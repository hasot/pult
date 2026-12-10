import Foundation

/// Дело задачи: контекст для агентов и читаемая заметка в Обсидиане.
@MainActor
enum CaseFile {

    /// Контекст для агента. Ревьюер не видит рассуждений исполнителя — только задачу, план, решения и дифф.
    static func context(store: AppStore, taskId: Int, forRole role: String) -> String {
        guard let t = store.task(taskId), let tpl = store.template(t.templateId) else { return "" }
        let p = store.project(t.projectId)
        var out = """
        # Задача #\(t.id): \(t.title)
        Проект: \(p?.name ?? "?") · флоу «\(tpl.name)»
        """
        if !t.branch.isEmpty { out += "\nВетка: \(t.branch) (worktree: \(t.worktree))" }
        out += "\nПорт dev-сервера этой задачи: \(AppStore.port(for: t.id)) (уже в переменной PORT) — параллельные задачи не должны занимать чужие порты."
        if !t.baseRef.isEmpty { out += "\nБазовый коммит: \(t.baseRef) — изменения задачи: `git diff \(t.baseRef.prefix(12))`" }
        if let l = t.linear {
            out += "\n\n## Задача в Linear (только чтение, повторяется из Linear)\n" + AppStore.linearBody(l)
            out += "\n\n## Задание агентам\n\(t.body.isEmpty ? "(отдельного задания нет — работай по задаче в Linear)" : t.body)"
        } else {
            out += "\n\n## Описание\n\(t.body.isEmpty ? "(нет)" : t.body)"
        }

        if let p, let mem = ProjectMemory.contextBlock(forRepo: p.path) { out += "\n\n" + mem }
        if let srv = ServerPolicy.contextBlock(port: AppStore.port(for: t.id)) { out += "\n\n" + srv }
        out += "\n\n" + mediaBlock(Paths.taskDir(t.id).appendingPathComponent("media").path)

        let hideWork = role == "reviewer"
        var stagesText = ""
        for (i, st) in tpl.stages.enumerated() where i < t.stages.count {
            let s = t.stages[i]
            guard s.status == "done", !s.output.isEmpty else { continue }
            if hideWork && st.kind == "work" && st.role == "executor" {
                stagesText += "\n### \(st.name)\n(рассуждения исполнителя скрыты — смотри изменения через git diff)\n"
                continue
            }
            stagesText += "\n### \(st.name)\n\(s.output.suffix(6000))\n"
        }
        if !stagesText.isEmpty { out += "\n\n## Пройденные этапы\(stagesText)" }

        let chats = (t.threads ?? []).filter { $0.council != true || $0.report != nil }
        if !chats.isEmpty || t.mainReport != nil {
            out += "\n\n## Чаты по задаче"
            if let r = t.mainReport { out += "\n\n### «\(t.mainTitle ?? "Чат 1")» — отчёт (переписка до него закрыта)\n\(r.prefix(5000))" }
            for c in chats {
                if let r = c.report {
                    out += "\n\n### «\(c.title)» — закрыт, отчёт\n\(r.prefix(5000))"
                } else if c.isOpen, let last = store.feed(taskId).last(where: { $0.thread == c.id && $0.kind == .chat }) {
                    out += "\n\n### «\(c.title)» — идёт, последний ответ\n\(last.text.prefix(800))"
                }
            }
        }
        out += "\n\nПолное дело задачи со всей перепиской всех чатов: `\(Paths.taskDir(t.id).appendingPathComponent("case.md").path)` — читай, если нужно подробнее, чем здесь."

        if !t.decisions.isEmpty {
            out += "\n\n## Решения\n" + t.decisions.map { "- [\($0.status)] \($0.text)" }.joined(separator: "\n")
        }
        let human = store.feed(taskId).filter { $0.kind == .human || $0.kind == .comment }
        if !human.isEmpty {
            out += "\n\n## Что сказал человек\n" + human.suffix(10).map { "- \($0.text)" }.joined(separator: "\n")
        }
        if role == "chat" {
            let chat = store.feed(taskId).filter { $0.kind == .agent || $0.kind == .chat || $0.kind == .verdict }
            if !chat.isEmpty {
                out += "\n\n## Лента (последнее)\n" + chat.suffix(12).map { e in
                    let who = e.kind == .chat ? "чат · \(e.model)" : "\(e.role) · \(e.model)"
                    return "**\(who)**: \(e.text.prefix(1500))"
                }.joined(separator: "\n\n")
            }
            if !t.summary.isEmpty { out += "\n\n## Итог\n\(t.summary)" }
        }
        return out
    }

    /// Скрины, видео и звук: агент работает в фоне, человек не видит его окон и не знает, откуда звук.
    /// Поэтому — в папку задачи, пути в ответ (Пульт покажет их кнопками), открыть только по готовности и ничего не играть.
    static func mediaBlock(_ dir: String) -> String {
        """
        ## Скриншоты, видео, звук
        Всё, что делаешь для человека (скрины, записи экрана, видео, музыка), сохраняй в `\(dir)` (или туда, куда он попросил) и в ответе давай полные пути к файлам — Пульт покажет их кнопками «открыть».
        Ничего не проигрывай и не показывай в фоне: не открывай видео и звук (`open`, `afplay`, `ffplay`, `qlmanage`), не запускай в симуляторе экраны со звуком, пока человек не согласился, — звук идёт из его Мака, а откуда, ему не видно. Записывай без звука, если звук не нужен.
        Когда файлы готовы — один раз открой папку в Finder (`open <папка>`), чтобы человек сразу их увидел.
        """
    }

    /// Что изменилось в задаче с прошлого сообщения этому чату: отчёты закрытых чатов и ответы других чатов.
    /// Дописывается перед следующим сообщением в уже идущий чат — так он знает, что сделали остальные.
    static func updates(store: AppStore, taskId: Int, since: Date?, thread: String) -> String {
        guard let since, let t = store.task(taskId) else { return "" }
        let fresh = store.feed(taskId).filter { $0.ts > since && $0.kind == .chat && ($0.thread ?? "") != thread }
        guard !fresh.isEmpty else { return "" }
        var lastPerChat: [String: FeedEvent] = [:]
        for e in fresh { lastPerChat[e.role == "chat-report" ? "r:" + (e.thread ?? "") : (e.thread ?? "")] = e }
        let name = { (th: String?) in th.flatMap { id in t.threads?.first { $0.id == id }?.title } ?? (t.mainTitle ?? "Чат 1") }
        let items = lastPerChat.values.sorted { $0.ts < $1.ts }.map { e in
            e.role == "chat-report" ? "**Отчёт закрытого чата «\(name(e.thread))»**\n\(e.text.prefix(4000))"
                                    : "**«\(name(e.thread))» ответил**\n\(e.text.prefix(800))"
        }
        return "## Пока тебя не было, в других чатах задачи\n" + items.joined(separator: "\n\n") + "\n\n---\nСообщение человека:\n"
    }

    /// Имя заметки задачи в волте (без .md) — на неё ссылается «Рейтинг моделей».
    nonisolated static func noteName(_ t: TaskItem) -> String {
        "\(t.id) — \(t.title.replacingOccurrences(of: "/", with: "-").prefix(60))"
    }

    /// Пишет/обновляет markdown-заметку задачи: case.md в папке задачи (её читают агенты) и копию в волте.
    /// На главном потоке только снимок данных; сборка markdown и запись — в очереди io (лента бывает в тысячи событий,
    /// а это зовётся на каждом сообщении и ответе). Очередь последовательная: запись, которую ещё не начали,
    /// пропускается, если следом поставили новую для той же задачи.
    static func write(store: AppStore, taskId: Int) {
        guard let t = store.task(taskId), let tpl = store.template(t.templateId) else { return }
        let pname = store.project(t.projectId)?.name ?? "без проекта"
        let roles = store.roles(for: t)
        let feed = store.feed(taskId)
        let gen = writeGen.withLock { g -> Int in g[taskId, default: 0] += 1; return g[taskId]! }
        AppStore.io.async {
            guard writeGen.withLock({ $0[taskId] }) == gen else { return }
            render(t, tpl, pname, roles, feed)
        }
    }

    private nonisolated static let writeGen = Locked<[Int: Int]>([:])

    private nonisolated static func render(_ t: TaskItem, _ tpl: FlowTemplate, _ pname: String, _ roles: [String: AgentRole], _ feed: [FeedEvent]) {
        let dir = Paths.vaultTasks + "/" + pname
        let inVault = FileManager.default.fileExists(atPath: Paths.vault)
        if inVault { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        let file = "\(dir)/\(noteName(t)).md"
        for old in (inVault ? (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] : []) where old.hasPrefix("\(t.id) — ") && dir + "/" + old != file {
            try? FileManager.default.removeItem(atPath: dir + "/" + old)   // название сменилось — заметка одна
        }
        let df = DateFormatter()
        df.dateFormat = "dd.MM HH:mm"

        var md = """
        ---
        tags: [пульт, задача]
        project: \(pname)
        status: \(t.status.rawValue)
        template: \(t.templateId)
        branch: \(t.branch)
        created: \(ISO8601DateFormatter().string(from: t.createdAt))\(scoreProps(t))
        ---

        # #\(t.id) \(t.title)

        > Сырые события: `\(Paths.events(t.id).path)`

        ## Итог
        \(t.summary.isEmpty ? "_пока нет — появится на этапе «Итог»_" : t.summary)

        ## Решения
        \(t.decisions.isEmpty ? "_пока нет_" : t.decisions.map { "- **\($0.status)** · \($0.text) _(\($0.source))_" }.joined(separator: "\n"))

        \(scoresSection(t))## Этапы
        \(tpl.stages.enumerated().map { i, s in
            let st = i < t.stages.count ? t.stages[i] : StageState(stageId: s.id)
            let mark = st.status == "done" ? "✓" : (st.status == "running" ? "▶" : "·")
            return "- \(mark) \(s.name) — \(roles[s.role]?.name ?? s.role)\(st.round > 0 ? " (раунд \(st.round))" : "")\(st.verdict.isEmpty ? "" : " · \(st.verdict)")"
        }.joined(separator: "\n"))

        ## Описание
        \(t.body)

        ## Лента

        """
        for e in feed where e.kind != .tool {
            let who: String
            switch e.kind {
            case .human: who = "я"
            case .comment: who = "я · комментарий"
            case .agent, .verdict, .question: who = "\(roles[e.role]?.name ?? e.role)\(e.model.isEmpty ? "" : " · \(e.model)")"
            case .chat: who = e.role == "chat-report" ? "отчёт чата" : "чат · \(e.model)"
            default: who = "Пульт"
            }
            let chatName = e.thread.flatMap { th in t.threads?.first { $0.id == th }?.title ?? th }
            let shots = (e.images ?? []).map { "\n![скрин](file://\($0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0))" }.joined()
            md += "\n**\(df.string(from: e.ts)) · \(chatName.map { "[\($0)] " } ?? "")\(who)**\(e.round > 0 ? " · раунд \(e.round)" : "")\n\(e.text)\(shots)\n"
        }
        if inVault { try? md.write(toFile: file, atomically: true, encoding: .utf8) }
        try? FileManager.default.createDirectory(at: Paths.taskDir(t.id), withIntermediateDirectories: true)
        try? md.write(to: Paths.taskDir(t.id).appendingPathComponent("case.md"), atomically: true, encoding: .utf8)
    }

    /// Средняя оценка каждой модели в задаче — свойствами заметки (для Bases и поиска).
    private nonisolated static func scoreProps(_ t: TaskItem) -> String {
        let all = t.scores ?? []
        guard !all.isEmpty else { return "" }
        let groups: [String: [StepScore]] = Dictionary(grouping: all, by: \.engine)
        var out = ""
        for key in groups.keys.sorted() {
            let v: [StepScore] = groups[key] ?? []
            let sum: Double = v.map(\.value).reduce(0, +)
            out += "\nscore_\(key): " + String(format: "%.1f", sum / Double(v.count))
        }
        return out
    }

    /// Раздел «Оценки»: шаг, модель, оценка судьи (или моя), почему.
    private nonisolated static func scoresSection(_ t: TaskItem) -> String {
        let all = (t.scores ?? []).sorted { $0.ts < $1.ts }
        guard !all.isEmpty || t.judgeError != nil else { return "" }
        let cell = { (x: String) in x.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ") }
        var md = "## Оценки моделей\n_Слепой судья, 1–5: точность · доказательность · полнота · применимость · калибровка. Сводка — [[Рейтинг моделей]]._\n\n"
        if !all.isEmpty {
            md += "| Шаг | Модель | Оценка | Критерии | Почему |\n|---|---|---|---|---|\n"
            for s in all {
                let who = (Engine(rawValue: s.engine)?.title ?? s.engine) + (s.model.isEmpty ? "" : " · \(s.model)")
                md += "| \(cell(s.label)) | \(who) | \(String(format: "%.1f", s.value))\(s.mine != nil ? " (моя)" : "") | \(s.criteriaValues.map(String.init).joined(separator: "·")) | \(cell(s.why)) |\n"
            }
        }
        if let e = t.judgeError { md += "\n_Судья не смог оценить часть шагов: \(cell(e))_\n" }
        return md + "\n"
    }
}

/// Значение под замком — для счётчиков, которые трогают и главный поток, и очередь io.
final class Locked<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()
    init(_ v: T) { value = v }
    func withLock<R>(_ f: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return f(&value) }
}
