import Foundation

/// Сводки по всем задачам сразу: расход за 7 дней, сколько задач ждут судью, сколько реплик в задаче.
/// Раньше главная, рейтинг и история считали их в body — и ради этого читали с диска ленты всех задач
/// (≈10 МБ) на главном потоке при каждом показе. Теперь — в фоне, с памятью по каждой задаче
/// (пересчитывается только задача, чья лента изменилась), а экраны читают готовые цифры.
@MainActor @Observable
final class WorkspaceStats {
    /// Расход за последние 7 дней по движку · модели · роли.
    var usage7d: [AppStore.UsageRow] = []
    /// Шаги моделей, которые можно оценить, — по задачам (сколько из них без оценки, считается по scores задачи).
    var steps: [Int: [UUID]] = [:]
    /// Реплик моделей в задаче (история).
    var replies: [Int: Int] = [:]
    var ready = false
}

/// Выжимка ленты одной задачи — всё, что нужно сводкам, без текстов.
struct FeedDigest: Sendable {
    struct Use: Sendable { let ts: Date; let engine: String; let model: String; let role: String; let usage: TurnUsage }
    let uses: [Use]
    let steps: [UUID]
    let replies: Int

    init(_ events: [FeedEvent]) {
        var uses: [Use] = [], steps: [UUID] = [], replies = 0
        for e in events {
            if let u = e.usage { uses.append(Use(ts: e.ts, engine: e.engine, model: e.model, role: e.role, usage: u)) }
            if AppStore.isStep(e) { steps.append(e.id) }
            if e.kind == .agent || e.kind == .chat { replies += 1 }
        }
        self.uses = uses; self.steps = steps; self.replies = replies
    }
}

/// Выжимки по задачам между пересчётами; ключ свежести — число событий и последнее (загруженная лента) или размер файла.
private final class DigestCache: @unchecked Sendable {
    private var store: [Int: (stamp: String, digest: FeedDigest)] = [:]
    private let lock = NSLock()
    func get(_ id: Int, stamp: String) -> FeedDigest? { lock.withLock { store[id].flatMap { $0.stamp == stamp ? $0.digest : nil } } }
    func set(_ id: Int, stamp: String, _ d: FeedDigest) { lock.withLock { store[id] = (stamp, d) } }
}

extension AppStore {
    private static let digests = DigestCache()

    /// Задач, где есть неоценённые шаги (кнопка «Оценить старые задачи»).
    var unjudgedTaskCount: Int {
        tasks.filter { t in
            guard let s = stats.steps[t.id], !s.isEmpty else { return false }
            let done = Set((t.scores ?? []).map(\.eventId))
            return s.contains { !done.contains($0) }
        }.count
    }

    /// Неоценённых шагов в задаче: из фоновой сводки, а пока её нет — полным разбором ленты.
    func unjudgedCount(_ id: Int) -> Int {
        guard let s = stats.steps[id] else { return unjudgedSteps(id).count }
        let done = Set((task(id)?.scores ?? []).map(\.eventId))
        return s.filter { !done.contains($0) }.count
    }

    /// Пересчитать сводки — не чаще раза в 3 секунды, в фоне. Зовётся при новых событиях с расходом или шагами и при показе экранов.
    func refreshStats(soon delay: Double = 3) {
        guard !statsScheduled else { return }
        statsScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + (stats.ready ? delay : 0)) { [weak self] in
            MainActor.assumeIsolated { self?.runStats() }
        }
    }

    private func runStats() {
        // загруженные ленты беру из памяти (массив копируется без копирования событий), остальные фон читает с диска
        let inputs: [(id: Int, events: [FeedEvent]?, url: URL)] = tasks.map { t in
            (t.id, loadedFeed(t.id), Paths.events(t.id))
        }
        let since = Date().addingTimeInterval(-7 * 86400)
        Task {
            let r = await Blocking.run { () -> (usage: [UsageRow], steps: [Int: [UUID]], replies: [Int: Int]) in
                var digests = [(Int, FeedDigest)](repeating: (0, FeedDigest([])), count: inputs.count)
                DispatchQueue.concurrentPerform(iterations: inputs.count) { i in
                    let x = inputs[i]
                    let stamp: String
                    if let ev = x.events { stamp = "m\(ev.count)|\(ev.last?.id.uuidString ?? "")" }
                    else { stamp = "f\(((try? FileManager.default.attributesOfItem(atPath: x.url.path))?[.size] as? Int) ?? 0)" }
                    if let d = AppStore.digests.get(x.id, stamp: stamp) { digests[i] = (x.id, d); return }
                    let d = FeedDigest(x.events ?? AppStore.readFeed(x.url))
                    AppStore.digests.set(x.id, stamp: stamp, d)
                    digests[i] = (x.id, d)
                }
                var m: [String: UsageRow] = [:]
                var steps: [Int: [UUID]] = [:], replies: [Int: Int] = [:]
                for (id, d) in digests {
                    steps[id] = d.steps
                    replies[id] = d.replies
                    for u in d.uses where u.ts >= since {
                        let key = "\(u.engine)|\(u.model)|\(u.role)"
                        var row = m[key] ?? UsageRow(key: key, engine: u.engine, model: u.model, role: u.role, turns: 0, usage: TurnUsage())
                        row.turns += 1
                        row.usage = row.usage + u.usage
                        m[key] = row
                    }
                }
                return (m.values.sorted { $0.usage.total > $1.usage.total }, steps, replies)
            }
            if stats.usage7d != r.usage { stats.usage7d = r.usage }
            if stats.steps != r.steps { stats.steps = r.steps }
            if stats.replies != r.replies { stats.replies = r.replies }
            if !stats.ready { stats.ready = true }
            statsScheduled = false
        }
    }
}
