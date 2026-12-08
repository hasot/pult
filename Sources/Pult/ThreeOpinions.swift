import Foundation

/// «Команда: три мнения» — без ведущего. Claude Code, Codex и Gemini отвечают на вопрос независимо (только чтение),
/// потом каждый вслепую оценивает чужие ответы — под буквами в случайном порядке, по рубрике скилла council, свой не оценивает.
/// Лучший по средней оценке ответ его автор дописывает итогом: подтверждённое из остальных, где разошлись.
/// Открытого спора нет намеренно: в споре мнения сходятся к самому настойчивому, а не к верному (см. скилл council).
/// Оценки сразу идут в рейтинг моделей (как оценки судьи), пункты итога — в «Решения».
extension AppStore {
    /// Ответ участника под буквой.
    private struct Opinion {
        let session: AgentSession
        let event: FeedEvent
        var letter = ""
        /// Оценки от других участников: кто оценил → критерии и почему.
        var marks: [(by: Engine, c: [Int], why: String)] = []
        var best = 0   // сколько раз назвали лучшим
        var avg: Double? {
            marks.isEmpty ? nil : marks.map { Double($0.c.reduce(0, +)) / 5 }.reduce(0, +) / Double(marks.count)
        }
    }

    func runThree(_ id: Int, th: String, topic: String, cwd: String, env: [String: String]) async {
        let k = Self.tkey(id, th)
        func stopped() -> Bool { councils[k] == nil }
        func say(_ text: String) { append(id, FeedEvent(kind: .system, text: text, thread: th)) }
        func finish() {
            councils[k]?.forEach { $0.close() }
            councils[k] = nil
            threadActivity[k] = nil
            settleChatStatus(id)
            CaseFile.write(store: self, taskId: id)
        }
        /// Комментарии пользователя, пришедшие по ходу, — во все следующие запросы.
        var notes = ""
        func takeComments() -> String {
            if let c = councilInbox.removeValue(forKey: k), !c.isEmpty {
                notes += c.map { "\n- " + $0 }.joined()
            }
            return notes.isEmpty ? "" : "\n\n## Комментарии пользователя — учти обязательно\(notes)"
        }

        var members = await openCouncilMembers(id, th: th, cwd: cwd, env: env)
        guard !stopped() else { members.forEach { $0.close() }; return }
        guard members.count >= 2 else {
            append(id, FeedEvent(kind: .error, text: "Трёх мнений не будет: открылось участников — \(members.count), нужно хотя бы два.", thread: th))
            finish(); return
        }

        // 1. каждый отвечает сам — друг друга не видят
        let base = CaseFile.context(store: self, taskId: id, forRole: "chat")
        threadActivity[k] = ("Отвечают независимо: \(members.map(\.engine.title).joined(separator: ", "))", Date())
        let ask = base + """


        ---
        # Три мнения — ты независимый участник
        Ты — {ENGINE}. На тот же вопрос независимо отвечают ещё две модели; их ответов ты не увидишь, пока не ответишь сам.
        Потом ответы оценят вслепую по точности, доказательности, полноте, применимости и калибровке.

        ## Вопрос от пользователя
        \(topic)

        ## Ограничения
        - Только чтение: ничего не меняй в файлах, не коммить, не пиши в чаты и трекеры.
        - Каждое фактическое утверждение — со ссылкой на источник (файл:строка, команда и её вывод, URL). Без ссылки — помечай «не проверено».
        - Нельзя сделать вывод из доступных данных — так и пиши: «не могу определить, потому что …».
        - Длина не достоинство: лучше короткий проверенный ответ, чем полный непроверенный.

        ## Формат ответа
        1. Короткий вывод — 3–5 строк.
        2. Находки: утверждение — доказательство со ссылкой — уверенность (высокая / средняя / низкая).
        3. Рекомендация или план, если вопрос этого требует.
        4. Чего не удалось проверить и что для этого нужно.
        """
        let comments = takeComments()
        let jobs = members.map { s in (s, Task { try await s.prompt(ask.replacingOccurrences(of: "{ENGINE}", with: s.engine.title) + comments) }) }
        var opinions: [Opinion] = []
        for (s, job) in jobs {
            do {
                let reply = AppStore.cleanAgentText(try await job.value)
                guard !stopped() else { return }
                let e = FeedEvent(kind: .chat, role: "council-answer", engine: s.engine.rawValue, model: s.model, round: 1,
                                  text: reply, usage: s.lastUsage, thread: th)
                append(id, e)
                opinions.append(Opinion(session: s, event: e))
            } catch {
                guard !stopped() else { return }
                append(id, FeedEvent(kind: .error, text: "\(s.engine.title) не ответил: \(error.localizedDescription)", thread: th))
                s.close()
                members.removeAll { $0 === s }
            }
        }
        guard !stopped() else { return }
        guard opinions.count >= 2 else {
            append(id, FeedEvent(kind: .error, text: "Ответил только \(opinions.first?.session.engine.title ?? "никто") — сравнивать не с чем.", thread: th))
            finish(); return
        }

        // 2. слепая перекрёстная оценка: буквы в случайном порядке, свой ответ не оценивают
        let letters = ["A", "B", "C"]
        opinions.shuffle()
        for i in opinions.indices { opinions[i].letter = letters[i] }
        threadActivity[k] = ("Оценивают вслепую: каждый — чужие ответы", Date())
        let comments2 = takeComments()
        let judging = opinions.map { mine in
            let others = opinions.filter { $0.session !== mine.session }.sorted { $0.letter < $1.letter }
            let list = others.map { "### Ответ \($0.letter)\n\(String($0.event.text.prefix(12000)))" }.joined(separator: "\n\n")
            let prompt = """
            # Три мнения — слепая оценка
            Другие участники ответили на тот же вопрос. Авторы скрыты под буквами, порядок случаен. Свой ответ ты не оцениваешь.
            Задача — проверить их утверждения по первоисточнику и оценить по рубрике, чтобы пользователь получил лучший ответ.

            \(list)

            ## Порядок работы
            1. Прочитай ответы целиком. Выпиши ключевые утверждения — те, от которых зависит вывод, и те, в которых ответы расходятся (с твоим тоже).
            2. Проверь их сам: читай код, git, запросы только на чтение. Ссылка в ответе — не доказательство, пока ты её не открыл.
            3. Только потом ставь оценки. Длина, уверенный тон и оформление оценку не повышают. Позиция буквы ничего не значит.
               Если узнаёшь стиль конкретной модели — оценивай содержание. Не занижай чужое, чтобы выиграл твой ответ: свой ты не оцениваешь.

            ## Рубрика — каждый критерий от 1 до 5
            \(Self.rubricTable)

            Только чтение: ничего не меняй, не коммить, не отправляй.

            ## Ответ
            Коротко по каждой букве: что подтвердилось, что неверно (с доказательством), что есть только у неё.
            Строка `ЛУЧШИЙ: <буква>` — какой из этих ответов лучше.
            В конце — JSON-массив в блоке ```json, по объекту на каждую букву:
            ```json
            [{"letter": "\(others.first?.letter ?? "A")", "accuracy": 4, "evidence": 3, "completeness": 4, "applicability": 5, "calibration": 4,
              "why": "1–2 фразы: главное сильное и слабое, что проверил"}]
            ```
            """
            return (mine, Task { try await mine.session.prompt(prompt + comments2) })
        }
        for (mine, job) in judging {
            let s = mine.session
            do {
                let reply = AppStore.cleanAgentText(try await job.value)
                guard !stopped() else { return }
                var marks: [String] = []
                for (o, c, why) in Self.rubricItems(reply) ?? [] {
                    guard let l = (o["letter"] as? String)?.trimmingCharacters(in: .whitespaces).uppercased(),
                          let i = opinions.firstIndex(where: { $0.letter == l }), opinions[i].session !== s else { continue }
                    opinions[i].marks.append((s.engine, c, why))
                    marks.append("\(l) \(String(format: "%.1f", Double(c.reduce(0, +)) / 5))")
                }
                if let r = reply.range(of: #"ЛУЧШИЙ:?\**\s*`?\s*([ABC])"#, options: .regularExpression),
                   let l = reply[r].last.map(String.init), let i = opinions.firstIndex(where: { $0.letter == l }), opinions[i].session !== s {
                    opinions[i].best += 1
                }
                // в ленту — разбор без JSON, оценки строкой
                var text = reply
                if let j = text.range(of: "```json", options: .backwards) { text = String(text[..<j.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines) }
                append(id, FeedEvent(kind: .chat, role: "council-judge", engine: s.engine.rawValue, model: s.model, round: 2,
                                     text: text + (marks.isEmpty ? "\n\n_(оценок в формате не дал)_" : "\n\n**Оценки:** " + marks.joined(separator: " · ")),
                                     usage: s.lastUsage, thread: th))
            } catch {
                guard !stopped() else { return }
                append(id, FeedEvent(kind: .error, text: "\(s.engine.title), оценка: \(error.localizedDescription)", thread: th))
            }
        }
        guard !stopped() else { return }

        // 3. подсчёт и раскрытие авторов
        let ranked = opinions.sorted { a, b in
            let x = a.avg ?? 0, y = b.avg ?? 0
            return x != y ? x > y : a.best > b.best
        }
        guard let winner = ranked.first, winner.avg != nil else {
            append(id, FeedEvent(kind: .error, text: "Оценок нет — победителя не определить. Ответы — выше.", thread: th)); finish(); return
        }
        let table = ranked.map { o in
            "\(o.session.engine.title) (\(o.letter)) — \(o.avg.map { String(format: "%.1f", $0) } ?? "—")" + (o.best > 0 ? ", лучшим назвали \(o.best)" : "")
        }.joined(separator: " · ")
        say("Слепая оценка: \(table). Лучший ответ — \(winner.session.engine.title), он пишет итог.")
        let source = "Три мнения (\(opinions.map(\.session.engine.title).joined(separator: ", ")))"
        setJudgedScores(id, opinions.map { o in (o.event, o.marks) })

        // 4. итог пишет автор лучшего ответа
        threadActivity[k] = ("Итог пишет \(winner.session.engine.title)", Date())
        let others = ranked.dropFirst().map { "### \($0.session.engine.title) (ответ \($0.letter), \($0.avg.map { String(format: "%.1f", $0) } ?? "—"))\n\(String($0.event.text.prefix(8000)))" }
            .joined(separator: "\n\n")
        let critique = opinions.flatMap { o in o.marks.map { "- \($0.by.title) об ответе \(o.session.engine.title): \($0.why)" } }.joined(separator: "\n")
        let summaryPrompt = """
        # Три мнения — итог
        Слепая оценка: \(table). Твой ответ признан лучшим — напиши итог для пользователя.

        ## Другие ответы
        \(others)

        ## Что сказали оценщики
        \(critique)

        ---
        Собери лучший ответ: твой — за основу; исправь то, в чём его упрекнули по существу; добавь из чужих ответов то,
        что подтвердилось и чего у тебя нет. Не выдумывай согласия, которого не было. Коротко, без пересказа оценок:
        ## Итог — ответ на вопрос
        ## Что взято из других ответов
        ## Где разошлись — кто что считает и чьи доводы сильнее
        ## Что делать дальше
        В самом конце отдельными строками: `РЕШЕНИЕ: <пункт>` — для каждого пункта, с которым согласны все ответы,
        и `СПОР: <пункт>` — для каждого, где ответы расходятся.
        """
        do {
            let reply = AppStore.cleanAgentText(try await winner.session.prompt(summaryPrompt + takeComments()))
            guard !stopped() else { return }
            let n = recordCouncilSummary(id, th: th, reply: reply, author: winner.session, source: source)
            if let t = task(id) { notify(t, "Три мнения: лучший ответ — \(winner.session.engine.title)\(n.dispute > 0 ? ", спорных пунктов \(n.dispute)" : "")") }
        } catch {
            if !stopped() { append(id, FeedEvent(kind: .error, text: "Итог не получился: \(error.localizedDescription)", thread: th)) }
        }
        finish()
        RatingNote.write(store: self)
    }

    /// Оценки ответов из «трёх мнений» — в рейтинг: среднее по оценщикам, судья не перепроверяет эти шаги.
    private func setJudgedScores(_ id: Int, _ items: [(FeedEvent, [(by: Engine, c: [Int], why: String)])]) {
        guard let i = taskIndex(id) else { return }
        let have = Set((tasks[i].scores ?? []).map(\.eventId))
        let run = UUID().uuidString   // один прогон — ответы сравниваются попарно в рейтинге
        let new: [StepScore] = items.compactMap { e, marks in
            guard !marks.isEmpty, !have.contains(e.id) else { return nil }
            let c = (0..<5).map { j in Int((Double(marks.map { $0.c[j] }.reduce(0, +)) / Double(marks.count)).rounded()) }
            return StepScore(eventId: e.id, ts: e.ts, engine: e.engine, model: e.model, role: e.role, kind: "работа",
                             label: chatTitle(tasks[i], e.thread ?? "") + " · три мнения",
                             judge: "вслепую: " + marks.map(\.by.title).joined(separator: ", "),
                             accuracy: c[0], evidence: c[1], completeness: c[2], applicability: c[3], calibration: c[4],
                             why: marks.map { "\($0.by.title): \($0.why)" }.joined(separator: " "), group: run)
        }
        tasks[i].scores = (tasks[i].scores ?? []) + new
        save()
    }
}
