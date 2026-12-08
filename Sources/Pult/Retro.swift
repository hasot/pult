import Foundation

/// Ретро. Период по умолчанию — от конца прошлого ретро до сейчас (прошлого нет — 7 дней); можно задать даты.
/// Цифры Пульт считает сам, без модели: задачи, PR, ошибки, вмешательства, расход, оценки моделей — и сравнивает
/// с периодом прошлого ретро. Поверх цифр модель (Claude, не смог — Codex; только чтение) пишет разбор и проверяет,
/// что стало с пунктами «Что поменять» из прошлого ретро. Итог — `retro/<дата конца>.md` и заметка в Обсидиане.
struct RetroDoc: Identifiable, Hashable {
    var id: String { file }
    let file: String       // имя без .md: 2026-12-08 (старые — 2026-W50)
    let path: String
    let from: Date?
    let to: Date?
    let modified: Date

    var end: Date { to ?? modified }

    /// «1 — 8 декабря».
    var title: String {
        guard let from, let to else { return file }
        return AppStore.periodText(from, to)
    }
}

/// Цифры периода — для таблицы «было → стало».
struct RetroMetrics {
    var active = 0, created = 0, done = 0, merged = 0, human = 0, errors = 0
    var judgeAvg: Double? = nil
    var judgeN = 0
    var firstPass: Double? = nil
    var days = 7.0
}

extension AppStore {
    static var retroDir: URL { Paths.support.appendingPathComponent("retro") }

    nonisolated static func periodText(_ from: Date, _ to: Date) -> String {
        let cal = Calendar.current
        let d = DateFormatter()
        d.locale = Locale(identifier: "ru")
        d.dateFormat = "d MMMM"
        let sameMonth = cal.component(.month, from: from) == cal.component(.month, from: to)
        let a = DateFormatter()
        a.locale = Locale(identifier: "ru")
        a.dateFormat = sameMonth ? "d" : "d MMMM"
        return "\(a.string(from: from)) — \(d.string(from: to))"
    }

    // MARK: - Ретро на диске

    func retroDocs() -> [RetroDoc] {
        let dir = Self.retroDir.path
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        let iso = ISO8601DateFormatter()
        return files.filter { $0.hasSuffix(".md") }.map { f in
            let p = dir + "/" + f
            let m = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date ?? .distantPast
            var from: Date?, to: Date?
            // период — из шапки заметки: `period: <iso> — <iso>`
            if let head = try? String(contentsOfFile: p, encoding: .utf8).prefix(600),
               let line = head.split(separator: "\n").first(where: { $0.hasPrefix("period:") }) {
                let parts = line.dropFirst("period:".count).components(separatedBy: " — ").map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2 { from = iso.date(from: parts[0]); to = iso.date(from: parts[1]) }
            }
            return RetroDoc(file: String(f.dropLast(3)), path: p, from: from, to: to, modified: m)
        }.sorted { $0.end > $1.end }
    }

    /// Прошлое ретро для периода, кончающегося в `to`: последнее, закончившееся раньше чем за сутки до `to`
    /// (пересборка сегодняшнего ретро не считает прошлым его же).
    func previousRetro(before to: Date) -> RetroDoc? {
        retroDocs().first { $0.end < to.addingTimeInterval(-86400) }
    }

    /// Начало периода по умолчанию: конец прошлого ретро, иначе 7 дней назад.
    func defaultRetroStart(to: Date = Date()) -> Date {
        previousRetro(before: to)?.end ?? to.addingTimeInterval(-7 * 86400)
    }

    // MARK: - Цифры

    struct RetroTask {
        let task: TaskItem
        let events: [FeedEvent]
        var engines: [String] { Array(Set(events.compactMap { Engine(rawValue: $0.engine)?.title })).sorted() }
        var human: Int { events.filter { $0.kind == .human }.count }
        var errors: [FeedEvent] { events.filter { $0.kind == .error } }
        var usage: TurnUsage { events.compactMap(\.usage).reduce(TurnUsage(), +) }
    }

    /// Задачи, в которых что-то происходило за период, — с событиями этого периода.
    func retroTasks(from: Date, to: Date) -> [RetroTask] {
        tasks.filter { $0.updatedAt >= from || $0.createdAt >= from || ($0.scores ?? []).contains { $0.ts >= from } }
            .compactMap { t in
                guard t.createdAt < to else { return nil }
                let ev = feed(t.id).filter { $0.ts >= from && $0.ts < to }
                // только служебные события (импорт карточки, синк Linear) — это не работа
                return ev.contains { $0.kind != .system } ? RetroTask(task: t, events: ev) : nil
            }
            .sorted { $0.task.id < $1.task.id }
    }

    /// Когда смёржен PR задачи: из gh, а у старых записей — по заметке «PR … смёржен» в ленте.
    func mergedAt(_ t: TaskItem) -> Date? {
        guard let pr = t.pr, pr.state == "MERGED" else { return nil }
        if let d = pr.mergedAt { return d }
        return feed(t.id).last { $0.kind == .system && $0.text.hasPrefix("PR ") && $0.text.contains("смёржен") }?.ts
    }

    private func retroFilter(from: Date, to: Date) -> RatingFilter {
        var f = RatingFilter()
        f.days = 0
        f.from = from
        f.until = to
        return f
    }

    func retroMetrics(from: Date, to: Date) -> RetroMetrics {
        let rt = retroTasks(from: from, to: to)
        var m = RetroMetrics()
        m.days = max(1, to.timeIntervalSince(from) / 86400)
        m.active = rt.count
        m.created = tasks.filter { $0.createdAt >= from && $0.createdAt < to }.count
        m.done = rt.filter { $0.task.status == .done }.count
        m.merged = tasks.filter { t in mergedAt(t).map { $0 >= from && $0 < to } ?? false }.count
        m.human = rt.map(\.human).reduce(0, +)
        m.errors = rt.map(\.errors.count).reduce(0, +)
        let f = retroFilter(from: from, to: to)
        let steps = ratedSteps(f)
        if !steps.isEmpty { m.judgeAvg = steps.map(\.value).reduce(0, +) / Double(steps.count); m.judgeN = steps.count }
        let outs = outcomeRows(f)
        let reviews = outs.map(\.reviews).reduce(0, +)
        if reviews > 0 { m.firstPass = Double(outs.map(\.firstPass).reduce(0, +)) / Double(reviews) }
        return m
    }

    /// Таблица «прошлый период → этот». Периоды разной длины — счётчики приводятся к 7 дням.
    func retroComparison(prev: RetroMetrics, cur: RetroMetrics) -> String {
        let norm = abs(prev.days / cur.days - 1) > 0.2
        func c(_ v: Int, _ m: RetroMetrics) -> Double { norm ? Double(v) / m.days * 7 : Double(v) }
        func fmt(_ v: Double) -> String { norm ? String(format: "%.1f", v) : String(Int(v.rounded())) }
        func row(_ name: String, _ a: Double?, _ b: Double?, better: Bool, f: (Double) -> String) -> String {
            guard let a, let b else { return "| \(name) | \(a.map(f) ?? "—") | \(b.map(f) ?? "—") | — |\n" }
            let d = b - a
            let same = abs(d) < max(0.05, abs(a) * 0.05)
            let mark = same ? "≈" : ((d > 0) == better ? "🟢" : "🔴")
            return "| \(name) | \(f(a)) | \(f(b)) | \(mark) \(d > 0 ? "+" : "")\(f(d)) |\n"
        }
        var md = norm ? "_Периоды разной длины (\(Int(prev.days.rounded())) и \(Int(cur.days.rounded())) дн.) — счётчики в среднем за 7 дней._\n\n" : ""
        md += "| Показатель | Прошлое ретро | Сейчас | Изменение |\n|---|---:|---:|---:|\n"
        md += row("Задач с активностью", c(prev.active, prev), c(cur.active, cur), better: true, f: fmt)
        md += row("Готово", c(prev.done, prev), c(cur.done, cur), better: true, f: fmt)
        md += row("PR смёржено", c(prev.merged, prev), c(cur.merged, cur), better: true, f: fmt)
        md += row("Твоих сообщений на задачу", prev.active > 0 ? Double(prev.human) / Double(prev.active) : nil,
                  cur.active > 0 ? Double(cur.human) / Double(cur.active) : nil, better: false) { String(format: "%.1f", $0) }
        md += row("Ошибок и обрывов", c(prev.errors, prev), c(cur.errors, cur), better: false, f: fmt)
        md += row("Оценка судьи", prev.judgeAvg, cur.judgeAvg, better: true) { String(format: "%.1f", $0) }
        md += row("Ревью с первого раза", prev.firstPass.map { $0 * 100 }, cur.firstPass.map { $0 * 100 }, better: true) { "\(Int($0.rounded()))%" }
        return md
    }

    /// Цифры периода — Markdown-таблицами. Без модели.
    func retroStats(_ rt: [RetroTask], from: Date, to: Date) -> String {
        func f1(_ v: Double) -> String { String(format: "%.1f", v) }
        func cell(_ s: String) -> String { s.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ") }
        func tok(_ n: Int) -> String { n >= 1_000_000 ? f1(Double(n) / 1_000_000) + " млн" : (n >= 1000 ? "\(n / 1000) тыс" : "\(n)") }
        let m = retroMetrics(from: from, to: to)
        let disputes = rt.flatMap { $0.task.decisions.filter { $0.status == "спор" } }
        var md = "| Показатель | Значение |\n|---|---:|\n"
        md += "| Задач с активностью | \(m.active) |\n"
        md += "| Новых задач | \(m.created) |\n"
        md += "| Готово | \(m.done) |\n"
        md += "| PR смёржено | \(m.merged) |\n"
        if Date().timeIntervalSince(to) < 3600 { md += "| Ждут тебя сейчас | \(tasks.filter { $0.status == .waiting && !$0.isExternal }.count) |\n" }
        md += "| Твоих сообщений агентам | \(m.human) |\n"
        md += "| Ошибок и обрывов | \(m.errors) |\n"
        md += "| Спорных пунктов в решениях задач | \(disputes.count) |\n"

        // расход и оценки по моделям
        var byEngine: [String: (usage: TurnUsage, steps: Int)] = [:]
        for t in rt { for e in t.events where Engine(rawValue: e.engine) != nil {
            var x = byEngine[e.engine] ?? (TurnUsage(), 0)
            if let u = e.usage { x.usage = x.usage + u }
            if e.kind == .agent || e.kind == .chat { x.steps += 1 }
            byEngine[e.engine] = x
        } }
        let f = retroFilter(from: from, to: to)
        let board = leaderboard(ratedSteps(f))
        md += "\n### Модели\n\n| Модель | Ответов | Токенов (с кэшем) | Стоимость по ценам API | Время работы | Оценка судьи |\n|---|---:|---:|---:|---:|---:|\n"
        for (k, v) in byEngine.sorted(by: { $0.value.steps > $1.value.steps }) {
            let score = board.first { $0.key == k }.map { f1($0.avg) + " (\($0.n))" } ?? "—"
            let cost = v.usage.costUsd.map { String(format: "$%.2f", $0) } ?? "—"
            md += "| \(Engine(rawValue: k)?.title ?? k) | \(v.steps) | \(tok(v.usage.total)) | \(cost) | \(Int(v.usage.seconds / 60)) мин | \(score) |\n"
        }
        let outs = outcomeRows(f).filter { $0.reviews > 0 }
        if !outs.isEmpty {
            md += "\n### Ревью этапов\n\n| Автор работы | Ревью | С первого раза | Раундов в среднем | Споров |\n|---|---:|---:|---:|---:|\n"
            for r in outs {
                md += "| \(Self.ratingKeyTitle(r.key)) | \(r.reviews) | \(Int((Double(r.firstPass) / Double(r.reviews) * 100).rounded()))% | \(f1(Double(r.rounds) / Double(r.reviews))) | \(r.escalated) |\n"
            }
        }

        md += "\n### Задачи\n\n| # | Задача | Проект | Модели | Статус | PR | Твоих сообщ. | Ошибок | Оценка |\n|---:|---|---|---|---|---|---:|---:|---:|\n"
        for t in rt.sorted(by: { $0.events.count > $1.events.count }).prefix(50) {
            let sc = (t.task.scores ?? []).filter { $0.ts >= from && $0.ts < to }
            let avg = sc.isEmpty ? "—" : f1(sc.map(\.value).reduce(0, +) / Double(sc.count))
            md += "| \(t.task.id) | \(cell(String(t.task.title.prefix(60)))) | \(cell(project(t.task.projectId)?.name ?? "—")) | \(t.engines.joined(separator: ", ")) | \(t.task.status.title) | \(t.task.pr?.state.lowercased() ?? "—") | \(t.human) | \(t.errors.count) | \(avg) |\n"
        }
        return md
    }

    // MARK: - Разбор моделью

    /// Разбор прошлого ретро без шапки и без его таблиц цифр — для сравнения.
    nonisolated static func retroAnalysis(_ md: String) -> String {
        var body = md
        if body.hasPrefix("---"), let r = body.range(of: "\n---", range: body.index(body.startIndex, offsetBy: 3)..<body.endIndex) {
            body = String(body[r.upperBound...])
        }
        for cut in ["\n## Цифры периода", "\n## Цифры недели"] {
            if let r = body.range(of: cut) { body = String(body[..<r.lowerBound]) }
        }
        return body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func retroPrompt(_ rt: [RetroTask], stats: String, from: Date, to: Date, prev: (doc: RetroDoc, text: String, comparison: String)?) -> String {
        var brief = ""
        for t in rt.sorted(by: { $0.events.count > $1.events.count }).prefix(40) {
            var s = "\n### #\(t.task.id) \(t.task.title)\nПроект: \(project(t.task.projectId)?.name ?? "—") · флоу: \(template(t.task.templateId)?.name ?? t.task.templateId) · статус: \(t.task.status.title)"
            s += " · модели: \(t.engines.joined(separator: ", ")) · твоих сообщений: \(t.human) · ошибок: \(t.errors.count)\n"
            if !t.task.body.isEmpty { s += "Задача: \(t.task.body.prefix(300))\n" }
            let report = [t.task.summary, t.task.mainReport ?? ""].first { !$0.isEmpty } ?? ""
            if !report.isEmpty { s += "Итог: \(report.prefix(700))\n" }
            for d in t.task.decisions where d.status == "спор" { s += "Спор: \(d.text.prefix(200))\n" }
            for e in t.errors.prefix(3) { s += "Ошибка: \(e.text.prefix(160))\n" }
            for sc in (t.task.scores ?? []).filter({ $0.ts >= from && $0.ts < to && $0.value < 3.5 }).prefix(3) {
                s += "Слабый шаг (\(Engine(rawValue: sc.engine)?.title ?? sc.engine), \(String(format: "%.1f", sc.value))): \(sc.why.prefix(200))\n"
            }
            let asks = t.events.filter { $0.kind == .human }.map { String($0.text.prefix(140)) }.prefix(4)
            if !asks.isEmpty { s += "Что писал пользователь: " + asks.joined(separator: " / ") + "\n" }
            brief += s
        }
        let prevBlock = prev.map { p in
            """

            ## Прошлое ретро (\(p.doc.title))
            Его разбор — особенно раздел «Что поменять»: проверь, что из этого сделано и помогло ли.
            \(p.text.prefix(12000))

            ## Цифры: прошлый период → этот (посчитал Пульт)
            \(p.comparison)
            """
        } ?? "\n(Прошлого ретро нет — это первое.)\n"
        let prevSection = prev == nil ? "" : """
        ## Что изменилось с прошлого ретро
        Сначала по каждому пункту «Что поменять» из прошлого ретро — строкой: ✅ сделано / ⚠️ частично / ❌ не сделано / ❓ не видно по данным,
        и доказательство из этого периода (#id, цифра). Потом 2–4 строки: что по цифрам стало лучше, что хуже и почему.

        """
        return """
        Ты ведёшь ретро разработчика, который работает с ИИ-агентами через Пульт (Claude Code, Codex, Gemini).
        Период: \(Self.periodText(from, to)) (\(Int((to.timeIntervalSince(from) / 86400).rounded())) дн.). Ниже цифры периода (их посчитал Пульт, они точные),
        краткое дело каждой задачи и прошлое ретро. Твоя задача — честный разбор, который поможет дальше работать лучше.

        ## Цифры периода
        \(stats)
        \(prevBlock)
        ## Задачи периода
        \(brief.prefix(40000))

        ---
        Правила:
        - Опирайся на цифры и дела задач, ссылайся на задачи как #id. Не выдумывай того, чего нет в данных; не хватает — так и скажи.
        - Ищи закономерности, а не пересказ: где агенты буксовали, где пользователь вмешивался чаще всего и почему,
          какие флоу и модели окупились, что повторялось. Что повторяется с прошлого ретро — отметь отдельно.
        - Только чтение: ничего не меняй, не коммить, никуда не пиши.
        - Пиши по-русски, просто и конкретно, без воды. Таблицы цифр не повторяй — они будут ниже твоего текста.

        Формат ответа — Markdown, ровно эти разделы:
        ## Коротко
        3–4 строки: как прошёл период.
        \(prevSection)## Что получилось хорошо
        ## Что пошло плохо и где теряли время
        ## Модели
        Кто как себя показал — по оценкам, ревью и делам задач; где какую модель стоит ставить.
        ## Что поменять дальше
        3–5 конкретных пунктов: флоу, промпты, модели на этапах, процесс. Каждый — что сделать и почему (#id).
        Невыполненные пункты прошлого ретро, которые всё ещё важны, — повтори с пометкой «(с прошлого ретро)».
        """
    }

    /// Собрать ретро за период: по умолчанию — от конца прошлого ретро до сейчас.
    /// Возвращает (удалось, короткий итог для истории расписания).
    @discardableResult
    func runRetro(from: Date? = nil, to: Date? = nil) async -> (ok: Bool, text: String) {
        guard !retroRunning else { return (false, "уже собирается") }
        retroRunning = true
        defer { retroRunning = false }
        let to = min(to ?? Date(), Date())
        let from = min(from ?? defaultRetroStart(to: to), to.addingTimeInterval(-3600))
        let period = Self.periodText(from, to)
        backfillOutcomes()   // сигналы ревью у задач, которые судья ещё не видел
        let rt = retroTasks(from: from, to: to)
        let stats = retroStats(rt, from: from, to: to)

        // прошлое ретро — его разбор и сравнение цифр
        var prev: (doc: RetroDoc, text: String, comparison: String)?
        if let p = previousRetro(before: to), let text = try? String(contentsOfFile: p.path, encoding: .utf8) {
            let pFrom = p.from ?? p.end.addingTimeInterval(-7 * 86400)
            let cmp = retroComparison(prev: retroMetrics(from: pFrom, to: p.end), cur: retroMetrics(from: from, to: to))
            prev = (p, Self.retroAnalysis(text), cmp)
        }

        var analysis = ""
        var who = ""
        var errors: [String] = []
        if rt.isEmpty {
            analysis = "## Коротко\nЗа этот период в Пульте ничего не происходило — разбирать нечего."
        } else {
            let prompt = retroPrompt(rt, stats: stats, from: from, to: to, prev: prev)
            for e in [Engine.claude, .codex] {
                let r = await Self.runJudgeQueued(e, prompt: prompt, cwd: Paths.home)
                if let t = r.text, t.contains("##") { analysis = AppStore.cleanAgentText(t); who = r.who; break }
                errors.append("\(e.title): \(r.error ?? "пустой ответ")")
            }
            if analysis.isEmpty { analysis = "## Коротко\n_Разбор моделью не получился: \(errors.joined(separator: "; ")). Ниже — только цифры._" }
        }
        let iso = ISO8601DateFormatter()
        let file = { () -> String in let d = DateFormatter(); d.dateFormat = "yyyy-MM-dd"; return d.string(from: to) }()
        let compare = prev.map { "\n## Цифры: прошлое ретро (\($0.doc.title)) → сейчас\n\($0.comparison)\n" } ?? ""
        let md = """
        ---
        tags: [пульт, ретро]
        period: \(iso.string(from: from)) — \(iso.string(from: to))
        \(prev.map { "previous: \($0.doc.file)\n" } ?? "")\(who.isEmpty ? "" : "author: \(who)\n")---

        # Ретро · \(period)

        \(analysis)
        \(compare)
        ## Цифры периода
        \(stats)
        """
        try? FileManager.default.createDirectory(at: Self.retroDir, withIntermediateDirectories: true)
        try? md.write(to: Self.retroDir.appendingPathComponent(file + ".md"), atomically: true, encoding: .utf8)
        if FileManager.default.fileExists(atPath: Paths.vault) {
            let dir = Paths.vaultRoot + "/Ретро"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? md.write(toFile: dir + "/\(file).md", atomically: true, encoding: .utf8)
        }
        retroVersion += 1
        let ok = errors.count < 2
        let text = rt.isEmpty ? "Ретро \(period): активности не было" : (ok ? "Ретро \(period) готово" : "Ретро \(period): только цифры, модель не ответила")
        notifyText("Пульт · ретро", text)
        return (ok, text)
    }

    /// Уведомление без задачи.
    func notifyText(_ title: String, _ body: String) {
        let q = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let script = "display notification \"\(q(body))\" with title \"\(q(title))\""
        DispatchQueue.global().async { shell(["osascript", "-e", script]) }
    }
}
