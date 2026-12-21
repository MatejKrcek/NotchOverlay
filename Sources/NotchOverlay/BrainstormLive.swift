import Foundation

/// Brainstorm: živý přepis jednoho mikrofonu. Stránka posílá zvuk (24 kHz mono PCM16)
/// přes /ws, tahle třída ho přeposílá do OpenAI Realtime a výsledky vrací stránce.
/// Prohlížeč neumí u WebSocketu poslat hlavičku s klíčem, proto jde zvuk přes appku.
///
/// Zvuk se posílá jen během řeči (s 0,6 s předstihem), takže ticho se neplatí.
/// gpt-live-transcribe nemá serverovou detekci pauz: konec věty určuje tahle třída.
/// Všechno běží na jedné sériové frontě (`queue` serveru).
final class BrainstormLive: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private static let realtimeURL = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!
    private static let sampleRate = 24000   // Realtime přijímá jen 24 kHz mono PCM16
    private static let sub = 480            // 20 ms

    private let queue: DispatchQueue
    private let key: String?
    private let send: (String) -> Void
    private var session: URLSession?
    private var up: URLSessionWebSocketTask?
    private var open = false
    private var ready = false
    private var closed = false
    private var reportedFailure = false
    private var pendingUp: [String] = []
    private var options: Set<String> = ["languages", "delay"]

    // detekce řeči
    private var hist: [Double] = []
    private var floor = -70.0
    private var sinceFloor = 0
    private var onset = 0
    private var inUtt = false
    private var uttMs = 0
    private var speechMs = 0
    private var silenceMs = 0
    private var hadDelta = false
    private var lastDelta = 0.0
    private var lastSpeechAt = BrainstormLive.now()
    private var preroll: [[Int16]] = []
    private var prerollMs = 0.0
    private var speaking = false
    private var awaiting = 0   // věty odeslané k přepisu, na které ještě nepřišel výsledek
    private var idleTimer: DispatchSourceTimer?

    private static func now() -> Double { Date().timeIntervalSince1970 * 1000 }

    init(queue: DispatchQueue, key: String?, send: @escaping (String) -> Void) {
        self.queue = queue
        self.key = key
        self.send = send
        super.init()
        connect()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self, !self.inUtt, Self.now() - self.lastSpeechAt > 180_000 else { return }
            self.emit(["type": "idle"])
        }
        t.resume()
        idleTimer = t
    }

    private func emit(_ o: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) else { return }
        send(s)
    }

    // MARK: - OpenAI Realtime

    private func connect() {
        guard let key, !key.isEmpty else {
            emit(["type": "error", "code": "key", "message": "The OpenAI API key is missing."])
            return
        }
        let delegateQueue = OperationQueue()
        delegateQueue.underlyingQueue = queue
        delegateQueue.maxConcurrentOperationCount = 1
        let s = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: delegateQueue)
        var req = URLRequest(url: Self.realtimeURL)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let task = s.webSocketTask(with: req)
        task.maximumMessageSize = 4 << 20
        session = s
        up = task
        task.resume()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        queue.async { [self] in
            guard !closed else { return }
            open = true
            webSocketTask.send(.string(sessionUpdate())) { _ in }
            receive()
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        queue.async { [self] in
            open = false
            ready = false
            if !closed && !reportedFailure {
                reportedFailure = true
                emit(["type": "closed", "code": closeCode.rawValue,
                      "reason": reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""])
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        queue.async { [self] in
            open = false
            ready = false
            guard !closed, !reportedFailure else { return }
            reportedFailure = true
            let status = (task.response as? HTTPURLResponse)?.statusCode
            if status == 401 {
                emit(["type": "error", "code": "key", "message": "OpenAI rejected the key. Check your OpenAI API key."])
            } else {
                BrainstormLog.log("[realtime] spojení selhalo: \(error.localizedDescription) (HTTP \(status.map(String.init) ?? "-"))")
                emit(["type": "error", "message": "Couldn't connect to OpenAI."])
            }
            emit(["type": "closed", "code": 1006, "reason": ""])
        }
    }

    private func receive() {
        up?.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                if case .success(let message) = result {
                    switch message {
                    case .string(let s): self.onUpstream(s)
                    case .data(let d): self.onUpstream(String(decoding: d, as: UTF8.self))
                    @unknown default: break
                    }
                    self.receive()
                }
            }
        }
    }

    /// Stejný tvar jako v appce transcribe, jen bližší mikrofon a čeština.
    private func sessionUpdate() -> String {
        var transcription: [String: Any] = ["model": BrainstormAI.transcribeModel]
        if options.contains("languages") { transcription["languages"] = BrainstormAI.languages }
        if options.contains("delay") { transcription["delay"] = "low" }
        let o: [String: Any] = [
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": Self.sampleRate],
                        "transcription": transcription,
                        "turn_detection": NSNull(),
                        "noise_reduction": ["type": "near_field"],
                    ],
                ],
            ],
        ]
        let d = (try? JSONSerialization.data(withJSONObject: o)) ?? Data()
        return String(decoding: d, as: UTF8.self)
    }

    private func onUpstream(_ raw: String) {
        guard let ev = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
              let type = ev["type"] as? String else { return }
        switch type {
        case "session.created", "transcription_session.created":
            // Pojistka: kdyby potvrzení nastavení nepřišlo, po 3 s jedeme dál s tím, co server má.
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.markReady() }
        case "session.updated", "transcription_session.updated":
            markReady()
        case "conversation.item.input_audio_transcription.delta":
            if let delta = ev["delta"] as? String, !delta.isEmpty {
                hadDelta = true
                lastDelta = Self.now()
                emit(["type": "delta", "item": ev["item_id"] ?? "", "text": delta])
            }
        case "input_audio_buffer.committed":
            emit(["type": "committed", "item": ev["item_id"] ?? ""])
        case "conversation.item.input_audio_transcription.completed":
            awaiting = max(0, awaiting - 1)
            emit(["type": "done", "item": ev["item_id"] ?? "", "text": ev["transcript"] as? String ?? "",
                  "pending": awaiting])
        case "conversation.item.input_audio_transcription.failed":
            awaiting = max(0, awaiting - 1)
            let msg = (ev["error"] as? [String: Any])?["message"] as? String ?? "transcription failed"
            emit(["type": "turn_error", "item": ev["item_id"] ?? "", "message": msg, "pending": awaiting])
        case "error":
            let msg = (ev["error"] as? [String: Any])?["message"] as? String ?? "unknown error"
            // Když server odmítne volitelné nastavení, zahodí se a relace se nastaví znovu.
            for opt in ["languages", "delay"] where options.contains(opt) && msg.lowercased().contains(opt) {
                BrainstormLog.log("[realtime] server odmítl '\(opt)', zkouším bez něj: \(msg)")
                options.remove(opt)
                up?.send(.string(sessionUpdate())) { _ in }
                return
            }
            let low = msg.lowercased()
            if low.contains("buffer too small") || low.contains("empty") {
                awaiting = max(0, awaiting - 1)
                return
            }
            BrainstormLog.log("[realtime] chyba: \(msg)")
            // Neplatný klíč hlásí OpenAI až po připojení; stránka pak otevře okno pro klíč.
            if (ev["error"] as? [String: Any])?["code"] as? String == "invalid_api_key" {
                emit(["type": "error", "code": "key", "message": "OpenAI rejected the key. Check your OpenAI API key."])
            } else {
                emit(["type": "error", "message": msg])
            }
        default:
            break
        }
    }

    private func markReady() {
        guard !ready, !closed, open, let up else { return }
        ready = true
        for m in pendingUp { up.send(.string(m)) { _ in } }
        pendingUp = []
        emit(["type": "ready", "model": BrainstormAI.transcribeModel])
    }

    private func sendUp(_ m: String) {
        if ready, open, let up { up.send(.string(m)) { _ in } }
        else if pendingUp.count < 400 { pendingUp.append(m) }
    }

    private func append(_ pcm: [Int16]) {
        let b64 = pcm.withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString()
        sendUp("{\"type\":\"input_audio_buffer.append\",\"audio\":\"\(b64)\"}")
    }

    // MARK: - Zvuk ze stránky

    /// Binární zpráva ze stránky: little-endian PCM16.
    func audio(_ bytes: [UInt8]) {
        let n = bytes.count / 2
        var pcm = [Int16](repeating: 0, count: n)
        for i in 0..<n { pcm[i] = Int16(bitPattern: UInt16(bytes[2 * i]) | UInt16(bytes[2 * i + 1]) << 8) }
        audio(pcm)
    }

    private func audio(_ pcm: [Int16]) {
        var startedHere = false
        var i = 0
        while i + Self.sub <= pcm.count {
            var sum = 0.0
            for j in i..<(i + Self.sub) {
                let v = Double(pcm[j])
                sum += v * v
            }
            let db = 20 * log10((sum / Double(Self.sub)).squareRoot() / 32768 + 1e-9)
            hist.append(db)
            if hist.count > 500 { hist.removeFirst() }   // posledních 10 s
            sinceFloor += 1
            if sinceFloor >= 25 {
                sinceFloor = 0
                let sorted = hist.sorted()
                floor = sorted[Int(Double(sorted.count) * 0.1)]
            }
            let speech = db > max(floor + 10, -52)
            if !inUtt {
                onset = speech ? onset + 1 : 0
                if onset >= 3 {
                    inUtt = true
                    startedHere = true
                    uttMs = 0; speechMs = 0; silenceMs = 0
                    hadDelta = false
                }
            } else {
                uttMs += 20
                if speech { speechMs += 20; silenceMs = 0 } else { silenceMs += 20 }
            }
            if speech { lastSpeechAt = Self.now() }
            i += Self.sub
        }

        if inUtt {
            if startedHere {
                for p in preroll { append(p) }
                preroll = []
                prerollMs = 0
            }
            append(pcm)
        } else {
            preroll.append(pcm)
            prerollMs += Double(pcm.count) / Double(Self.sampleRate) * 1000
            while prerollMs > 600 && preroll.count > 1 {
                prerollMs -= Double(preroll.removeFirst().count) / Double(Self.sampleRate) * 1000
            }
        }
        setSpeaking(inUtt && silenceMs < 300)

        if inUtt {
            let wordsStopped = hadDelta && Self.now() - lastDelta > 1200 && silenceMs >= 300
            if silenceMs >= 800 || wordsStopped || (uttMs >= 20_000 && silenceMs >= 200) || uttMs >= 30_000 {
                endUtterance()
            }
        }
    }

    private func setSpeaking(_ v: Bool) {
        guard v != speaking else { return }
        speaking = v
        emit(["type": "vad", "speaking": v])
    }

    private func endUtterance() {
        guard inUtt else { return }
        inUtt = false
        onset = 0
        if speechMs >= 200 {
            awaiting += 1
            sendUp("{\"type\":\"input_audio_buffer.commit\"}")
        } else {
            sendUp("{\"type\":\"input_audio_buffer.clear\"}")
        }
        setSpeaking(false)
    }

    /// Textová zpráva ze stránky: {type: "stop" | "commit"}.
    func control(_ msg: [String: Any]) {
        let type = msg["type"] as? String
        if type == "stop" || type == "commit" { endUtterance() }
        // Při vypnutí mikrofonu: když už se nic nepřepisuje, stránka může skončit hned.
        if type == "stop" { emit(["type": "stopping", "pending": awaiting]) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        idleTimer?.cancel()
        idleTimer = nil
        up?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()   // URLSession drží delegáta, dokud se nezruší
        up = nil
        session = nil
    }
}
