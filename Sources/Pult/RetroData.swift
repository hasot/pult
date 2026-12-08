import Foundation

/// Цифры ретро для графиков: лежат рядом с заметкой (`retro/<дата>.json`), экран «Ретро» рисует по ним
/// активность по дням, где и когда ты пишешь агентам, теги в Slack, вклад моделей. Считает Пульт, без модели.
struct RetroData: Codable {
    struct Day: Codable, Hashable { var day: Date; var mine = 0; var answers = 0; var done = 0; var merged = 0; var errors = 0 }
    struct Count: Codable, Hashable { var name: String; var n: Int }
    struct Hour: Codable, Hashable { var weekday: Int; var hour: Int; var n: Int }   // weekday 1 = пн … 7 = вс
    struct Model: Codable, Hashable { var name: String; var engine: String; var answers: Int; var cost: Double?; var minutes: Int; var score: Double? }
    struct Tag: Codable, Hashable { var kind: String; var where_: String; var author: String; var summary: String; var taskId: Int; var at: Date }
    struct ProjectStat: Codable, Hashable { var name: String; var group: String; var tasks = 0; var mine = 0; var answers = 0; var done = 0; var merged = 0; var cost = 0.0 }
    struct Metric: Codable, Hashable { var name: String; var prev: Double?; var cur: Double; var better: Bool; var unit: String }

    var from: Date
    var to: Date
    var days: [Day] = []
    var projects: [Count] = []       // твои сообщения агентам по проектам
    var hours: [Hour] = []           // когда ты пишешь агентам
    var tags: [Tag] = []             // теги в Slack за период
    var projectStats: [ProjectStat] = []
    var models: [Model] = []
    var metrics: [Metric] = []
}

extension AppStore {
    static func retroDataURL(_ mdPath: String) -> URL {
        URL(fileURLWithPath: (mdPath as NSString).deletingPathExtension + ".json")
    }

    func loadRetroData(_ doc: RetroDoc) -> RetroData? {
        guard let d = try? Data(contentsOf: Self.retroDataURL(doc.path)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(RetroData.self, from: d)
    }

    func retroData(_ rt: [RetroTask], from: Date, to: Date, prev: RetroMetrics?) -> RetroData {
        let cal = Calendar.current
        var data = RetroData(from: from, to: to)

        // по дням
        var byDay: [Date: RetroData.Day] = [:]
        var d = cal.startOfDay(for: from)
        while d < to { byDay[d] = RetroData.Day(day: d); d = cal.date(byAdding: .day, value: 1, to: d)! }
        var hours: [String: Int] = [:]
        var projects: [String: Int] = [:]
        for t in rt {
            let pname = project(t.task.projectId)?.name ?? "—"
            for e in t.events {
                let day = cal.startOfDay(for: e.ts)
                switch e.kind {
                case .human:
                    byDay[day]?.mine += 1
                    projects[pname, default: 0] += 1
                    let wd = (cal.component(.weekday, from: e.ts) + 5) % 7 + 1
                    hours["\(wd)|\(cal.component(.hour, from: e.ts))", default: 0] += 1
                case .agent, .chat: byDay[day]?.answers += 1
                case .error: byDay[day]?.errors += 1
                default: break
                }
            }
            if t.task.status == .done, let last = t.events.last { byDay[cal.startOfDay(for: last.ts)]?.done += 1 }
        }
        let ids = Set(rt.map(\.task.projectId))
        for t in tasks where ids.contains(t.projectId) { if let m = mergedAt(t), m >= from, m < to { byDay[cal.startOfDay(for: m)]?.merged += 1 } }

        // по проектам
        var ps: [UUID: RetroData.ProjectStat] = [:]
        for t in rt {
            let p = project(t.task.projectId)
            var x = ps[t.task.projectId] ?? .init(name: p?.name ?? "—", group: p?.group ?? "Свои проекты")
            x.tasks += 1
            x.mine += t.human
            x.answers += t.events.filter { $0.kind == .agent || $0.kind == .chat }.count
            if t.task.status == .done { x.done += 1 }
            if let m = mergedAt(t.task), m >= from, m < to { x.merged += 1 }
            x.cost += t.usage.costUsd ?? 0
            ps[t.task.projectId] = x
        }
        data.projectStats = ps.values.sorted { ($0.mine + $0.answers) > ($1.mine + $1.answers) }
        data.days = byDay.values.sorted { $0.day < $1.day }
        data.projects = projects.map { .init(name: $0.key, n: $0.value) }.sorted { $0.n > $1.n }
        data.hours = hours.map { k, n in
            let p = k.split(separator: "|").compactMap { Int($0) }
            return .init(weekday: p[0], hour: p[1], n: n)
        }

        // теги в Slack — запросы слушателя, пришедшие за период
        data.tags = tasks.compactMap { t in
            guard let r = t.request, r.createdAt >= from, r.createdAt < to else { return nil }
            let kind = ["review-pr": "Ревью PR", "analysis": "Ревью анализа", "question": "Вопрос"][r.kind] ?? r.kind
            return .init(kind: kind, where_: r.where_, author: r.author, summary: String(r.summary.prefix(160)), taskId: t.id, at: r.createdAt)
        }.sorted { $0.at < $1.at }

        // модели
        var byEngine: [String: (usage: TurnUsage, answers: Int)] = [:]
        for t in rt { for e in t.events where Engine(rawValue: e.engine) != nil {
            var x = byEngine[e.engine] ?? (TurnUsage(), 0)
            if let u = e.usage { x.usage = x.usage + u }
            if e.kind == .agent || e.kind == .chat { x.answers += 1 }
            byEngine[e.engine] = x
        } }
        var f = RatingFilter()
        f.days = 0; f.from = from; f.until = to
        let board = leaderboard(ratedSteps(f))
        data.models = byEngine.map { k, v in
            .init(name: Engine(rawValue: k)?.title ?? k, engine: k, answers: v.answers, cost: v.usage.costUsd,
                  minutes: Int(v.usage.seconds / 60), score: board.first { $0.key == k }?.avg)
        }.sorted { $0.answers > $1.answers }

        // показатели с прошлым ретро (счётчики — в среднем за 7 дней, если периоды разной длины)
        let cur = retroMetrics(from: from, to: to)
        let norm = prev.map { abs($0.days / cur.days - 1) > 0.2 } ?? false
        func c(_ v: Int, _ m: RetroMetrics) -> Double { norm ? Double(v) / m.days * 7 : Double(v) }
        func perTask(_ m: RetroMetrics) -> Double? { m.active > 0 ? Double(m.human) / Double(m.active) : nil }
        data.metrics = [
            .init(name: "Задач с активностью", prev: prev.map { c($0.active, $0) }, cur: c(cur.active, cur), better: true, unit: ""),
            .init(name: "Готово", prev: prev.map { c($0.done, $0) }, cur: c(cur.done, cur), better: true, unit: ""),
            .init(name: "PR смёржено", prev: prev.map { c($0.merged, $0) }, cur: c(cur.merged, cur), better: true, unit: ""),
            .init(name: "Твоих сообщений на задачу", prev: prev.flatMap(perTask), cur: perTask(cur) ?? 0, better: false, unit: ""),
            .init(name: "Ошибок и обрывов", prev: prev.map { c($0.errors, $0) }, cur: c(cur.errors, cur), better: false, unit: ""),
            .init(name: "Тегов в Slack", prev: nil, cur: Double(data.tags.count), better: false, unit: ""),
        ]
        if let j = cur.judgeAvg { data.metrics.append(.init(name: "Оценка судьи", prev: prev?.judgeAvg, cur: j, better: true, unit: "")) }
        if let fp = cur.firstPass { data.metrics.append(.init(name: "Ревью с первого раза", prev: prev?.firstPass.map { $0 * 100 }, cur: fp * 100, better: true, unit: "%")) }
        return data
    }

    func saveRetroData(_ data: RetroData, mdPath: String) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(data) { try? d.write(to: Self.retroDataURL(mdPath), options: .atomic) }
    }

    /// Графики для заметки в Обсидиане (mermaid): активность по дням и где ты пишешь агентам.
    static func retroMermaid(_ data: RetroData) -> String {
        let df = DateFormatter()
        df.dateFormat = "dd.MM"
        func q(_ s: String) -> String { s.replacingOccurrences(of: "\"", with: "'") }
        var md = ""
        if data.days.count > 1 {
            md += "```mermaid\nxychart-beta\n    title \"Твои сообщения агентам и ответы моделей по дням\"\n"
            md += "    x-axis [" + data.days.map { "\"\(df.string(from: $0.day))\"" }.joined(separator: ", ") + "]\n"
            md += "    y-axis \"сообщений\"\n"
            md += "    bar [" + data.days.map { "\($0.answers)" }.joined(separator: ", ") + "]\n"
            md += "    line [" + data.days.map { "\($0.mine)" }.joined(separator: ", ") + "]\n```\n\n"
        }
        if !data.projects.isEmpty {
            md += "```mermaid\npie showData\n    title \"Где ты писал агентам\"\n"
            for p in data.projects.prefix(8) { md += "    \"\(q(p.name))\" : \(p.n)\n" }
            md += "```\n\n"
        }
        if !data.tags.isEmpty {
            let byWhere = Dictionary(grouping: data.tags, by: \.where_).map { ($0.key, $0.value.count) }.sorted { $0.1 > $1.1 }
            md += "```mermaid\npie showData\n    title \"Теги в Slack по каналам\"\n"
            for (k, n) in byWhere.prefix(8) { md += "    \"\(q(k.isEmpty ? "—" : k))\" : \(n)\n" }
            md += "```\n\n"
        }
        return md
    }
}
