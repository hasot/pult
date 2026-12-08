import Foundation

/// Настройки Пульта — `settings.json` в папке данных. Пишут их мастер первого запуска, экран «Настройки»
/// и сами агенты через `pult config set …`; Пульт перечитывает файл, когда он меняется.
struct PultSettings: Codable, Equatable {
    /// Волт Обсидиана: сюда пишутся заметки задач и рейтинг моделей. nil — дело задачи живёт только в Пульте.
    var vault: String?
    /// Папка Пульта внутри волта.
    var vaultFolder: String?
    /// Папка `node_modules/.bin` с адаптерами ACP (claude-agent-acp, codex-acp). nil — ищу сам.
    var adapters: String?
    /// Общий скрипт подготовки worktree (env, пакеты), если у репозитория нет своего `.pult/setup.sh`.
    var worktreeSetup: String?
    /// Папка с другими чекаутами репозиториев (`<папка>/<репозиторий>/*`): оттуда берутся недостающие `.env*`.
    var envDonors: String?
    /// Папка слушателя запросов (jobs/, state.json — например, бот, ловящий упоминания в Slack). nil — экран «Запросы» выключен.
    var requestsDir: String?
    /// Мастер первого запуска пройден.
    var onboarded: Bool?

    static let keys = ["vault", "vaultFolder", "adapters", "worktreeSetup", "envDonors", "requestsDir", "onboarded"]
}

enum Settings {
    nonisolated(unsafe) private(set) static var current: PultSettings = load()
    nonisolated(unsafe) private static var loadedAt: Date?

    static var url: URL { Paths.support.appendingPathComponent("settings.json") }

    private static func mtime() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func load() -> PultSettings {
        loadedAt = mtime()
        if let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(PultSettings.self, from: d) { return s }
        // файла ещё нет: если Пультом уже пользовались (есть проекты) — мастер не показываю, пути нахожу сам
        let s = PultSettings(vault: Detect.obsidianVault(), onboarded: Detect.hasProjects() ? true : nil)
        write(s)
        return s
    }

    static func save(_ s: PultSettings) {
        current = s
        write(s)
    }

    private static func write(_ s: PultSettings) {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? e.encode(s) { try? d.write(to: url, options: .atomic) }
        loadedAt = mtime()
    }

    static func update(_ f: (inout PultSettings) -> Void) { var s = current; f(&s); save(s) }

    /// Файл поменяли снаружи (агент через `pult config set`) — перечитать. true, если что-то изменилось.
    @discardableResult
    static func reloadIfChanged() -> Bool {
        guard let m = mtime(), m != loadedAt else { return false }
        let old = current
        current = load()
        return current != old
    }
}

/// Что есть на Маке: программы, адаптеры, волт Обсидиана. Только чтение.
enum Detect {
    struct Tool: Identifiable {
        var id: String { name }
        let name: String
        let title: String
        let required: Bool
        let path: String?
        let hint: String
    }

    static let tools: [(name: String, title: String, required: Bool, hint: String)] = [
        ("claude", "Claude Code", false, "npm install -g @anthropic-ai/claude-code, потом `claude` и вход"),
        ("codex", "Codex CLI", false, "npm install -g @openai/codex, потом `codex` и вход"),
        ("agy", "Gemini (Antigravity CLI)", false, "по желанию: установи Antigravity CLI и войди командой `agy`"),
        ("node", "Node.js", true, "brew install node — нужен адаптерам Claude Code и Codex"),
        ("git", "git", true, "xcode-select --install"),
        ("gh", "GitHub CLI", false, "brew install gh, потом gh auth login — статусы PR у задач"),
    ]

    static func which(_ name: String) -> String? {
        let dirs = (UserEnv.merged["PATH"] ?? "").split(separator: ":").map(String.init) + [Paths.home + "/.local/bin"]
        return dirs.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func scanTools() -> [Tool] {
        tools.map { Tool(name: $0.name, title: $0.title, required: $0.required, path: which($0.name), hint: $0.hint) }
    }

    /// Хотя бы одна модель, с которой Пульт может работать.
    static func engines(_ tools: [Tool]) -> [Engine] {
        let has = Set(tools.filter { $0.path != nil }.map(\.name))
        var out: [Engine] = []
        if has.contains("claude"), adaptersInstalled(.claude) { out.append(.claude) }
        if has.contains("codex"), adaptersInstalled(.codex) { out.append(.codex) }
        if has.contains("agy") { out.append(.gemini) }
        return out
    }

    static func adaptersInstalled(_ e: Engine) -> Bool { FileManager.default.isExecutableFile(atPath: Paths.adapter(for: e)) }

    /// Волт, открытый в Обсидиане последним (`obsidian.json`).
    static func obsidianVault() -> String? {
        let f = Paths.home + "/Library/Application Support/obsidian/obsidian.json"
        guard let d = FileManager.default.contents(atPath: f),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let vaults = o["vaults"] as? [String: [String: Any]] else { return nil }
        let list = vaults.values.compactMap { v -> (String, Bool, Double)? in
            guard let p = v["path"] as? String, FileManager.default.fileExists(atPath: p) else { return nil }
            return (p, v["open"] as? Bool ?? false, (v["ts"] as? NSNumber)?.doubleValue ?? 0)
        }
        return list.max { ($0.1 ? 1 : 0, $0.2) < ($1.1 ? 1 : 0, $1.2) }?.0
    }

    static func hasProjects() -> Bool {
        guard let d = try? Data(contentsOf: Paths.state),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return false }
        return !((o["projects"] as? [Any]) ?? []).isEmpty
    }

    /// Поставить адаптеры ACP в папку данных Пульта (npm). Возвращает вывод npm при ошибке.
    static func installAdapters() async -> String? {
        let dir = Paths.support.appendingPathComponent("adapters").path
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let r = await Task.detached {
            shell(["npm", "install", "--prefix", dir, "--no-fund", "--no-audit",
                   "@agentclientprotocol/claude-agent-acp", "@agentclientprotocol/codex-acp"], cwd: dir)
        }.value
        return r.code == 0 ? nil : String(r.out.suffix(800))
    }
}
