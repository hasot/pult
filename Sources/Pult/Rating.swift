import Foundation

/// Рейтинг моделей: средние с погрешностью, динамика, критерии, попарный рейтинг из «трёх мнений» (Брэдли — Терри),
/// согласие судьи со мной и объективные сигналы (ревью этапов, PR). Всё считается из задач на лету — ничего не хранится,
/// кроме `TaskItem.outcome`.

/// Чью оценку считать.
enum ScoreSource: String, CaseIterable, Identifiable {
    case mineFirst, judge, mine
    var id: String { rawValue }
    var title: String {
        switch self {
        case .mineFirst: "моя главнее"
        case .judge: "только судья"
        case .mine: "только мои"
        }
    }
}

/// Настройки среднего на экране «Рейтинг моделей».
struct RatingFilter: Equatable {
    var days = 30                       // 0 — всё время
    var kind = ""                       // "" — все типы шагов
    var project: UUID? = nil
    var criteria: Set<Int> = [0, 1, 2, 3, 4]
    var source: ScoreSource = .mineFirst
    var byModel = false
    /// Учитывать оценки из «трёх мнений» (участники оценивают друг друга) вместе с оценками судьи.
    var withThree = true

    /// Точные границы (ретро за выбранные даты) — главнее `days`.
    var from: Date? = nil
    var until: Date? = nil

    var since: Date? { from ?? (days == 0 ? nil : Date().addingTimeInterval(-Double(days) * 86400)) }
}

/// Одна оценка шага с задачей — после фильтра.
struct RatedStep {
    let task: TaskItem
    let score: StepScore
    let value: Double
    let key: String          // движок или движок|модель
}

struct LeaderRow: Identifiable {
    var id: String { key }
    let key: String
    let engine: String
    let model: String
    var values: [Double] = []
    var tasks: Set<Int> = []
    var byKind: [String: [Double]] = [:]
    var mine = 0
    var n: Int { values.count }
    var avg: Double { values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count) }
    /// Половина 95%-го доверительного интервала среднего (нормальное приближение).
    var ci: Double {
        guard n > 1 else { return 0 }
        let m = avg
        let sd = (values.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(n - 1)).squareRoot()
        return 1.96 * sd / Double(n).squareRoot()
    }
    func kindAvg(_ k: String) -> (Double, Int)? {
        guard let v = byKind[k], !v.isEmpty else { return nil }
        return (v.reduce(0, +) / Double(v.count), v.count)
    }
}

struct TrendPoint: Identifiable {
    var id: String { key + "\(date.timeIntervalSince1970)" }
    let key: String
    let date: Date
    let avg: Double
    let n: Int
}

struct CriterionPoint: Identifiable {
    var id: String { key + criterion }
    let key: String
    let criterion: String
    let avg: Double
}

/// Попарный рейтинг: сила по Брэдли — Терри в шкале Эло (средняя модель — 1000) и 95%-й интервал бутстрепом.
struct PairRating: Identifiable {
    var id: String { key }
    let key: String
    let elo: Double
    let low: Double
    let high: Double
    let wins: Int
    let losses: Int
    let ties: Int
}

struct JudgeAgreement: Identifiable {
    var id: String { judge }
    let judge: String
    let n: Int
    let mae: Double          // средняя разница |судья − я|
    let within1: Double      // доля, где разница меньше 1 балла
    let bias: Double         // судья − я: >0 — судья щедрее меня
}

struct OutcomeRow: Identifiable {
    var id: String { key }
    let key: String
    var reviews = 0
    var firstPass = 0
    var rounds = 0
    var escalated = 0
    var prMerged = 0
    var prClosed = 0
    var prOpen = 0
}

extension AppStore {
    // MARK: - Объективные сигналы задачи

    /// Как прошли ревью этапов во флоу: автор проверяемого этапа, сколько раундов, приняли ли с первого раза.
    /// Главный автор задачи — модель с самым большим объёмом работы (ей засчитывается PR).
    func outcome(_ id: Int) -> TaskOutcome? {
        guard let t = task(id) else { return nil }
        let f = feed(id)
        var work: [String: Int] = [:]
        var models: [String: String] = [:]
        for e in f where Self.stepKind(e.role) == "работа" && Engine(rawValue: e.engine) != nil && (e.kind == .agent || e.kind == .chat) {
            work[e.engine, default: 0] += e.text.count
            if !e.model.isEmpty { models[e.engine] = e.model }
        }
        guard let main = work.max(by: { $0.value < $1.value })?.key else { return nil }
        var out = TaskOutcome(engine: main, model: models[main] ?? "")
        if let tpl = template(t.templateId) {
            for st in tpl.stages where st.kind == "review" {
                let verdicts = f.filter { $0.kind == .verdict && $0.stageId == st.id }
                guard !verdicts.isEmpty else { continue }
                // автор — тот, кто делал проверяемый этап (или отвечал на возражения в этом этапе)
                let authorEvent = f.last { $0.kind == .agent && $0.stageId == (st.reviews ?? "") && Engine(rawValue: $0.engine) != nil }
                guard let a = authorEvent else { continue }
                let accepted = verdicts.contains { $0.text == "ПРИНЯТО" }
                out.reviews.append(ReviewOutcome(engine: a.engine, model: a.model, stage: st.name, rounds: verdicts.count,
                                                 accepted: accepted, firstPass: verdicts.first?.text == "ПРИНЯТО"))
            }
        }
        return out
    }

    /// Сигналы у старых задач, которые судья видел до появления `outcome`, — досчитать один раз.
    func backfillOutcomes() {
        var changed = false
        for i in tasks.indices where tasks[i].outcome == nil && tasks[i].status == .done && !tasks[i].isExternal {
            if let o = outcome(tasks[i].id) { tasks[i].outcome = o; changed = true }
        }
        if changed { save() }
    }

    // MARK: - Оценки после фильтра

    func ratedSteps(_ f: RatingFilter) -> [RatedStep] {
        let since = f.since
        var out: [RatedStep] = []
        for t in tasks where f.project == nil || t.projectId == f.project {
            for s in t.scores ?? [] {
                if let since, s.ts < since { continue }
                if let until = f.until, s.ts >= until { continue }
                if !f.kind.isEmpty && s.kind != f.kind { continue }
                if !f.withThree && s.role == "council-answer" { continue }
                let crit = f.criteria.isEmpty ? Set(0..<5) : f.criteria
                let judgeV = crit.map { Double(s.criteriaValues[$0]) }.reduce(0, +) / Double(crit.count)
                let v: Double?
                switch f.source {
                case .mineFirst: v = s.mine.map(Double.init) ?? judgeV
                case .judge: v = judgeV
                case .mine: v = s.mine.map(Double.init)
                }
                guard let v else { continue }
                out.append(RatedStep(task: t, score: s, value: v, key: f.byModel ? s.engine + "|" + s.model : s.engine))
            }
        }
        return out
    }

    func leaderboard(_ steps: [RatedStep]) -> [LeaderRow] {
        var m: [String: LeaderRow] = [:]
        for r in steps {
            var row = m[r.key] ?? LeaderRow(key: r.key, engine: r.score.engine, model: r.key.contains("|") ? r.score.model : "")
            row.values.append(r.value)
            row.tasks.insert(r.task.id)
            row.byKind[r.score.kind, default: []].append(r.value)
            if r.score.mine != nil { row.mine += 1 }
            m[r.key] = row
        }
        return m.values.sorted { ($0.avg, $0.n) > ($1.avg, $1.n) }
    }

    /// Средняя по неделям (по дням, если период — неделя).
    func trend(_ steps: [RatedStep], days: Int) -> [TrendPoint] {
        let cal = Calendar.current
        let unit: Calendar.Component = days > 0 && days <= 14 ? .day : .weekOfYear
        var m: [String: [Date: [Double]]] = [:]
        for r in steps {
            guard let start = cal.dateInterval(of: unit, for: r.score.ts)?.start else { continue }
            m[r.key, default: [:]][start, default: []].append(r.value)
        }
        return m.flatMap { key, buckets in
            buckets.map { d, v in TrendPoint(key: key, date: d, avg: v.reduce(0, +) / Double(v.count), n: v.count) }
        }.sorted { $0.date < $1.date }
    }

    /// Средняя по каждому критерию — оценка судьи (моя одна цифра на шаг, по критериям её нет).
    func criteriaAverages(_ steps: [RatedStep]) -> [CriterionPoint] {
        var m: [String: [[Int]]] = [:]
        for r in steps { m[r.key, default: []].append(r.score.criteriaValues) }
        return m.flatMap { key, rows in
            StepScore.criteria.indices.map { i in
                CriterionPoint(key: key, criterion: StepScore.criteria[i], avg: Double(rows.map { $0[i] }.reduce(0, +)) / Double(rows.count))
            }
        }
    }

    // MARK: - Попарно: «три мнения»

    /// Один прогон «трёх мнений» → пары ответов (у кого оценка выше — тот выиграл, равные — ничья).
    func threeOpinionPairs(_ steps: [RatedStep]) -> [[(String, String, Double)]] {
        let three = steps.filter { $0.score.role == "council-answer" }
        let groups = Dictionary(grouping: three) { r in
            r.score.group ?? "\(r.task.id)|\(r.score.label)|\(Int(r.score.judgedAt.timeIntervalSince1970 / 120))"
        }
        return groups.values.compactMap { g in
            var pairs: [(String, String, Double)] = []
            for i in g.indices { for j in g.indices where j > i && g[i].key != g[j].key {
                let a = g[i], b = g[j]
                let res: Double = abs(a.value - b.value) < 0.05 ? 0.5 : (a.value > b.value ? 1 : 0)
                pairs.append((a.key, b.key, res))
            } }
            return pairs.isEmpty ? nil : pairs
        }
    }

    /// Сила по Брэдли — Терри (MM-алгоритм Хантера, ничья — по полпобеды) + бутстреп по прогонам для интервала.
    func pairRatings(_ steps: [RatedStep]) -> [PairRating] {
        let groups = threeOpinionPairs(steps)
        let all = groups.flatMap { $0 }
        guard !all.isEmpty else { return [] }
        // 201 подгонка по 200 итераций — дорого для body: те же партии — тот же ответ из кэша
        var h = Hasher()
        for g in groups { h.combine(g.count); for (a, b, r) in g { h.combine(a); h.combine(b); h.combine(r) } }
        let key = h.finalize()
        if let hit = Self.pairCache[key] { return hit }
        let keys = Array(Set(all.flatMap { [$0.0, $0.1] })).sorted()
        func fit(_ pairs: [(String, String, Double)]) -> [String: Double] {
            var p = Dictionary(uniqueKeysWithValues: keys.map { ($0, 1.0) })
            // слабое априорное: каждая пара моделей «сыграла» одну ничью — без этого 3:0 даёт бесконечную силу
            var games = pairs
            for i in keys.indices { for j in keys.indices where j > i { games.append((keys[i], keys[j], 0.5)) } }
            for _ in 0..<200 {
                var next = p
                for k in keys {
                    var w = 0.0, d = 0.0
                    for (a, b, r) in games where a == k || b == k {
                        let other = a == k ? b : a
                        w += a == k ? r : 1 - r
                        d += 1 / (p[k]! + p[other]!)
                    }
                    next[k] = d > 0 ? max(w, 1e-6) / d : p[k]!
                }
                let g = exp(next.values.map { log($0) }.reduce(0, +) / Double(next.count))
                p = next.mapValues { $0 / g }
            }
            return p.mapValues { 1000 + 400 * log10($0) }
        }
        let point = fit(all)
        var boots: [String: [Double]] = [:]
        var rng = SplitMix(seed: 42)   // с постоянным зерном: интервал не прыгает от перерисовки к перерисовке
        for _ in 0..<200 {
            let sample = (0..<groups.count).flatMap { _ in groups[Int.random(in: 0..<groups.count, using: &rng)] }
            for (k, v) in fit(sample) { boots[k, default: []].append(v) }
        }
        let out = keys.map { k in
            let b = (boots[k] ?? []).sorted()
            let lo = b.isEmpty ? point[k]! : b[Int(Double(b.count) * 0.025)]
            let hi = b.isEmpty ? point[k]! : b[min(b.count - 1, Int(Double(b.count) * 0.975))]
            var w = 0, l = 0, t = 0
            for (a, bb, r) in all where a == k || bb == k {
                let mine = a == k ? r : 1 - r
                if mine == 0.5 { t += 1 } else if mine == 1 { w += 1 } else { l += 1 }
            }
            return PairRating(key: k, elo: point[k]!, low: lo, high: hi, wins: w, losses: l, ties: t)
        }.sorted { $0.elo > $1.elo }
        if Self.pairCache.count > 32 { Self.pairCache.removeAll() }
        Self.pairCache[key] = out
        return out
    }
    private static var pairCache: [Int: [PairRating]] = [:]

    // MARK: - Судья против меня

    /// Насколько судья совпадает с моими оценками — по семейству судьи. Мало совпадений — его баллам верить нельзя.
    func judgeAgreement(_ steps: [RatedStep]) -> [JudgeAgreement] {
        let mine = steps.filter { $0.score.mine != nil }
        let by = Dictionary(grouping: mine) { r -> String in
            let j = r.score.judge
            if j.hasPrefix("вслепую") { return "три мнения" }
            return Engine(rawValue: String(j.split(separator: ":").first ?? ""))?.title ?? j
        }
        return by.map { judge, rows in
            let d = rows.map { $0.score.judgeValue - Double($0.score.mine!) }
            return JudgeAgreement(judge: judge, n: rows.count,
                                  mae: d.map(abs).reduce(0, +) / Double(d.count),
                                  within1: Double(d.filter { abs($0) < 1 }.count) / Double(d.count),
                                  bias: d.reduce(0, +) / Double(d.count))
        }.sorted { $0.n > $1.n }
    }

    // MARK: - Ревью и PR

    func outcomeRows(_ f: RatingFilter) -> [OutcomeRow] {
        var m: [String: OutcomeRow] = [:]
        for t in tasks where (f.project == nil || t.projectId == f.project) && (f.since.map { t.updatedAt >= $0 } ?? true)
            && (f.until.map { t.createdAt < $0 } ?? true) {
            guard let o = t.outcome else { continue }
            for r in o.reviews {
                let k = f.byModel ? r.engine + "|" + r.model : r.engine
                var row = m[k] ?? OutcomeRow(key: k)
                row.reviews += 1
                row.rounds += r.rounds
                if r.firstPass { row.firstPass += 1 }
                if !r.accepted { row.escalated += 1 }
                m[k] = row
            }
            if let pr = t.pr {
                let k = f.byModel ? o.engine + "|" + o.model : o.engine
                var row = m[k] ?? OutcomeRow(key: k)
                switch pr.state {
                case "MERGED": row.prMerged += 1
                case "CLOSED": row.prClosed += 1
                default: row.prOpen += 1
                }
                m[k] = row
            }
        }
        return m.values.sorted { $0.key < $1.key }
    }

    /// «Claude Code» или «Claude Code · Opus 4.8» — подпись ключа рейтинга.
    nonisolated static func ratingKeyTitle(_ key: String) -> String {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard let e = Engine(rawValue: parts.first ?? "") else { return key }
        guard parts.count > 1, !parts[1].isEmpty else { return e.title }
        return e.title + " · " + parts[1]
    }
}

/// Генератор с зерном для бутстрепа: один и тот же набор партий — одни и те же интервалы.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
