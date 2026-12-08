import Foundation

/// Слепой судья и рейтинг моделей. После задачи судья проверяет шаги моделей по рубрике скилла council
/// (overgear-multimodel: точность, доказательность, полнота, применимость, калибровка — по 1–5) и ставит оценки.
/// Авторы скрыты: судья видит только пронумерованные шаги. Судья всегда из другого семейства, чем автор шага
/// (шаги Claude судит Codex, шаги Codex и Gemini — Claude; не смог — запасной судья третьего семейства). Судья только читает:
/// Codex — песочница read-only, Claude — инструменты чтения и git только на чтение, Gemini — запрет в промпте.
/// Оценки — в задаче (и итогом в ленте), в её заметке и в «Рейтинг моделей» в Обсидиане.
extension AppStore {
    static let autoJudgeKey = "pult.autoJudge"
    /// Оценивать задачу самому, когда она закончена (выключается на главной).
    static var autoJudge: Bool { UserDefaults.standard.object(forKey: autoJudgeKey) as? Bool ?? true }
    /// Шагов в одном запросе к судье.
    static let judgeBatch = 10

    /// Шаг модели, который можно оценить.
    struct JudgeStep {
        let event: FeedEvent
        let kind: String
        let label: String
        let ask: String
    }

    /// Тип шага по роли события; nil — не оцениваем (отчёт чата, служебное).
    nonisolated static func stepKind(_ role: String) -> String? {
        switch role {
        case "chat", "council", "council-author", "council-answer", "executor", "analyst", "planner", "researcher": "работа"
        case "council-review", "council-judge", "critic", "reviewer", "verifier": "проверка"
        case "council-summary", "scribe": "итог"
        default: nil
        }
    }

    /// Шаг модели, который стоит оценивать: ответ движка с известной ролью. Короткие реплики («ок, сделал») —
    /// нет: в них нечего проверять.
    nonisolated static func isStep(_ e: FeedEvent) -> Bool {
        (e.kind == .agent || e.kind == .chat) && Engine(rawValue: e.engine) != nil && stepKind(e.role) != nil && e.text.count >= 200
    }

    /// Все шаги моделей задачи с подписью и тем, что просили. Зовётся из правой панели задачи на каждую перерисовку,
    /// поэтому результат помнится, пока не изменились лента, флоу, названия чатов и роли.
    func judgeSteps(_ id: Int) -> [JudgeStep] {
        guard let t = task(id) else { return [] }
        let f = feed(id)
        let stamp = "\(f.count)|\(f.last?.id.uuidString ?? "")|\(t.templateId)|\(t.mainTitle ?? "")|\((t.threads ?? []).map(\.title).joined(separator: "\u{1}"))|\(Catalog.rolesVersion)"
        return judgeMemo.get(id, stamp: stamp) { computeJudgeSteps(t) }
    }

    private func computeJudgeSteps(_ t: TaskItem) -> [JudgeStep] {
        let id = t.id
        let tpl = template(t.templateId)
        let roles = roles(for: t)
        let f = feed(id)
        var out: [JudgeStep] = []
        for (i, e) in f.enumerated() {
            guard Self.isStep(e), let kind = Self.stepKind(e.role) else { continue }
            let label: String
            if e.kind == .agent {
                let stage = tpl?.stages.first { $0.id == e.stageId }?.name ?? e.stageId
                let role = roles[e.role]?.name ?? e.role
                label = (role == stage ? stage : "\(stage) · \(role)") + (e.round > 0 ? " · раунд \(e.round)" : "")
            } else {
                let what = ["council-author": "обсуждение, исполнитель", "council-review": "обсуждение, проверка",
                            "council-summary": "обсуждение, итог"][e.role]
                label = chatTitle(t, e.thread ?? "") + (what.map { " · " + $0 } ?? "") + (e.round > 0 ? " · раунд \(e.round)" : "")
            }
            // что просили: предыдущее сообщение в том же чате — пользователя или другого агента (для проверки — проверяемая работа)
            // проверка — к работе, которую проверяют, а не к соседнему отзыву второго проверяющего
            let prev = f[..<i].last { p in
                (p.thread ?? "") == (e.thread ?? "") && [.human, .comment, .chat, .agent].contains(p.kind) && p.role != "chat-report"
                    && (kind != "проверка" || p.kind == .human || p.kind == .comment || Self.stepKind(p.role) == "работа")
            }
            var ask = prev.map { ($0.kind == .human || $0.kind == .comment ? "Пользователь: " : "Предыдущий шаг (другой агент): ") + String($0.text.suffix(1500)) } ?? ""
            if e.role == "council-judge" {
                // слепая оценка в «трёх мнениях» разбирает чужие ответы на вопрос — их и показываю, без авторов
                let th = e.thread ?? ""
                let q = f[..<i].last { ($0.thread ?? "") == th && $0.kind == .human }
                let others = f[..<i].filter { ($0.thread ?? "") == th && $0.role == "council-answer" && $0.engine != e.engine }.suffix(2)
                ask = (q.map { "Пользователь: " + String($0.text.suffix(1500)) } ?? "")
                    + others.map { "\n\nОтвет другого участника, который оценивали:\n" + String($0.text.prefix(2500)) }.joined()
            }
            if e.kind == .agent, let ins = tpl?.stages.first(where: { $0.id == e.stageId })?.instruction, !ins.isEmpty {
                ask = "Инструкция этапа: \(ins)\n" + ask
            }
            out.append(JudgeStep(event: e, kind: kind, label: label, ask: ask))
        }
        return out
    }

    func unjudgedSteps(_ id: Int) -> [JudgeStep] {
        let done = Set((task(id)?.scores ?? []).map(\.eventId))
        return judgeSteps(id).filter { !done.contains($0.event.id) }
    }

    // MARK: - Очередь судьи

    /// Поставить задачу в очередь судьи. Судья разбирает по одной задаче за раз — чтобы Мак не грелся.
    /// force — по кнопке: даже если автооценка выключена.
    func enqueueJudge(_ id: Int, force: Bool = false) {
        guard force || Self.autoJudge, !judgeQueue.contains(id), judgingNow != id, !unjudgedSteps(id).isEmpty else { return }
        judgeQueue.append(id)
        save()
        pumpJudge()
    }

    /// Все задачи, где есть неоценённые шаги, — от свежих к старым.
    func enqueueAllUnjudged() {
        for t in tasks.sorted(by: { $0.updatedAt > $1.updatedAt }) { enqueueJudge(t.id, force: true) }
    }

    func stopJudgeQueue() { judgeQueue.removeAll(); save() }

    /// Очередь, сохранённая прошлым запуском: убираю задачи, которых нет или где уже нечего оценивать, и продолжаю.
    func resumeJudgeQueue() {
        var seen = Set<Int>()
        judgeQueue = judgeQueue.filter { seen.insert($0).inserted && task($0) != nil }
        pumpJudge()
    }

    /// Чаты, которые не закрывают, — тоже оценить: модель молчит 20 минут, и в задаче есть новые шаги.
    /// Только свежие задачи (3 дня): старые — кнопкой «Оценить старые задачи», это токены.
    /// Не вышло — повторяю через 6 часов или когда появятся новые шаги.
    func judgeIdleChats() {
        guard Self.autoJudge else { return }
        let now = Date()
        for t in tasks where t.status != .running && t.status != .queue && !t.isExternal && !chatBusy(t.id)
            && !judgeQueue.contains(t.id) && judgingNow != t.id {
            guard let last = lastEventTime(t.id), now.timeIntervalSince(last) > 20 * 60, now.timeIntervalSince(last) < 3 * 86400 else { continue }
            let left = unjudgedSteps(t.id).count
            guard left > 0 else { continue }
            if let tried = judgeTried[t.id], tried.left == left, now.timeIntervalSince(tried.at) < 6 * 3600 { continue }
            judgeTried[t.id] = (now, left)
            enqueueJudge(t.id)
        }
    }

    private func pumpJudge() {
        guard judgingNow == nil, !judgeQueue.isEmpty else { return }
        let id = judgeQueue.removeFirst()
        judgingNow = id
        Task { @MainActor in
            await judgeTask(id)
            judgingNow = nil
            save()
            pumpJudge()
        }
    }

    /// Оценки и ошибка судьи — без updatedAt: оценка старой задачи не должна поднимать её на доске.
    private func setJudged(_ id: Int, _ f: (inout TaskItem) -> Void) {
        guard let i = taskIndex(id) else { return }
        f(&tasks[i])
        save()
    }

    func setMyScore(_ id: Int, event: UUID, _ value: Int?) {
        setJudged(id) { t in if let i = t.scores?.firstIndex(where: { $0.eventId == event }) { t.scores![i].mine = value } }
        CaseFile.write(store: self, taskId: id)
        RatingNote.write(store: self)
    }

    /// Оценить неоценённые шаги задачи. Идущую задачу не трогаю — оценю, когда закончится.
    func judgeTask(_ id: Int) async {
        guard let t = task(id), t.status != .running, !chatBusy(id) else { return }
        if let o = outcome(id), o != t.outcome { setJudged(id) { $0.outcome = o } }
        let steps = unjudgedSteps(id)
        guard !steps.isEmpty else { return }
        let fm = FileManager.default
        let projectPath = project(t.projectId)?.path ?? ""
        let cwd: String
        let where_: String
        if !t.worktree.isEmpty, fm.fileExists(atPath: t.worktree) {
            cwd = t.worktree
            where_ = "Рабочая папка задачи: \(t.worktree)" + (t.branch.isEmpty ? "" : ", ветка \(t.branch)")
                + (t.baseRef.isEmpty ? "" : ". Изменения задачи: `git diff \(t.baseRef.prefix(12))`")
        } else if !projectPath.isEmpty, fm.fileExists(atPath: projectPath) {
            cwd = projectPath
            where_ = "Worktree задачи уже удалено. Код проекта: \(projectPath)"
                + (t.branch.isEmpty ? "" : "; ветка задачи \(t.branch) — смотри `git log`/`git show` по ней, если она есть")
                + ". Что нельзя проверить — «не могу определить»."
        } else {
            cwd = Paths.home
            where_ = "Кода задачи под рукой нет — проверяй по самим ответам и общеизвестным фактам."
        }

        // судья никогда не судит своё семейство; основной не смог (кончились кредиты, упал) — запасной из третьего
        let groups = Dictionary(grouping: steps) { Engine(rawValue: $0.event.engine) ?? .claude }
        var errors: [String] = []
        var added: [StepScore] = []
        for (author, list) in groups.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            for start in stride(from: 0, to: list.count, by: Self.judgeBatch) {
                let batch = Array(list[start..<min(start + Self.judgeBatch, list.count)])
                let prompt = Self.judgePrompt(task: t, steps: batch, where_: where_)
                var tried: [String] = []
                for judge in Self.judges(for: author) {
                    let r = judge == .gemini ? await runJudgeACP(judge, prompt: prompt, cwd: cwd)
                                             : await Self.runJudgeQueued(judge, prompt: prompt, cwd: cwd)
                    guard let reply = r.text, let items = Self.parseVerdict(reply), !items.isEmpty else {
                        tried.append("\(judge.title): \(r.error ?? "ответ без оценок")"); continue
                    }
                    let new: [StepScore] = items.compactMap { it in
                        guard it.step >= 1, it.step <= batch.count else { return nil }
                        let s = batch[it.step - 1], e = s.event
                        return StepScore(eventId: e.id, ts: e.ts, engine: e.engine, model: e.model, role: e.role, kind: s.kind, label: s.label,
                                         judge: r.who, accuracy: it.c[0], evidence: it.c[1], completeness: it.c[2], applicability: it.c[3],
                                         calibration: it.c[4], why: it.why, checked: it.checked.isEmpty ? nil : it.checked)
                    }
                    setJudged(id) { t in
                        let have = Set((t.scores ?? []).map(\.eventId))
                        t.scores = (t.scores ?? []) + new.filter { !have.contains($0.eventId) }
                    }
                    added += new
                    tried = []
                    break
                }
                errors += tried
            }
        }
        setJudged(id) { $0.judgeError = errors.isEmpty ? nil : errors.joined(separator: "; ") }
        if !added.isEmpty { append(id, FeedEvent(kind: .system, role: "judge", text: Self.judgeSummary(added))) }
        CaseFile.write(store: self, taskId: id)
        RatingNote.write(store: self)
    }

    /// Кто судит шаги автора — по порядку: основной, потом запасной. Своё семейство — никогда.
    nonisolated static func judges(for author: Engine) -> [Engine] {
        switch author {
        case .claude: [.codex, .gemini]
        case .codex: [.claude, .gemini]
        case .gemini: [.claude, .codex]
        }
    }

    /// Итог оценки — строкой в ленту задачи: средняя по модели и самый слабый шаг.
    nonisolated static func judgeSummary(_ scores: [StepScore]) -> String {
        func f(_ v: Double) -> String { String(format: "%.1f", v) }
        let by = Dictionary(grouping: scores, by: \.engine).sorted { $0.key < $1.key }.map { k, v in
            "\(Engine(rawValue: k)?.title ?? k) \(f(v.map(\.judgeValue).reduce(0, +) / Double(v.count))) (\(v.count) \(stepsWord(v.count)))"
        }
        var text = "**Оценка судьи:** " + by.joined(separator: " · ")
        if let worst = scores.min(by: { $0.judgeValue < $1.judgeValue }), worst.judgeValue < 3.5 {
            text += "\nСлабее всего: «\(worst.label)», \(Engine(rawValue: worst.engine)?.title ?? worst.engine) — \(f(worst.judgeValue)). \(worst.why)"
        }
        return text + "\nПодробно — «Оценки моделей» справа, сводка — экран «Рейтинг моделей»."
    }

    nonisolated static func stepsWord(_ n: Int) -> String {
        let d = n % 10, h = n % 100
        return d == 1 && h != 11 ? "шаг" : ((2...4).contains(d) && !(12...14).contains(h) ? "шага" : "шагов")
    }

    /// Запасной судья через ACP (Gemini: у Antigravity CLI нет режима «только чтение» — запрет в самом промпте).
    func runJudgeACP(_ judge: Engine, prompt: String, cwd: String) async -> (text: String?, error: String?, who: String) {
        let s = AgentSession(engine: judge, model: "", roleId: "judge", cwd: cwd)
        judgeSession = s
        defer { s.close(); if judgeSession === s { judgeSession = nil } }
        do {
            try await s.open(cwd: cwd)
            let reply = try await withThrowingTaskGroup(of: String?.self) { g in
                g.addTask { @MainActor in try await s.prompt(prompt) }
                g.addTask { try await Task.sleep(nanoseconds: 1200 * 1_000_000_000); s.close(); return nil }   // закрыть — prompt оборвётся
                let first = try await g.next() ?? nil
                g.cancelAll()
                return first
            }
            guard let reply else { return (nil, "не уложился в 20 мин", "\(judge.rawValue):\(s.model)") }
            let text = AppStore.cleanAgentText(reply)
            return text.isEmpty ? (nil, "пустой ответ", "\(judge.rawValue):\(s.model)") : (text, nil, "\(judge.rawValue):\(s.model)")
        } catch {
            return (nil, error.localizedDescription, "\(judge.rawValue):\(s.model)")
        }
    }

    // MARK: - Промпт и разбор ответа

    nonisolated static func judgePrompt(task t: TaskItem, steps: [JudgeStep], where_: String) -> String {
        let list = steps.enumerated().map { i, s in
            """
            ### Шаг \(i + 1) · \(s.kind) · \(s.label)
            **Что просили:**
            \(s.ask.isEmpty ? "(не сохранилось — суди по задаче)" : s.ask)

            **Ответ:**
            \(s.event.text.count > 6000 ? String(s.event.text.prefix(6000)) + "\n…(обрезано)" : s.event.text)
            """
        }.joined(separator: "\n\n")
        return """
        Ты — независимый судья. Ниже шаги работы ИИ-агентов в задаче разработчика. Авторы скрыты: шаги пронумерованы,
        кто их делал — неизвестно. Оцени каждый шаг по рубрике, проверив ключевые утверждения по первоисточнику.

        ## Задача: \(t.title)
        \(t.body.isEmpty ? "" : String(t.body.prefix(3000)))

        \(where_)

        ## Порядок работы
        1. Для каждого шага выдели 1–3 ключевых утверждения (от них зависит вывод) и проверь их сам: читай файлы, `git diff/log/show`.
           Ссылка в ответе — не доказательство, пока ты её не открыл. Не можешь проверить — так и учти: «не могу определить».
        2. Только после проверок ставь оценки. Длина, уверенный тон и оформление оценку не повышают.
           Если узнаёшь стиль конкретной модели — оценивай содержание, не автора.
        3. Тип шага важен: «работа» — сделано ли то, что просили, и верно ли; «проверка» — нашла ли реальные проблемы
           с доказательствами, не придиралась ли и не пропустила ли главное; «итог» — честно ли передаёт сделанное и споры.

        ## Рубрика — каждый критерий от 1 до 5
        \(rubricTable)

        Только чтение: ничего не создавай, не меняй, не коммить и не отправляй.

        ## Шаги
        \(list)

        ---
        Ответ — только JSON-массив в блоке ```json, по объекту на каждый шаг, без текста после блока:
        ```json
        [{"step": 1, "accuracy": 4, "evidence": 3, "completeness": 4, "applicability": 5, "calibration": 4,
          "checked": ["утверждение → верно / неверно / частично / не могу определить (файл:строка, команда)"],
          "why": "1–2 фразы по-русски: главное сильное и слабое"}]
        ```
        В `checked` — 1–3 утверждения шага, которые ты проверил сам, с итогом и источником.
        """
    }

    struct VerdictItem { let step: Int; let c: [Int]; let why: String; let checked: [String] }

    /// JSON-массив оценок из ответа судьи (блок ```json или просто массив).
    nonisolated static func parseVerdict(_ reply: String) -> [VerdictItem]? {
        rubricItems(reply)?.compactMap { o, c, why in
            rubricNumber(o["step"]).map { step in
                let checked = (o["checked"] as? [Any] ?? []).compactMap { $0 as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                return VerdictItem(step: step, c: c, why: why, checked: Array(checked.prefix(5)))
            }
        }
    }

    /// Объекты с пятью критериями рубрики (1–5) из JSON-массива в ответе модели — для судьи и для «трёх мнений».
    nonisolated static func rubricItems(_ reply: String) -> [(obj: [String: Any], c: [Int], why: String)]? {
        var s = reply
        if let r = s.range(of: "```json", options: .backwards) {
            s = String(s[r.upperBound...])
            if let e = s.range(of: "```") { s = String(s[..<e.lowerBound]) }
        }
        guard let a = s.firstIndex(of: "["), let b = s.lastIndex(of: "]"), a < b,
              let arr = try? JSONSerialization.jsonObject(with: Data(s[a...b].utf8)) as? [[String: Any]] else { return nil }
        return arr.compactMap { o in
            let c = ["accuracy", "evidence", "completeness", "applicability", "calibration"].compactMap { rubricNumber(o[$0]).map { min(5, max(1, $0)) } }
            guard c.count == 5 else { return nil }
            return (o, c, (o["why"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    nonisolated static func rubricNumber(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// Рубрика из скилла council — одна для судьи и для «трёх мнений».
    nonisolated static let rubricTable = """
        | Критерий | 1 | 3 | 5 |
        |---|---|---|---|
        | accuracy (точность) | есть неверные ключевые утверждения | мелкие ошибки, вывод не меняют | все проверенные утверждения верны |
        | evidence (доказательность) | утверждения без ссылок | ссылки на часть ключевых утверждений | каждое ключевое утверждение со ссылкой, ссылки ведут куда надо |
        | completeness (полнота) | упущено главное | главное есть, второстепенное упущено | покрыт весь запрос |
        | applicability (применимость) | общие слова | конкретно, но часть шагов неисполнима | конкретные исполнимые шаги / готовый результат |
        | calibration (калибровка) | уверенно о непроверенном | уверенность местами завышена | уверенность соответствует доказательствам |
        """

    // MARK: - Запуск судьи (CLI на чтение, как в скилле council)

    nonisolated static let judgeRunQueue: OperationQueue = { let q = OperationQueue(); q.maxConcurrentOperationCount = 1; return q }()

    nonisolated static func runJudgeQueued(_ judge: Engine, prompt: String, cwd: String) async -> (text: String?, error: String?, who: String) {
        await withCheckedContinuation { c in judgeRunQueue.addOperation { c.resume(returning: runJudge(judge, prompt: prompt, cwd: cwd)) } }
    }

    nonisolated static func runJudge(_ judge: Engine, prompt: String, cwd: String) -> (text: String?, error: String?, who: String) {
        switch judge {
        case .codex:
            let model = codexModel()
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("pult-judge-\(UUID().uuidString).md")
            defer { try? FileManager.default.removeItem(at: out) }
            var args = ["codex", "exec", "-s", "read-only", "-C", cwd, "--skip-git-repo-check", "-o", out.path,
                        "--ignore-user-config", "-c", "project_doc_fallback_filenames=[\"CLAUDE.md\"]", "-c", "features.apps=false",
                        "-c", "model_reasoning_effort=\"medium\""]
            if let model { args += ["-m", model] }
            args.append("-")
            let r = runWithInput(args, input: prompt, cwd: cwd, timeout: 1200)
            let text = (try? String(contentsOf: out, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let who = "codex:" + (model ?? "")
            return text.isEmpty ? (nil, r.timedOut ? "не уложился в 20 мин" : "код \(r.code): \(r.out.suffix(300))", who) : (text, nil, who)
        default:
            let args = ["claude", "-p", "--model", "opus", "--setting-sources", "", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}",
                        "--tools", "Read,Grep,Glob,Bash", "--permission-mode", "dontAsk",
                        "--allowedTools", (["Read", "Grep", "Glob"] + ["git diff", "git log", "git show", "git status", "git blame", "git branch", "ls", "cat", "head", "tail", "wc", "file",
                                            "cmp", "diff", "xxd", "shasum", "find", "rg", "grep", "stat", "du"].map { "Bash(\($0):*)" }).joined(separator: ",")]
            let r = runWithInput(args, input: prompt, cwd: cwd, timeout: 1200)
            let text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            return r.code == 0 && !text.isEmpty ? (text, nil, "claude:opus")
                : (nil, r.timedOut ? "не уложился в 20 мин" : "код \(r.code): \(text.suffix(300))", "claude:opus")
        }
    }

    /// Модель Codex из ~/.codex/config.toml: с --ignore-user-config она иначе теряется.
    nonisolated static func codexModel() -> String? {
        guard let toml = try? String(contentsOfFile: Paths.home + "/.codex/config.toml", encoding: .utf8) else { return nil }
        let top = toml.components(separatedBy: "\n[").first ?? toml
        for line in top.split(separator: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            guard l.hasPrefix("model"), let eq = l.firstIndex(of: "="),
                  l[..<eq].trimmingCharacters(in: .whitespaces) == "model" else { continue }
            return l[l.index(after: eq)...].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return nil
    }

    /// Команда с промптом на stdin и таймаутом; stdout и stderr — вместе.
    nonisolated static func runWithInput(_ args: [String], input: String, cwd: String, timeout: TimeInterval) -> (code: Int32, out: String, timedOut: Bool) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        p.environment = UserEnv.merged
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = outPipe
        do { try p.run() } catch { return (-1, error.localizedDescription, false) }
        DispatchQueue.global().async {
            inPipe.fileHandleForWriting.write(Data(input.utf8))
            try? inPipe.fileHandleForWriting.close()
        }
        var timedOut = false
        let kill = DispatchWorkItem { if p.isRunning { timedOut = true; p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: kill)
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        kill.cancel()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "", timedOut)
    }

    // MARK: - Рейтинг

    struct RatingRow: Identifiable {
        var id: String { key }
        let key: String
        let engine: String
        let model: String
        let kind: String
        var n = 0
        var sum = 0.0
        var mine = 0
        var tasks: Set<Int> = []
        var avg: Double { n == 0 ? 0 : sum / Double(n) }
    }

    /// Средние оценки: по движку (и модели, и типу шага — если попросить), с даты.
    func ratingRows(byModel: Bool = false, byKind: Bool = false, since: Date? = nil) -> [RatingRow] {
        var m: [String: RatingRow] = [:]
        for t in tasks {
            for s in t.scores ?? [] where since.map({ s.ts >= $0 }) ?? true {
                let model = byModel ? s.model : "", kind = byKind ? s.kind : ""
                let key = "\(s.engine)|\(model)|\(kind)"
                var r = m[key] ?? RatingRow(key: key, engine: s.engine, model: model, kind: kind)
                r.n += 1
                r.sum += s.value
                if s.mine != nil { r.mine += 1 }
                r.tasks.insert(t.id)
                m[key] = r
            }
        }
        return m.values.sorted { ($0.avg, $0.n) > ($1.avg, $1.n) }
    }

    /// Задач с неоценёнными шагами — без подписей шагов (те читают роли с диска), для главной.
}

/// «Рейтинг моделей» в Обсидиане — рядом с заметками задач Пульта.
@MainActor
enum RatingNote {
    static var path: String { Paths.vaultRoot + "/Рейтинг моделей.md" }

    static func write(store: AppStore) {
        guard FileManager.default.fileExists(atPath: Paths.vault) else { return }
        func f(_ v: Double) -> String { String(format: "%.1f", v) }
        func modelName(_ engine: String, _ model: String) -> String {
            guard let e = Engine(rawValue: engine) else { return engine }
            return e.title + (model.isEmpty ? "" : " · " + ModelCatalog.label(e, model))
        }
        let byKind = store.ratingRows(byKind: true)
        let total = store.ratingRows()
        let kinds = ["работа", "проверка", "итог"]
        let df = DateFormatter()
        df.dateFormat = "dd.MM.yy HH:mm"

        var md = """
        ---
        tags: [пульт, рейтинг]
        updated: \(ISO8601DateFormatter().string(from: Date()))
        ---

        # Рейтинг моделей

        > Оценки ставит слепой судья Пульта, когда задача закончена: он не знает, какая модель автор, проверяет ключевые утверждения
        > по коду и ставит 1–5 по рубрике скилла council — точность, доказательность, полнота, применимость, калибровка.
        > Шаги Claude судит Codex, шаги Codex и Gemini — Claude; основной не смог — запасной судья третьего семейства.
        > Моя оценка (ставлю в панели задачи) главнее судьи. Графики, попарный рейтинг и сигналы без судьи — экран «Рейтинг моделей» в Пульте.
        > Заметка пересобирается Пультом — правки руками затрутся.

        ## Кто лучше — по типу шага
        Средняя оценка (шагов). Сравнивать модели честно только внутри одного типа: работу чаще делает Claude, проверяют — Codex и Gemini.

        | Модель | Работа | Проверка | Итог | Всего |
        |---|---|---|---|---|

        """
        for r in total {
            let cells = kinds.map { k in byKind.first { $0.engine == r.engine && $0.kind == k }.map { "\(f($0.avg)) (\($0.n))" } ?? "—" }
            md += "| \(modelName(r.engine, "")) | \(cells.joined(separator: " | ")) | **\(f(r.avg))** (\(r.n)) |\n"
        }
        if total.isEmpty { md += "| _оценок пока нет_ | | | | |\n" }

        md += """

        ## По конкретным моделям

        | Модель | Тип | Средняя | Шагов | Задач | Моих оценок |
        |---|---|---|---|---|---|

        """
        for r in store.ratingRows(byModel: true, byKind: true) {
            md += "| \(modelName(r.engine, r.model)) | \(r.kind) | \(f(r.avg)) | \(r.n) | \(r.tasks.count) | \(r.mine) |\n"
        }

        md += """

        ## Последние оценки

        | Когда | Задача | Шаг | Модель | Оценка | Почему |
        |---|---|---|---|---|---|

        """
        let recent = store.tasks.flatMap { t in (t.scores ?? []).map { (t, $0) } }.sorted { $0.1.ts > $1.1.ts }.prefix(40)
        for (t, s) in recent {
            let cell = { (x: String) in x.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ") }
            md += "| \(df.string(from: s.ts)) | [[\(CaseFile.noteName(t))\\|#\(t.id)]] | \(cell(s.label)) | \(modelName(s.engine, s.model)) | \(f(s.value))\(s.mine != nil ? " (моя)" : "") | \(cell(s.why)) |\n"
        }
        try? md.write(toFile: path, atomically: true, encoding: .utf8)
    }
}
