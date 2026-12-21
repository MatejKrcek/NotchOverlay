import Foundation

/// Brainstorm: volání OpenAI Responses API. Z toho, co člověk řekl, dělá změny
/// myšlenkové mapy, karty s perspektivami a otázkami a shrnutí pro export.
/// Klíč patří uživateli (BrainstormKey), stránka ho nikdy nevidí.
enum BrainstormAI {
    struct Failure: Error {
        let status: Int
        let message: String
    }

    // Názvy modelů na jednom místě. Mapu, otázky a shrnutí jde přepsat přes
    // `defaults write com.matejkrcek.notchoverlay brainstormMapModel <model>` (a Coach),
    // úroveň uvažování hotových vět přes brainstormMapEffort.
    static let transcribeModel = "gpt-live-transcribe"
    static let languages = ["en", "cs"]
    static var mapModel: String { UserDefaults.standard.string(forKey: "brainstormMapModel") ?? "gpt-6-luna" }
    static var mapEffort: String { UserDefaults.standard.string(forKey: "brainstormMapEffort") ?? "low" }
    static var coachModel: String { UserDefaults.standard.string(forKey: "brainstormCoachModel") ?? "gpt-6.1-sol" }
    static let coachEffort = "low"
    static let fallbackModel = "gpt-6-luna"

    private static let responsesURL = URL(string: "https://api.openai.com/v1/responses")!
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForResource = 200
        return URLSession(configuration: c)
    }()

    /// Naváže spojení s OpenAI dopředu (TLS, HTTP/2), aby první zakreslení po zapnutí
    /// mikrofonu nečekalo na připojení. Seznam modelů nic nestojí.
    static func warmUp(key: String) {
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
        req.timeoutInterval = 10
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    // MARK: - Responses API

    static func respond(key: String, model: String, effort: String, instructions: String, input: String,
                        name: String, schema: [String: Any], maxTokens: Int, priority: Bool = false,
                        timeout: TimeInterval, attempts: Int = 4) async throws -> Any {
        var body: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "input": input,
            "reasoning": ["effort": effort],
            "text": ["format": ["type": "json_schema", "name": name, "schema": schema, "strict": true]],
            "max_output_tokens": maxTokens,
            "store": false,
        ]
        if priority { body["service_tier"] = "priority" }

        for attempt in 0..<attempts {
            var req = URLRequest(url: responsesURL)
            req.httpMethod = "POST"
            req.timeoutInterval = timeout
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: req)
            } catch let e as URLError where e.code == .timedOut {
                throw Failure(status: 504, message: "OpenAI didn't answer in time.")
            } catch {
                throw Failure(status: 502, message: "Couldn't connect to OpenAI: \(error.localizedDescription)")
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]

            if !(200..<300).contains(status) {
                let msg = ((json["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(status)"
                let low = msg.lowercased()
                if status == 400, body["service_tier"] != nil, low.contains("service_tier") {
                    body["service_tier"] = nil
                    continue
                }
                if status == 400, body["reasoning"] != nil, low.contains("reasoning") || low.contains("effort") {
                    body["reasoning"] = nil
                    continue
                }
                if status == 404 || low.contains("model"), body["model"] as? String != fallbackModel {
                    BrainstormLog.log("[responses] model \(body["model"] ?? "") nejde (\(msg)), přepínám na \(fallbackModel)")
                    body["model"] = fallbackModel
                    continue
                }
                throw Failure(status: status, message: msg)
            }

            // Model občas vrátí víc zpráv: bere se první text, který je platný JSON.
            for item in json["output"] as? [[String: Any]] ?? [] where item["type"] as? String == "message" {
                for c in item["content"] as? [[String: Any]] ?? [] where c["type"] as? String == "output_text" {
                    if let text = c["text"] as? String, let d = text.data(using: .utf8),
                       let parsed = try? JSONSerialization.jsonObject(with: d) {
                        return parsed
                    }
                }
            }
            let resultStatus = json["status"] as? String
            let reason = (json["incomplete_details"] as? [String: Any])?["reason"] as? String ?? "-"
            BrainstormLog.log("[responses] \(body["model"] ?? ""): nečitelná odpověď (status \(resultStatus ?? "-"), \(reason))")
            if attempt < 3 && resultStatus != "incomplete" { continue }   // ojedinělý výpadek formátu
            throw Failure(status: 502, message: resultStatus == "incomplete"
                          ? "The answer didn't fit the limit." : "The model didn't return a readable answer.")
        }
        throw Failure(status: 502, message: "The model rejected every setting.")
    }

    // MARK: - Jazyk

    // Jazyk výstupu se určuje tady, ne v modelu: model věty se smíšenými slovy hodnotí
    // pokaždé jinak. Počítají se stavební slova věty (anglická proti českým) a česká slova
    // s diakritikou. Slova společná oběma jazykům (a, to, do, i, by, my, on, no, pro, us,
    // okay, next) se nepočítají. Čeština s anglickými termíny tak zůstane česká,
    // střídání celých českých a anglických vět dá angličtinu.
    private static let englishWords: Set<String> = [
        "the", "and", "is", "are", "was", "were", "be", "been", "being", "am", "it", "its", "it's",
        "this", "that", "these", "those", "what", "which", "who", "how", "why", "when", "where",
        "of", "for", "with", "from", "about", "into", "in", "at", "or", "but", "so", "if", "then",
        "than", "because", "we", "you", "they", "he", "she", "me", "our", "your", "their", "his",
        "her", "them", "i'm", "i've", "i'd", "i'll", "we're", "you're", "they're", "don't",
        "doesn't", "didn't", "can't", "won't", "isn't", "aren't", "that's", "there's", "let's",
        "have", "has", "had", "does", "did", "will", "would", "can", "could", "should", "must",
        "need", "want", "think", "maybe", "also", "just", "really", "very", "some", "any", "all",
        "each", "every", "not", "there", "here", "one", "two", "three", "first", "second", "third",
        "like", "get", "make", "going", "know", "yes", "lot", "much", "many", "more", "most",
    ]
    private static let czechWords: Set<String> = [
        "je", "jsem", "jsi", "jsme", "jste", "jsou", "byl", "byla", "bylo", "byli", "bude", "budu",
        "budeme", "se", "si", "ze", "že", "ale", "nebo", "tak", "jak", "když", "jestli", "aby",
        "protože", "takže", "který", "která", "které", "co", "kdo", "kde", "proč", "kam", "už",
        "ještě", "taky", "také", "jen", "jenom", "asi", "moc", "hodně", "prostě", "vlastně", "jako",
        "teď", "pak", "potom", "tam", "tady", "tohle", "toto", "ten", "ta", "ty", "na", "v", "ve",
        "z", "k", "ke", "s", "u", "o", "od", "po", "při", "za", "před", "mezi", "bez", "mi", "mě",
        "mně", "nás", "vás", "jeho", "její", "jejich", "můj", "moje", "náš", "naše", "hele", "jo",
        "ne", "ano", "něco", "nic", "všechno", "mám", "máme", "má", "máš", "mít", "chci", "chceme",
        "musím", "musíme", "můžu", "můžeme", "není", "nejsou", "bych", "bychom", "jenže", "teda",
    ]
    private static let czechLetters = CharacterSet(charactersIn: "áčďéěíňóřšťúůýžÁČĎÉĚÍŇÓŘŠŤÚŮÝŽ")

    /// "Czech" nebo "English" podle posledních 8 promluv. Prázdná řeč dá angličtinu.
    static func language(_ texts: [String]) -> String {
        let (cz, en) = languageCounts(texts)
        guard cz + en > 0 else { return "English" }
        return Double(en) / Double(cz + en) >= 0.25 ? "English" : "Czech"
    }

    /// Jde z těch textů vůbec poznat jazyk? (Jen jména a termíny nestačí.)
    static func hasLanguage(_ texts: [String]) -> Bool {
        let (cz, en) = languageCounts(texts)
        return cz + en > 0
    }

    private static func languageCounts(_ texts: [String]) -> (Int, Int) {
        var cz = 0, en = 0
        for text in texts.suffix(8) {
            let words = text.lowercased()
                .replacingOccurrences(of: "’", with: "'")
                .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
                .filter { !$0.isEmpty }
            for w in words {
                if englishWords.contains(w) { en += 1 }
                else if czechWords.contains(w) || w.rangeOfCharacter(from: czechLetters) != nil { cz += 1 }
            }
        }
        return (cz, en)
    }

    /// Poslední řádek vstupu pro model: v jakém jazyce psát.
    static func languageLine(_ texts: [String]) -> String {
        language(texts) == "Czech"
            ? "Language: write in Czech; keep the English terms they use."
            : "Language: write in English."
    }

    // MARK: - Schémata

    private static let types = ["topic", "idea", "question", "task", "risk", "fact"]
    private static let kinds = ["causes", "enables", "blocks"]
    private static let str: [String: Any] = ["type": "string"]

    /// Objekt pro strict json_schema: všechny vlastnosti povinné, nic navíc.
    private static func obj(_ props: KeyValuePairs<String, Any>) -> [String: Any] {
        var p: [String: Any] = [:]
        var required: [String] = []
        for (k, v) in props {
            p[k] = v
            required.append(k)
        }
        return ["type": "object", "additionalProperties": false, "required": required, "properties": p]
    }

    private static func array(_ items: Any) -> [String: Any] { ["type": "array", "items": items] }
    private static func oneOf(_ values: [String]) -> [String: Any] { ["type": "string", "enum": values] }

    static let mapSchema: [String: Any] = obj([
        "title": str,
        "add": array(obj(["id": str, "parent": str, "type": oneOf(types), "text": str])),
        "update": array(obj(["id": str, "text": str, "type": oneOf(types + ["keep"]), "parent": str])),
        "remove": array(str),
        "links_add": array(obj(["from": str, "to": str, "kind": oneOf(kinds), "label": str])),
        "links_remove": array(obj(["from": str, "to": str])),
    ])

    static let coachSchema: [String: Any] = obj([
        "perspectives": array(obj(["lens": str, "points": array(str)])),
        "questions": array(str),
    ])

    static let summarySchema: [String: Any] = obj([
        "summary": str,
        "key_points": array(str),
        "decisions": array(str),
        "open_questions": array(str),
        "next_steps": array(str),
        "risks": array(str),
    ])

    // MARK: - Pokyny pro model

    static let mapInstructions = """
    You keep a live mind map for one person who is thinking out loud, in English or Czech. You get the current map and their newest speech. Return a JSON patch that keeps the map a clear, SIMPLE picture of their thinking. It must read at a glance.

    The map is a tree of circles:
    - root: the central topic in the middle. Its label is the map title.
    - Every node has exactly one parent: another node id, or "root". The line from parent to child is how the map shows structure, so put every thought under the node it belongs to.
    - Text as short as possible: 1-3 words, at most 5. The parent gives the context: under "Where to fly" write "USA", not "Fly to the US next year". Under "Criteria" write "Safety", "Food", "Price". No verbs like "considering", no filler. (In Czech the same: under "Kam letět" write "USA", not "Letět příští rok do US"; under "Kritéria" write "Bezpečnost", "Jídlo", "Cena"; no "zvažuje".)
    - Group thoughts. When they list options, make one node for the choice (e.g. "Where to fly" / "Kam letět") with the options as its children. Keep the count they state: an option said as "A or B" ("North or South Korea" / "Severní nebo Jižní Korea") stays ONE node ("Korea"), so three options they announce are three nodes. When they list criteria, parameters, pros or cons, make one node like "Criteria" / "Kritéria" with one-word children. Criteria that apply to all options sit once under that node; never repeat them under each option and never link them to the options.
    - Main branches (children of root) are themes, 1-3 words.
    - types: topic = grouping node (a theme, "Where to fly", "Criteria"); idea = an option or proposal; question = an open question; task = a concrete next step; risk = a worry or obstacle; fact = known information, a number, a constraint or a decision.
    - links: cross-links are rare. Only between nodes in DIFFERENT branches, and only for a real dependency they state: causes (A leads to B), enables (B needs A first), blocks (A prevents B). Most patches have none and a whole map has a few at most. Never link siblings, never link a node to its parent, never use a link for "alternative" or "applies to".

    The examples show the form, not the language.

    Rules:
    - Language: write new and changed text in the language named on the last line of the input. In Czech keep the English terms they use ("Pricing", "Málo case studies"). Do not translate nodes the new speech does not touch. Never Slovak: a transcript that looks Slovak is misheard Czech.
    - Live transcription can mishear words or produce fragments in other languages. Infer the meaning and ignore the noise.
    - Never duplicate. If the new speech repeats or refines a node, change it in update.
    - If they change their mind or correct themselves, update, move (new parent) or remove nodes.
    - When the structure becomes clearer (e.g. they now say these were options), move existing nodes under a new grouping node with update.parent.
    - New ids are "n<number>", counting up from the next id given. A new node may have another new node as its parent.
    - Usually 0-5 new nodes per patch. Ignore filler, false starts and remarks to the app.
    - title: the central topic in 1-4 words, in the language named on the last line, when the map has no title, the old one no longer fits, or the old one is in the other language; otherwise "".
    - In update, "" for text or parent and "keep" for type mean no change.
    - Empty arrays when nothing applies.
    """

    static let rebuildNote = """


    This is a rebuild: the map is empty and you get the whole session at once. Build the complete map from it with the same rules: few nodes, 1-3 word labels, options and criteria grouped, cross-links only for real stated dependencies. Write the whole map, title included, in the language named on the last line of the input.
    """

    static let coachInstructions = """
    You are a sharp thinking partner for someone who is brainstorming out loud. You see their mind map and what they said recently. Help them think better, not more. Each item is shown on a small swipeable card, so be SHORT.

    Return:
    - perspectives: exactly 2. Each is a lens they have not used yet. lens: 2-4 words (e.g. "Customer view", "A year from now", "If it failed", "Opposite assumption", "Smallest first step", "What a competitor would do"; in Czech e.g. "Pohled zákazníka", "Za rok", "Kdyby to selhalo"). points: 2-3 bullet points, each at most 8 words, telegraphic, applied to THEIR content with their specifics. No full sentences, no filler.
    - questions: exactly 3 questions they should ask themselves now, each at most 14 words. Specific to the board: expose hidden assumptions, missing pieces, contradictions, priorities and the next decisive step. No generic coaching questions.

    Language: the one named on the last line of the input. In Czech use the informal "ty" and keep their English terms. Never Slovak. Do not repeat or paraphrase the earlier prompts listed in the input.
    """

    static let summaryInstructions = """
    You write the summary of a brainstorming session that someone did out loud. You get their mind map and the full transcript of what they said.

    Return:
    - summary: 3-6 sentences. What they were thinking about, where they got to, and what matters most. Concrete, with their specifics.
    - key_points: the main ideas and conclusions, 3-8 items.
    - decisions: what they decided. Only real decisions they stated; an empty list if none.
    - open_questions: questions that are still open.
    - next_steps: concrete next steps they mentioned or that clearly follow, each starting with a verb.
    - risks: worries, risks and obstacles they named.

    Language: the one named on the last line of the input. In Czech keep their English terms. Plain and short sentences, no filler. Never Slovak. Do not invent facts that are not in the board or the transcript.
    """

    // MARK: - Vstupy

    /// Hodnota z JSONu jako text (jako `${x}` v JS).
    private static func s(_ v: Any?) -> String {
        switch v {
        case let x as String: return x
        case nil, is NSNull: return ""
        case let x?: return "\(x)"
        }
    }

    /// Mapa jako odsazený strom pro model: `id | type | text`.
    static func boardText(_ b: [String: Any]) -> String {
        let nodes = b["nodes"] as? [[String: Any]] ?? []
        let ids = Set(nodes.map { s($0["id"]) })
        var kids: [String: [[String: Any]]] = [:]
        for n in nodes {
            let parent = s(n["parent"])
            kids[!parent.isEmpty && ids.contains(parent) ? parent : "root", default: []].append(n)
        }
        var out: [String] = []
        func walk(_ id: String, _ depth: Int) {
            for n in kids[id] ?? [] {
                out.append("\(String(repeating: "  ", count: depth))- \(s(n["id"])) | \(s(n["type"])) | \(s(n["text"]))")
                if depth < 12 { walk(s(n["id"]), depth + 1) }
            }
        }
        walk("root", 0)
        let linkLines = (b["links"] as? [[String: Any]] ?? [])
            .map { "\(s($0["from"])) -> \(s($0["to"])) | \(s($0["kind"])) | \(s($0["label"]))" }
        let links = linkLines.isEmpty ? "(none)" : linkLines.joined(separator: "\n")
        let free = (b["free"] as? [[String: Any]] ?? []).map { "- \(s($0["id"])) | \(s($0["text"]))" }
        let title = s(b["title"])
        var text = "Map title (root): \(title.isEmpty ? "(untitled)" : title)\n\nTree under root (id | type | text):\n"
            + (out.isEmpty ? "(empty)" : out.joined(separator: "\n"))
            + "\n\nCross-links (from -> to | kind | label):\n\(links)"
        if !free.isEmpty {
            text += "\n\nNotes the person placed by hand outside the tree (context only; never update, move or remove them):\n"
                + free.joined(separator: "\n")
        }
        return text
    }

    /// Posledních `n` položek jako odrážky.
    private static func lines(_ a: Any?, _ n: Int) -> String {
        let items = (a as? [Any] ?? []).suffix(n).map { "- " + String(s($0).prefix(2000)) }
        return items.isEmpty ? "(none)" : items.joined(separator: "\n")
    }

    /// Promluvy jako texty (pro určení jazyka).
    private static func speechList(_ a: Any?) -> [String] {
        (a as? [Any] ?? []).map { s($0) }.filter { !$0.isEmpty }
    }

    private static func nextId(_ p: [String: Any]) -> Int {
        let n = (p["next"] as? [String: Any])?["n"]
        if let i = n as? Int, i > 0 { return i }
        if let d = n as? Double, d >= 1 { return Int(d) }
        return 1
    }

    // MARK: - Akce stránky

    static func mapPatch(_ p: [String: Any], key: String) async throws -> Any {
        let board = boardText(p["board"] as? [String: Any] ?? [:])
        if p["rebuild"] as? Bool == true {
            let text = String(s(p["text"]).prefix(60_000))
            let tail = text.split(separator: "\n").map(String.init)
            let input = "\(board)\n\nWhole session, in order (build the map from it):\n\(text)\n\nNext id: n\(nextId(p))\n\n\(languageLine(tail))"
            return try await respond(key: key, model: mapModel, effort: mapEffort,
                                     instructions: mapInstructions + rebuildNote, input: input,
                                     name: "board_patch", schema: mapSchema, maxTokens: 10_000,
                                     priority: true, timeout: 90)
        }
        let text = String(s(p["text"]).prefix(8000))
        let speech = speechList(p["recent"]) + [text]
        if p["partial"] as? Bool == true {
            // Kousek rozpracované věty: rychle a bez opakování. Když z něj ještě nejde poznat
            // jazyk (jen jméno nebo termín), počká se na další slova.
            guard hasLanguage(speech) else { return emptyPatch }
            let input = "\(board)\n\nRecent speech (already on the board, context only):\n\(lines(p["recent"], 6))\n\nNew speech, still being spoken (put this on the board):\n\(text)\n\nThis speech is live: they are in the middle of the sentence. Put on the map only the thoughts that are already clear and ignore an unfinished end. The rest of the sentence comes in the next patch, so do not guess it.\n\nNext id: n\(nextId(p))\n\n\(languageLine(speech))"
            return try await respond(key: key, model: mapModel, effort: "none", instructions: mapInstructions,
                                     input: input, name: "board_patch", schema: mapSchema, maxTokens: 2000,
                                     priority: true, timeout: 4, attempts: 1)
        }
        // Název z nedořečené věty: hotová věta ho smí vylepšit.
        // Hesla z kousků téže věty: hotová věta je přepíše, sloučí nebo smaže, aby byla v mapě jednou.
        let provisional = (p["provisional"] as? [Any] ?? []).map { s($0) }.filter { !$0.isEmpty }.prefix(40)
        let provisionalNote = provisional.isEmpty ? "" :
            "Nodes \(provisional.joined(separator: ", ")) were drawn from fragments of this same speech while it was still being spoken. They are provisional: update, merge or remove them so that this speech is on the map once, with no near-duplicates, in the language named on the last line.\n\n"
        let titleNote = p["titleDraft"] as? Bool == true
            ? "The map title was set from an unfinished sentence. In this patch always return a title again: the central topic of the whole map in 1-4 words, judged from everything said so far (the same title is fine if it already fits).\n\n" : ""
        let input = "\(board)\n\nRecent speech (already on the board, context only):\n\(lines(p["recent"], 6))\n\nNew speech (put this on the board):\n\(text)\n\n\(provisionalNote)\(titleNote)Next id: n\(nextId(p))\n\n\(languageLine(speech))"
        return try await respond(key: key, model: mapModel, effort: mapEffort, instructions: mapInstructions,
                                 input: input, name: "board_patch", schema: mapSchema, maxTokens: 4000,
                                 priority: true, timeout: 45)
    }

    private static let emptyPatch: [String: Any] = ["title": "", "add": [], "update": [], "remove": [],
                                                     "links_add": [], "links_remove": []]

    static func coach(_ p: [String: Any], key: String) async throws -> Any {
        let input = "\(boardText(p["board"] as? [String: Any] ?? [:]))\n\nRecent speech:\n\(lines(p["recent"], 12))\n\nEarlier prompts (do not repeat):\n\(lines(p["avoid"], 20))\n\n\(languageLine(speechList(p["recent"])))"
        return try await respond(key: key, model: coachModel, effort: coachEffort, instructions: coachInstructions,
                                 input: input, name: "coach", schema: coachSchema, maxTokens: 6000, timeout: 90)
    }

    static func summarize(_ p: [String: Any], key: String) async throws -> Any {
        let list = speechList(p["transcript"])
        let tail = String(list.joined(separator: "\n").suffix(400_000))
        let input = "\(boardText(p["board"] as? [String: Any] ?? [:]))\n\nFull transcript:\n\(tail.isEmpty ? "(empty)" : tail)\n\n\(languageLine(list))"
        return try await respond(key: key, model: coachModel, effort: coachEffort, instructions: summaryInstructions,
                                 input: input, name: "summary", schema: summarySchema, maxTokens: 8000, timeout: 150)
    }
}

/// Záznam brainstormu: do systémového logu, v testovacím režimu i na výstup.
enum BrainstormLog {
    nonisolated(unsafe) static var verbose = false

    static func log(_ s: String) {
        if verbose {
            print("[brainstorm] " + s)
            fflush(stdout)
        } else {
            NSLog("[brainstorm] %@", s)
        }
    }
}
