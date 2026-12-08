import Foundation

/// Ретро недели. Цифры Пульт считает сам, без модели: задачи, PR, ошибки, споры, вмешательства, расход, оценки моделей.
/// Поверх цифр модель (Claude, не смог — Codex; только чтение) пишет разбор: что хорошо, что плохо, где теряли время,
/// кто из моделей как себя показал, что поменять. Итог — `retro/<неделя>.md` в папке данных и заметка в Обсидиане.
struct RetroDoc: Identifiable, Hashable {
    var id: String { week }
    let week: String       // 2026-W50
    let path: String
    let date: Date
}

extension AppStore {
    static var retroDir: URL { Paths.support.appendingPathComponent("retro") }

    /// Неделя по ISO: 2026-W50.
    nonisolated static func isoWeek(_ d: Date) -> String {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = .current
        let c = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: d)
        return String(format: "%04d-W%02d", c.yearForWeekOfYear ?? 0, c.weekOfYear ?? 0)
    }

    func retroDocs() -> [RetroDoc] {
        let dir = Self.retroDir.path
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return files.filter { $0.hasSuffix(".md") }.map { f in
            let p = dir + "/" + f
            let d = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date ?? .distantPast
            return RetroDoc(week: String(f.dropLast(3)), path: p, date: d)
        }.sorted { $0.week > $1.week }
    }

    // MARK: - Цифры

    struct RetroTask {
        let task: TaskItem
        let events: [FeedEvent]
        var engines: [String] { Array(Set(events.compactMap { Engine(rawValue: $0.engine)?.title })).sorted() }
        var human: Int { events.filter { $0.kind == .human }.count }
        var errors: [FeedEvent] { events.filter { $0.kind == .error } }
        var usage: TurnUsage { events.compactMap(\.usage).reduce(TurnUsage(), +) }
        var span: TimeInterval { (events.last?.ts ?? .distantPast).timeIntervalSince(events.first?.ts ?? .distantPast) }
    }

    /// Задачи, в которых что-то происходило за период, — с событиями этого периода.
    func retroTasks(from: Date, to: Date) -> [RetroTask] {
        tasks.filter { $0.updatedAt >= from || $0.createdAt >= from || ($0.scores ?? []).contains { $0.ts >= from } }
            .compactMap { t in
                let ev = feed(t.id).filter { $0.ts >= from && $0.ts < to }
                return ev.isEmpty ? nil : RetroTask(task: t, events: ev)
            }
            .sorted { $0.task.id < $1.task.id }
    }

    /// Цифры недели — Markdown-таблицами. Без модели.
    func retroStats(_ rt: [RetroTask], from: Date, to: Date) -> String {
        func f1(_ v: Double) -> String { String(format: "%.1f", v) }
        func cell(_ s: String) -> String { s.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ") }
        func tok(_ n: Int) -> String { n >= 1_000_000 ? f1(Double(n) / 1_000_000) + " млн" : (n >= 1000 ? "\(n / 1000) тыс" : "\(n)") }
        let created = tasks.filter { $0.createdAt >= from && $0.createdAt < to }
        let done = rt.filter { $0.task.status == .done }
        let merged = rt.filter { $0.task.pr?.state == "MERGED" }
        let waiting = tasks.filter { $0.status == .waiting && !$0.isExternal }
        let disputes = rt.flatMap { $0.task.decisions.filter { $0.status == "спор" } }
        var md = "| Показатель | Значение |\n|---|---:|\n"
        md += "| Задач с активностью | \(rt.count) |\n"
        md += "| Новых задач | \(created.count) |\n"
        md += "| Готово | \(done.count) |\n"
        md += "| PR смёржено | \(merged.count) |\n"
        md += "| Ждут тебя сейчас | \(waiting.count) |\n"
        md += "| Твоих сообщений агентам | \(rt.map(\.human).reduce(0, +)) |\n"
        md += "| Ошибок и обрывов | \(rt.map(\.errors.count).reduce(0, +)) |\n"
        md += "| Спорных пунктов в решениях задач | \(disputes.count) |\n"

        // расход и оценки по моделям
        var byEngine: [String: (usage: TurnUsage, steps: Int)] = [:]
        for t in rt { for e in t.events where Engine(rawValue: e.engine) != nil {
            var x = byEngine[e.engine] ?? (TurnUsage(), 0)
            if let u = e.usage { x.usage = x.usage + u }
            if e.kind == .agent || e.kind == .chat { x.steps += 1 }
            byEngine[e.engine] = x
        } }
        var f = RatingFilter()
        f.days = max(1, Int(to.timeIntervalSince(from) / 86400))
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
        for t in rt.sorted(by: { $0.events.count > $1.events.count }).prefix(40) {
            let sc = (t.task.scores ?? []).filter { $0.ts >= from }
            let avg = sc.isEmpty ? "—" : f1(sc.map(\.value).reduce(0, +) / Double(sc.count))
            md += "| \(t.task.id) | \(cell(String(t.task.title.prefix(60)))) | \(cell(project(t.task.projectId)?.name ?? "—")) | \(t.engines.joined(separator: ", ")) | \(t.task.status.title) | \(t.task.pr?.state.lowercased() ?? "—") | \(t.human) | \(t.errors.count) | \(avg) |\n"
        }
        return md
    }

    // MARK: - Разбор моделью

    func retroPrompt(_ rt: [RetroTask], stats: String, from: Date, to: Date) -> String {
        let df = DateFormatter()
        df.dateFormat = "d MMMM"
        df.locale = Locale(identifier: "ru")
        var brief = ""
        for t in rt.sorted(by: { $0.events.count > $1.events.count }).prefix(30) {
            var s = "\n### #\(t.task.id) \(t.task.title)\nПроект: \(project(t.task.projectId)?.name ?? "—") · флоу: \(template(t.task.templateId)?.name ?? t.task.templateId) · статус: \(t.task.status.title)"
            s += " · модели: \(t.engines.joined(separator: ", ")) · твоих сообщений: \(t.human) · ошибок: \(t.errors.count)\n"
            if !t.task.body.isEmpty { s += "Задача: \(t.task.body.prefix(300))\n" }
            let report = [t.task.summary, t.task.mainReport ?? ""].first { !$0.isEmpty } ?? ""
            if !report.isEmpty { s += "Итог: \(report.prefix(700))\n" }
            for d in t.task.decisions where d.status == "спор" { s += "Спор: \(d.text.prefix(200))\n" }
            for e in t.errors.prefix(3) { s += "Ошибка: \(e.text.prefix(160))\n" }
            for sc in (t.task.scores ?? []).filter({ $0.ts >= from && $0.value < 3.5 }).prefix(3) {
                s += "Слабый шаг (\(Engine(rawValue: sc.engine)?.title ?? sc.engine), \(String(format: "%.1f", sc.value))): \(sc.why.prefix(200))\n"
            }
            let asks = t.events.filter { $0.kind == .human }.map { String($0.text.prefix(140)) }.prefix(4)
            if !asks.isEmpty { s += "Что писал пользователь: " + asks.joined(separator: " / ") + "\n" }
            brief += s
        }
        return """
        Ты ведёшь ретро недели разработчика, который работает с ИИ-агентами через Пульт (Claude Code, Codex, Gemini).
        Период: \(df.string(from: from)) — \(df.string(from: to)). Ниже цифры недели (их посчитал Пульт, они точные) и краткое дело
        каждой задачи. Твоя задача — честный разбор, который поможет на следующей неделе работать лучше.

        ## Цифры недели
        \(stats)

        ## Задачи недели
        \(brief.prefix(40000))

        ---
        Правила:
        - Опирайся на цифры и дела задач, ссылайся на задачи как #id. Не выдумывай того, чего нет в данных; не хватает — так и скажи.
        - Ищи закономерности, а не пересказ: где агенты буксовали, где пользователь вмешивался чаще всего и почему,
          какие флоу и модели окупились, что повторялось.
        - Только чтение: ничего не меняй, не коммить, никуда не пиши.
        - Пиши по-русски, просто и конкретно, без воды. Таблицу цифр не повторяй — она будет ниже твоего текста.

        Формат ответа — Markdown, ровно эти разделы:
        ## Коротко
        3–4 строки: как прошла неделя.
        ## Что получилось хорошо
        ## Что пошло плохо и где теряли время
        ## Модели
        Кто как себя показал — по оценкам, ревью и делам задач; где какую модель стоит ставить.
        ## Что поменять на следующей неделе
        3–5 конкретных пунктов: флоу, промпты, модели на этапах, процесс. Каждый — что сделать и почему (#id).
        """
    }

    /// Собрать ретро за последние 7 дней. Возвращает (удалось, короткий итог для истории расписания).
    @discardableResult
    func runRetro(days: Int = 7) async -> (ok: Bool, text: String) {
        guard !retroRunning else { return (false, "уже собирается") }
        retroRunning = true
        defer { retroRunning = false }
        let to = Date()
        let from = to.addingTimeInterval(-Double(days) * 86400)
        let week = Self.isoWeek(to)
        let rt = retroTasks(from: from, to: to)
        let stats = retroStats(rt, from: from, to: to)
        var analysis = ""
        var who = ""
        var errors: [String] = []
        if rt.isEmpty {
            analysis = "## Коротко\nЗа неделю в Пульте ничего не происходило — разбирать нечего."
        } else {
            let prompt = retroPrompt(rt, stats: stats, from: from, to: to)
            for e in [Engine.claude, .codex] {
                let r = await Self.runJudgeQueued(e, prompt: prompt, cwd: Paths.home)
                if let t = r.text, t.contains("##") { analysis = AppStore.cleanAgentText(t); who = r.who; break }
                errors.append("\(e.title): \(r.error ?? "пустой ответ")")
            }
            if analysis.isEmpty { analysis = "## Коротко\n_Разбор моделью не получился: \(errors.joined(separator: "; ")). Ниже — только цифры._" }
        }
        let df = DateFormatter()
        df.dateFormat = "d MMMM"
        df.locale = Locale(identifier: "ru")
        let md = """
        ---
        tags: [пульт, ретро]
        week: \(week)
        period: \(ISO8601DateFormatter().string(from: from)) — \(ISO8601DateFormatter().string(from: to))
        \(who.isEmpty ? "" : "author: \(who)\n")---

        # Ретро недели \(week) · \(df.string(from: from)) — \(df.string(from: to))

        \(analysis)

        ## Цифры недели
        \(stats)
        """
        try? FileManager.default.createDirectory(at: Self.retroDir, withIntermediateDirectories: true)
        try? md.write(to: Self.retroDir.appendingPathComponent(week + ".md"), atomically: true, encoding: .utf8)
        if FileManager.default.fileExists(atPath: Paths.vault) {
            let dir = Paths.vaultRoot + "/Ретро"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? md.write(toFile: dir + "/\(week).md", atomically: true, encoding: .utf8)
        }
        retroVersion += 1
        let ok = errors.count < 2
        let text = rt.isEmpty ? "Ретро \(week): активности не было" : (ok ? "Ретро \(week) готово" : "Ретро \(week): только цифры, модель не ответила")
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
