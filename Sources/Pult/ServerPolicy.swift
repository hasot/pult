import Foundation

/// Один dev-сервер на задачу: агенты не поднимают сервер сами, а зовут `bin/pult-server` — он запускает общий
/// для всех чатов задачи сервер отдельно от агентов (или отдаёт адрес уже запущенного). Пульт держит лимит
/// одновременных серверов и гасит простаивающие. Настройки лежат в servers.json — их читает и скрипт.
struct ServerPolicy: Codable, Equatable {
    var enabled = true
    var max = 2
    /// 0 — не гасить по простою.
    var idleMinutes = 30

    static var file: URL { Paths.support.appendingPathComponent("servers.json") }
    static var script: String { Paths.pultBin + "/pult-server" }

    static func load() -> ServerPolicy {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(ServerPolicy.self, from: $0) } ?? ServerPolicy()
    }
    func save() {
        if let d = try? JSONEncoder().encode(self) { try? d.write(to: Self.file, options: .atomic) }
    }

    /// Запущенный через pult-server сервер задачи (tasks/<id>/server.json).
    struct Managed: Codable { var pgid: Int32; var cmd: String; var log: String; var started: Double?; var ports: [Int]? }

    static func managed(_ taskId: Int) -> Managed? {
        let url = Paths.taskDir(taskId).appendingPathComponent("server.json")
        guard let m = (try? Data(contentsOf: url)).flatMap({ try? JSONDecoder().decode(Managed.self, from: $0) }),
              killpg(m.pgid, 0) == 0 else { return nil }
        return m
    }

    /// Последнее обращение агента к серверу (start/status трогают файл).
    static func lastUsed(_ taskId: Int) -> Date? {
        let path = Paths.taskDir(taskId).appendingPathComponent("server.json").path
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// Остановить сервер задачи целиком (всю группу процессов: pnpm → turbo → next).
    @discardableResult
    static func stop(_ taskId: Int) -> Bool {
        let url = Paths.taskDir(taskId).appendingPathComponent("server.json")
        guard let m = managed(taskId) else { try? FileManager.default.removeItem(at: url); return false }
        killpg(m.pgid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if killpg(m.pgid, 0) == 0 { killpg(m.pgid, SIGKILL) } }
        try? FileManager.default.removeItem(at: url)
        return true
    }

    /// Блок для дела задачи: как пользоваться общим сервером.
    static func contextBlock(port: Int) -> String? {
        let p = load()
        guard p.enabled else { return nil }
        let s = script
        return """
        ## Dev-сервер задачи — один на задачу, общий для всех чатов и агентов
        Сам dev-сервер НЕ запускай (никаких `pnpm dev`, `next dev`, `npm start` в фоне) — так на ноутбуке плодятся копии.
        Сервер общий для всех агентов задачи, в том числе для Claude, Codex и Gemini в обсуждении: сначала `\(s) status` — поднят ли уже.
        Нужен сервер — выполни `\(s) start -- <команда из корня worktree>` (например `\(s) start -- pnpm dev:main`):
        если сервер задачи уже работает (или его прямо сейчас поднимает другой агент), получишь его адрес, если нет — Пульт поднимет его на порту \(port) и дождётся, пока откроется.
        Если `start` отказал, потому что порт задачи занят процессом не из pult-server, — пользуйся этим сервером, второй не поднимай.
        Статус — `\(s) status`, лог — `\(s) log`, перезапуск (в т.ч. с другой командой) — `\(s) restart -- <команда>`.
        В конце работы сервер не останавливай — им пользуются другие чаты; простаивающий Пульт погасит сам.
        """
    }
}
