import Foundation

/// Флоу-шаблоны и роли агентов. Шаблоны — JSON-файлы в Application Support/Pult/templates,
/// роли — главный список `~/.claude/agents/harness-*.md` + список проекта `.claude/agents/`.
enum Catalog {

    // MARK: - Templates

    /// Финал флоу «Ревью PR»: принятые критиком замечания уходят в PR одним ревью — approve или request changes.
    static let publishReviewInstruction = """
    Опубликуй в PR итог ревью, принятый критиком, одним ревью GitHub. Код не меняй.
    1. `gh pr view <N> --json state,headRefOid,author` и `gh api user -q .login`. Если PR закрыт или смёржен — ничего не публикуй, так и напиши.
    2. Есть хотя бы один BLOCKER или CRITICAL → event REQUEST_CHANGES: на каждое такое замечание inline-комментарий на его файл и строку из diff (`path`, `line`, `side: RIGHT`), текст — «**BLOCKER**/**CRITICAL**: суть и что исправить». IMPORTANT и MINOR — тоже inline, с пометкой уровня, они не блокируют.
    3. BLOCKER и CRITICAL нет → event APPROVE. IMPORTANT и MINOR, если есть, — inline-комментариями с пометкой уровня.
    4. Общий комментарий ревью (`body`) в конце: вердикт одной строкой («Всё ок, апрув» или «Нужны правки: N блокеров/критичных»), что проверено (тесты, линт, CI), список замечаний по уровням.
    5. Публикуй одним запросом: `gh api repos/{owner}/{repo}/pulls/<N>/reviews -X POST --input review.json` с `commit_id` = headRefOid, `event`, `body`, `comments`. Строка комментария должна попадать в diff PR, иначе GitHub отклонит весь запрос — такие замечания перенеси в `body`.
    6. PR твой (author = текущий login) — GitHub не даст APPROVE/REQUEST_CHANGES: публикуй с event COMMENT и напиши об этом.
    В ответе — ссылка на опубликованное ревью и выбранный event.
    """

    static let defaultTemplates: [FlowTemplate] = [
        FlowTemplate(id: "chat", name: "Чат", summary: "без флоу — работаешь с моделью сам, флоу можно запустить позже", stages: []),
        FlowTemplate(id: "team-claude", name: "Команда: ведёт Claude", summary: "Claude делает, Codex и Gemini оценивают, предлагают правки и критикуют друг друга — до согласия", stages: [], lead: "claude"),
        FlowTemplate(id: "team-gemini", name: "Команда: ведёт Gemini", summary: "Gemini делает, Claude и Codex оценивают, предлагают правки и критикуют друг друга — до согласия", stages: [], lead: "gemini"),
        FlowTemplate(id: "team-codex", name: "Команда: ведёт Codex", summary: "Codex делает, Claude и Gemini оценивают, предлагают правки и критикуют друг друга — до согласия", stages: [], lead: "codex"),
        FlowTemplate(id: "team-three", name: "Команда: три мнения", summary: "Claude, Codex и Gemini отвечают независимо, потом вслепую оценивают ответы друг друга; лучший ответ дописывает итог", writesCode: false, stages: [], mode: "three"),
        FlowTemplate(id: "quick", name: "Быстрая правка", summary: "Работа → Проверка → Итог", stages: [
            FlowStage(id: "work", name: "Работа", role: "executor"),
            FlowStage(id: "check", name: "Проверка", role: "verifier", kind: "review", reviews: "work", maxRounds: 2),
            FlowStage(id: "summary", name: "Итог", role: "scribe", kind: "summary"),
        ]),
        FlowTemplate(id: "feature", name: "Фича", summary: "Полный харнес: разбор, план, критик, работа, ревью, проверка, итог", stages: [
            FlowStage(id: "intake", name: "Разбор", role: "analyst",
                      instruction: "Переформулируй задачу своими словами, перечисли допущения. Если без ответа человека нельзя двигаться — задай вопрос."),
            FlowStage(id: "plan", name: "План", role: "planner",
                      instruction: "Напиши короткий план реализации: какие файлы, какие шаги, как проверить. Код не пиши."),
            FlowStage(id: "critic", name: "Критик плана", role: "critic", kind: "review", reviews: "plan", maxRounds: 3),
            FlowStage(id: "work", name: "Работа", role: "executor",
                      instruction: "Реализуй утверждённый план в этом worktree. Закоммить изменения в текущую ветку."),
            FlowStage(id: "review", name: "Ревью", role: "reviewer", kind: "review", reviews: "work", maxRounds: 3),
            FlowStage(id: "check", name: "Проверка", role: "verifier", kind: "review", reviews: "work", maxRounds: 2),
            FlowStage(id: "summary", name: "Итог", role: "scribe", kind: "summary"),
        ]),
        FlowTemplate(id: "research", name: "Исследование", summary: "Без кода: разбор, изучение, критик, итог", writesCode: false, stages: [
            FlowStage(id: "intake", name: "Разбор", role: "analyst",
                      instruction: "Переформулируй вопрос, перечисли, что нужно выяснить."),
            FlowStage(id: "study", name: "Изучение", role: "researcher",
                      instruction: "Изучи код/данные и ответь на вопрос с доказательствами (файлы, строки). Ничего не меняй."),
            FlowStage(id: "critic", name: "Критик", role: "critic", kind: "review", reviews: "study", maxRounds: 2),
            FlowStage(id: "summary", name: "Итог", role: "scribe", kind: "summary"),
        ]),
        FlowTemplate(id: "review-pr", name: "Ревью PR", summary: "Для слушателя Slack: ревью PR → approve/request changes в GitHub → итог", writesCode: false, stages: [
            FlowStage(id: "review", name: "Ревью PR", role: "reviewer",
                      instruction: "Сделай ревью указанного PR (gh pr diff/view). Найди BLOCKER/CRITICAL/IMPORTANT/MINOR с файлом и строкой."),
            FlowStage(id: "critic", name: "Проверка замечаний", role: "critic", kind: "review", reviews: "review", maxRounds: 2),
            FlowStage(id: "publish", name: "Публикация ревью", role: "reviewer", instruction: Self.publishReviewInstruction),
            FlowStage(id: "summary", name: "Итог", role: "scribe", kind: "summary"),
        ]),
        FlowTemplate(id: "analysis", name: "Анализ задачи", summary: "Для слушателя Slack: что происходит в задаче, декомпозиция", writesCode: false, stages: [
            FlowStage(id: "study", name: "Анализ", role: "researcher",
                      instruction: "Разбери задачу: что происходит (3–6 строк), что меняется для юзера, что бэк/фронт, декомпозиция фронта, риски."),
            FlowStage(id: "critic", name: "Критик", role: "critic", kind: "review", reviews: "study", maxRounds: 2),
            FlowStage(id: "summary", name: "Итог", role: "scribe", kind: "summary"),
        ]),
        FlowTemplate(id: "question", name: "Вопрос", summary: "Короткий ответ: как сейчас / варианты / рекомендую", writesCode: false, stages: [
            FlowStage(id: "study", name: "Ответ", role: "researcher",
                      instruction: "Ответь по схеме: как сейчас / варианты / рекомендую. Опирайся на код."),
            FlowStage(id: "summary", name: "Итог", role: "scribe", kind: "summary"),
        ]),
    ]

    static func loadTemplates() -> [FlowTemplate] {
        let dir = Paths.templates
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        for t in defaultTemplates {
            let f = dir.appendingPathComponent("\(t.id).json")
            if !FileManager.default.fileExists(atPath: f.path), let d = try? enc.encode(t) {
                try? d.write(to: f)
            }
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let dec = JSONDecoder()
        let loaded = files.filter { $0.pathExtension == "json" }
            .compactMap { try? dec.decode(FlowTemplate.self, from: Data(contentsOf: $0)) }
        let order = defaultTemplates.map(\.id)
        return loaded.sorted { (order.firstIndex(of: $0.id) ?? 99, $0.name) < (order.firstIndex(of: $1.id) ?? 99, $1.name) }
    }

    // MARK: - Roles

    /// Роли зовутся из body экрана задачи: файлы перечитываю, только когда изменились (имена и время правки
    /// harness-*.md), и проверяю это не чаще раза в 2 секунды.
    private static let rolesLock = NSLock()
    nonisolated(unsafe) private static var rolesCache: [String: (stamp: String, checked: Date, roles: [String: AgentRole])] = [:]
    /// Растёт, когда роли перечитаны, — ключ для кэшей, где есть имена ролей.
    nonisolated(unsafe) private(set) static var rolesVersion = 0

    static func roles(projectPath: String?) -> [String: AgentRole] {
        let key = projectPath ?? ""
        let now = Date()
        if let c = rolesLock.withLock({ rolesCache[key] }), now.timeIntervalSince(c.checked) < 2 { return c.roles }
        let stamp = harnessStamp(Paths.globalAgents) + "|" + (projectPath.map { harnessStamp($0 + "/.claude/agents") } ?? "")
        if let c = rolesLock.withLock({ rolesCache[key] }), c.stamp == stamp {
            rolesLock.withLock { rolesCache[key]?.checked = now }
            return c.roles
        }
        let map = loadRoles(projectPath: projectPath)
        rolesLock.withLock { rolesCache[key] = (stamp, now, map); rolesVersion += 1 }
        return map
    }

    /// Имена и время правки файлов harness-*.md в папке — по ним видно, что роли надо перечитать.
    private static func harnessStamp(_ dir: String) -> String {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasPrefix("harness-") && $0.hasSuffix(".md") }.sorted()
        return names.map { n in
            let t = (try? fm.attributesOfItem(atPath: dir + "/" + n)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(n)@\(t)"
        }.joined(separator: ",")
    }

    private static func loadRoles(projectPath: String?) -> [String: AgentRole] {
        // роли — только из файлов агентов: главный список ~/.claude/agents/harness-*.md, поверх — проектные
        var map: [String: AgentRole] = [:]
        func overlay(_ dir: String, scope: String) {
            for f in mdFiles(in: dir) where (f as NSString).lastPathComponent.hasPrefix("harness-") {
                guard let a = parseAgent(file: f, scope: scope) else { continue }
                let key = String((f as NSString).lastPathComponent.dropFirst("harness-".count).dropLast(3))
                var r = map[key] ?? a
                r.name = a.name; r.description = a.description; r.prompt = a.prompt
                r.engine = a.engine; r.model = a.model; r.file = f; r.scope = scope; r.id = key
                map[key] = r
            }
        }
        overlay(Paths.globalAgents, scope: "главный")
        if let projectPath { overlay(projectPath + "/.claude/agents", scope: "проект") }
        return map
    }

    /// Все агенты каталога (для экрана «Агенты»).
    static func agents(in dir: String, scope: String) -> [AgentRole] {
        mdFiles(in: dir).compactMap { parseAgent(file: $0, scope: scope) }
    }

    static func mdFiles(in dir: String) -> [String] {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return items.filter { $0.hasSuffix(".md") }.sorted().map { dir + "/" + $0 }
    }

    static func parseAgent(file: String, scope: String) -> AgentRole? {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
        var fm: [String: String] = [:]
        var body = text
        if text.hasPrefix("---") {
            let parts = text.components(separatedBy: "\n---")
            if parts.count >= 2 {
                for line in parts[0].split(separator: "\n").dropFirst() {
                    guard let i = line.firstIndex(of: ":") else { continue }
                    let k = line[..<i].trimmingCharacters(in: .whitespaces)
                    let v = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    fm[k] = v
                }
                body = parts.dropFirst().joined(separator: "\n---").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let base = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
        let engine = Engine(rawValue: fm["engine"] ?? "") ?? .claude
        var model = fm["model"] ?? engine.defaultModel
        if model == "inherit" { model = engine.defaultModel }
        return AgentRole(id: base, name: fm["title"] ?? fm["name"] ?? base,
                         description: fm["description"] ?? "", engine: engine, model: model,
                         prompt: body, file: file, scope: scope)
    }
}
