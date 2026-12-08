import Foundation

/// Минимальный клиент Agent Client Protocol (JSON-RPC 2.0 поверх stdio, одна строка = одно сообщение).
final class ACPClient {
    typealias JSON = [String: Any]

    let engine: Engine
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private var buffer = Data()
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<JSON, Error>] = [:]
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "acp.write")

    /// session/update и прочие уведомления агента
    var onNotification: ((String, JSON) -> Void)?
    var onExit: ((Int32) -> Void)?
    private(set) var stderrTail = ""

    var pid: Int32 { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    init(engine: Engine, cwd: String, env: [String: String] = [:]) {
        self.engine = engine
        process.executableURL = URL(fileURLWithPath: Paths.adapter(for: engine))
        process.arguments = Paths.adapterArgs(for: engine)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = UserEnv.merged.merging(env) { $1 }   // ключи из моего шелла + порт задачи
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    func start() throws {
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { return }
            self?.consume(d)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            self.lock.lock()
            self.stderrTail = String((self.stderrTail + s).suffix(4000))
            self.lock.unlock()
        }
        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            self.stdoutPipe.fileHandleForReading.readabilityHandler = nil
            self.stderrPipe.fileHandleForReading.readabilityHandler = nil
            self.lock.lock()
            let waiting = self.pending
            self.pending = [:]
            self.lock.unlock()
            for (_, c) in waiting {
                c.resume(throwing: ACPError.exited(p.terminationStatus, self.stderrTail))
            }
            self.onExit?(p.terminationStatus)
        }
        try process.run()
    }

    func terminate() {
        guard process.isRunning else { return }
        // гасим всё дерево агента, а не только адаптер
        ProcessTree.killTree(root: process.processIdentifier)
    }

    // MARK: - JSON-RPC

    func request(_ method: String, _ params: JSON) async throws -> JSON {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSON, Error>) in
            lock.lock()
            let id = nextId
            nextId += 1
            pending[id] = c
            lock.unlock()
            send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        }
    }

    private func respond(id: Any, result: JSON) {
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func respondError(id: Any, code: Int, message: String) {
        send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func send(_ obj: JSON) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        ACPLog.write("→ \(engine.rawValue) \(obj["method"] ?? "response") id=\(obj["id"] ?? "-")")
        data.append(0x0A)
        let h = stdinPipe.fileHandleForWriting
        writeQueue.async { try? h.write(contentsOf: data) }
    }

    private func consume(_ d: Data) {
        lock.lock()
        buffer.append(d)
        var lines: [Data] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer.subdata(in: buffer.startIndex..<nl))
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        lock.unlock()
        for line in lines where !line.isEmpty {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? JSON else { continue }
            handle(obj)
        }
    }

    private func handle(_ m: JSON) {
        let method = m["method"] as? String
        if method != "session/update" { ACPLog.write("← \(engine.rawValue) \(method ?? "result") id=\(m["id"] ?? "-") \(m["error"] != nil ? "ERROR \(m["error"]!)" : "")") }
        if let method, let id = m["id"] {
            handleAgentRequest(id: id, method: method, params: m["params"] as? JSON ?? [:])
            return
        }
        if let method {
            onNotification?(method, m["params"] as? JSON ?? [:])
            return
        }
        guard let id = (m["id"] as? Int) ?? (m["id"] as? NSNumber)?.intValue else { return }
        lock.lock()
        let c = pending.removeValue(forKey: id)
        lock.unlock()
        if let err = m["error"] as? JSON {
            var text = err["message"] as? String ?? "\(err)"
            if let data = err["data"] as? JSON, let inner = data["message"] as? String {
                // у Codex настоящая причина лежит во вложенном JSON
                if let d = inner.data(using: .utf8), let o = (try? JSONSerialization.jsonObject(with: d)) as? JSON,
                   let e = o["error"] as? JSON, let msg = e["message"] as? String { text += ": " + msg } else { text += ": " + inner }
            }
            c?.resume(throwing: ACPError.rpc(text))
        } else {
            c?.resume(returning: m["result"] as? JSON ?? [:])
        }
    }

    /// Запросы агента к клиенту. Агенты работают в dangerous-режиме: разрешения одобряем сами.
    private func handleAgentRequest(id: Any, method: String, params: JSON) {
        switch method {
        case "session/request_permission":
            let options = params["options"] as? [JSON] ?? []
            let pick = options.first { ($0["kind"] as? String) == "allow_always" }
                ?? options.first { ($0["kind"] as? String) == "allow_once" }
                ?? options.first
            if let optionId = pick?["optionId"] as? String {
                respond(id: id, result: ["outcome": ["outcome": "selected", "optionId": optionId]])
            } else {
                respond(id: id, result: ["outcome": ["outcome": "cancelled"]])
            }
            onNotification?("pult/permission_auto", params)
        default:
            respondError(id: id, code: -32601, message: "Пульт не поддерживает \(method)")
        }
    }
}

enum ACPError: LocalizedError {
    case rpc(String)
    case exited(Int32, String)
    var errorDescription: String? {
        switch self {
        case .rpc(let m): return "ACP: \(m)"
        case .exited(let code, let tail): return "Агент завершился (код \(code)). \(tail.suffix(400))"
        }
    }
}

/// Сессия агента поверх ACP: один процесс-адаптер = одна сессия (так проще считать процессы по задаче).
final class AgentSession {
    let client: ACPClient
    let engine: Engine
    let roleId: String
    private(set) var sessionId = ""
    private(set) var model: String
    private(set) var availableModels: [(value: String, name: String)] = []
    private var cwd = ""
    private var turns = 0
    /// Модели пришли старым полем `models` — менять их надо session/set_model, а не set_config_option.
    private var legacyModels = false

    private var replyBuffer = ""
    private var pendingTools: [String: String] = [:]   // toolCallId → общее название, пока не пришла команда

    /// Подробность вызова: команда терминала («$ pnpm dev»), файл или уточнённое название от адаптера.
    static func toolDetail(_ u: [String: Any]) -> String? {
        let raw = u["rawInput"] as? [String: Any] ?? [:]
        if let c = raw["command"] as? String, !c.isEmpty { return "$ " + String(c.prefix(300)) }
        if let t = u["title"] as? String, !t.isEmpty, !["Terminal", "Read", "Edit", "Write"].contains(t) { return t }
        if let f = (raw["file_path"] as? String) ?? (raw["path"] as? String) { return ((u["title"] as? String) ?? "файл") + " " + (f as NSString).lastPathComponent }
        return nil
    }
    private var turnCost: Double?
    private let bufLock = NSLock()
    /// Расход последнего хода (из ответа на session/prompt + usage_update).
    private(set) var lastUsage: TurnUsage?
    /// чанки ответа и вызовы инструментов — наружу, в ленту
    var onChunk: ((String) -> Void)?
    var onTool: ((String) -> Void)?

    init(engine: Engine, model: String, roleId: String, cwd: String, env: [String: String] = [:]) {
        self.engine = engine
        self.model = model
        self.roleId = roleId
        self.client = ACPClient(engine: engine, cwd: cwd, env: env)
        client.onNotification = { [weak self] method, params in
            self?.notification(method, params)
        }
    }

    var pid: Int32 { client.pid }

    func open(cwd: String) async throws {
        try client.start()
        _ = try await client.request("initialize", [
            "protocolVersion": 1,
            "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false],
        ])
        self.cwd = cwd
        let res: [String: Any]
        do {
            res = try await client.request("session/new", ["cwd": cwd, "mcpServers": [Any]()])
        } catch ACPError.rpc(let m) where engine == .gemini {
            throw ACPError.rpc(Self.geminiHint(m))
        }
        sessionId = res["sessionId"] as? String ?? ""
        var current = ""
        // Gemini отдаёт модели старым полем models {availableModels: [{modelId, name}], currentModelId}
        if let m = res["models"] as? [String: Any], let list = m["availableModels"] as? [[String: Any]] {
            current = m["currentModelId"] as? String ?? ""
            legacyModels = true
            availableModels = list.compactMap { o in
                guard let v = o["modelId"] as? String else { return nil }
                return (v, o["name"] as? String ?? v)
            }
            ModelCatalog.remember(engine, availableModels, current: current)
        }
        if let opts = res["configOptions"] as? [[String: Any]],
           let m = opts.first(where: { ($0["id"] as? String) == "model" }),
           let list = m["options"] as? [[String: Any]] {
            current = m["currentValue"] as? String ?? ""
            availableModels = list.compactMap { o in
                guard let v = o["value"] as? String else { return nil }
                return (v, o["name"] as? String ?? v)
            }
            ModelCatalog.remember(engine, availableModels, current: current)
        }
        // вся свобода — dangerous-режим
        _ = try? await client.request("session/set_mode", ["sessionId": sessionId, "modeId": engine.dangerousMode])
        // модель ставим, только если она задана и есть в списке движка; иначе — его выбор по умолчанию
        if !model.isEmpty, availableModels.isEmpty || availableModels.contains(where: { $0.value == model }) {
            try? await setModel(model)
        } else {
            model = current
        }
    }

    func setModel(_ value: String) async throws {
        guard !value.isEmpty else { return }
        if legacyModels {
            _ = try await client.request("session/set_model", ["sessionId": sessionId, "modelId": value])
        } else {
            _ = try await client.request("session/set_config_option", [
                "sessionId": sessionId, "configId": "model", "value": value,
            ])
        }
        model = value
    }

    /// Отправить сообщение и дождаться конца хода. Возвращает полный текст ответа.
    /// Сообщение модели: текст и картинки (скрины) — ACP image-блоками, оба движка их принимают.
    func prompt(_ text: String, images: [URL] = []) async throws -> String {
        bufLock.withLock { replyBuffer = ""; turnCost = nil }
        let started = Date()
        turns += 1
        var blocks: [[String: Any]] = [["type": "text", "text": turns == 1 ? Self.engineContext(engine, cwd: cwd) + text : text]]
        for u in images {
            guard let d = try? Data(contentsOf: u) else { continue }
            let ext = u.pathExtension.lowercased()
            let mime = ext == "jpg" || ext == "jpeg" ? "image/jpeg" : (ext == "gif" ? "image/gif" : (ext == "webp" ? "image/webp" : "image/png"))
            blocks.append(["type": "image", "data": d.base64EncodedString(), "mimeType": mime])
        }
        let res: [String: Any]
        do {
            res = try await client.request("session/prompt", ["sessionId": sessionId, "prompt": blocks])
        } catch ACPError.rpc(let m) where engine == .gemini {
            throw ACPError.rpc(Self.geminiHint(m))
        }
        var u = TurnUsage()
        if let x = res["usage"] as? [String: Any] {
            func n(_ k: String) -> Int { (x[k] as? NSNumber)?.intValue ?? 0 }
            u.input = n("inputTokens"); u.output = n("outputTokens")
            u.cacheRead = n("cachedReadTokens"); u.cacheWrite = n("cachedWriteTokens")
            if u.total == 0 { u.input = n("totalTokens") }
        }
        u.seconds = Date().timeIntervalSince(started)
        let (r, cost) = bufLock.withLock { (replyBuffer, turnCost) }
        u.costUsd = cost
        lastUsage = u
        return r
    }

    /// Понятная причина, почему Gemini (agy) не работает: не вошёл или у аккаунта нет доступа.
    static func geminiHint(_ m: String) -> String {
        if m.contains("PERMISSION_DENIED") || m.contains("403") {
            let project = m.range(of: #"projects/[\w-]+"#, options: .regularExpression).map { String(m[$0].dropFirst(9)) } ?? "проекте Google Cloud"
            return "Gemini (agy): у твоего аккаунта нет доступа к Gemini Enterprise в \(project). Нужна роль «Gemini Enterprise User» (roles/discoveryengine.agentspaceUser) — её выдаёт админ Google Cloud. Или войди в agy личным Google-аккаунтом."
        }
        if m.lowercased().contains("auth") || m.contains("API key") || m.lowercased().contains("login") {
            return "Gemini (agy) не авторизован: запусти `agy` в терминале и войди Google-аккаунтом — потом повтори здесь."
        }
        return m
    }

    /// Gemini читает только GEMINI.md — правила проекта из CLAUDE.md/AGENTS.md отдаём ему первым сообщением.
    static func engineContext(_ e: Engine, cwd: String) -> String {
        guard e == .gemini, !cwd.isEmpty else { return "" }
        let fm = FileManager.default
        if fm.fileExists(atPath: cwd + "/GEMINI.md") { return "" }
        for name in ["CLAUDE.md", "AGENTS.md"] {
            if let t = try? String(contentsOfFile: cwd + "/" + name, encoding: .utf8), !t.isEmpty {
                return "## Правила проекта (\(name))\n\n\(t.prefix(20000))\n\n---\n\n"
            }
        }
        return ""
    }

    func cancel() {
        Task { _ = try? await client.request("session/cancel", ["sessionId": sessionId]) }
    }

    func close() { client.terminate() }

    private func notification(_ method: String, _ params: [String: Any]) {
        guard method == "session/update", let u = params["update"] as? [String: Any],
              let kind = u["sessionUpdate"] as? String else { return }
        switch kind {
        case "agent_message_chunk":
            if let c = u["content"] as? [String: Any], let t = c["text"] as? String {
                bufLock.lock(); replyBuffer += t; bufLock.unlock()
                onChunk?(t)
            }
        case "usage_update":
            if let c = u["cost"] as? [String: Any], let a = (c["amount"] as? NSNumber)?.doubleValue {
                bufLock.withLock { turnCost = a }
            }
        case "tool_call":
            // Claude присылает tool_call с общим названием («Terminal»), а саму команду — следующим tool_call_update.
            // Поэтому в ленту пишем, когда известна команда или файл; без подробностей — по завершении.
            let title = u["title"] as? String ?? (u["kind"] as? String ?? "инструмент")
            bufLock.withLock { if !replyBuffer.isEmpty && !replyBuffer.hasSuffix("\n\n") { replyBuffer += "\n\n" } }
            let id = u["toolCallId"] as? String ?? UUID().uuidString
            if let d = Self.toolDetail(u) { onTool?(d) } else { bufLock.withLock { pendingTools[id] = title } }
        case "tool_call_update":
            guard let id = u["toolCallId"] as? String, let title = bufLock.withLock({ pendingTools[id] }) else { break }
            if let d = Self.toolDetail(u) {
                bufLock.withLock { _ = pendingTools.removeValue(forKey: id) }
                onTool?(d)
            } else if let st = u["status"] as? String, st == "completed" || st == "failed" {
                bufLock.withLock { _ = pendingTools.removeValue(forKey: id) }
                onTool?(title)
            }
        default:
            break
        }
    }
}

/// Модели, которые реально отдают движки (из session/new), — без захардкоженных списков.
enum ModelCatalog {
    struct Entry: Codable { var value: String; var name: String }
    private static var file: URL { Paths.support.appendingPathComponent("models.json") }
    private static let lock = NSLock()

    nonisolated(unsafe) private static var cachedAll: [String: [Entry]]?
    nonisolated(unsafe) private static var cachedDefaults: [String: String]?

    static func all() -> [String: [Entry]] {
        lock.withLock {
            if let c = cachedAll { return c }
            let d = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: [Entry]].self, from: $0) } ?? [:]
            cachedAll = d
            return d
        }
    }

    static func models(_ e: Engine) -> [Entry] { all()[e.rawValue] ?? [] }

    /// Какую модель движок берёт, если Пульт её не задаёт (currentValue из session/new — настройки самого Claude Code / Codex).
    private static var defaultsFile: URL { Paths.support.appendingPathComponent("models-default.json") }
    private static func defaults() -> [String: String] {
        lock.withLock {
            if let c = cachedDefaults { return c }
            let d = (try? Data(contentsOf: defaultsFile)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
            cachedDefaults = d
            return d
        }
    }
    static func defaultName(_ e: Engine) -> String? {
        guard let v = defaults()[e.rawValue] else { return nil }
        return models(e).first { $0.value == v }?.name ?? v
    }
    /// Подпись модели для экрана: пустая = «по умолчанию · Opus 5.5».
    static func label(_ e: Engine, _ model: String) -> String {
        if model.isEmpty { return defaultName(e).map { "по умолчанию · \($0)" } ?? "по умолчанию" }
        return models(e).first { $0.value == model }?.name ?? model
    }

    static func remember(_ e: Engine, _ list: [(value: String, name: String)], current: String) {
        guard !list.isEmpty else { return }
        var m = all()
        m[e.rawValue] = list.map { Entry(value: $0.value, name: $0.name) }
        var defs = defaults()
        if !current.isEmpty { defs[e.rawValue] = current }
        lock.withLock {
            if let d = try? JSONEncoder().encode(m) { try? d.write(to: file, options: .atomic) }
            if let d = try? JSONEncoder().encode(defs) { try? d.write(to: defaultsFile, options: .atomic) }
            cachedAll = m
            cachedDefaults = defs
        }
        NotificationCenter.default.post(name: .modelsChanged, object: nil)
    }

    /// Если движок ещё ни разу не открывался — спросить у него список моделей (один короткий процесс).
    static func probeMissing() {
        for e in Engine.allCases where models(e).isEmpty || defaults()[e.rawValue] == nil {
            Task.detached {
                let s = AgentSession(engine: e, model: "", roleId: "probe", cwd: Paths.home)
                try? await s.open(cwd: Paths.home)
                s.close()
            }
        }
    }
}

extension Notification.Name { static let modelsChanged = Notification.Name("pult.modelsChanged") }

enum ACPLog {
    private static let q = DispatchQueue(label: "acp.log")
    static func write(_ line: String) {
        let url = Paths.support.appendingPathComponent("acp.log")
        let ts = ISO8601DateFormatter().string(from: Date())
        q.async {
            let d = Data("\(ts) \(line)\n".utf8)
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() } else { try? d.write(to: url) }
        }
    }
}
