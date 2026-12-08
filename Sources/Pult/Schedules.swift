import Foundation

/// Расписания Пульта: «по пятницам в 18:00 — ретро недели», «каждый день в 9:00 — чат в проекте X с таким-то заданием».
/// Срабатывают, пока Пульт открыт; пропущенный запуск (Мак спал, Пульт был закрыт) выполняется один раз при следующем
/// старте. Хранятся в `schedules.json` в папке данных — правит их экран «Расписание» и `pult schedule …`.
struct PultSchedule: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    /// retro — ретро недели; task — задача по флоу в проекте.
    var kind: String
    /// Дни недели 1 = пн … 7 = вс; пусто — каждый день.
    var days: [Int] = []
    var time = "09:00"
    /// Вместо дней и времени: раз в N часов.
    var everyHours: Int? = nil
    var projectId: UUID? = nil
    var templateId: String? = nil
    /// Для чата: каким движком отвечать (claude / codex / gemini). nil — Claude.
    var engine: String? = nil
    var body = ""
    var paused = false
    var createdAt = Date()
    var lastRun: Date? = nil
    var runs: [ScheduleRun] = []

    /// Ближайший запуск строго после `after`.
    func next(after: Date) -> Date? {
        let cal = Calendar.current
        if let h = everyHours, h > 0 {
            var d = (lastRun ?? createdAt).addingTimeInterval(Double(h) * 3600)
            while d <= after { d = d.addingTimeInterval(Double(h) * 3600) }
            return d
        }
        let hm = time.split(separator: ":").compactMap { Int($0) }
        guard hm.count == 2 else { return nil }
        let start = cal.startOfDay(for: after)
        for k in 0...8 {
            guard let day = cal.date(byAdding: .day, value: k, to: start),
                  let at = cal.date(bySettingHour: hm[0], minute: hm[1], second: 0, of: day) else { continue }
            let wd = (cal.component(.weekday, from: day) + 5) % 7 + 1   // вс=1 … сб=7 → пн=1 … вс=7
            if (days.isEmpty || days.contains(wd)) && at > after { return at }
        }
        return nil
    }

    /// Пора запускать: со времени прошлого запуска наступил хотя бы один срок.
    func due(_ now: Date) -> Bool {
        guard !paused, let n = next(after: lastRun ?? createdAt) else { return false }
        return n <= now
    }

    static let dayNames = ["пн", "вт", "ср", "чт", "пт", "сб", "вс"]

    /// «по пт в 18:00», «каждый день в 09:00», «раз в 6 ч».
    var ruleText: String {
        if let h = everyHours, h > 0 { return "раз в \(h) ч" }
        if days.isEmpty || days.count == 7 { return "каждый день в \(time)" }
        if days.sorted() == [1, 2, 3, 4, 5] { return "по будням в \(time)" }
        return "по " + days.sorted().map { Self.dayNames[$0 - 1] }.joined(separator: ", ") + " в \(time)"
    }
}

struct ScheduleRun: Codable, Hashable {
    var at: Date
    var ok: Bool
    var text: String
    var taskId: Int? = nil
}

extension AppStore {
    static var schedulesURL: URL { Paths.support.appendingPathComponent("schedules.json") }

    /// Прочитать расписания; файла нет — первое расписание: ретро недели по пятницам в 18:00.
    func loadSchedules() {
        let enc = JSONDecoder()
        enc.dateDecodingStrategy = .iso8601
        if let d = try? Data(contentsOf: Self.schedulesURL), let s = try? enc.decode([PultSchedule].self, from: d) {
            schedules = s
        } else {
            schedules = [PultSchedule(title: "Ретро недели", kind: "retro", days: [5], time: "18:00")]
            saveSchedules()
        }
    }

    func saveSchedules() {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? e.encode(schedules) { try? d.write(to: Self.schedulesURL, options: .atomic) }
    }

    func updateSchedule(_ id: UUID, _ f: (inout PultSchedule) -> Void) {
        guard let i = schedules.firstIndex(where: { $0.id == id }) else { return }
        f(&schedules[i])
        saveSchedules()
    }

    /// Раз в минуту: что пора — запустить. Пропущенный запуск догоняется один раз, а не за каждый пропущенный срок.
    func checkSchedules() {
        let now = Date()
        for s in schedules where s.due(now) { runSchedule(s.id) }
    }

    /// Запустить сейчас (по сроку или кнопкой).
    func runSchedule(_ id: UUID) {
        guard let s = schedules.first(where: { $0.id == id }) else { return }
        let now = Date()
        updateSchedule(id) { $0.lastRun = now }
        switch s.kind {
        case "retro":
            guard !retroRunning else { record(id, ScheduleRun(at: now, ok: false, text: "Ретро уже собирается")); return }
            Task { @MainActor in
                let r = await runRetro(project: s.projectId)   // с проектом — ретро этого проекта
                record(id, ScheduleRun(at: now, ok: r.ok, text: r.text))
            }
        default:
            guard let pid = s.projectId, project(pid) != nil else {
                record(id, ScheduleRun(at: now, ok: false, text: "Проект не найден")); return
            }
            let df = DateFormatter()
            df.dateFormat = "dd.MM HH:mm"
            let tplId = s.templateId ?? "chat"
            let isChat = template(tplId)?.stages.isEmpty ?? true
            let tid = createTask(projectId: pid, title: "\(s.title) · \(df.string(from: now))", body: isChat ? "" : s.body,
                                 templateId: tplId, source: "расписание")
            // чат без флоу ждёт первого сообщения — задание расписания и есть это сообщение
            if isChat, !s.body.isEmpty { chat(tid, text: s.body, engine: s.engine.flatMap(Engine.init) ?? .claude, model: "") }
            record(id, ScheduleRun(at: now, ok: true, text: "Задача #\(tid)", taskId: tid))
        }
    }

    private func record(_ id: UUID, _ r: ScheduleRun) {
        updateSchedule(id) { s in s.runs = Array(([r] + s.runs).prefix(20)) }
    }

    /// Команды расписаний из входящих (`pult schedule …`). Ответ — текст для CLI.
    func scheduleCommand(_ action: String, _ o: [String: Any]) -> String {
        func find() -> PultSchedule? {
            let q = (o["id"] as? String ?? "").lowercased()
            guard !q.isEmpty else { return nil }
            return schedules.first { $0.id.uuidString.lowercased().hasPrefix(q) || $0.title.lowercased() == q }
        }
        switch action {
        case "schedule-list":
            let df = DateFormatter()
            df.dateFormat = "dd.MM HH:mm"
            let rows: [[String: Any]] = schedules.map { s in
                var r: [String: Any] = ["id": String(s.id.uuidString.prefix(8)).lowercased(), "title": s.title, "kind": s.kind,
                                        "rule": s.ruleText, "paused": s.paused]
                if let n = s.next(after: Date()) { r["next"] = df.string(from: n) }
                if let l = s.runs.first { r["last"] = df.string(from: l.at) + " — " + l.text }
                if let p = s.projectId.flatMap(project) { r["project"] = p.name }
                if let t = s.templateId { r["template"] = t }
                return r
            }
            let d = (try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            return String(data: d, encoding: .utf8) ?? "[]"
        case "schedule-add":
            let title = (o["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty else { return "ERR: нужен --title" }
            let kind = o["kind"] as? String ?? "task"
            var s = PultSchedule(title: title, kind: kind)
            if let d = o["days"] as? String { s.days = Self.parseDays(d) }
            if let t = o["time"] as? String { s.time = t }
            if let h = o["every_hours"] as? Int, h > 0 { s.everyHours = h }
            s.body = o["body"] as? String ?? ""
            s.templateId = o["template"] as? String
            s.engine = o["engine"] as? String
            if kind == "retro", let pname = o["project"] as? String {
                guard let p = projects.first(where: { $0.name == pname || $0.path == pname }) else { return "ERR: проект «\(pname)» не найден" }
                s.projectId = p.id
            }
            if kind == "task" {
                let pname = o["project"] as? String ?? ""
                guard let p = projects.first(where: { $0.name == pname || $0.path == pname }) else { return "ERR: проект «\(pname)» не найден" }
                s.projectId = p.id
            }
            guard s.next(after: Date()) != nil else { return "ERR: не понял время (нужно ЧЧ:ММ)" }
            schedules.append(s)
            saveSchedules()
            return "OK: \(String(s.id.uuidString.prefix(8)).lowercased()) — \(s.title), \(s.ruleText)"
        case "schedule-run", "schedule-pause", "schedule-resume", "schedule-remove":
            guard let s = find() else { return "ERR: расписание не найдено" }
            switch action {
            case "schedule-run": runSchedule(s.id); return "OK: запущено — \(s.title)"
            case "schedule-pause": updateSchedule(s.id) { $0.paused = true }; return "OK: на паузе — \(s.title)"
            case "schedule-resume": updateSchedule(s.id) { $0.paused = false; $0.lastRun = Date() }; return "OK: снова работает — \(s.title)"
            default:
                schedules.removeAll { $0.id == s.id }
                saveSchedules()
                return "OK: удалено — \(s.title)"
            }
        default:
            return "ERR: неизвестная команда \(action)"
        }
    }

    /// «пн,ср,пт» / «1,3,5» / «будни» / «каждый день».
    nonisolated static func parseDays(_ s: String) -> [Int] {
        let l = s.lowercased()
        if l.contains("будн") || l.contains("weekday") { return [1, 2, 3, 4, 5] }
        if l.contains("кажд") || l.contains("daily") || l.contains("every") || l == "*" || l.isEmpty { return [] }
        let en = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
        return l.split(whereSeparator: { ", ".contains($0) }).compactMap { p in
            if let n = Int(p), (1...7).contains(n) { return n }
            if let i = en.firstIndex(of: String(p.prefix(3))) { return i + 1 }
            return PultSchedule.dayNames.firstIndex(of: String(p.prefix(2))).map { $0 + 1 }
        }.sorted()
    }
}
