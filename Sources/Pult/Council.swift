import Foundation

/// Обсуждение втроём: один делает работу, остальные ставят оценку и предлагают правки, исполнитель их вносит или
/// отклоняет с доводами, проверяющие разбирают и правки друг друга — пока все не согласятся (или не кончатся раунды).
/// Итог — в ленту вкладки, общие пункты — в «Решения», спорные — в «Решения» со статусом «спор».
extension AppStore {
    static let councilRounds = 3

    /// Запустить обсуждение. `work` — уже готовая работа (ответ агента), тогда исполнитель — её автор и сразу идёт оценка.
    @discardableResult
    func startCouncil(_ id: Int, topic: String, thread: String? = nil, author: Engine = .claude, work: String? = nil) -> String? {
        guard let t = task(id) else { return nil }
        let short = (work ?? topic).split(whereSeparator: \.isNewline).first.map { String($0.prefix(40)) } ?? ""
        let th = thread ?? addCouncilThread(id, title: "Обсуждение · " + AppStore.cleanAgentText(short))
        let k = Self.tkey(id, th)
        if councils[k] != nil {   // идёт обсуждение — сообщение становится комментарием к следующему раунду
            addComment(id, work ?? topic, thread: th)
            return th
        }
        update(id) { t in
            if th.isEmpty { t.chatsClosedAt = nil; t.stageModels = (t.stageModels ?? [:]).merging(["chat": "\(author.rawValue):"]) { $1 } }
            if let i = t.threads?.firstIndex(where: { $0.id == th }) { t.threads![i].engine = author.rawValue; t.threads![i].closedAt = nil }
        }
        append(id, FeedEvent(kind: .human, role: "me", text: work == nil ? topic : "Оцените ответ \(author.title) и доведите до общего вывода:\n\n" + (work ?? ""), thread: th))
        update(id) { if $0.status == .idle { $0.status = .running } }
        threadActivity[k] = ("Запускаю Claude Code, Codex и Gemini", Date())
        _ = t
        Task { @MainActor in
            while settingUp.contains(id) { try? await Task.sleep(nanoseconds: 1_000_000_000) }   // ждём worktree и пакеты
            guard let t = task(id) else { return }
            let cwd = t.worktree.isEmpty ? (project(t.projectId)?.path ?? Paths.home) : t.worktree
            if work == nil, isThree(t, th) { await runThree(id, th: th, topic: topic, cwd: cwd, env: taskEnv(id)); return }
            await runCouncil(id, th: th, topic: topic, author: author, work: work, cwd: cwd, env: taskEnv(id))
        }
        return th
    }

    /// Пустая вкладка-обсуждение: что напишешь в неё — то исполнитель и сделает, а остальные оценят.
    @discardableResult
    func addCouncilThread(_ id: Int, title: String = "Обсуждение втроём") -> String {
        let th = addThread(id, engine: .claude, model: "", title: title)
        update(id) { t in if let i = t.threads?.firstIndex(where: { $0.id == th }) { t.threads![i].council = true } }
        return th
    }

    /// Открыть Claude Code, Codex и Gemini для обсуждения; кто не открылся — не участвует (пишу в ленту почему).
    func openCouncilMembers(_ id: Int, th: String, cwd: String, env: [String: String]) async -> [AgentSession] {
        let k = Self.tkey(id, th)
        let all = Engine.allCases.map { AgentSession(engine: $0, model: "", roleId: "council", cwd: cwd, env: env) }
        councils[k] = all
        var members: [AgentSession] = []
        await withTaskGroup(of: (Int, Error?).self) { g in
            for (i, s) in all.enumerated() { g.addTask { do { try await s.open(cwd: cwd); return (i, nil) } catch { return (i, error) } } }
            for await (i, err) in g {
                let s = all[i]
                if let err {
                    s.close()
                    append(id, FeedEvent(kind: .system, text: "\(s.engine.title) не участвует: \(err.localizedDescription)", thread: th))
                } else {
                    members.append(s)
                    registerLive(s, taskId: id, roleName: "Обсуждение · \(s.engine.title)")
                }
            }
        }
        members.sort { Engine.allCases.firstIndex(of: $0.engine)! < Engine.allCases.firstIndex(of: $1.engine)! }
        for s in members {
            let name = s.engine.title
            s.onTool = { [weak self] tool in Task { @MainActor in
                self?.append(id, FeedEvent(kind: .tool, role: "council", engine: s.engine.rawValue, text: "\(name): \(tool)", thread: th))
            } }
        }
        return members
    }

    /// Итог обсуждения в ленту, `РЕШЕНИЕ:`/`СПОР:` — в «Решения». Возвращает (решений, споров).
    @discardableResult
    func recordCouncilSummary(_ id: Int, th: String, reply: String, author: AgentSession, source: String) -> (ok: Int, dispute: Int) {
        let lines = reply.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        func items(_ prefix: String) -> [String] {
            lines.compactMap { l in
                let l = l.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "**", with: "")
                guard let r = l.range(of: prefix) else { return nil }
                let v = l[r.upperBound...].trimmingCharacters(in: .whitespaces)
                return v.isEmpty ? nil : v
            }
        }
        let ok = items("РЕШЕНИЕ:"), dispute = items("СПОР:")
        let body = lines.filter { !$0.contains("РЕШЕНИЕ:") && !$0.contains("СПОР:") }.joined(separator: "\n")
        append(id, FeedEvent(kind: .chat, role: "council-summary", engine: author.engine.rawValue, model: author.model,
                             text: body, usage: author.lastUsage, thread: th))
        update(id) { t in
            t.decisions += ok.map { Decision(text: String($0.prefix(400)), status: "принято", source: source) }
            t.decisions += dispute.map { Decision(text: String($0.prefix(400)), status: "спор", source: source) }
        }
        return (ok.count, dispute.count)
    }

    private func runCouncil(_ id: Int, th: String, topic: String, author authorEngine: Engine, work: String?,
                            cwd: String, env: [String: String]) async {
        let k = Self.tkey(id, th)
        func stopped() -> Bool { councils[k] == nil }
        func finish() {
            councils[k]?.forEach { $0.close() }
            councils[k] = nil
            threadActivity[k] = nil
            settleChatStatus(id)
            CaseFile.write(store: self, taskId: id)
        }
        func say(_ text: String) { append(id, FeedEvent(kind: .system, text: text, thread: th)) }

        var members = await openCouncilMembers(id, th: th, cwd: cwd, env: env)
        guard !stopped() else { members.forEach { $0.close() }; return }

        // исполнитель — выбранный движок (или автор ответа), если он открылся; иначе первый из открывшихся
        guard var author = members.first(where: { $0.engine == authorEngine }) ?? members.first else {
            append(id, FeedEvent(kind: .error, text: "Обсуждения не будет: ни один движок не открылся.", thread: th)); finish(); return
        }
        var reviewers: [AgentSession] { members.filter { $0 !== author } }
        var names: [String] { members.map(\.engine.title) }
        if author.engine != authorEngine { say("\(authorEngine.title) недоступен — исполнитель \(author.engine.title)") }

        let base = CaseFile.context(store: self, taskId: id, forRole: "chat")
        /// Комментарии пользователя, пришедшие во время обсуждения, — в каждый следующий запрос, пока раунд не разослан.
        var pending: String = ""
        func takeComments() -> String {
            if let c = councilInbox.removeValue(forKey: k), !c.isEmpty {
                pending = "\n\n## Комментарии пользователя — учти обязательно и ответь на каждый по существу\n" + c.map { "- " + $0 }.joined(separator: "\n")
            }
            return pending
        }
        var version = work ?? ""
        var reviews: [Engine: String] = [:]
        var agreed = false
        var rounds = 0

        /// Ход исполнителя; nil — не смог (тогда исполнителем становится следующий).
        func authorTurn(_ prompt: String, round: Int) async -> String? {
            threadActivity[k] = (round == 0 ? "\(author.engine.title) делает работу" : "\(author.engine.title) вносит правки", Date())
            do {
                let reply = AppStore.cleanAgentText(try await author.prompt(prompt + takeComments()))
                pending = ""
                guard !stopped() else { return nil }
                append(id, FeedEvent(kind: .chat, role: "council-author", engine: author.engine.rawValue, model: author.model, round: round,
                                     text: reply, usage: author.lastUsage, thread: th))
                return reply
            } catch {
                if !stopped() { append(id, FeedEvent(kind: .error, text: "\(author.engine.title): \(error.localizedDescription)", thread: th)) }
                return nil
            }
        }

        // 0. работа: исполнитель делает задание (если готовой работы нет)
        if work == nil {
            var done: String?
            while done == nil, !stopped() {
                let others = reviewers.map(\.engine.title).joined(separator: " и ")
                done = await authorTurn(base + """


                ---
                # Обсуждение втроём — ты исполнитель
                Ты — \(author.engine.title). Сделай задание ниже полностью. Если для него нужны правки кода — вноси их в этом worktree,
                как в обычном чате (не коммить, не пушь). Потом \(others.isEmpty ? "другие агенты" : others) оценят работу и предложат правки,
                ты их внесёшь или отклонишь с доводами.

                ## Задание от пользователя
                \(topic)

                Закончи блоком `РЕЗУЛЬТАТ:` — итог работы целиком: вывод/ответ и, если менял код, какие файлы и что в них.
                """, round: 0)
                if done == nil, !stopped() {
                    // исполнитель упал — выбывает, работу берёт следующий
                    members.removeAll { $0 === author }
                    guard let next = members.first else { break }
                    say("\(author.engine.title) выбывает — работу берёт \(next.engine.title)")
                    author.close(); author = next
                }
            }
            guard !stopped() else { return }
            guard let done else { append(id, FeedEvent(kind: .error, text: "Работу сделать некому.", thread: th)); finish(); return }
            version = done
        }
        guard !reviewers.isEmpty else {
            append(id, FeedEvent(kind: .error, text: "Оценивать некому: открылся только \(author.engine.title).", thread: th)); finish(); return
        }

        // 1…N. оценка → правки
        var limit = Self.councilRounds
        var round = 0
        while round < limit {
            round += 1
            rounds = round
            let revs = reviewers
            threadActivity[k] = ("Раунд \(round): оценивают \(revs.map(\.engine.title).joined(separator: ", "))", Date())
            let prev = reviews
            let notes = takeComments()
            let prompts: [Engine: String] = Dictionary(uniqueKeysWithValues: revs.map { s in
                let peers = revs.filter { $0 !== s }.map(\.engine.title).joined(separator: " и ")
                let ask = """
                Проверь работу по существу: код — через git diff/git status и файлы, данные — запросами только на чтение.
                Ничего не меняй в файлах, не коммить, не пиши в чаты и трекеры — правки вносит исполнитель.
                Ответ:
                `ОЦЕНКА: N/10`
                — что хорошо (коротко);
                — проблемы с доказательствами (файл:строка, команда и её вывод);
                `ПРАВКИ:` — нумерованный список конкретных правок (что именно и где изменить); нет правок — так и напиши;
                \(prev.isEmpty || peers.isEmpty ? "" : "— по правкам \(peers): какие поддерживаешь, какие нет и почему;\n")\
                последней строкой — `СОГЛАСИЕ: да`, если работу можно принять (правок по существу не осталось), или `СОГЛАСИЕ: нет — <главное>`.
                """
                if prev[s.engine] == nil {
                    return (s.engine, base + """


                    ---
                    # Обсуждение втроём — ты проверяющий
                    Ты — \(s.engine.title). Исполнитель — \(author.engine.title)\(peers.isEmpty ? "" : ", второй проверяющий — \(peers)").
                    Цель — общий верный результат для пользователя: не соглашайся из вежливости, но и не придирайся ради придирок.

                    ## Задание
                    \(work == nil ? topic : "Ответ \(author.engine.title) в этой задаче (лента выше) — оценить и довести до верного вывода.")

                    ## Работа исполнителя (версия \(round))
                    \(String(version.suffix(12000)))

                    \(ask)
                    """)
                }
                let peerReviews = revs.filter { $0 !== s }
                    .map { "### \($0.engine.title)\n\(String((prev[$0.engine] ?? "(нет)").suffix(6000)))" }.joined(separator: "\n\n")
                return (s.engine, """
                # Раунд \(round): новая версия от \(author.engine.title)
                Исполнитель ответил на правки и обновил работу:

                \(String(version.suffix(12000)))
                \(peerReviews.isEmpty ? "" : "\n## Оценки других проверяющих в прошлом раунде\n\(peerReviews)\n")
                ---
                Проверь, как внесены правки (твои и чужие), и не появилось ли новых проблем.
                \(ask)
                """)
            })
            var now: [Engine: String] = [:]
            let jobs = revs.map { s in (s, Task { try await s.prompt(prompts[s.engine]! + notes) }) }
            if !notes.isEmpty { pending = notes }   // исполнитель тоже получит их вместе с оценками
            for (s, job) in jobs {
                do {
                    let reply = AppStore.cleanAgentText(try await job.value)
                    guard !stopped() else { return }
                    now[s.engine] = reply
                    append(id, FeedEvent(kind: .chat, role: "council-review", engine: s.engine.rawValue, model: s.model, round: round,
                                         text: reply, usage: s.lastUsage, thread: th))
                } catch {
                    guard !stopped() else { return }
                    append(id, FeedEvent(kind: .error, text: "\(s.engine.title), раунд \(round): \(error.localizedDescription)", thread: th))
                    if reviews[s.engine] == nil {   // не ответил ни разу — выбывает
                        s.close()
                        members.removeAll { $0 === s }
                        say("\(s.engine.title) выбывает из обсуждения")
                    }
                }
            }
            guard !stopped() else { return }
            for (e, r) in now { reviews[e] = r }
            guard !reviewers.isEmpty else {
                append(id, FeedEvent(kind: .error, text: "Оценивать некому: остался только \(author.engine.title).", thread: th)); finish(); return
            }
            let scores = reviewers.map { "\($0.engine.title) \(Self.score(reviews[$0.engine] ?? "") ?? "?")" }.joined(separator: ", ")
            let yes = reviewers.filter { Self.agrees(now[$0.engine] ?? "") }
            agreed = yes.count == reviewers.count
            // пришёл комментарий пользователя — работу дорабатывают и проверяют ещё раз, даже если её уже приняли
            let fresh = !(councilInbox[k] ?? []).isEmpty
            if fresh && round == limit && limit < Self.councilRounds + 2 { limit += 1 }
            if agreed && !fresh { say("Оценки: \(scores) — все приняли работу"); break }
            if round == limit { say("Оценки: \(scores) — раунды кончились, \(agreed ? "комментарий учтёт итог" : "согласия нет")"); break }
            if agreed && fresh { agreed = false; say("Оценки: \(scores) — но пришёл твой комментарий: \(author.engine.title) дорабатывает, проверяющие посмотрят ещё раз"); }
            else {
            say("Оценки: \(scores) — \(author.engine.title) вносит правки")
            }

            // правки: исполнитель принимает или отклоняет каждую
            let all3 = reviewers.compactMap { s in now[s.engine].map { "### \(s.engine.title)\n\(String($0.suffix(8000)))" } }.joined(separator: "\n\n")
            guard let next = await authorTurn("""
            # Раунд \(round): оценки проверяющих
            \(all3)

            ---
            Разбери каждую правку: прими и внеси (в работу и, если нужно, в код) или отклони с доводом — не соглашайся из вежливости.
            Ответ: список «правка — принята/отклонена — почему», затем блок `РЕЗУЛЬТАТ:` — обновлённая работа целиком.
            """, round: round) else {
                if !stopped() { say("Исполнитель не ответил — подвожу итог по тому, что есть") }
                break
            }
            version = next
        }
        guard !stopped() else { return }

        // итог пишет исполнитель: финальная версия, что поменялось, оценки, остался ли спор
        threadActivity[k] = ("Итог пишет \(author.engine.title)", Date())
        let last = reviewers.map { "### \($0.engine.title)\n\(String((reviews[$0.engine] ?? "(нет)").suffix(6000)))" }.joined(separator: "\n\n")
        let summaryPrompt = """
        Обсуждение закончено: \(rounds) раунд(а) оценки, \(agreed ? "проверяющие приняли работу" : "полного согласия нет").
        Последние оценки проверяющих:

        \(last)

        ---
        Напиши итог для пользователя — коротко, без пересказа спора:
        ## Итог — финальный вывод/результат
        ## Что поменялось после оценки — какие правки приняты
        ## Оценки — кто сколько поставил
        ## Где остался спор — если есть: кто что считает и чьи доводы сильнее (не выдумывай согласия, которого не было)
        ## Что делать дальше
        В самом конце отдельными строками: `РЕШЕНИЕ: <пункт>` — для каждого пункта, с которым согласны все,
        и `СПОР: <пункт>` — для каждого, где согласия нет.
        """
        do {
            let reply = AppStore.cleanAgentText(try await author.prompt(summaryPrompt + takeComments()))
            guard !stopped() else { return }
            let n = recordCouncilSummary(id, th: th, reply: reply, author: author, source: "Обсуждение (\(names.joined(separator: ", ")))")
            if let t = task(id) {
                notify(t, agreed ? "Обсуждение: работу приняли все (\(n.ok) решений)" : "Обсуждение: остался спор — \(n.dispute) пункт(а) ждут тебя")
            }
        } catch {
            if !stopped() { append(id, FeedEvent(kind: .error, text: "Итог не получился: \(error.localizedDescription)", thread: th)) }
        }
        finish()
    }

    /// Последняя строка «СОГЛАСИЕ: да» (регистр и разметка не важны).
    static func agrees(_ reply: String) -> Bool {
        guard let line = reply.split(whereSeparator: \.isNewline).last(where: { $0.uppercased().contains("СОГЛАСИЕ") }) else { return false }
        let v = line.uppercased().replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "`", with: "")
        guard let r = v.range(of: "СОГЛАСИЕ:") else { return false }
        return v[r.upperBound...].trimmingCharacters(in: .whitespaces).hasPrefix("ДА")
    }

    /// «ОЦЕНКА: 7/10» → «7/10».
    static func score(_ reply: String) -> String? {
        guard let r = reply.range(of: #"ОЦЕНКА:?\**\s*`?\s*(\d{1,2})\s*/\s*10"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let digits = reply[r].components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty }
        return digits.first.map { $0 + "/10" }
    }
}
