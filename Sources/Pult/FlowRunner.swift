import Foundation

/// Ведёт задачу по флоу-шаблону: этап за этапом, споры автора и проверяющего, вопросы человеку, итог.
@MainActor
final class FlowRunner {
    unowned let store: AppStore
    let taskId: Int
    private var sessions: [AgentSession] = []
    private var stopped = false
    /// Сколько раз за прогон этап повторён на другом движке из-за лимита — чтобы не крутиться, если лимит кончается у всех.
    private var limitRetries = 0

    init(store: AppStore, taskId: Int) {
        self.store = store
        self.taskId = taskId
    }

    func stop() {
        stopped = true
        sessions.forEach { $0.close() }
        sessions.removeAll()
    }

    private var task: TaskItem? { store.task(taskId) }

    func run() async {
        guard let t = task, let tpl = store.template(t.templateId), !tpl.stages.isEmpty else { return }
        defer { closeAll() }
        while !stopped, let t = task, t.currentStage < tpl.stages.count {
            let stage = tpl.stages[t.currentStage]
            store.update(taskId) { $0.stages[$0.currentStage].status = "running" }
            store.append(taskId, FeedEvent(kind: .stage, stageId: stage.id, text: "Этап «\(stage.name)»"))
            do {
                let ok: Bool
                switch stage.kind {
                case "review": ok = try await runReview(stage, tpl: tpl)
                case "summary": ok = try await runSummary(stage)
                default: ok = try await runWork(stage)
                }
                closeAll()
                if !ok || stopped { CaseFile.write(store: store, taskId: taskId); return }
                store.update(taskId) {
                    $0.stages[$0.currentStage].status = "done"
                    $0.currentStage += 1
                }
                CaseFile.write(store: store, taskId: taskId)
            } catch {
                store.streaming[taskId] = nil   // недописанный ответ этапа не висит на экране
                if stopped { return }
                store.append(taskId, FeedEvent(kind: .error, stageId: stage.id, text: error.localizedDescription))
                // движок упёрся в лимит — запоминаю и повторяю этап: roleFor отдаст его движку, у которого лимит есть
                if let hit = error as? EngineLimitHit {
                    store.markLimited(hit)
                    closeAll()
                    if limitRetries < 3, store.fallbackEngine(for: hit.engine) != nil {
                        limitRetries += 1
                        continue
                    }
                }
                let allOut = error is EngineLimitHit && Engine.allCases.allSatisfy { store.limitedUntil($0) != nil }
                store.update(taskId) {
                    $0.status = .waiting
                    $0.waitReason = .error
                    $0.waitText = allOut ? "Этап «\(stage.name)» стоит: все модели упёрлись в лимит. Напиши, когда лимит появится, — этап повторится"
                        : "Этап «\(stage.name)» упал: \(error.localizedDescription.prefix(300))"
                    $0.stages[$0.currentStage].status = "pending"
                }
                CaseFile.write(store: store, taskId: taskId)
                return
            }
        }
        _ = t
    }

    // MARK: - Stages

    /// Обычный этап: автор делает работу. Может задать вопрос человеку.
    private func runWork(_ stage: FlowStage) async throws -> Bool {
        let role = try roleFor(stage.role, stage: stage.id)
        let s = try await openSession(role)
        let prompt = CaseFile.context(store: store, taskId: taskId, forRole: role.id) + """


        ---
        Твоя роль: \(role.name). \(role.prompt)
        Текущий этап: «\(stage.name)». \(stage.instruction)

        Протокол Пульта:
        - В конце ответа обязательно строка `ИТОГ ЭТАПА:` и 1–3 предложения, что сделано.
        - Если без ответа человека двигаться нельзя — вместо работы напиши строку `ВОПРОС ЧЕЛОВЕКУ:` и сам вопрос.
        """
        let reply = try await say(s, role: role, stage: stage, round: 0, prompt)
        if var q = marker("ВОПРОС ЧЕЛОВЕКУ:", in: reply) {
            if let r = q.range(of: "ИТОГ ЭТАПА:") { q = String(q[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines) }
            wait(.question, q, stage: stage)
            store.append(taskId, FeedEvent(kind: .question, role: role.id, stageId: stage.id, text: q))
            return false
        }
        store.update(taskId) { $0.stages[$0.currentStage].output = reply }
        return true
    }

    /// Этап проверки: проверяющий против автора, до maxRounds раундов.
    private func runReview(_ stage: FlowStage, tpl: FlowTemplate) async throws -> Bool {
        let checker = try roleFor(stage.role, stage: stage.id)
        let authorStage = tpl.stages.first { $0.id == stage.reviews }
        let author = try roleFor(authorStage?.role ?? "executor", stage: authorStage?.id)
        let cs = try await openSession(checker)
        var authorSession: AgentSession?
        let target = authorStage?.name ?? "предыдущий"

        var prompt = CaseFile.context(store: store, taskId: taskId, forRole: checker.id) + """


        ---
        Твоя роль: \(checker.name). \(checker.prompt)
        Проверь результат этапа «\(target)». \(stage.instruction)
        Протокол Пульта: закончи ответ строкой `ВЕРДИКТ: ПРИНЯТО` или `ВЕРДИКТ: ЕСТЬ ВОЗРАЖЕНИЯ`, после неё — пронумерованный список возражений (каждое конкретно).
        """
        for round in 1...max(1, stage.maxRounds) {
            store.update(taskId) { $0.stages[$0.currentStage].round = round }
            let verdict = try await say(cs, role: checker, stage: stage, round: round, prompt)
            if isAccepted(verdict) {
                store.append(taskId, FeedEvent(kind: .verdict, role: checker.id, stageId: stage.id, round: round, text: "ПРИНЯТО"))
                store.update(taskId) {
                    $0.stages[$0.currentStage].verdict = "принято"
                    $0.decisions.append(Decision(text: "«\(target)» принят \(checker.name.lowercased())ом", status: "принято", source: "\(stage.name), раунд \(round)"))
                }
                return true
            }
            let objections = marker("ВЕРДИКТ: ЕСТЬ ВОЗРАЖЕНИЯ", in: verdict) ?? verdict
            store.append(taskId, FeedEvent(kind: .verdict, role: checker.id, stageId: stage.id, round: round, text: "ЕСТЬ ВОЗРАЖЕНИЯ"))
            if round == stage.maxRounds {
                store.update(taskId) {
                    $0.stages[$0.currentStage].verdict = "спор"
                    $0.decisions.append(Decision(text: String(objections.prefix(400)), status: "спор", source: "\(stage.name), \(round) раунда"))
                }
                wait(.dispute, "Спор не сошёлся за \(round) раунда. Возражения \(checker.name.lowercased())а:\n\(objections.prefix(1500))\n\nРассуди: напиши решение — задача продолжится.", stage: stage)
                return false
            }
            // автор отвечает: исправляет или аргументированно спорит
            if authorSession == nil {
                let a = try await openSession(author)
                authorSession = a
                let intro = CaseFile.context(store: store, taskId: taskId, forRole: author.id) + """


                ---
                Твоя роль: \(author.name). \(author.prompt)
                Ты автор этапа «\(target)».
                """
                _ = intro
                let reply = try await say(a, role: author, stage: stage, round: round, intro + "\n\(checker.name) возразил:\n\(objections)\n\nИсправь то, с чем согласен (в этом worktree), по остальному аргументированно возрази. Закончи строкой `ИТОГ ЭТАПА:`.")
                prompt = "Автор ответил:\n\(reply)\n\nПроверь снова (в том числе изменения в worktree). Закончи `ВЕРДИКТ: ПРИНЯТО` или `ВЕРДИКТ: ЕСТЬ ВОЗРАЖЕНИЯ` со списком."
            } else if let a = authorSession {
                let reply = try await say(a, role: author, stage: stage, round: round, "\(checker.name) снова возразил:\n\(objections)\n\nИсправь или аргументированно возрази. Закончи `ИТОГ ЭТАПА:`.")
                prompt = "Автор ответил:\n\(reply)\n\nПроверь снова. Закончи `ВЕРДИКТ: ПРИНЯТО` или `ВЕРДИКТ: ЕСТЬ ВОЗРАЖЕНИЯ` со списком."
            }
        }
        return true
    }

    /// Итог: летописец пишет итог и решения. Задача уходит на приёмку.
    private func runSummary(_ stage: FlowStage) async throws -> Bool {
        let role = try roleFor(stage.role, stage: stage.id)
        let s = try await openSession(role)
        let prompt = CaseFile.context(store: store, taskId: taskId, forRole: role.id) + """


        ---
        Твоя роль: \(role.name). \(role.prompt)
        Напиши итог задачи строго в формате:
        ## Итог
        3–6 строк: что сделали, к чему пришли, что осталось открытым (ветка, PR, если есть).
        ## Решения
        - [принято] текст
        - [спор] текст
        Ничего не меняй в файлах.
        """
        let reply = try await say(s, role: role, stage: stage, round: 0, prompt)
        let summary = section("## Итог", in: reply) ?? reply
        var decisions: [Decision] = []
        if let d = section("## Решения", in: reply) {
            for line in d.split(separator: "\n") {
                let l = line.trimmingCharacters(in: .whitespaces)
                guard l.hasPrefix("-") else { continue }
                var status = "принято"
                var text = String(l.dropFirst()).trimmingCharacters(in: .whitespaces)
                if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
                    status = String(text[text.index(after: text.startIndex)..<close])
                    text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                }
                decisions.append(Decision(text: text, status: status, source: "итог"))
            }
        }
        store.update(taskId) {
            $0.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !decisions.isEmpty { $0.decisions = decisions }
            $0.stages[$0.currentStage].output = reply
            $0.stages[$0.currentStage].status = "done"
            $0.currentStage += 1
            $0.status = .waiting
            $0.waitReason = .acceptance
            $0.waitText = "Итог готов — принять работу?"
        }
        return false
    }

    // MARK: - Helpers

    /// Роль этапа; если в задаче для этапа выбрана своя модель — движок и модель берутся оттуда.
    private func roleFor(_ id: String, stage: String? = nil) throws -> AgentRole {
        guard let t = task, var r = store.roles(for: t)[id] else {
            throw ACPError.rpc("Нет роли «\(id)» — добавь ~/.claude/agents/harness-\(id).md")
        }
        if let st = stage, let o = t.stageModels?[st] {
            let parts = o.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            if let e = Engine(rawValue: String(parts[0])) { r.engine = e; r.model = parts.count > 1 ? String(parts[1]) : "" }
        }
        // движок без лимита — роль на это время берёт другой, с его моделью по умолчанию
        if let until = store.limitedUntil(r.engine), let alt = store.fallbackEngine(for: r.engine) {
            let tf = DateFormatter()
            tf.dateFormat = Calendar.current.isDateInToday(until) ? "HH:mm" : "d MMM HH:mm"
            store.append(taskId, FeedEvent(kind: .system, role: r.id,
                                           text: "У \(r.engine.title) кончился лимит (до \(tf.string(from: until))) — \(r.name.lowercased()) работает на \(alt.title)"))
            r.engine = alt
            r.model = ""
        }
        return r
    }

    private func cwd() -> String {
        guard let t = task else { return Paths.home }
        return t.worktree.isEmpty ? (store.project(t.projectId)?.path ?? Paths.home) : t.worktree
    }

    private func openSession(_ role: AgentRole) async throws -> AgentSession {
        let dir = cwd()
        let s = AgentSession(engine: role.engine, model: role.model, roleId: role.id, cwd: dir, env: store.taskEnv(taskId))
        sessions.append(s)
        try await s.open(cwd: dir)
        store.registerLive(s, taskId: taskId, roleName: role.name)
        let id = taskId
        s.onChunk = { [weak store] c in Task { @MainActor in store?.stream(id, role: role.id, c) } }
        s.onTool = { [weak store] title in
            Task { @MainActor in store?.append(id, FeedEvent(kind: .tool, role: role.id, engine: role.engine.rawValue, text: title)) }
        }
        return s
    }

    private func say(_ s: AgentSession, role: AgentRole, stage: FlowStage, round: Int, _ text: String) async throws -> String {
        if stopped { throw ACPError.rpc("остановлено") }
        let reply: String
        do { reply = try await s.prompt(text) } catch {
            if !stopped, let hit = EngineLimitHit.detect(s.engine, error.localizedDescription) { throw hit }
            throw error
        }
        // Gemini сообщает о кончившейся квоте обычным ответом — его в ленту не пишу, это ошибка
        if let hit = EngineLimitHit.detect(s.engine, reply, reply: true) { throw hit }
        store.streaming[taskId] = nil
        store.append(taskId, FeedEvent(kind: .agent, role: role.id, engine: s.engine.rawValue, model: s.model,
                                       stageId: stage.id, round: round, text: reply, usage: s.lastUsage))
        return reply
    }

    private func wait(_ reason: WaitReason, _ text: String, stage: FlowStage) {
        store.update(taskId) {
            $0.status = .waiting
            $0.waitReason = reason
            $0.waitText = text
            $0.stages[$0.currentStage].status = reason == .dispute ? "running" : "pending"
        }
    }

    private func closeAll() {
        for s in sessions {
            store.unregisterLive(pid: s.pid)
            s.close()
        }
        sessions.removeAll()
    }

    private func isAccepted(_ text: String) -> Bool {
        let u = text.uppercased()
        if let r = u.range(of: "ВЕРДИКТ:", options: .backwards) {
            return u[r.upperBound...].trimmingCharacters(in: .whitespaces).hasPrefix("ПРИНЯТО")
        }
        return false
    }

    private func marker(_ m: String, in text: String) -> String? {
        guard let r = text.range(of: m, options: [.backwards, .caseInsensitive]) else { return nil }
        let rest = text[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }

    private func section(_ h: String, in text: String) -> String? {
        guard let r = text.range(of: h) else { return nil }
        let rest = text[r.upperBound...]
        if let next = rest.range(of: "\n## ") { return String(rest[..<next.lowerBound]) }
        return String(rest)
    }
}
