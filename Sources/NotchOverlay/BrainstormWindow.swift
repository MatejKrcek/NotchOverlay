import AppKit
import WebKit

/// Brainstorm: okno s myšlenkovou mapou. Mluvíš nahlas a z řeči roste mapa koleček,
/// vpravo dole jsou karty s perspektivami a otázkami. Stránka běží z BrainstormServer
/// (127.0.0.1), mikrofon povoluje jen jí. Zavření okna stránku uloží a zahodí
/// (mikrofon se tím vypne), další otevření ji načte znovu.
final class BrainstormWindowController: NSObject, NSWindowDelegate, WKUIDelegate, WKNavigationDelegate,
    WKDownloadDelegate {
    static let shared = BrainstormWindowController()

    private var window: NSWindow?
    private var web: WKWebView?
    private var port: UInt16?
    private var closing = false
    private var downloadTargets: [ObjectIdentifier: URL] = [:]

    /// Otevře okno. `newSession`: předchozí mapa jde do historie a začne se prázdná.
    func present(newSession: Bool = false) {
        BrainstormEditMenu.install()
        BrainstormServer.shared.start { [weak self] port in
            guard let self else { return }
            guard let port else {
                let a = NSAlert()
                a.messageText = "Brainstorm couldn't start"
                a.informativeText = "The local server for the brainstorm page didn't start."
                NSApp.activate(ignoringOtherApps: true)
                a.runModal()
                return
            }
            self.show(port: port, newSession: newSession)
        }
    }

    var isOpen: Bool { window?.isVisible == true }

    private func show(port: UInt16, newSession: Bool) {
        self.port = port
        let w = window ?? makeWindow()
        if let web, web.url?.host == "127.0.0.1" {
            if newSession { web.evaluateJavaScript("window.brainstormNew && window.brainstormNew()") }
        } else {
            let web = makeWebView()
            w.contentView = web
            self.web = web
            var c = URLComponents(string: "http://127.0.0.1:\(port)/")!
            if newSession { c.queryItems = [URLQueryItem(name: "new", value: "1")] }
            web.load(URLRequest(url: c.url!))
        }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let visible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let size = NSSize(width: min(1380, visible.width * 0.9), height: min(900, visible.height * 0.9))
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Brainstorm"
        w.minSize = NSSize(width: 760, height: 520)
        w.isReleasedWhenClosed = false
        w.tabbingMode = .disallowed
        w.delegate = self
        if !w.setFrameUsingName("NotchOverlayBrainstorm") { w.center() }
        w.setFrameAutosaveName("NotchOverlayBrainstorm")
        window = w
        return w
    }

    private func makeWebView() -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let v = WKWebView(frame: .zero, configuration: cfg)
        v.uiDelegate = self
        v.navigationDelegate = self
        v.allowsMagnification = false
        if #available(macOS 13.3, *) { v.isInspectable = true }
        return v
    }

    // MARK: - Zavření: uložit, pak stránku zahodit (vypne mikrofon)

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !closing, let web else { return true }
        closing = true
        var done = false
        let finish = { [weak self] in
            guard !done else { return }
            done = true
            sender.close()
            self?.closing = false
        }
        web.callAsyncJavaScript("if (window.brainstormFlush) await window.brainstormFlush();", arguments: [:],
                                in: nil, in: .page) { _ in finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: finish)   // stránka neodpovídá
        return false
    }

    func windowWillClose(_ notification: Notification) {
        web?.stopLoading()
        web?.removeFromSuperview()
        web = nil
        window?.contentView = nil
    }

    // MARK: - Mikrofon jen pro vlastní stránku

    private func isOwnPage(_ url: URL?) -> Bool {
        guard let url, let port else { return false }
        return url.scheme == "http" && (url.host == "127.0.0.1" || url.host == "localhost") && url.port == Int(port)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let own = (origin.host == "127.0.0.1" || origin.host == "localhost") && origin.port == Int(port ?? 0)
        decisionHandler(own && type == .microphone ? .grant : .deny)
    }

    // MARK: - Odkazy ven do prohlížeče, export jako stažení

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        guard let url = action.request.url, action.targetFrame?.isMainFrame ?? true else {
            decisionHandler(.allow)
            return
        }
        if isOwnPage(url) || ["about", "blob", "data"].contains(url.scheme ?? "") {
            decisionHandler(.allow)
            return
        }
        if action.navigationType == .linkActivated { NSWorkspace.shared.open(url) }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, url.scheme == "https" || url.scheme == "http" { NSWorkspace.shared.open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        let id = ObjectIdentifier(download)
        let decide: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .OK, let url = panel.url else { completionHandler(nil); return }
            try? FileManager.default.removeItem(at: url)   // přepsání panel už potvrdil
            self?.downloadTargets[id] = url
            completionHandler(url)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: decide) } else { decide(panel.runModal()) }
    }

    func downloadDidFinish(_ download: WKDownload) {
        downloadTargets[ObjectIdentifier(download)] = nil
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadTargets[ObjectIdentifier(download)] = nil
        BrainstormLog.log("export se nepovedl: \(error.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Spadlý obsah stránky: načíst znovu (plocha je uložená na disku).
        webView.reload()
    }
}

/// Appka v menu baru nemá hlavní menu, takže ⌘C/⌘V/⌘Z/⌘A v polích nefungují.
/// Skryté hlavní menu s Úpravami je zapne (v okně Brainstormu i u pole s klíčem).
enum BrainstormEditMenu {
    static func install() {
        if let menu = NSApp.mainMenu, menu.items.contains(where: { $0.submenu?.title == "Edit" }) { return }
        let main = NSApp.mainMenu ?? NSMenu()
        if main.items.isEmpty {
            let appItem = NSMenuItem()
            let appMenu = NSMenu(title: "NotchOverlay")
            appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
            appItem.submenu = appMenu
            main.addItem(appItem)
        }
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
}

/// Vývojářský režim: jen Brainstorm, bez islandu, účtů a kvót (nesahá na jejich Keychain).
///   NotchOverlay --brainstorm-test <port> <složka dat> [složka stránky] [--window]
/// Klíč bere z proměnné OPENAI_API_KEY a drží ho jen v paměti.
enum BrainstormDev {
    static func handle(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--brainstorm-test") else { return false }
        let rest = Array(args[(i + 1)...]).filter { !$0.hasPrefix("--") }
        let server = BrainstormServer.shared
        BrainstormLog.verbose = true
        if let p = rest.first.flatMap(UInt16.init) { server.config.port = p }
        if rest.count > 1 { server.config.dataDir = URL(fileURLWithPath: rest[1], isDirectory: true) }
        if rest.count > 2 { server.config.webDir = URL(fileURLWithPath: rest[2], isDirectory: true) }
        var memoryKey = ProcessInfo.processInfo.environment["OPENAI_API_KEY"].flatMap { $0.isEmpty ? nil : $0 }
        server.readKey = { memoryKey }
        server.saveKey = { memoryKey = $0; return true }
        if args.contains("--window") {
            BrainstormWindowController.shared.present()
        } else {
            server.start { port in BrainstormLog.log("ready \(port.map(String.init) ?? "FAILED")") }
        }
        return true
    }
}
