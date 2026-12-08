import Foundation

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path

    /// PULT_SUPPORT — своя папка данных (тестовый экземпляр не трогает рабочий state.json).
    /// Считается один раз: путь за время работы не меняется, а обращаются к нему на каждом событии ленты.
    static let support: URL = {
        let env = ProcessInfo.processInfo.environment["PULT_SUPPORT"] ?? ""
        let u = !env.isEmpty ? URL(fileURLWithPath: env, isDirectory: true)
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Pult", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    static var state: URL { support.appendingPathComponent("state.json") }
    static var templates: URL { dir("templates") }
    static var inbox: URL { dir("inbox") }
    static var avatars: URL { dir("avatars") }
    static func taskDir(_ id: Int) -> URL { dir("tasks/\(id)") }
    static func events(_ id: Int) -> URL { taskDir(id).appendingPathComponent("events.jsonl") }

    static func dir(_ name: String) -> URL {
        let u = support.appendingPathComponent(name, isDirectory: true)
        // папку создаю один раз за запуск, а не на каждое обращение (events() зовётся на каждом событии ленты)
        if createdLock.withLock({ created.insert(name).inserted }) {
            try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }
        return u
    }
    private static let createdLock = NSLock()
    nonisolated(unsafe) private static var created: Set<String> = []

    /// Папка исходников Пульта, если он запущен из сборки (`.build/…/Pult`): ищу вверх `Package.swift` рядом с `bin/pult`.
    static let repoRoot: String? = {
        guard var u = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() else { return nil }
        for _ in 0..<5 {
            if FileManager.default.fileExists(atPath: u.appendingPathComponent("Package.swift").path),
               FileManager.default.fileExists(atPath: u.appendingPathComponent("bin/pult").path) { return u.path }
            u.deleteLastPathComponent()
        }
        return nil
    }()

    /// Адаптеры ACP: PULT_ADAPTERS → настройки → папка данных Пульта (ставит мастер) → рядом с исходниками.
    static var adaptersBin: String {
        if let p = ProcessInfo.processInfo.environment["PULT_ADAPTERS"] { return p }
        if let p = Settings.current.adapters, !p.isEmpty { return p.expandingTilde }
        let own = support.path + "/adapters/node_modules/.bin"
        let candidates = [own, repoRoot.map { $0 + "/adapters/node_modules/.bin" }].compactMap { $0 }
        return candidates.first { FileManager.default.fileExists(atPath: $0 + "/claude-agent-acp") || FileManager.default.fileExists(atPath: $0 + "/codex-acp") } ?? own
    }

    static func adapter(for e: Engine) -> String {
        switch e {
        case .claude: adaptersBin + "/claude-agent-acp"
        case .codex: adaptersBin + "/codex-acp"
        case .gemini: agyBin   // Gemini — это Antigravity CLI: `agy acp` сам говорит по ACP, адаптер не нужен
        }
    }
    static func adapterArgs(for e: Engine) -> [String] { e == .gemini ? ["acp"] : [] }

    /// Antigravity CLI (`agy`): первый найденный в PATH шелла, по умолчанию ~/.local/bin/agy.
    static var agyBin: String {
        if let p = ProcessInfo.processInfo.environment["PULT_AGY"] { return p }
        let dirs = (UserEnv.merged["PATH"] ?? "").split(separator: ":").map(String.init) + [home + "/.local/bin"]
        return dirs.map { $0 + "/agy" }.first { FileManager.default.isExecutableFile(atPath: $0) } ?? home + "/.local/bin/agy"
    }

    /// Скрипты Пульта для агентов (pult, pult-server).
    static var pultBin: String {
        if let p = ProcessInfo.processInfo.environment["PULT_BIN"] { return p }
        if let r = Bundle.main.resourceURL?.appendingPathComponent("bin").path, FileManager.default.fileExists(atPath: r + "/pult") { return r }
        return (repoRoot ?? home + "/.pult") + "/bin"
    }

    /// Волт Обсидиана — сюда пишется читаемая часть дела задачи; "" — волта нет, заметки не пишутся.
    /// PULT_VAULT — другой волт (тестовый прогон не пишет в настоящий Обсидиан).
    static var vault: String { ProcessInfo.processInfo.environment["PULT_VAULT"] ?? Settings.current.vault?.expandingTilde ?? "" }
    /// Папка Пульта в волте (по умолчанию «Пульт» в корне).
    static var vaultRoot: String { vault + "/" + (Settings.current.vaultFolder.flatMap { $0.isEmpty ? nil : $0 } ?? "Пульт") }
    static var vaultTasks: String { vaultRoot + "/Задачи" }

    static let globalAgents = home + "/.claude/agents"
    static let globalClaudeMd = home + "/.claude/CLAUDE.md"
    static let globalMemory = home + "/.claude/projects/-Users-\(NSUserName())/memory/MEMORY.md"
}

extension String {
    var slug: String {
        let map: [Character: String] = ["а":"a","б":"b","в":"v","г":"g","д":"d","е":"e","ё":"e","ж":"zh","з":"z","и":"i","й":"y","к":"k","л":"l","м":"m","н":"n","о":"o","п":"p","р":"r","с":"s","т":"t","у":"u","ф":"f","х":"h","ц":"c","ч":"ch","ш":"sh","щ":"sch","ы":"y","э":"e","ю":"yu","я":"ya"]
        var out = ""
        for ch in lowercased() {
            if let m = map[ch] { out += m }
            else if ch.isASCII && (ch.isLetter || ch.isNumber) { out.append(ch) }
            else if !out.hasSuffix("-") { out += "-" }
        }
        let t = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(t.prefix(40))
    }

    var expandingTilde: String { (self as NSString).expandingTildeInPath }
}

/// Блокирующая работа (команды, git, разбор больших файлов) — в своём пуле потоков GCD, а не в кооперативном пуле
/// Swift Concurrency: тот размером с число ядер, и пара зависших команд в `Task.detached` останавливала всю async-работу Пульта.
enum Blocking {
    static let queue = DispatchQueue(label: "pult.blocking", qos: .userInitiated, attributes: .concurrent)
    static func run<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in queue.async { c.resume(returning: work()) } }
    }
}

@discardableResult
func shell(_ args: [String], cwd: String? = nil, env: [String: String] = [:]) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    p.environment = UserEnv.merged.merging(env) { $1 }
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    // stdin — /dev/null: иначе команда наследует терминал, из которого запущен Пульт, и при чтении из него
    // получает SIGTTIN и останавливается навсегда (так висели `claude plugin list` и держали потоки)
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return (-1, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

/// Окружение моего шелла (`~/.zshenv`, `~/.zprofile`, `~/.zshrc`): ключи и настройки, которые уже есть на Маке
/// (LINEAR_API_KEY, токены, PATH). Пульт и его агенты видят то же, что терминал, даже если Пульт открыт из Finder.
enum UserEnv {
    static let shared: [String: String] = load()

    /// Окружение процесса + окружение шелла поверх (шелл главнее), PATH дополнен стандартными папками.
    static let merged: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        for (k, v) in shared where !["PWD", "OLDPWD", "SHLVL", "_"].contains(k) { env[k] = v }
        let extra = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + extra
        return env
    }()

    private static func load() -> [String: String] {
        let shellPath = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let marker = "__PULT_ENV__"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shellPath)
        p.arguments = ["-lic", "printf '\(marker)'; /usr/bin/env -0"]
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [:] }
        // шелл может зависнуть на чём-то интерактивном — не ждём дольше 10 с
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard let text = String(data: data, encoding: .utf8), let r = text.range(of: marker, options: .backwards) else { return [:] }
        var env: [String: String] = [:]
        for item in text[r.upperBound...].split(separator: "\0") {
            guard let eq = item.firstIndex(of: "=") else { continue }
            env[String(item[..<eq])] = String(item[item.index(after: eq)...])
        }
        return env
    }
}
