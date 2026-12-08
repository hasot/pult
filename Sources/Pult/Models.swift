import Foundation

// MARK: - Engines

enum Engine: String, Codable, CaseIterable, Identifiable {
    case claude, codex, gemini
    var id: String { rawValue }
    var title: String {
        switch self { case .claude: "Claude Code"; case .codex: "Codex"; case .gemini: "Gemini" }
    }
    /// ACP-режим «вся свобода» для движка.
    var dangerousMode: String {
        switch self { case .claude: "bypassPermissions"; case .codex: "agent-full-access"; case .gemini: "accept-edits" }
    }
    /// "" — модель, которую движок выбирает сам (настройки Claude Code / аккаунт Codex).
    var defaultModel: String { "" }
}

// MARK: - Projects

struct Project: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var path: String
    var colorIndex: Int = 0
    var defaultTemplate: String = "feature"
    var maxAgents: Int = 3
    /// Ключи команд Linear через запятую (PRO,ENG): доска проекта — зеркало этих команд. nil — проект без Linear.
    var linearTeam: String? = nil
    /// Папка в сайдбаре («Работа», «Личное»…); nil — без папки.
    var group: String? = nil
    var linearTeams: [String] {
        (linearTeam ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

// MARK: - Tasks

enum TaskStatus: String, Codable, CaseIterable {
    case backlog, idle, queue, running, waiting, done, stuck
    /// Незнакомый статус (файл от более новой версии) — «Открыт», а не ошибка разбора всего state.json.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TaskStatus(rawValue: raw) ?? .idle
    }
    var title: String {
        switch self {
        case .backlog: return "Бэклог"
        case .idle: return "Открыт"
        case .queue: return "Очередь"
        case .running: return "В работе"
        case .waiting: return "Ждёт меня"
        case .done: return "Готово"
        case .stuck: return "Застряло"
        }
    }
}

enum WaitReason: String, Codable {
    case question      // агент спросил человека
    case dispute       // спор не сошёлся
    case acceptance    // итог готов, нужно принять
    case error         // упало
    case stopped       // остановлено вручную
    case external      // запрос ко мне (ревью / анализ / вопрос) — разобрать самому
}

struct StageState: Codable, Hashable {
    var stageId: String
    var status: String = "pending"   // pending | running | done | skipped
    var round: Int = 0
    var output: String = ""          // последний ответ автора этапа
    var verdict: String = ""         // для этапов проверки
}

struct Decision: Codable, Hashable, Identifiable {
    var id: UUID = UUID()
    var text: String
    var status: String  // "принято" | "спор" | "отклонено"
    var source: String
}

struct TaskItem: Codable, Identifiable, Hashable {
    var id: Int
    var projectId: UUID
    var title: String
    var body: String
    var templateId: String
    var status: TaskStatus = .queue
    var waitReason: WaitReason? = nil
    var waitText: String = ""
    var currentStage: Int = 0
    var stages: [StageState] = []
    var decisions: [Decision] = []
    var summary: String = ""
    var branch: String = ""
    var worktree: String = ""
    var baseRef: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var source: String = "вручную"   // вручную | slack | linear | cli
    /// Зеркало issue Linear (только чтение). Задача — локальная, Linear лишь подтягивается.
    var linear: LinearRef? = nil
    /// Запрос ко мне из Slack (ревью PR, ревью анализа, вопрос) — от слушателя.
    var request: RequestRef? = nil
    /// Моя пометка — только в Пульте.
    var note: String? = nil
    /// Направление карточки бэклога («Оплата», «SEO»…) — группировка внутри колонки «Бэклог».
    var lane: String? = nil
    /// Когда я последний раз открывал задачу во «Входящих» — для непрочитанного.
    var seenAt: Date? = nil
    /// PR ветки задачи — обновляется через gh.
    var pr: PRInfo? = nil
    /// Другие PR, которые открыла задача: в соседних репозиториях (монолит) или из других веток. Берутся из ссылок в чате.
    var morePRs: [PRInfo]? = nil
    /// Дополнительные чаты в этой же задаче (тот же worktree и ветка), у каждого своя модель. Первый чат («Чат 1») — вне списка.
    var threads: [ChatThread]? = nil
    /// Задача закрыта крестиком: worktree удалено, в сайдбаре не видна, история — в «Истории» и Обсидиане.
    var archivedAt: Date? = nil
    /// Название дал я сам — Linear и автоназвание его не трогают. autoTitled — название уже придумала модель.
    var customTitle: Bool? = nil
    var autoTitled: Bool? = nil
    /// Чат 1 закрыт (процесс погашен, отчёт в задаче). Задача открывается на странице «Задача». Напишешь — чат вернётся.
    var chatsClosedAt: Date? = nil
    var mainReport: String? = nil
    /// Первый чат задачи («Чат 1» — вкладка без id): своё название и режим «обсуждение втроём», как у остальных чатов.
    var mainTitle: String? = nil
    var mainCouncil: Bool? = nil
    /// Обсуждение в Чате 1 — «три мнения»: все отвечают независимо, потом вслепую оценивают друг друга (ThreeOpinions.swift).
    var mainThree: Bool? = nil
    /// Модель на этап этой задачи: id этапа → "engine:model" (model "" — выбор движка). Перекрывает роль.
    var stageModels: [String: String]? = nil
    /// Оценки шагов моделей слепым судьёй (Judge.swift) — по ним копится рейтинг моделей.
    var scores: [StepScore]? = nil
    /// Последняя попытка судьи не удалась — почему (снимается при следующей удачной).
    var judgeError: String? = nil
    /// Объективные сигналы задачи — без судьи: как прошли ревью этапов (Rating.swift). Статус PR — в `pr`.
    var outcome: TaskOutcome? = nil
    /// Все PR задачи: основной (ветка задачи) и остальные.
    var allPRs: [PRInfo] { (pr.map { [$0] } ?? []) + (morePRs ?? []) }
    /// Чужой PR, который меня тегнули отревьюить (запрос из Slack): статус, апрув, CI — из gh.
    var reviewPR: PRInfo? = nil

    var linearId: String? { linear?.identifier }
    /// Запрос, который идёт без агентов Пульта (ревью/анализ вне агентов Пульта) — планировщик его не трогает.
    var isExternal: Bool { request != nil && worktree.isEmpty }
}

struct LinearRef: Codable, Hashable {
    var id: String
    var identifier: String
    var url: String
    var stateName: String
    var stateType: String
    var stateColor: String
    var priority: Int
    var priorityLabel: String
    var estimate: Double?
    var labels: [LinearLabel]
    var teamKey: String
    var projectName: String
    var cycle: String
    var description: String
    var assigned: Bool = true

    var isClosed: Bool { stateType == "completed" || stateType == "canceled" }
}

struct RequestRef: Codable, Hashable {
    var kind: String          // review-pr | analysis | question
    var key: String           // pr-1218 | <канал>-<ts>
    var slackUrl: String
    var where_: String
    var author: String
    var summary: String
    var issue: String?
    var pr: String?
    var prUrl: String?
    var prState: String?      // OPEN | MERGED | CLOSED
    var verdict: String?      // approved | not-approved
    var createdAt: Date

    var kindTitle: String {
        switch kind {
        case "review-pr": return "Ревью PR" + (pr.map { " #\($0)" } ?? "")
        case "analysis": return "Ревью анализа" + (issue.map { " \($0)" } ?? "")
        default: return "Вопрос" + (issue.map { " \($0)" } ?? "")
        }
    }
}

/// Оценка одного шага модели (ответ в чате, этап флоу, ход в обсуждении). Рубрика — из скилла council: 5 критериев по 1–5.
struct StepScore: Codable, Hashable, Identifiable {
    var id: UUID { eventId }
    var eventId: UUID
    var ts: Date               // когда модель сделала шаг
    var engine: String
    var model: String
    var role: String           // роль события: chat, council-review, executor…
    var kind: String           // работа | проверка | итог
    var label: String          // «Чат 2», «Работа · Исполнитель»…
    var judge: String          // кто судил: "codex:gpt-…", "claude:opus"
    var accuracy: Int
    var evidence: Int
    var completeness: Int
    var applicability: Int
    var calibration: Int
    var why: String
    var judgedAt: Date = Date()
    /// Моя оценка 1–5 — главнее оценки судьи.
    var mine: Int? = nil
    /// Что судья проверил сам: «утверждение → верно/неверно/не могу определить (источник)».
    var checked: [String]? = nil
    /// Один прогон «трёх мнений»: ответы с одинаковым group сравниваются попарно (рейтинг Брэдли — Терри).
    var group: String? = nil

    var judgeValue: Double { Double(accuracy + evidence + completeness + applicability + calibration) / 5 }
    var value: Double { mine.map(Double.init) ?? judgeValue }

    static let criteria = ["точность", "доказательность", "полнота", "применимость", "калибровка"]
    var criteriaValues: [Int] { [accuracy, evidence, completeness, applicability, calibration] }
}

/// Чем кончилось ревью работы модели во флоу: приняли с первого раза, после доработок или спор ушёл человеку.
struct ReviewOutcome: Codable, Hashable {
    var engine: String      // автор проверяемого этапа
    var model: String
    var stage: String       // этап проверки
    var rounds: Int         // сколько раз проверяющий выносил вердикт
    var accepted: Bool
    var firstPass: Bool     // ПРИНЯТО с первого раунда
}

/// Объективные сигналы задачи: кто главный автор и как прошли ревью.
struct TaskOutcome: Codable, Hashable {
    var engine: String      // модель, сделавшая больше всего работы, — ей засчитывается PR
    var model: String
    var reviews: [ReviewOutcome] = []
}

// MARK: - Feed (дело задачи)

enum FeedKind: String, Codable {
    case stage, agent, tool, human, system, error, question, verdict, chat
    /// Комментарий к задаче, как в Jira: заметка в ленте, агенты видят её в деле задачи, но не отвечают на неё.
    case comment
}

/// Расход одного хода агента — как его сообщил сам движок (ACP `usage`, у Claude ещё стоимость).
struct TurnUsage: Codable, Hashable {
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    var costUsd: Double? = nil
    var seconds: Double = 0
    var total: Int { input + output + cacheRead + cacheWrite }

    static func + (a: TurnUsage, b: TurnUsage) -> TurnUsage {
        TurnUsage(input: a.input + b.input, output: a.output + b.output, cacheRead: a.cacheRead + b.cacheRead,
                  cacheWrite: a.cacheWrite + b.cacheWrite,
                  costUsd: (a.costUsd == nil && b.costUsd == nil) ? nil : (a.costUsd ?? 0) + (b.costUsd ?? 0),
                  seconds: a.seconds + b.seconds)
    }
}

struct ChatThread: Codable, Hashable, Identifiable {
    var id: String          // t2, t3…
    var title: String
    var engine: String
    var model: String
    /// Вкладка-обсуждение: каждое сообщение уходит Claude, Codex и Gemini, они спорят до общего вывода.
    var council: Bool? = nil
    /// Обсуждение — «три мнения» вместо «один делает, остальные правят».
    var three: Bool? = nil
    /// Закрытый чат: вкладка скрыта, переписка и отчёт остаются в задаче, другие чаты видят отчёт в контексте.
    var closedAt: Date? = nil
    var report: String? = nil
    var isOpen: Bool { closedAt == nil }
}

struct FeedEvent: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var ts: Date = Date()
    var kind: FeedKind
    var role: String = ""      // ключ роли (executor, reviewer…) или "me"
    var engine: String = ""
    var model: String = ""
    var stageId: String = ""
    var round: Int = 0
    var text: String
    var usage: TurnUsage? = nil
    var thread: String? = nil   // nil — Чат 1 / флоу, иначе id дополнительного чата
    var images: [String]? = nil  // вложенные картинки (пути в папке задачи)
}

// MARK: - Flow templates

struct FlowStage: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var role: String
    /// work — делает автор; review — проверяет предыдущий этап `reviews`; summary — итог
    var kind: String = "work"
    var reviews: String? = nil
    var maxRounds: Int = 3
    var instruction: String = ""
}

struct FlowTemplate: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var summary: String
    var writesCode: Bool = true
    var stages: [FlowStage]
    /// Флоу «Команда»: ведущий движок делает работу, остальные переделывают, перепроверяют и критикуют друг друга до согласия.
    var lead: String? = nil
    /// "three" — флоу «Команда: три мнения» (без ведущего).
    var mode: String? = nil
}

// MARK: - Roles (агенты)

struct AgentRole: Identifiable, Hashable {
    var id: String          // ключ: executor, reviewer…
    var name: String        // «Исполнитель»
    var description: String
    var engine: Engine
    var model: String
    var prompt: String
    var file: String?       // откуда прочитан
    var scope: String       // "главный" | "проект" | "встроенный"
    var avatarSeed: String { "pult-\(id)" }
}
