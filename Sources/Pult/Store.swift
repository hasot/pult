import Foundation
import SwiftUI

/// Агент, который прямо сейчас запущен Пультом.
struct LiveAgent: Identifiable, Hashable {
    var id: Int32 { pid }
    let pid: Int32
    let taskId: Int
    let roleId: String
    let roleName: String
    let engine: Engine
    let model: String
    var state: String
}

/// Лента задачи — свой наблюдаемый объект: новое событие перерисовывает только экраны, которые читают эту задачу,
/// а не всё приложение.
@MainActor @Observable
final class FeedBox {
    var events: [FeedEvent] = []
    /// Прочитана с диска. Наблюдаемое: экран задачи показывает «загружаю», пока лента читается в фоне.
    var loaded = false
}

/// Идущий ответ модели. Куски приходят десятками в секунду; в box текст попадает не чаще ~15 раз в секунду
/// и читается только пузырём ответа — остальной экран задачи из-за него не перерисовывается.
@MainActor @Observable
final class StreamBox {
    var active = false
    var role = ""
    var text = ""   // уже очищенный для показа
}

/// Что сейчас делает один чат («Думает», «Read File.tsx») — для строки внизу ленты. Отдельный объект: текст меняется на
/// каждом вызове инструмента, и перерисовываться должна эта строка, а не весь экран задачи.
@Observable @MainActor
final class ActivityBox {
    @ObservationIgnored let id: Int
    @ObservationIgnored let thread: String
    private(set) var text: String?
    private(set) var since: Date?
    init(_ id: Int, _ thread: String) { self.id = id; self.thread = thread }
    func set(_ a: (text: String, since: Date)?) {
        if text != a?.text { text = a?.text }
        if since != a?.since { since = a?.since }
    }
}

/// Последнее событие задачи для сайдбара и списков (время, чьё) — без загрузки всей ленты.
struct ActivityStamp: Equatable {
    let ts: Date
    let role: String
    /// Начало текста — превью во входящих.
    let text: String
    init(_ e: FeedEvent) { ts = e.ts; role = e.role; text = String(e.text.prefix(240)) }
}

private struct PersistedState: Codable {
    var projects: [Project] = []
    var tasks: [TaskItem] = []
    var nextTaskId: Int = 1
    var groups: [String]? = nil   // порядок папок в сайдбаре
    var judgeQueue: [Int]? = nil  // очередь судьи (вместе с той, что оценивалась) — переживает перезапуск
}

@MainActor @Observable
final class AppStore {
    var projects: [Project] = []
    var tasks: [TaskItem] = []
    var templates: [FlowTemplate] = []
    /// Движки, упёршиеся в лимит, и до какого времени их не звать (limits.json) — этапы флоу на это время берёт другой движок.
    var engineLimits: [String: Date] = EngineLimitHit.load()
    /// Ленты задач: загружаются при первом обращении, каждая — свой наблюдаемый объект.
    @ObservationIgnored private var feedBoxes: [Int: FeedBox] = [:]
    /// Последнее значимое событие задачи (не действие модели и не служебное) — сайдбар, входящие, главная.
    private(set) var stamps: [Int: ActivityStamp] = [:]
    /// Время последнего события любого вида — судье, чтобы не грузить ленты всех задач.
    @ObservationIgnored private var lastEventAt: [Int: Date] = [:]
    /// Текст идущих ответов — сырой, с отметками \u{1} между кусками. На экран идёт через StreamBox (streamBox(_:)).
    @ObservationIgnored var streaming: [Int: (role: String, text: String)] = [:] {
        didSet { streamsChanged(immediate: streaming.count != oldValue.count) }
    }
    @ObservationIgnored private var streamBoxes: [String: StreamBox] = [:]
    @ObservationIgnored private var streamFlushPending = false
    @ObservationIgnored private var flushedLen: [String: Int] = [:]
    /// Что сейчас происходит в задаче — для индикатора в ленте («готовлю worktree», «думает», «читает файл…»).
    /// Экраны этот словарь не наблюдают (текст меняется на каждом вызове инструмента — весь экран задачи перерисовывался бы
    /// ~10 раз в секунду): занят ли чат — activeKeys, меняется только на старте и в конце; текст — activityBox.
    @ObservationIgnored var activity: [Int: (text: String, since: Date)] = [:] { didSet { activityChanged() } }
    /// Ключи чатов, где сейчас идёт работа: "\(id)" — activity, tkey(id, чат) — threadActivity.
    private(set) var activeKeys: Set<String> = []
    @ObservationIgnored private var activityBoxes: [String: ActivityBox] = [:]
    func activityBox(_ id: Int, _ th: String) -> ActivityBox {
        let k = Self.tkey(id, th)
        if let b = activityBoxes[k] { return b }
        let b = ActivityBox(id, th)
        b.set(activityNow(id, th))
        activityBoxes[k] = b
        return b
    }
    /// Работа в чате: Чат 1 — это activity этапов/чата или threadActivity[tkey(id, "")].
    func activityNow(_ id: Int, _ th: String) -> (text: String, since: Date)? {
        th.isEmpty ? (activity[id] ?? threadActivity[Self.tkey(id, "")]) : threadActivity[Self.tkey(id, th)]
    }
    func isActive(_ id: Int, _ th: String) -> Bool {
        activeKeys.contains(Self.tkey(id, th)) || (th.isEmpty && activeKeys.contains("\(id)"))
    }
    private func activityChanged() {
        var keys = Set(threadActivity.keys)
        for id in activity.keys { keys.insert("\(id)") }
        if keys != activeKeys { activeKeys = keys }
        for b in activityBoxes.values { b.set(activityNow(b.id, b.thread)) }
    }
    func setActivity(_ id: Int, _ text: String?) {
        if let text {
            guard activity[id]?.text != text else { return }   // то же самое — не дёргаю экраны
            activity[id] = (text, activity[id]?.since ?? Date())
        } else if activity[id] != nil { activity[id] = nil }
    }

    /// Шум от хуков Claude Code («hook gave no usable answer») — в ленту не пускаем.
    nonisolated static func cleanAgentText(_ s: String) -> String {
        guard s.contains("hook gave no usable answer") else { return s }
        return s.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.contains("hook gave no usable answer") }
            .joined(separator: "\n")
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var liveAgents: [LiveAgent] = []
    /// Настройки Пульта (settings.json) — копия для экранов; меняются через saveSettings или снаружи (`pult config set`).
    private(set) var settings = Settings.current
    func saveSettings(_ f: (inout PultSettings) -> Void) {
        Settings.update(f)
        settingsChanged()
    }
    private func settingsChanged() {
        let wasRequests = settings.requestsDir
        settings = Settings.current
        if settings.requestsDir != wasRequests { Task { await requests.sync() } }
    }
    var lastError: String?
    /// Задачу открыли с доски — показать страницу задачи (как в Jira), а не чат. Сбрасывается, как только экран задачи её прочитал.
    @ObservationIgnored var openAsPage = false

    let monitor = ProcessMonitor()
    let services = ServicesModel()
    let linear = LinearSync()
    let requests = RequestsSync()
    let ext = ExtensionsModel()
    let signals = TaskSignals()
    @ObservationIgnored private var nextTaskId = 1
    @ObservationIgnored private var runners: [Int: FlowRunner] = [:]
    @ObservationIgnored private var chats: [Int: AgentSession] = [:]

    // MARK: дополнительные чаты задачи — параллельно в том же worktree
    @ObservationIgnored var threadStreaming: [String: String] = [:] {
        didSet { streamsChanged(immediate: threadStreaming.count != oldValue.count) }
    }
    @ObservationIgnored var threadActivity: [String: (text: String, since: Date)] = [:] { didSet { activityChanged() } }
    @ObservationIgnored private var threadChats: [String: AgentSession] = [:]
    /// Обсуждения втроём: вкладка → сессии участников (чтобы «Стоп» и закрытие вкладки их гасили).
    var councils: [String: [AgentSession]] = [:]
    /// Комментарии пользователя к идущему обсуждению — участники получат их в следующем раунде.
    @ObservationIgnored var councilInbox: [String: [String]] = [:]
    static func tkey(_ id: Int, _ th: String) -> String { "\(id)#\(th)" }
    /// Очередь слепого судьи (Judge.swift): задачи, ждущие оценки, и та, что оценивается сейчас.
    var judgeQueue: [Int] = []
    var judgingNow: Int?
    /// Когда судья последний раз брался за неоконченный чат и сколько шагов там было (Judge.swift, judgeIdleChats).
    /// Сессия судьи (Gemini по ACP) — погасить при самоперезапуске.
    @ObservationIgnored var judgeSession: AgentSession?
    @ObservationIgnored var judgeTried: [Int: (at: Date, left: Int)] = [:]
    /// Расписания (Schedules.swift) и ретро недели (Retro.swift).
    var schedules: [PultSchedule] = []
    var retroRunning = false
    var retroVersion = 0

    /// Название чата: "" — первый чат задачи («Чат 1»), иначе дополнительный.
    func chatTitle(_ t: TaskItem, _ th: String) -> String {
        th.isEmpty ? (t.mainTitle ?? "Чат 1") : (t.threads?.first { $0.id == th }?.title ?? th)
    }
    /// Чат в режиме «обсуждение втроём»: сообщение — задание, исполнитель делает, остальные оценивают.
    func isCouncil(_ t: TaskItem, _ th: String) -> Bool {
        th.isEmpty ? t.mainCouncil == true : t.threads?.first { $0.id == th }?.council == true
    }
    /// Переключить чат между обычным и обсуждением. Идущее обсуждение не прерываю — режим сработает со следующего сообщения.
    func setCouncil(_ id: Int, _ th: String, _ on: Bool, three: Bool = false) {
        update(id) { t in
            if th.isEmpty { t.mainCouncil = on ? true : nil; t.mainThree = on && three ? true : nil }
            else if let i = t.threads?.firstIndex(where: { $0.id == th }) { t.threads![i].council = on ? true : nil; t.threads![i].three = on && three ? true : nil }
        }
    }
    /// Обсуждение «три мнения»: каждый отвечает сам, потом слепая перекрёстная оценка.
    func isThree(_ t: TaskItem, _ th: String) -> Bool {
        th.isEmpty ? t.mainThree == true : t.threads?.first { $0.id == th }?.three == true
    }

    /// Новый чат в задаче: тот же worktree и ветка, своя модель. Возвращает его id.
    @discardableResult
    func addThread(_ id: Int, engine: Engine, model: String, title: String? = nil) -> String {
        let existing = task(id)?.threads ?? []
        let n = (existing.compactMap { Int($0.id.dropFirst()) }.max() ?? 1) + 1
        let th = ChatThread(id: "t\(n)", title: title ?? "Чат \(n)", engine: engine.rawValue, model: model)
        update(id) { $0.threads = ($0.threads ?? []) + [th] }
        return th.id
    }

    /// Закрыть чат, не закрывая задачу: вкладка уходит в «Закрытые», переписка остаётся в задаче,
    /// а короткий отчёт чата (что сделано, решения, файлы, открытые вопросы) попадает в дело — его видят все чаты задачи.
    func closeThread(_ id: Int, _ th: String) {
        let k = Self.tkey(id, th)
        threadChats[k]?.close(); threadChats[k] = nil
        councils[k]?.forEach { $0.close() }; councils[k] = nil
        threadStreaming[k] = nil; threadActivity[k] = nil
        lastTurnAt[k] = nil
        guard let t = task(id), let chat = t.threads?.first(where: { $0.id == th }) else { return }
        update(id) { t in if let i = t.threads?.firstIndex(where: { $0.id == th }) { t.threads![i].closedAt = Date() } }
        settleChatStatus(id)
        if openChatCount(id) == 0, !chatBusy(id), runners[id] == nil { sweepTaskProcesses(id) }   // это был последний чат
        let msgs = feed(id).filter { $0.thread == th && ($0.kind == .human || $0.kind == .comment || $0.kind == .chat) && $0.role != "chat-report" }
        guard msgs.contains(where: { $0.kind == .chat }) else {
            append(id, FeedEvent(kind: .system, text: "Чат «\(chat.title)» закрыт", thread: th)); return
        }
        let transcript = msgs.map { ($0.kind == .chat ? "АГЕНТ (\($0.engine)\($0.role.hasPrefix("council") ? ", " + $0.role : "")): " : "ПОЛЬЗОВАТЕЛЬ: ") + $0.text }.joined(separator: "\n\n")
        let title = chat.title
        append(id, FeedEvent(kind: .system, text: "Чат «\(title)» закрыт — пишу отчёт в задачу", thread: th))
        Task {
            let report = await Self.chatReportQueued(title: title, transcript: transcript)
                ?? "Отчёт не получился — переписка чата сохранена в задаче. Последний ответ агента:\n\n" + String(msgs.last(where: { $0.kind == .chat })?.text.prefix(3000) ?? "")
            update(id) { t in if let i = t.threads?.firstIndex(where: { $0.id == th }) { t.threads![i].report = report } }
            append(id, FeedEvent(kind: .chat, role: "chat-report", engine: chat.engine, text: report, thread: th))
            CaseFile.write(store: self, taskId: id)
        }
    }

    /// Есть ли у задачи что закрывать: открытые вкладки чатов или основной чат с перепиской / живым процессом.
    func openChatCount(_ id: Int) -> Int {
        guard let t = task(id) else { return 0 }
        let main = t.chatsClosedAt == nil && (chats[id] != nil || feed(id).contains { $0.thread == nil && $0.kind == .chat && $0.role != "chat-report" }) ? 1 : 0
        return main + (t.threads?.filter(\.isOpen).count ?? 0)
    }

    /// Закрыть все чаты задачи: процессы гасятся, по каждому чату с перепиской — отчёт в задачу. Задача и worktree остаются.
    /// Где агент прямо сейчас работает — не трогаю.
    @discardableResult
    func closeAllChats(_ id: Int, sampled: Bool = false) -> Bool {
        guard let t = task(id), !chatBusy(id), runners[id] == nil, openChatCount(id) > 0 else { return false }
        for th in t.threads ?? [] where th.isOpen { closeThread(id, th.id) }
        closeMainChat(id)
        sweepTaskProcesses(id, sampled: sampled)
        enqueueJudge(id)   // чаты закрыты — работа на паузе, судья оценит шаги
        return true
    }

    /// Чаты задачи закрыты — не оставляю от неё ни одного процесса: агенты гасятся вместе с детьми при закрытии сессии,
    /// а здесь — серверы задачи и всё, что работает в её worktree (то, что агент запустил через nohup/& и что пережило его).
    /// Окна терминала и процессы редакторов (VS Code, Cursor, Xcode…), открытые в папке задачи, не трогаю.
    /// sampled — список процессов уже снят в этом же действии (закрытие чатов всего проекта): полный обход процессов
    /// идёт на главном потоке, на каждую задачу заново он подвешивал интерфейс.
    func sweepTaskProcesses(_ id: Int, sampled: Bool = false) {
        for s in signals.servers[id] ?? [] { signals.stopServer(s) }
        _ = ServerPolicy.stop(id)
        if !sampled { monitor.sample() }
        let snap = monitor.snapshot, par = monitor.parents, me = getpid()
        let set = Set(monitor.taskProcs[id] ?? [])
        func underApp(_ pid: Int32) -> Bool {
            var p = pid, hops = 0
            while let pp = par[p], pp > 1, hops < 40 {
                if pp == me { return false }
                if let n = snap[pp]?.name, Self.isUserApp(n) { return true }
                p = pp; hops += 1
            }
            return false
        }
        let roots = set.filter { p in
            guard p != me, let info = snap[p], !info.tty, !Self.isUserApp(info.name) else { return false }
            return !set.contains(info.ppid) && !underApp(p)
        }
        for p in roots { ProcessTree.killTree(root: p) }
        if !roots.isEmpty {
            append(id, FeedEvent(kind: .system, role: "housekeeping", text: "Погасил оставшиеся процессы задачи: \(roots.count) (серверы, node и прочее в её папке)"))
        }
    }

    /// Терминалы, shell и редакторы — их процессы при уборке задачи не трогаю.
    nonisolated static func isUserApp(_ name: String) -> Bool {
        let n = name.lowercased()
        if ["zsh", "-zsh", "bash", "-bash", "fish", "login", "pult"].contains(n) { return true }
        return ["ghostty", "terminal", "iterm", "warp", "tmux", "code", "cursor", "electron", "xcode", "idea", "webstorm", "zed", "sublime", "nova"].contains { n.contains($0) }
    }

    /// То же для всех задач проекта. Возвращает (сколько чатов закрыто, сколько задач пропущено — там идёт работа).
    func closeAllChats(project pid: UUID) -> (chats: Int, tasks: Int, skipped: Int) {
        var chatsN = 0, tasksN = 0, skipped = 0
        monitor.sample()   // один раз на весь проект; процессы одной задачи не трогают процессы другой
        for t in tasks where t.projectId == pid && t.archivedAt == nil {
            let n = openChatCount(t.id)
            // чаты уже закрыты, а процессы остались (сироты-серверы и node) — тоже убираю
            if n == 0, !chatBusy(t.id), runners[t.id] == nil, !(monitor.taskProcs[t.id] ?? []).isEmpty { sweepTaskProcesses(t.id, sampled: true); continue }
            guard n > 0 else { continue }
            if chatBusy(t.id) || runners[t.id] != nil { skipped += 1; continue }
            if closeAllChats(t.id, sampled: true) { chatsN += n; tasksN += 1 }
        }
        return (chatsN, tasksN, skipped)
    }

    /// Основной чат: гашу процесс, пишу отчёт по переписке после прошлого отчёта (прошлый отчёт идёт в основу — отчёт копится).
    func closeMainChat(_ id: Int) {
        chats[id]?.close(); chats[id] = nil
        let mk = Self.tkey(id, "")
        councils[mk]?.forEach { $0.close() }; councils[mk] = nil; threadActivity[mk] = nil
        lastTurnAt[mk] = nil
        guard let t = task(id), t.chatsClosedAt == nil else { return }
        update(id) { $0.chatsClosedAt = Date() }
        let since = feed(id).last { $0.role == "chat-report" && $0.thread == nil }?.ts ?? .distantPast
        let msgs = feed(id).filter { $0.thread == nil && $0.ts > since && ($0.kind == .human || $0.kind == .comment || $0.kind == .chat || $0.kind == .agent || $0.kind == .verdict) && $0.role != "chat-report" }
        guard msgs.contains(where: { $0.kind != .human && $0.kind != .comment }) else { return }
        var transcript = msgs.map { ($0.kind == .human || $0.kind == .comment ? "ПОЛЬЗОВАТЕЛЬ: " : "АГЕНТ (\($0.engine.isEmpty ? $0.role : $0.engine)): ") + $0.text }.joined(separator: "\n\n")
        if let prev = t.mainReport { transcript = "ПРОШЛЫЙ ОТЧЁТ ЭТОГО ЧАТА (включи его факты в новый):\n\(prev)\n\nПЕРЕПИСКА ПОСЛЕ НЕГО:\n\n" + transcript }
        let engine = t.stageModels?["chat"].flatMap { String($0.split(separator: ":").first ?? "") } ?? ""
        let title = chatTitle(t, "")
        append(id, FeedEvent(kind: .system, text: "Чат «\(title)» закрыт — пишу отчёт в задачу"))
        Task {
            guard let report = await Self.chatReportQueued(title: title, transcript: transcript) else {
                append(id, FeedEvent(kind: .system, text: "Чат «\(title)» закрыт: отчёт не получился — переписка осталась в задаче")); return
            }
            update(id) { $0.mainReport = report }
            append(id, FeedEvent(kind: .chat, role: "chat-report", engine: engine, text: report))
            CaseFile.write(store: self, taskId: id)
        }
    }

    /// Отчёты пишутся не больше трёх одновременно — при «закрыть все» их могут быть десятки.
    nonisolated static let reportQueue: OperationQueue = { let q = OperationQueue(); q.maxConcurrentOperationCount = 3; return q }()
    nonisolated static func chatReportQueued(title: String, transcript: String) async -> String? {
        await withCheckedContinuation { c in reportQueue.addOperation { c.resume(returning: chatReport(title: title, transcript: transcript)) } }
    }

    /// Вернуть закрытый чат: агент стартует заново, но получает дело задачи и отчёт этого чата.
    func reopenThread(_ id: Int, _ th: String) {
        update(id) { t in if let i = t.threads?.firstIndex(where: { $0.id == th }) { t.threads![i].closedAt = nil } }
    }

    /// Что было открыто в задаче в последний раз (вкладка чата и «Задача»/«Чаты») — при возврате в задачу открываю то же.
    /// Хранится между запусками.
    func lastView(_ id: Int) -> (thread: String, page: Bool)? {
        guard let v = (UserDefaults.standard.dictionary(forKey: "pult.lastView") as? [String: String])?[String(id)] else { return nil }
        let p = v.split(separator: "|", omittingEmptySubsequences: false)
        return (String(p.first ?? ""), p.count > 1 && p[1] == "1")
    }
    func rememberView(_ id: Int, thread: String, page: Bool) {
        var d = UserDefaults.standard.dictionary(forKey: "pult.lastView") as? [String: String] ?? [:]
        d[String(id)] = thread + "|" + (page ? "1" : "0")
        UserDefaults.standard.set(d, forKey: "pult.lastView")
    }

    /// Когда каждый чат последний раз получал сообщение — чтобы следующим сообщением дослать, что за это время сделали другие чаты.
    @ObservationIgnored var lastTurnAt: [String: Date] = [:]
    /// Растёт при «Стоп» и закрытии задачи: чат, который ждал worktree, после ожидания видит, что его отменили.
    @ObservationIgnored var stopGen: [Int: Int] = [:]
    /// Ждать, пока worktree задачи поднимется; false — пока ждали, задачу остановили или закрыли.
    func waitForSetup(_ id: Int) async -> Bool {
        let gen = stopGen[id] ?? 0
        repeat {
            while settingUp.contains(id) { try? await Task.sleep(nanoseconds: 300_000_000) }
            restoreWorktreeIfNeeded(id)   // пока ждали, worktree могли удалить — поднимаю из ветки и жду снова
        } while settingUp.contains(id)
        return (stopGen[id] ?? 0) == gen && task(id).map { $0.archivedAt == nil } ?? false
    }

    nonisolated static func chatReport(title: String, transcript: String) -> String? {
        let body = transcript.count > 60000 ? "…(начало переписки обрезано)…\n" + String(transcript.suffix(60000)) : transcript
        let r = shell(["claude", "-p", "--model", "sonnet", "--setting-sources", "", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}",
                       "--tools", "", "--system-prompt",
                       "Ты пишешь отчёт закрытого рабочего чата для дела задачи. Его прочитают пользователь и другие агенты, которые продолжат работу без этой переписки. По-русски, коротко, только факты из переписки, без вступлений. Разделы (пустые пропускай): **Сделано** — что изменено и проверено; **Решения** — что выбрали и почему; **Файлы и коммиты** — пути, ветки, PR; **Не доделано / открытые вопросы**; **Важно знать** — грабли, договорённости, что не трогать. Не выдумывай: чего нет в переписке — не пиши.",
                       "Чат «\(title)»:\n\n\(body)"])
        guard r.code == 0 else { return nil }
        let t = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }


    /// Остановить ответ одного дополнительного чата, не трогая остальные.
    func stopThread(_ id: Int, _ th: String) {
        let k = Self.tkey(id, th)
        threadChats[k]?.close(); threadChats[k] = nil
        councils[k]?.forEach { $0.close() }; councils[k] = nil
        threadStreaming[k] = nil; threadActivity[k] = nil
        append(id, FeedEvent(kind: .system, text: "Остановлено вручную", thread: th))
        settleChatStatus(id)
    }

    func renameThread(_ id: Int, _ th: String, _ title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        update(id) { t in
            if th.isEmpty { t.mainTitle = title; return }
            if let i = t.threads?.firstIndex(where: { $0.id == th }) { t.threads![i].title = title }
        }
    }

    /// Чат-задача «работает», пока отвечает хоть один из её чатов.
    func chatBusy(_ id: Int) -> Bool {
        activeKeys.contains("\(id)") || streaming[id] != nil || activeKeys.contains { $0.hasPrefix("\(id)#") }
    }
    func settleChatStatus(_ id: Int) {
        guard let t = task(id), t.status == .running, template(t.templateId)?.stages.isEmpty ?? false, !chatBusy(id) else { return }
        update(id) { $0.status = .idle }
    }

    private func chatThread(_ id: Int, _ th: String, text: String, engine: Engine, model: String, images: [URL] = []) {
        guard let t = task(id) else { return }
        let k = Self.tkey(id, th)
        append(id, FeedEvent(kind: .human, role: "me", text: text, thread: th, images: images.isEmpty ? nil : images.map(\.path)))
        update(id) { t in
            if t.status == .idle { t.status = .running }
            if let i = t.threads?.firstIndex(where: { $0.id == th }) { t.threads![i].engine = engine.rawValue; t.threads![i].model = model }
        }
        threadActivity[k] = (settingUp.contains(id) ? "Готовлю worktree: env-файлы и пакеты" : "Запускаю \(engine.title)", Date())
        let title = t.threads?.first { $0.id == th }?.title ?? th
        Task { @MainActor in
            do {
                var s = threadChats[k]
                var first = false
                guard await waitForSetup(id) else { threadActivity[k] = nil; settleChatStatus(id); return }
                let cwd = task(id).map { $0.worktree.isEmpty ? (project($0.projectId)?.path ?? Paths.home) : $0.worktree } ?? Paths.home
                if s == nil || s?.engine != engine {
                    s?.close()
                    threadActivity[k] = ("Запускаю \(engine.title)", threadActivity[k]?.since ?? Date())
                    let ns = AgentSession(engine: engine, model: model, roleId: "chat", cwd: cwd, env: taskEnv(id))
                    try await ns.open(cwd: cwd)
                    threadChats[k] = ns
                    s = ns
                    first = true
                    registerLive(ns, taskId: id, roleName: title)
                } else if s?.model != model {
                    try? await s?.setModel(model)
                }
                guard let session = s else { return }
                session.onChunk = { [weak self] c in Task { @MainActor in
                    guard let self else { return }
                    var cur = self.threadStreaming[k] ?? ""
                    if cur.hasSuffix("\u{1}") { cur.removeLast(); if !cur.isEmpty { cur += "\n\n" } }
                    self.threadStreaming[k] = cur + c
                    if let a = self.threadActivity[k], a.text != "Пишет ответ" { self.threadActivity[k] = ("Пишет ответ", a.since) }
                } }
                session.onTool = { [weak self] tool in Task { @MainActor in
                    guard let self else { return }
                    self.append(id, FeedEvent(kind: .tool, role: "chat", text: tool, thread: th))
                    if let a = self.threadActivity[k] { self.threadActivity[k] = (tool, a.since) }
                    if let cur = self.threadStreaming[k], !cur.isEmpty, !cur.hasSuffix("\u{1}") { self.threadStreaming[k] = cur + "\u{1}" }
                } }
                if let a = threadActivity[k] { threadActivity[k] = ("Думает", a.since) }
                let since = lastTurnAt[k]
                lastTurnAt[k] = Date()
                CaseFile.write(store: self, taskId: id)
                let prompt = first
                    ? CaseFile.context(store: self, taskId: id, forRole: "chat")
                      + "\n\n---\nТы — «\(title)», отдельный чат в этой задаче. Параллельно в том же worktree и на той же ветке могут работать другие чаты (их сообщения — в ленте выше). Не откатывай и не переписывай чужие изменения, перед правками сверяйся с git status.\n\nСообщение человека:\n" + text
                    : CaseFile.updates(store: self, taskId: id, since: since, thread: th) + text
                let reply = try await session.prompt(prompt, images: images)
                threadStreaming[k] = nil
                threadActivity[k] = nil
                append(id, FeedEvent(kind: .chat, role: "chat", engine: engine.rawValue, model: session.model, text: Self.cleanAgentText(reply), usage: session.lastUsage, thread: th))
                if first { autoTitle(id, thread: th) }
                settleChatStatus(id)
                CaseFile.write(store: self, taskId: id)
            } catch {
                threadStreaming[k] = nil
                threadActivity[k] = nil
                append(id, FeedEvent(kind: .error, text: "\(title): \(error.localizedDescription)", thread: th))
                settleChatStatus(id)
            }
        }
    }
    @ObservationIgnored private var inboxTimer: Timer?

    init() {
        load()
        templates = Catalog.loadTemplates()
        // задачи, которые шли при закрытии Пульта, — на паузу: процессов больше нет
        var cutChats: [Int] = []
        for i in tasks.indices where tasks[i].status == .running && !tasks[i].isExternal {
            if template(tasks[i].templateId)?.stages.isEmpty ?? false { tasks[i].status = .idle; cutChats.append(tasks[i].id); continue }   // чат
            tasks[i].status = .waiting
            tasks[i].waitReason = .stopped
            tasks[i].waitText = "Пульт был закрыт во время работы. Продолжить?"
        }
        save()
        for id in cutChats {
            append(id, FeedEvent(kind: .error, text: "Ответ оборвался: Пульт закрылся посреди хода модели. Что она успела изменить, осталось в worktree — напиши «продолжай», и она продолжит с этого места."))
        }
        monitor.attribution = { [weak self] in
            guard let self else { return [] }
            return self.tasks.filter { t in t.archivedAt == nil || self.liveAgents.contains(where: { $0.taskId == t.id }) }.compactMap { t in
                let roots = self.liveAgents.filter { $0.taskId == t.id }.map(\.pid) + (self.signals.servers[t.id] ?? []).map(\.pid)
                let wt = t.worktree.isEmpty || t.worktree == self.project(t.projectId)?.path ? "" : t.worktree
                return roots.isEmpty && wt.isEmpty ? nil : TaskRoots(taskId: t.id, roots: roots, worktree: wt)
            }
        }
        monitor.start()
        if !PerfHarness.on { signals.start(self) }
        // сайдбару — время и «чьё» последнее событие каждой задачи, по хвостам файлов, не читая ленты целиком
        Task { await scanStamps() }
        // ленты задач, которые скорее всего откроют (открытые и свежие), — заранее в фоне: клик по задаче без ожидания
        let warm = tasks.filter { $0.archivedAt == nil && ($0.status != .done || $0.updatedAt > Date().addingTimeInterval(-3 * 86400)) }
            .sorted { $0.updatedAt > $1.updatedAt }.prefix(40).map(\.id)
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)   // после первого кадра и разбора хвостов
            await preloadFeeds(Array(warm))
            refreshStats()
        }
        // чаты, названные ссылкой (первая строка сообщения), — придумать нормальное название один раз;
        // ленты для этого читаются в фоне, а не на главном потоке при запуске
        if !PerfHarness.on {
            let candidates = tasks.filter { $0.archivedAt == nil && $0.linear == nil && !$0.isExternal }.map(\.id)
            Task {
                await preloadFeeds(candidates, warmText: false)
                for id in candidates {
                    guard let t = task(id), t.linear == nil else { continue }
                    let firstMsg = feed(t.id).first { $0.kind == .human && $0.thread == nil }?.text ?? ""
                    if Self.linearIdent(in: t.title + "\n" + t.body + "\n" + firstMsg) != nil { linkLinear(t.id, from: t.title + "\n" + t.body + "\n" + firstMsg); continue }
                    guard t.customTitle != true, t.autoTitled != true else { continue }
                    if t.title.hasPrefix("http") || (!firstMsg.isEmpty && firstMsg.hasPrefix(t.title)) { autoTitle(t.id) }
                }
            }
        }
        ModelCatalog.probeMissing()
        services.refresh()
        linear.onSynced = { [weak self] in self?.applyLinear() }
        linear.linkedIds = { [weak self] in self?.tasks.compactMap { $0.linear?.id } ?? [] }
        // раньше задачи из Linear заводились сами — убираем незапущенные (задача Пульта = начатая разработка)
        tasks.removeAll { $0.status == .idle && $0.linear != nil && $0.worktree.isEmpty }
        if !PerfHarness.on { linear.start() }
        requests.onChanged = { [weak self] jobs in self?.applyRequests(jobs) }
        if !PerfHarness.on { requests.start() }
        updateDockBadge()
        launchedExeDate = Self.exeDate()
        inboxTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                if Settings.reloadIfChanged() { self?.settingsChanged() }
                self?.readInbox(); self?.relaunchIfUpdated()
            }
        }
        loadSchedules()
        judgeTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            // тестовые прогоны (--…-test на копии данных) не должны сами звать судью и запускать расписания
            guard !AppStore.isTestRun else { return }
            Task { @MainActor in self?.judgeIdleChats(); self?.checkSchedules() }
        }
        if !AppStore.isTestRun { resumeJudgeQueue() }
        schedule()
        // выход из Пульта — дописать state.json и ленты, не теряя последних четверти секунды:
        // и при обычном закрытии, и при exit() (самоперезапуск, тестовые режимы)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushSave(sync: true); AppStore.io.sync {} }
        }
        Self.live.add(self)
        if !Self.exitHooked {
            Self.exitHooked = true
            atexit {
                guard Thread.isMainThread else { AppStore.io.sync {}; return }
                MainActor.assumeIsolated { for s in AppStore.live.allObjects where s.saveScheduled { s.flushSave(sync: true) } }
                AppStore.io.sync {}
            }
        }
    }
    @ObservationIgnored private var judgeTimer: Timer?
    nonisolated static let isTestRun = CommandLine.arguments.contains { $0.hasSuffix("-test") || $0.hasPrefix("--render-") }

    // замер отклика (Perf.swift): текст идущего ответа и его конец
    func perfStreamText(_ id: Int) -> String { (streaming[id]?.text ?? "").replacingOccurrences(of: "\u{1}", with: "") }
    func perfEndStream(_ id: Int) { streaming[id] = nil }

    // MARK: - Самообновление: бинарник пересобрали — перезапуститься, как только никто не работает

    @ObservationIgnored private var launchedExeDate: Date?
    private static func exeDate() -> Date? {
        guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: exe.path))?[.modificationDate] as? Date
    }

    /// Свежая сборка на диске и ни одна задача не идёт → сохранить, погасить агентов, запустить новую версию.
    /// Чаты потом продолжаются с того же места (session-id в задаче), входящие новая версия разберёт при старте.
    private func relaunchIfUpdated() {
        guard let was = launchedExeDate, let now = Self.exeDate(), now > was.addingTimeInterval(1),
              let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return }
        // пока бинарник ещё пишется (swift build / build-app.sh) — подождать следующий тик
        guard Date().timeIntervalSince(now) > 10 else { return }
        // судья не держит обновление: его очередь (с текущей задачей впереди) сохранится в state.json, оценки пишутся по ходу,
        // новая версия продолжит с того же места — иначе фоновая дооценка на часы откладывала бы перезапуск
        guard !tasks.contains(where: { !$0.isExternal && ($0.status == .running || $0.status == .queue) }), settingUp.isEmpty else { return }
        flushSave(sync: true)
        for a in liveAgents { ProcessTree.killTree(root: a.pid) }
        if let j = judgeSession { ProcessTree.killTree(root: j.pid) }
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let bundle = Bundle.main.bundleURL
        let cmd = bundle.pathExtension == "app"
            ? "sleep 1; open -n \(q(bundle.path))"
            : "sleep 1; cd \(q(FileManager.default.currentDirectoryPath)) && nohup \(q(exe.path)) >/dev/null 2>&1 &"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", cmd]
        guard (try? p.run()) != nil else { return }
        exit(0)
    }

    // MARK: - Persistence

    private func load() {
        guard let d = try? Data(contentsOf: Paths.state) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let s = try? dec.decode(PersistedState.self, from: d) else {
            // не разобрали — не затираем: копия рядом, иначе первый же save() сотрёт все задачи
            let bak = Paths.state.deletingLastPathComponent().appendingPathComponent("state.unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: Paths.state, to: bak)
            lastError = "state.json не прочитан — копия: \(bak.lastPathComponent)"
            return
        }
        projects = s.projects
        tasks = s.tasks
        nextTaskId = s.nextTaskId
        groups = s.groups ?? []
        judgeQueue = s.judgeQueue ?? []
    }

    /// Сохранение state.json: изменения за четверть секунды сливаются в одну запись, кодирование и запись — в фоне
    /// (файл ~0,6 МБ, а save() зовётся на каждое изменение задачи — раньше это было на главном потоке).
    func save() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in MainActor.assumeIsolated { self?.flushSave() } }
    }
    @ObservationIgnored private var saveScheduled = false
    /// Все живые хранилища (в тестовых режимах их бывает несколько) — чтобы дописать их при exit().
    nonisolated(unsafe) private static let live = NSHashTable<AppStore>.weakObjects()
    nonisolated(unsafe) private static var exitHooked = false

    /// Записать state.json сейчас. sync — дождаться записи (перед выходом из приложения).
    func flushSave(sync: Bool = false) {
        saveScheduled = false
        let s = PersistedState(projects: projects, tasks: tasks, nextTaskId: nextTaskId, groups: groups,
                                   judgeQueue: (judgingNow.map { [$0] } ?? []) + judgeQueue.filter { $0 != judgingNow })
        let url = Paths.state
        let work = {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            enc.outputFormatting = [.prettyPrinted]
            if let d = try? enc.encode(s) { try? d.write(to: url, options: .atomic) }
        }
        if sync { Self.io.sync(execute: work) } else { Self.io.async(execute: work) }
    }

    /// Очередь записи на диск: state.json и ленты. Последовательная — порядок записей сохраняется.
    nonisolated static let io = DispatchQueue(label: "pult.io", qos: .utility)

    // MARK: - Lookups

    func project(_ id: UUID) -> Project? { projects.first { $0.id == id } }
    func template(_ id: String) -> FlowTemplate? { templates.first { $0.id == id } }
    func taskIndex(_ id: Int) -> Int? { tasks.firstIndex { $0.id == id } }
    func task(_ id: Int) -> TaskItem? { tasks.first { $0.id == id } }

    func roles(for task: TaskItem) -> [String: AgentRole] {
        Catalog.roles(projectPath: project(task.projectId)?.path)
    }

    func feed(_ taskId: Int) -> [FeedEvent] { feedBox(taskId).events }

    /// Лента, если уже в памяти; нет — nil (вью перерисуется, когда её дочитают в фоне). Для мест, которые не должны читать диск в body.
    func feedIfLoaded(_ taskId: Int) -> [FeedEvent]? {
        let b = peekFeedBox(taskId)
        return b.loaded ? b.events : nil
    }

    /// Лента задачи без чтения с диска: экран смотрит loaded и, если её ещё нет, грузит в фоне (preloadFeeds).
    func peekFeedBox(_ taskId: Int) -> FeedBox {
        if let b = feedBoxes[taskId] { return b }
        let b = FeedBox()
        feedBoxes[taskId] = b
        return b
    }

    /// Лента задачи как наблюдаемый объект; при первом обращении читается с диска.
    func feedBox(_ taskId: Int) -> FeedBox {
        if let b = feedBoxes[taskId], b.loaded { return b }
        let b = feedBoxes[taskId] ?? FeedBox()
        feedBoxes[taskId] = b
        b.events = Self.readFeed(Paths.events(taskId))
        b.loaded = true
        return b
    }

    nonisolated static func readFeed(_ url: URL) -> [FeedEvent] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var out: [FeedEvent] = []
        out.reserveCapacity(data.count / 400)
        for line in data.split(separator: 0x0A) where !line.isEmpty {
            if let e = try? dec.decode(FeedEvent.self, from: Data(line)) { out.append(e) }
        }
        return out
    }

    /// Ленты задач — в фоне, пока их никто не открыл (поиск названий при запуске и т.п.).
    /// Вход в задачу: последний открытый в ней чат (и «Задача»/«Чаты», как было). Впервые — флоу «Команда» открывает
    /// вкладку обсуждения; все чаты закрыты или открыл с доски — страница «Задача».
    func startView(_ id: Int) -> (thread: String, page: Bool) {
        guard let t = task(id) else { return ("", false) }
        let last = lastView(id)
        let th = last?.thread ?? ""
        var thread = th.isEmpty || t.threads?.contains(where: { $0.id == th }) == true ? th : ""
        if last == nil, let team = teamThread(t) { thread = team }
        return (thread, openAsPage || FeedRow.allClosed(t) || (last?.page ?? false))
    }

    /// Флоу «Команда»: работа идёт во вкладке обсуждения.
    func teamThread(_ t: TaskItem) -> String? {
        guard template(t.templateId)?.lead != nil else { return nil }
        return t.threads?.first { $0.council == true }?.id
    }

    /// warmText — заодно разобрать разметку последних ответов (их первыми раскладывает открытая задача); для фонового
    /// чтения всех лент (автоназвания) не нужно.
    func preloadFeeds(_ ids: [Int], warmText: Bool = true) async {
        let todo = ids.filter { feedBoxes[$0]?.loaded != true }
        guard !todo.isEmpty else { return }
        let urls = todo.map { ($0, Paths.events($0)) }
        let loaded = await Blocking.run { () -> [(Int, [FeedEvent])] in
            var out = [(Int, [FeedEvent])](repeating: (0, []), count: urls.count)
            DispatchQueue.concurrentPerform(iterations: urls.count) { i in
                let events = AppStore.readFeed(urls[i].1)
                if warmText && RichText.on {
                    for e in events.suffix(400).filter({ $0.kind == .chat || $0.kind == .agent }).suffix(12) {
                        MarkdownText.warm(AgentMessage.shown(AppStore.cleanAgentText(e.text)))
                    }
                }
                out[i] = (urls[i].0, events)
            }
            return out
        }
        for (id, events) in loaded where feedBoxes[id]?.loaded != true {   // пока читали, ленту могли открыть — она уже свежее
            let b = feedBoxes[id] ?? FeedBox()
            b.events = events
            b.loaded = true
            feedBoxes[id] = b
        }
    }

    /// Последнее значимое событие каждой задачи и время последнего события — по хвостам файлов, в фоне при запуске.
    private func scanStamps() async {
        let urls = tasks.map { ($0.id, Paths.events($0.id)) }
        let res = await Blocking.run { () -> [(Int, ActivityStamp?, Date?)] in
            var out = [(Int, ActivityStamp?, Date?)](repeating: (0, nil, nil), count: urls.count)
            DispatchQueue.concurrentPerform(iterations: urls.count) { i in
                let (stamp, last) = AppStore.tailStamp(urls[i].1)
                out[i] = (urls[i].0, stamp, last)
            }
            return out
        }
        var st = stamps
        for (id, stamp, last) in res {
            if st[id] == nil, let stamp { st[id] = stamp }
            if lastEventAt[id] == nil, let last { lastEventAt[id] = last }
        }
        stamps = st
    }

    /// С конца файла: последнее событие любого вида и последнее значимое (как lastActivity).
    nonisolated static func tailStamp(_ url: URL) -> (ActivityStamp?, Date?) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return (nil, nil) }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var window: UInt64 = 64 * 1024
        while true {
            let start = size > window ? size - window : 0
            try? h.seek(toOffset: start)
            let data = h.readDataToEndOfFile()
            var lines = data.split(separator: 0x0A)
            if start > 0, !lines.isEmpty { lines.removeFirst() }   // первая строка окна может быть обрезана
            var last: Date?
            for line in lines.reversed() {
                guard let e = try? dec.decode(FeedEvent.self, from: Data(line)) else { continue }
                if last == nil { last = e.ts }
                if e.kind != .tool && !isHousekeeping(e) { return (ActivityStamp(e), last) }
            }
            if start == 0 { return (nil, last) }
            window *= 4
        }
    }

    // MARK: - Projects

    func addProject(path: String) {
        let name = (path as NSString).lastPathComponent
        guard !projects.contains(where: { $0.path == path }) else { return }
        projects.append(Project(name: name, path: path, colorIndex: projects.count % Palette.projects.count))
        save()
    }

    /// Чаты без проекта — в «Загрузках»: там лежит то, с чем обычно приходишь (скачанный файл, выгрузка, скрин).
    /// Это обычный проект без git (модель работает прямо в папке, без worktree и ветки); заводится при первом таком чате.
    static let looseName = "Без проекта"
    nonisolated static var loosePath: String { Paths.home + "/Downloads" }

    var looseProject: Project? { projects.first { $0.path == Self.loosePath } }

    func looseProjectId() -> UUID {
        if let p = looseProject { return p.id }
        let p = Project(name: Self.looseName, path: Self.loosePath, colorIndex: projects.count % Palette.projects.count, defaultTemplate: "chat")
        projects.append(p)
        save()
        return p.id
    }

    // MARK: - Папки проектов и порядок (сайдбар, перетаскивание)

    var groups: [String] = []

    func addGroup(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !groups.contains(n) else { return }
        groups.append(n)
        save()
    }

    func renameGroup(_ old: String, to new: String) {
        let n = new.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != old, !groups.contains(n), let i = groups.firstIndex(of: old) else { return }
        groups[i] = n
        for j in projects.indices where projects[j].group == old { projects[j].group = n }
        save()
    }

    /// Папка удаляется, проекты из неё остаются — без папки.
    func removeGroup(_ name: String) {
        groups.removeAll { $0 == name }
        for j in projects.indices where projects[j].group == name { projects[j].group = nil }
        save()
    }

    func moveGroup(_ name: String, before other: String?) {
        guard let from = groups.firstIndex(of: name) else { return }
        groups.remove(at: from)
        let to = other.flatMap { groups.firstIndex(of: $0) } ?? groups.count
        groups.insert(name, at: to)
        save()
    }

    /// Перенести проект в папку (nil — без папки) и поставить перед `before` (или в конец).
    func moveProject(_ id: UUID, toGroup group: String?, before: UUID? = nil) {
        guard let from = projects.firstIndex(where: { $0.id == id }), id != before else { return }
        var p = projects.remove(at: from)
        p.group = group
        if let g = group, !groups.contains(g) { groups.append(g) }
        let to = before.flatMap { b in projects.firstIndex { $0.id == b } } ?? projects.count
        projects.insert(p, at: to)
        save()
    }

    func removeProject(_ p: Project) {
        projects.removeAll { $0.id == p.id }
        save()
    }

    /// Команды проектов от `pult project …` (агент-настройщик и скрипты): добавить, изменить, убрать. Ответ — "ok …" или "ошибка: …".
    func projectCommand(_ action: String, _ o: [String: Any]) -> String {
        let key = (o["project"] as? String ?? o["path"] as? String ?? "").expandingTilde
        func find() -> Int? { projects.firstIndex { $0.name == key || $0.path == key } }
        func str(_ k: String) -> String? { (o[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        switch action {
        case "project-add":
            var isDir: ObjCBool = false
            let path = (key as NSString).standardizingPath
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return "ошибка: нет папки \(path)" }
            if projects.contains(where: { $0.path == path }) { return "ok: уже есть" }
            var p = Project(name: str("name") ?? (path as NSString).lastPathComponent, path: path, colorIndex: projects.count % Palette.projects.count)
            if let g = str("group") { p.group = g; if !groups.contains(g) { groups.append(g) } }
            if let l = str("linear") { p.linearTeam = l }
            if let t = str("template"), template(t) != nil { p.defaultTemplate = t }
            projects.append(p)
            save()
            return "ok: добавлен \(p.name)"
        case "project-set":
            guard let i = find() else { return "ошибка: нет проекта \(key)" }
            if let n = str("name") { projects[i].name = n }
            if let g = o["group"] as? String { projects[i].group = g.isEmpty ? nil : g; if !g.isEmpty, !groups.contains(g) { groups.append(g) } }
            if let l = o["linear"] as? String { projects[i].linearTeam = l.isEmpty ? nil : l }
            if let t = str("template"), template(t) != nil { projects[i].defaultTemplate = t }
            if let m = o["max_agents"] as? Int { projects[i].maxAgents = max(1, m) }
            save()
            return "ok"
        case "project-remove":
            guard let i = find() else { return "ошибка: нет проекта \(key)" }
            let p = projects[i]
            if tasks.contains(where: { $0.projectId == p.id && $0.archivedAt == nil }) { return "ошибка: у проекта есть задачи — убери его в Пульте вручную" }
            removeProject(p)
            return "ok"
        default:
            return "ошибка: неизвестная команда \(action)"
        }
    }

    // MARK: - Linear (только чтение): каждое issue — локальная задача Пульта

    func project(forTeam key: String) -> Project? { projects.first { $0.linearTeams.contains(key) } }

    /// Подбор флоу (§6.3): мелкое (оценка ≤ 1) → быстрый цикл, иначе — флоу проекта по умолчанию.
    func suggestedTemplate(estimate: Double?, projectId: UUID) -> String {
        if let e = estimate, e > 0, e <= 1, template("quick") != nil { return "quick" }
        return project(projectId)?.defaultTemplate ?? "feature"
    }

    /// Задачи из Linear, чьи команды не связаны ни с одним проектом, — показываем счётчик в «Фоновых службах».
    var unmappedLinear = 0

    /// Повторить Linear в задачах Пульта, привязанных к issue: название, статус, описание, метки — всё из Linear.
    /// Задачи Пульта из Linear не создаются сами — только когда я начинаю разработку («Новая задача»).
    private func applyLinear() {
        let all = Dictionary((linear.issues + linear.linked).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var changed = false
        for i in tasks.indices {
            guard let old = tasks[i].linear, let issue = all[old.id] else { continue }
            let ref = issue.ref
            let title = tasks[i].customTitle == true || tasks[i].request != nil ? tasks[i].title : "\(issue.identifier) \(issue.title)"
            guard old != ref || tasks[i].title != title else { continue }
            tasks[i].linear = ref
            tasks[i].title = title
            changed = true
            if old.stateName != ref.stateName {
                append(tasks[i].id, FeedEvent(kind: .system, text: "Linear: \(old.stateName) → \(ref.stateName)"))
            }
            if old.description != ref.description {
                append(tasks[i].id, FeedEvent(kind: .system, text: "Linear: описание задачи обновилось"))
            }
        }
        unmappedLinear = Set(linear.issues.filter { project(forTeam: $0.teamKey) == nil && !$0.isClosed }.map(\.id)).count
        if changed { save() }
    }

    /// Ключ задачи Linear из ссылки вида linear.app/<ws>/issue/ENG-1670/… (просто «ENG-1670» в тексте не беру — это может быть отсылка к другой задаче).
    nonisolated static func linearIdent(in text: String) -> String? {
        guard let r = text.range(of: #"linear\.app/[^/\s]+/issue/[A-Za-z]{2,10}-\d+"#, options: .regularExpression) else { return nil }
        return text[r].split(separator: "/").last.map { $0.uppercased() }
    }

    /// Задача Пульта начата со ссылки на Linear (в названии, описании или первом сообщении) — привязываю к этой задаче Linear:
    /// название «ENG-1670 …», статус и описание дальше повторяются из Linear. В Linear ничего не пишу.
    func linkLinear(_ id: Int, from text: String) {
        guard let t = task(id), t.linear == nil, !t.isExternal else { return }
        var ident = Self.linearIdent(in: text)
        // название уже начинается с ключа известной команды: «ENG-1670 …»
        if ident == nil, let r = t.title.range(of: #"^[A-Z]{2,10}-\d+(?=\s|$)"#, options: .regularExpression),
           linear.teams.contains(where: { t.title.hasPrefix($0.key + "-") }) { ident = String(t.title[r]) }
        guard let ident else { return }
        Task {
            guard let issue = try? await linear.search(ident, teamKeys: []).first, issue.identifier == ident,
                  let cur = task(id), cur.linear == nil else { return }
            update(id) { t in
                t.linear = issue.ref
                if t.customTitle != true && t.request == nil { t.title = "\(issue.identifier) \(issue.title)" }
            }
            append(id, FeedEvent(kind: .system, text: "Привязал к Linear: \(issue.identifier) · \(issue.state.name)"))
            CaseFile.write(store: self, taskId: id)
        }
    }

    func task(forIssue id: String) -> TaskItem? {
        tasks.filter { $0.linear?.id == id }.max { $0.id < $1.id }
    }

    /// Предложения для «Новой задачи»: мои открытые задачи из Linear, по которым ещё нет задачи Пульта.
    func suggestedIssues(projectId: UUID?) -> [LinearIssue] {
        let teams = projectId.flatMap { project($0)?.linearTeams }
        return linear.issues.filter { i in
            !i.isClosed && task(forIssue: i.id) == nil && (teams == nil || teams!.isEmpty || teams!.contains(i.teamKey))
        }.sorted { a, b in
            if a.state.rank != b.state.rank { return a.state.rank > b.state.rank }   // «в работе» выше бэклога
            return (a.priority == 0 ? 9 : a.priority) < (b.priority == 0 ? 9 : b.priority)
        }
    }

    static func linearBody(_ r: LinearRef) -> String {
        """
        Linear: \(r.identifier) — \(r.url)
        Статус в Linear: \(r.stateName)\(r.priority == 0 ? "" : " · приоритет \(r.priorityLabel)")\(r.labels.isEmpty ? "" : " · метки: " + r.labels.map(\.name).joined(separator: ", "))

        \(r.description.isEmpty ? "(описания в Linear нет)" : r.description)

        Важно: в Linear ничего не пиши и статусы не меняй — Пульт только читает Linear.
        """
    }

    /// После перепривязки команд — пересобрать задачи из Linear.
    func linkLinearTeam(_ key: String, to projectId: UUID?) {
        for i in projects.indices {
            var keys = projects[i].linearTeams.filter { $0 != key }
            if projects[i].id == projectId { keys.append(key) }
            projects[i].linearTeam = keys.isEmpty ? nil : keys.joined(separator: ",")
        }
        save()
        applyLinear()
    }

    // MARK: - Запросы ко мне (внешний слушатель, см. Requests.swift): ревью PR, ревью анализа, вопросы

    /// Первый разбор при запуске Пульта — без уведомлений, чтобы не сыпать пачкой.
    @ObservationIgnored private var quiet = true

    private func applyRequests(_ jobs: [RequestRef]) {
        defer { quiet = false }
        // проект запросов — тот, чей репозиторий ревьюит слушатель (review.py → REPO)
        let repoPath = RequestsSync.watcherConfig().repoPath
        guard let p = projects.first(where: { $0.path == repoPath }) else { return }
        let fresh = Date().addingTimeInterval(-7 * 86400)
        for var r in jobs {
            if let i = tasks.firstIndex(where: { $0.request?.key == r.key }) {
                let old = tasks[i].request!
                r.createdAt = old.createdAt
                guard old != r else { continue }
                tasks[i].request = r
                let id = tasks[i].id
                if old.verdict != r.verdict, let v = r.verdict {
                    append(id, FeedEvent(kind: .system, text: v == "approved" ? "Ревью готово — автоапрув ✅" : "Ревью готово — автоапрува нет, реши, что идёт в PR"))
                }
                if old.prState != r.prState, let st = r.prState, st != "OPEN" {
                    append(id, FeedEvent(kind: .system, text: st == "MERGED" ? "PR смёржен" : "PR закрыт"))
                }
                // isExternal = «ещё без worktree»; пока worktree поднимается в фоне, задача уже взята агентами
                if tasks[i].isExternal && tasks[i].status != .done && !settingUp.contains(id) { applyRequestStatus(id, r) }
            } else {
                let id = nextTaskId
                nextTaskId += 1
                let tpl = r.kind == "review-pr" ? "review-pr" : (r.kind == "analysis" ? "analysis" : "question")
                var t = TaskItem(id: id, projectId: p.id, title: "\(r.kindTitle) · \(r.summary)",
                                 body: "Запрос от \(r.author) в \(r.where_): \(r.summary)\nSlack: \(r.slackUrl)" + (r.prUrl.map { "\nPR: \($0)" } ?? ""),
                                 templateId: template(tpl) != nil ? tpl : p.defaultTemplate)
                t.source = "slack"
                t.request = r
                t.createdAt = r.createdAt
                let old = r.createdAt < fresh
                t.seenAt = old ? Date() : nil
                t.status = old ? .done : .running
                tasks.append(t)
                append(id, FeedEvent(ts: r.createdAt, kind: .system, text: "\(r.author) в \(r.where_): \(r.summary)\n\(r.slackUrl)"))
                if !old { applyRequestStatus(id, r, notifyNew: true) }
            }
        }
        save()
    }

    /// Статус запроса, пока агенты Пульта его не взяли (автозапуск выключен): ревью — по вердикту и PR, анализ/вопрос — ждут меня.
    private func applyRequestStatus(_ id: Int, _ r: RequestRef, notifyNew: Bool = false) {
        update(id) { t in
            switch (r.kind, r.verdict, r.prState) {
            case ("review-pr", _, "MERGED"), ("review-pr", _, "CLOSED"), ("review-pr", "approved", _):
                t.status = .done; t.waitReason = nil
                t.waitText = r.verdict == "approved" ? "Апрувнуто автоматически" : "PR \(r.prState == "MERGED" ? "смёржен" : "закрыт")"
            case ("review-pr", "not-approved", _):
                t.status = .waiting; t.waitReason = .external
                t.waitText = "Ревью готово, автоапрува нет — посмотри замечания в чате задачи и реши, что идёт в PR."
            case ("review-pr", _, _):
                t.status = .waiting; t.waitReason = .external; t.waitText = "Нужно ревью PR — «Взять агентами Пульта», чтобы запустить ревью"
            case ("analysis", _, _):
                t.status = .waiting; t.waitReason = .external
                t.waitText = "\(r.author) просит посмотреть анализ\(r.issue.map { " \($0)" } ?? ""): \(r.summary)."
            default:
                t.status = .waiting; t.waitReason = .external
                t.waitText = "\(r.author) спрашивает: \(r.summary)"
            }
        }
        if notifyNew, let t = task(id), t.status != .waiting {
            notify(t, "Новый запрос: \(r.kindTitle)")
        }
        if notifyNew, UserDefaults.standard.object(forKey: "pult.requests.autoRun") as? Bool ?? true {
            runRequestAnalysis(id)
        }
    }

    /// Разобрать запрос агентом Пульта: чат в worktree проекта с промптом слушателя (тред, задача Linear, формат отчёта)
    /// и твоей памятью. Только чтение — в Slack, Linear, GitHub ничего не уходит.
    func runRequestAnalysis(_ id: Int) {
        guard let t = task(id), let r = t.request, !settingUp.contains(id), !chatBusy(id) else { return }   // уже разбирается
        if r.kind == "review-pr", let pr = r.pr { runRequestReview(id, pr: pr); return }
        let prompt = RequestsSync.analysisPrompt(key: r.key) ?? """
        Разбери запрос за пользователя (только чтение, ничего не отправляй): \(r.author) в \(r.where_): \(r.summary)
        Задача: \(r.issue ?? "ищи в треде"). Тред: \(r.slackUrl)
        Ответ: *Что происходит в задаче*, *Что проверили*, *Ошибки и что добавить*, *Мелочи* — по-русски, коротко.
        """
        launch(id, templateId: "chat")
        let what = r.kind == "question" ? "вопрос" : "анализ"
        chat(id, text: prompt, engine: .claude, model: "",
             display: "Разбери \(what)\(r.issue.map { " " + $0 } ?? ""): \(r.summary)\n\(r.author) · \(r.where_) · \(r.slackUrl)\n(запущено автоматически по запросу слушателя, промпт — ANALYZE_PROMPT.md слушателя)")
    }

    /// Ревью PR агентом Пульта: промпт со свежим тредом даёт сам слушатель (`review.py prompt N`), иначе — общий промпт ниже.
    /// Агент пишет `.review-verdict.json` в корень worktree — по нему слушатель может решить про автоапрув.
    private func runRequestReview(_ id: Int, pr: String) {
        let script = RequestsSync.dir + "/review.py"
        Task {
            let r = await Blocking.run { shell(["/usr/bin/python3", script, "prompt", pr]) }
            let out = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = r.code == 0 && !out.isEmpty ? out : """
            Ревью PR #\(pr). Сначала: `git fetch -q origin main && git fetch -q origin pull/\(pr)/head && git checkout -q --detach FETCH_HEAD`.
            Ничего не публикуй в GitHub/Slack и не меняй код. Пронумерованный список замечаний (файл:строка, суть, текст комментария).
            В конце запиши `.review-verdict.json` в корень worktree: {"head", "critical", "important", "suggestions", "critical_items", "minor_items"}.
            """
            launch(id, templateId: "chat")
            chat(id, text: prompt, engine: .claude, model: "",
                 display: "Ревью PR #\(pr)\n(запущено автоматически по запросу слушателя)")
        }
    }

    /// «Разобрано» — запрос закрыт мной (в Пульте; в Slack/Linear ничего не уходит).
    func resolve(_ id: Int) {
        update(id) { $0.status = .done; $0.waitReason = nil; $0.waitText = "Разобрано" }
        append(id, FeedEvent(kind: .system, text: "Разобрано"))
    }

    // MARK: - Расход: что потратили агенты (по данным движков)

    @ObservationIgnored let judgeMemo = KeyedMemo<Int, [JudgeStep]>()
    /// Сводки по всем задачам (Stats.swift) — считаются в фоне.
    let stats = WorkspaceStats()
    @ObservationIgnored var statsScheduled = false
    /// Лента, если уже загружена, — без чтения с диска.
    func loadedFeed(_ id: Int) -> [FeedEvent]? { feedBoxes[id].flatMap { $0.loaded ? $0.events : nil } }
    @ObservationIgnored private let usageMemo = KeyedMemo<Int, [UsageRow]>()

    struct UsageRow: Identifiable, Equatable { var id: String { key }; let key: String; let engine: String; let model: String; let role: String; var turns: Int; var usage: TurnUsage }

    /// Расход по задаче или по всем задачам с даты: по движку · модели · роли.
    /// По одной задаче — помню, пока лента не изменилась (правая панель задачи зовёт это на каждую перерисовку).
    func usageRows(taskId: Int? = nil, since: Date? = nil) -> [UsageRow] {
        if let taskId, since == nil {
            let f = feed(taskId)
            return usageMemo.get(taskId, stamp: "\(f.count)|\(f.last?.id.uuidString ?? "")") { computeUsageRows(taskId: taskId, since: nil) }
        }
        return computeUsageRows(taskId: taskId, since: since)
    }

    private func computeUsageRows(taskId: Int?, since: Date?) -> [UsageRow] {
        var m: [String: UsageRow] = [:]
        for t in tasks where taskId == nil || t.id == taskId {
            for e in feed(t.id) {
                guard let u = e.usage, since.map({ e.ts >= $0 }) ?? true else { continue }
                let key = "\(e.engine)|\(e.model)|\(e.role)"
                var r = m[key] ?? UsageRow(key: key, engine: e.engine, model: e.model, role: e.role, turns: 0, usage: TurnUsage())
                r.turns += 1
                r.usage = r.usage + u
                m[key] = r
            }
        }
        return m.values.sorted { $0.usage.total > $1.usage.total }
    }

    func setStageModel(_ taskId: Int, stage: String, _ value: String?) {
        update(taskId) {
            var m = $0.stageModels ?? [:]
            m[stage] = value
            $0.stageModels = m.isEmpty ? nil : m
        }
    }

    // MARK: - Входящие: непрочитанное и уведомления

    /// Последнее событие задачи для сайдбара (время, «непрочитано»). Служебное — закрытие чатов и их отчёты — не считается:
    /// иначе «закрыть все чаты» делает все задачи свежими и непрочитанными разом.
    func lastActivity(_ id: Int) -> ActivityStamp? { stamps[id] }
    /// Время последнего события задачи любого вида (без чтения ленты, если она ещё не загружена).
    func lastEventTime(_ id: Int) -> Date? { lastEventAt[id] ?? feedBoxes[id]?.events.last?.ts }

    nonisolated static func isHousekeeping(_ e: FeedEvent) -> Bool {
        e.role == "chat-report" || e.role == "housekeeping"
            || (e.kind == .system && (e.text.hasPrefix("Чат «") && e.text.contains("закрыт") || e.text.hasPrefix("Основной чат закрыт") || e.text.hasPrefix("Отчёт основного чата")))
    }

    func isUnread(_ t: TaskItem) -> Bool {
        guard t.status != .backlog, let e = stamps[t.id], e.role != "me" else { return false }
        return e.ts > (t.seenAt ?? .distantPast)
    }

    func markSeen(_ id: Int) {
        guard let i = taskIndex(id) else { return }
        // уже прочитано — не трогаю tasks: каждая запись перерисовывает все экраны, что читают задачи
        if let seen = tasks[i].seenAt, (stamps[id]?.ts ?? .distantPast) <= seen { return }
        tasks[i].seenAt = Date()
        save()
        updateDockBadge()
    }

    var waitingCount: Int { tasks.filter { $0.status == .waiting }.count }

    func updateDockBadge() {
        let n = waitingCount
        NSApp?.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }

    /// Уведомление macOS (через osascript: Пульт запускается без бандла из терминала).
    func notify(_ t: TaskItem, _ text: String) {
        guard !quiet else { return }
        let title = t.title.replacingOccurrences(of: "\"", with: "'")
        let body = text.prefix(180).replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
        let script = "display notification \"\(body)\" with title \"Пульт · #\(t.id)\" subtitle \"\(title.prefix(80))\""
        DispatchQueue.global().async { shell(["osascript", "-e", script]) }
    }

    // MARK: - Tasks

    @discardableResult
    func createTask(projectId: UUID, title: String, body: String, templateId: String, source: String = "вручную", linear: LinearRef? = nil) -> Int {
        let id = nextTaskId
        nextTaskId += 1
        let tpl = template(templateId) ?? templates.first!
        var t = TaskItem(id: id, projectId: projectId, title: title, body: body, templateId: tpl.id)
        t.stages = tpl.stages.map { StageState(stageId: $0.id) }
        t.source = source
        t.linear = linear
        if let lead = tpl.lead {   // флоу «Команда»: Чат 1 сразу в режиме обсуждения, ведущий — в поле ввода; переключается в чате
            t.mainCouncil = true
            t.stageModels = ["chat": lead + ":"]
        }
        if tpl.mode == "three" { t.mainCouncil = true; t.mainThree = true }   // «Команда: три мнения» — ведущего нет
        if tpl.stages.isEmpty { t.status = .idle }   // чат без флоу — работаю сам
        tasks.append(t)
        flushSave()   // новый номер задачи — на диск сразу: после сбоя тот же номер не должен достаться другой задаче
        append(id, FeedEvent(kind: .system, text: tpl.stages.isEmpty ? "Чат открыт (\(source))" : "Задача создана (\(source)) · флоу «\(tpl.name)»"))
        prepareWorktree(id)
        if linear == nil { linkLinear(id, from: title + "\n" + body) }
        schedule()
        return id
    }

    /// Карточка бэклога: план на потом — без worktree, ветки и агентов, пока не нажму «Запустить агентов».
    @discardableResult
    func createBacklog(projectId: UUID, title: String, body: String, lane: String?, source: String = "вручную") -> Int {
        let id = nextTaskId
        nextTaskId += 1
        var t = TaskItem(id: id, projectId: projectId, title: title, body: body, templateId: "chat")
        t.status = .backlog
        t.source = source
        let l = lane?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        t.lane = l.isEmpty ? nil : l
        tasks.append(t)
        flushSave()
        append(id, FeedEvent(kind: .system, text: "В бэклоге (\(source))\(t.lane.map { " · \($0)" } ?? "")"))
        return id
    }

    /// Правка карточки бэклога из входящих: направление, заголовок, описание; done: true — убрать в «Готово».
    /// Запущенные задачи не трогает — у них свой ход.
    func updateBacklog(_ id: Int, _ o: [String: Any]) {
        guard let i = taskIndex(id), tasks[i].status == .backlog else { return }
        var notes: [String] = []
        if let l = o["lane"] as? String {
            let l = l.trimmingCharacters(in: .whitespacesAndNewlines)
            if (tasks[i].lane ?? "") != l { tasks[i].lane = l.isEmpty ? nil : l; notes.append("направление: \(l.isEmpty ? "без направления" : l)") }
        }
        if let t = o["title"] as? String, !t.isEmpty, t != tasks[i].title { tasks[i].title = t; notes.append("заголовок") }
        if let b = o["body"] as? String, b != tasks[i].body { tasks[i].body = b; notes.append("описание") }
        if o["done"] as? Bool == true { tasks[i].status = .done; notes.append("готово") }
        guard !notes.isEmpty else { return }
        tasks[i].updatedAt = Date()
        save()
        append(id, FeedEvent(kind: .system, text: "Бэклог обновлён: " + notes.joined(separator: ", ")))
    }

    /// «Запустить агентов» для незапущенной задачи (из Linear, запрос из Slack): флоу, worktree, очередь.
    func launch(_ id: Int, templateId: String) {
        guard let tpl = template(templateId), let i = taskIndex(id) else { return }
        tasks[i].templateId = tpl.id
        tasks[i].stages = tpl.stages.map { StageState(stageId: $0.id) }
        tasks[i].currentStage = 0
        tasks[i].status = tpl.stages.isEmpty ? .idle : .queue   // «Чат» — без флоу
        tasks[i].waitReason = nil
        tasks[i].waitText = ""
        save()
        append(id, FeedEvent(kind: .system, text: tpl.stages.isEmpty ? "Открыт чат" : "Агенты запущены · флоу «\(tpl.name)»"))
        // worktree уже поднимается (второй клик «Запустить» во время фонового git) — второй раз не начинаю
        if settingUp.contains(id) {}
        else if tasks[i].worktree.isEmpty && tasks[i].branch.isEmpty { prepareWorktree(id) } else { restoreWorktreeIfNeeded(id) }
        schedule()
    }

    /// Каждая задача — своё worktree и своя ветка, чтобы задачи шли параллельно.
    /// git идёт в фоне (`worktree add` в большом репо — секунды): пока задача в settingUp, агенты её не берут
    /// и чаты ждут — так же, как ждут env и пакеты.
    private func prepareWorktree(_ id: Int) {
        guard !settingUp.contains(id), let t = task(id), let p = project(t.projectId) else { return }
        let repo = p.path, name = p.name
        let slug = t.title.slug.isEmpty ? "task" : t.title.slug
        settingUp.insert(id)
        Task {
            let r = await Blocking.run { () -> (isGit: Bool, base: String, branch: String, wt: String, code: Int32, out: String) in
                guard shell(["git", "-C", repo, "rev-parse", "--is-inside-work-tree"]).out.contains("true") else { return (false, "", "", "", 0, "") }
                let base = shell(["git", "-C", repo, "rev-parse", "HEAD"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
                let branch = "pult/\(id)-\(slug)"
                let wt = "\((repo as NSString).deletingLastPathComponent)/.pult-worktrees/\(name)/\(id)-\(slug)"
                try? FileManager.default.createDirectory(atPath: (wt as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                let x = shell(["git", "-C", repo, "worktree", "add", "-b", branch, wt, "HEAD"])
                return (true, base, branch, wt, x.code, x.out)
            }
            var setup = false
            // пока git работал, задачу закрыли или удалили — worktree не нужно, агентов не запускаю
            if r.isGit, r.code == 0, task(id).map({ $0.archivedAt != nil }) ?? true {
                _ = await Blocking.run { shell(["git", "-C", repo, "worktree", "remove", "--force", r.wt]) }
                if task(id) != nil { update(id) { $0.branch = r.branch; $0.baseRef = r.base } }   // ветка остаётся задаче — поднимется, если вернёшься
                settingUp.remove(id)
                return
            }
            if !r.isGit {
                update(id) { $0.worktree = repo }
                append(id, FeedEvent(kind: .system, text: repo == Self.loosePath ? "Чат без проекта — работаем в папке «Загрузки»" : "Папка проекта не git — работаем прямо в ней, без worktree"))
            } else if r.code == 0 {
                update(id) { $0.worktree = r.wt; $0.branch = r.branch; $0.baseRef = r.base }
                append(id, FeedEvent(kind: .system, text: "Создано worktree \(r.wt) · ветка \(r.branch)"))
                setup = runSetup(id, repo: repo, worktree: r.wt)
            } else {
                if task(id)?.worktree.isEmpty == true { update(id) { $0.worktree = repo } }
                append(id, FeedEvent(kind: .error, text: "Не удалось создать worktree, работаем в папке проекта: \(r.out)"))
            }
            if !setup { settingUp.remove(id) }
            schedule()
        }
    }

    /// Worktree задачи удалили (через Пульт или руками), а работа продолжается — поднимаем его заново из ветки задачи
    /// (все её коммиты на месте), снова ставим env и пакеты. Без этого модель пошла бы работать в основную папку репо.
    func restoreWorktreeIfNeeded(_ id: Int) {
        guard let i = taskIndex(id), let p = project(tasks[i].projectId), !tasks[i].branch.isEmpty else { return }
        let wt = tasks[i].worktree
        guard wt.isEmpty || (wt != p.path && !FileManager.default.fileExists(atPath: wt)) else { return }
        guard !settingUp.contains(id) else { return }   // уже поднимается
        let repo = p.path
        let branch = tasks[i].branch
        let slug = String(branch.split(separator: "/").last ?? Substring("task-\(id)"))
        let path = wt.isEmpty ? "\((repo as NSString).deletingLastPathComponent)/.pult-worktrees/\(p.name)/\(slug)" : wt
        settingUp.insert(id)   // чаты и флоу ждут, пока worktree поднимется
        Task {
            let r = await Blocking.run { () -> (code: Int32, out: String) in
                _ = shell(["git", "-C", repo, "worktree", "prune"])
                try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                return shell(["git", "-C", repo, "worktree", "add", path, branch])
            }
            var setup = false
            if r.code == 0 {
                update(id) { $0.worktree = path }
                append(id, FeedEvent(kind: .system, text: "Worktree восстановлено из ветки \(branch) · \(path)"))
                setup = runSetup(id, repo: repo, worktree: path)
            } else {
                append(id, FeedEvent(kind: .error, text: "Не удалось восстановить worktree из ветки \(branch): \(r.out.prefix(300))"))
            }
            if !setup { settingUp.remove(id) }
            schedule()
        }
    }

    // MARK: - Подготовка worktree: env и пакеты, свой порт

    private(set) var settingUp: Set<Int> = []

    static func port(for id: Int) -> Int { 4100 + id % 900 }

    /// Окружение агентов задачи: свой порт, чтобы параллельные worktree не конфликтовали.
    func taskEnv(_ id: Int) -> [String: String] {
        let t = task(id)
        let wt = t.map { $0.worktree.isEmpty ? (project($0.projectId)?.path ?? "") : $0.worktree } ?? ""
        return ["PORT": "\(Self.port(for: id))", "PULT_TASK": "\(id)", "PULT_WORKTREE": wt,
                "PULT_SUPPORT": Paths.support.path, "PULT_SERVER": ServerPolicy.script]
    }

    /// Скрипт подготовки: свой у проекта (.pult/setup.sh) или общий из настроек (worktreeSetup).
    static func setupScript(repo: String) -> String? {
        [repo + "/.pult/setup.sh", Settings.current.worktreeSetup?.expandingTilde].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// Недостающие .env* (кроме *.example*) из самого свежего чекаута того же репозитория в папке envDonors (настройки): <папка>/<repo>/*.
    /// Только копирование, содержимое не читается; уже существующие файлы не трогаются.
    nonisolated static func copyDonorEnv(repo: String, worktree: String) -> [String] {
        let fm = FileManager.default
        guard let donors = Settings.current.envDonors?.expandingTilde, !donors.isEmpty else { return [] }
        let base = donors + "/" + (repo as NSString).lastPathComponent
        guard let dirs = try? fm.contentsOfDirectory(atPath: base) else { return [] }
        func envFiles(_ root: String) -> [String] {
            var out: [String] = []
            guard let e = fm.enumerator(atPath: root) else { return [] }
            while let rel = e.nextObject() as? String {
                let name = (rel as NSString).lastPathComponent
                if ["node_modules", ".git", ".next", ".turbo", "dist", "build"].contains(name) { e.skipDescendants(); continue }
                if e.level > 4 { e.skipDescendants(); continue }
                if (name == ".env" || name.hasPrefix(".env.")) && !name.contains(".example") { out.append(rel) }
            }
            return out
        }
        // свежесть — по самому новому env-файлу в worktree
        let candidates = dirs.map { base + "/" + $0 }.compactMap { d -> (String, [String], Date)? in
            let files = envFiles(d)
            let newest = files.compactMap { (try? fm.attributesOfItem(atPath: d + "/" + $0))?[.modificationDate] as? Date }.max()
            return newest.map { (d, files, $0) }
        }
        guard let src = candidates.max(by: { $0.2 < $1.2 }) else { return [] }
        var copied: [String] = []
        for rel in src.1 {
            let dst = worktree + "/" + rel
            guard !fm.fileExists(atPath: dst), fm.fileExists(atPath: (dst as NSString).deletingLastPathComponent) else { continue }
            if (try? fm.copyItem(atPath: src.0 + "/" + rel, toPath: dst)) != nil { copied.append(rel) }
        }
        return copied
    }

    /// true — подготовка пошла и сама снимет settingUp, когда закончит.
    @discardableResult
    private func runSetup(_ id: Int, repo: String, worktree: String) -> Bool {
        guard let script = Self.setupScript(repo: repo) else {
            append(id, FeedEvent(kind: .system, text: "Скрипта подготовки нет (.pult/setup.sh в репозитории или общий в настройках) — env и пакеты не ставлю"))
            return false
        }
        settingUp.insert(id)
        append(id, FeedEvent(kind: .system, text: "Подготовка worktree: \(script.replacingOccurrences(of: Paths.home, with: "~")) — env-файлы и пакеты…"))
        let log = Paths.taskDir(id).appendingPathComponent("setup.log")
        // SUPERSET_ROOT_PATH — для общих скриптов подготовки, написанных под Superset
        let env = taskEnv(id).merging(["SUPERSET_ROOT_PATH": repo, "PULT_ROOT_PATH": repo]) { $1 }
        Task {
            let started = Date()
            let r = await Blocking.run { shell(["bash", script], cwd: worktree, env: env) }
            // env, которых нет в основном репо, — из самого свежего чекаута в папке envDonors
            let fromDonors = await Blocking.run { Self.copyDonorEnv(repo: repo, worktree: worktree) }
            try? (r.out + fromDonors.map { "\nenv (копия): \($0)" }.joined()).write(to: log, atomically: true, encoding: .utf8)
            settingUp.remove(id)
            let envs = r.out.split(separator: "\n").filter { $0.hasPrefix("env: ") }.map { String($0.dropFirst(5)) } + fromDonors
            let secs = Int(Date().timeIntervalSince(started))
            if r.code == 0 {
                append(id, FeedEvent(kind: .system, text: "Worktree готово за \(secs) с" + (envs.isEmpty ? "" : " · env: " + envs.joined(separator: ", ")) + " · порт \(Self.port(for: id))"))
            } else {
                append(id, FeedEvent(kind: .error, text: "Подготовка worktree упала (код \(r.code)), лог: \(log.path)\n" + r.out.split(separator: "\n").suffix(6).joined(separator: "\n")))
            }
            schedule()
        }
        return true
    }

    // MARK: - Названия чатов

    func renameTask(_ id: Int, _ title: String) {
        let n = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, task(id)?.title != n else { return }
        update(id) { $0.title = n; $0.customTitle = true }
        CaseFile.write(store: self, taskId: id)
    }

    /// Короткое название по первому сообщению и ответу — дешёвая модель (haiku) без плагинов и MCP, ~$0.003.
    nonisolated static func suggestTitle(first: String, reply: String) -> String? {
        let r = shell(["claude", "-p", "--model", "haiku", "--setting-sources", "", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}",
                       "--tools", "", "--system-prompt",
                       "Ты даёшь короткие названия рабочим чатам разработчика. Ответ — только название: 2-5 слов по-русски, без кавычек, без точки, без пояснений. Ссылки не открывай, суди по тексту.",
                       "Первое сообщение: \(first.prefix(1500))\nОтвет модели: \(reply.prefix(1500))"])
        guard r.code == 0 else { return nil }
        let t = r.out.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"«».*#"))
        guard !t.isEmpty, t.count <= 60, !t.contains("\n") else { return nil }
        return t
    }

    /// После первого ответа: чат с названием-ссылкой или первой строкой получает нормальное название (если я не назвал сам).
    func autoTitle(_ id: Int, thread: String = "") {
        guard let t = task(id) else { return }
        let feed = self.feed(id).filter { ($0.thread ?? "") == thread }
        guard let first = feed.first(where: { $0.kind == .human }), let reply = feed.first(where: { $0.kind == .chat }) else { return }
        if thread.isEmpty {
            guard t.linear == nil, t.request == nil, t.customTitle != true, t.autoTitled != true else { return }
            update(id) { $0.autoTitled = true }
        } else {
            guard let th = t.threads?.first(where: { $0.id == thread }), th.title.hasPrefix("Чат ") else { return }
        }
        let f = first.text, rp = reply.text
        Task {
            guard let title = await Blocking.run({ Self.suggestTitle(first: f, reply: rp) }) else { return }
            if thread.isEmpty {
                guard task(id)?.customTitle != true, task(id)?.linear == nil else { return }
                update(id) { $0.title = title }
                CaseFile.write(store: self, taskId: id)
            } else if task(id)?.threads?.first(where: { $0.id == thread })?.title.hasPrefix("Чат ") == true {
                renameThread(id, thread, title)
            }
        }
    }

    /// Закрыть задачу (крестик в сайдбаре): остановить модели и серверы, удалить worktree, оставить историю.
    /// Ветка, PR, лента, заметка в Обсидиане остаются; если написать в задачу снова — worktree поднимется из ветки.
    func archive(_ id: Int) {
        guard task(id) != nil else { return }
        stop(id)
        ServerPolicy.stop(id)
        for s in signals.servers[id] ?? [] { signals.stopServer(s) }
        if let t = task(id), let p = project(t.projectId), !t.branch.isEmpty, !t.worktree.isEmpty, t.worktree != p.path,
           FileManager.default.fileExists(atPath: t.worktree) {
            let wt = t.worktree, repo = p.path
            update(id) { $0.worktree = "" }
            Task {
                let r = await Blocking.run { shell(["git", "-C", repo, "worktree", "remove", "--force", wt]) }
                if r.code != 0 { append(id, FeedEvent(kind: .error, text: "Не удалось удалить worktree \(wt): \(r.out.prefix(300))")) }
            }
        }
        update(id) { t in
            t.archivedAt = Date()
            if t.status != .done { t.status = .done; t.waitReason = nil; t.waitText = "Закрыта: worktree удалено, история сохранена" }
        }
        append(id, FeedEvent(kind: .system, text: "Задача закрыта: worktree удалено, история и ветка сохранены"))
        CaseFile.write(store: self, taskId: id)
        enqueueJudge(id)
    }

    /// Незакоммиченные файлы в worktree — пропадут при удалении. `git status` в большом репо — сотни мс, поэтому в фоне.
    func dirtyFiles(_ id: Int) async -> [String] {
        guard let t = task(id), !t.worktree.isEmpty else { return [] }
        let wt = t.worktree
        return await Blocking.run {
            guard FileManager.default.fileExists(atPath: wt) else { return [] }
            return shell(["git", "-C", wt, "status", "--porcelain"]).out.split(separator: "\n").map { String($0.dropFirst(3)) }
        }
    }

    /// Закрыть задачу по кнопке: чистое worktree — сразу, с незакоммиченными файлами — сначала спросить (ask).
    func archiveAsking(_ id: Int, ask: @escaping ([String]) -> Void, done: @escaping () -> Void = {}) {
        Task {
            let d = await dirtyFiles(id)
            if d.isEmpty { archive(id); done() } else { ask(d) }
        }
    }

    /// Удаление worktree с node_modules — секунды: git в фоне.
    func removeWorktree(_ id: Int) {
        guard let t = task(id), let p = project(t.projectId), !t.branch.isEmpty, t.worktree != p.path, !t.worktree.isEmpty else { return }
        guard !settingUp.contains(id) else { return }
        let repo = p.path, wt = t.worktree, branch = t.branch
        // путь убираю сразу, а на время удаления задача в settingUp: чат в этот момент подождёт и поднимет worktree заново
        update(id) { $0.worktree = "" }
        settingUp.insert(id)
        Task {
            let r = await Blocking.run { shell(["git", "-C", repo, "worktree", "remove", "--force", wt]) }
            settingUp.remove(id)
            append(id, FeedEvent(kind: r.code == 0 ? .system : .error,
                                 text: r.code == 0 ? "Worktree удалено. Ветка \(branch) и вся история задачи остались; напишешь в чат или запустишь агентов — worktree поднимется заново из ветки" : "Не удалось удалить worktree: \(r.out)"))
            if r.code != 0, task(id)?.worktree.isEmpty == true { update(id) { $0.worktree = wt } }
            schedule()
        }
    }

    func schedule() {
        for p in projects {
            let running = tasks.filter { $0.projectId == p.id && runners[$0.id] != nil }.count
            var free = max(0, p.maxAgents - running)
            for t in tasks where t.projectId == p.id && t.status == .queue && free > 0 && !settingUp.contains(t.id) {
                start(t.id)
                free -= 1
            }
        }
    }

    private func start(_ id: Int) {
        restoreWorktreeIfNeeded(id)   // worktree удалили — сначала поднять (schedule() позовёт снова, когда будет готово)
        guard let i = taskIndex(id), runners[id] == nil, !settingUp.contains(id) else { return }
        if let tpl = template(tasks[i].templateId), tasks[i].stages.count != tpl.stages.count {
            tasks[i].stages = tpl.stages.map { StageState(stageId: $0.id) }
            tasks[i].currentStage = 0
        }
        tasks[i].status = .running
        tasks[i].waitReason = nil
        tasks[i].waitText = ""
        save()
        let r = FlowRunner(store: self, taskId: id)
        runners[id] = r
        Task { @MainActor in
            await r.run()
            self.runners[id] = nil
            self.schedule()
        }
    }

    func stop(_ id: Int) {
        stopGen[id, default: 0] += 1   // чаты, которые ещё ждут worktree, не стартуют
        runners[id]?.stop()
        runners[id] = nil
        chats[id]?.close()
        chats[id] = nil
        streaming[id] = nil            // недописанный ответ флоу не висит на экране
        for (k, s) in threadChats where k.hasPrefix("\(id)#") { s.close(); threadChats[k] = nil; threadStreaming[k] = nil; threadActivity[k] = nil }
        for (k, ss) in councils where k.hasPrefix("\(id)#") { ss.forEach { $0.close() }; councils[k] = nil; threadActivity[k] = nil }
        guard let i = taskIndex(id) else { return }
        if tasks[i].status == .running || tasks[i].status == .queue {
            update(id) {
                $0.status = .waiting
                $0.waitReason = .stopped
                $0.waitText = "Остановлено вручную."
            }
            append(id, FeedEvent(kind: .system, text: "Задача остановлена, все процессы погашены"))
        }
    }

    /// Ответ человека на «Ждёт меня»: вопрос, спор, продолжение.
    func answer(_ id: Int, text: String) {
        guard let t = task(id) else { return }
        append(id, FeedEvent(kind: .human, role: "me", text: text))
        switch t.waitReason {
        case .dispute:
            update(id) {
                if $0.currentStage < $0.stages.count {
                    $0.stages[$0.currentStage].status = "done"
                    $0.stages[$0.currentStage].verdict = "решил человек"
                    $0.currentStage += 1
                }
                $0.decisions.append(Decision(text: text, status: "принято", source: "решение человека"))
                $0.status = .queue
            }
            schedule()
        case .acceptance:
            accept(id)
        case .external:
            break   // запрос идёт вне Пульта: ответ — просто заметка в деле
        default:
            update(id) { $0.status = .queue }
            schedule()
        }
    }

    func resume(_ id: Int) {
        update(id) { $0.status = .queue }
        schedule()
    }

    func accept(_ id: Int) {
        update(id) {
            $0.status = .done
            $0.waitReason = nil
            $0.waitText = ""
        }
        append(id, FeedEvent(kind: .system, text: "Работа принята"))
        CaseFile.write(store: self, taskId: id)
    }

    func changeTemplate(_ id: Int, to templateId: String) {
        guard let tpl = template(templateId), let t = task(id) else { return }
        // уже сделанные этапы с теми же id сохраняются
        let done = Dictionary(uniqueKeysWithValues: t.stages.map { ($0.stageId, $0) })
        update(id) {
            $0.templateId = tpl.id
            $0.stages = tpl.stages.map { done[$0.id] ?? StageState(stageId: $0.id) }
            $0.currentStage = $0.stages.firstIndex { $0.status != "done" } ?? $0.stages.count
        }
        append(id, FeedEvent(kind: .system, text: "Флоу сменён на «\(tpl.name)»"))
    }

    func delete(_ id: Int) {
        stop(id)
        tasks.removeAll { $0.id == id }
        save()
    }

    // MARK: - Chat (любая модель видит всё дело)

    func chat(_ id: Int, text: String, engine: Engine, model: String, thread: String = "", images: [URL] = [], display: String? = nil) {
        if task(id)?.archivedAt != nil {   // написал в закрытую задачу — снова открыта
            update(id) { t in t.archivedAt = nil; if t.status == .done { t.status = .idle } }
        }
        // написал в карточку бэклога — это старт работы: чат в своём worktree, а не в основной папке проекта
        if task(id)?.status == .backlog { launch(id, templateId: "chat") }
        if thread.isEmpty, !feed(id).contains(where: { $0.kind == .human }) { linkLinear(id, from: text) }
        restoreWorktreeIfNeeded(id)
        if !thread.isEmpty, task(id)?.threads?.first(where: { $0.id == thread })?.isOpen == false { reopenThread(id, thread) }
        if thread.isEmpty, task(id)?.chatsClosedAt != nil { update(id) { $0.chatsClosedAt = nil } }   // написал в закрытый чат — он снова открыт
        // чат в режиме обсуждения: сообщение — задание, выбранный движок делает, остальные оценивают и правят
        if let t = task(id), isCouncil(t, thread) { startCouncil(id, topic: text, thread: thread, author: engine); return }
        if !thread.isEmpty { chatThread(id, thread, text: text, engine: engine, model: model, images: images); return }
        guard let t = task(id) else { return }
        append(id, FeedEvent(kind: .human, role: "me", text: display ?? text, images: images.isEmpty ? nil : images.map(\.path)))
        setActivity(id, settingUp.contains(id) ? "Готовлю worktree: env-файлы и пакеты" : "Запускаю \(engine.title)")
        let isChat = template(t.templateId)?.stages.isEmpty ?? false
        if isChat { update(id) { if $0.status == .idle { $0.status = .running }; $0.stageModels = ($0.stageModels ?? [:]).merging(["chat": "\(engine.rawValue):\(model)"]) { $1 } } }
        Task { @MainActor in
            do {
                var s = chats[id]
                var first = false
                guard await waitForSetup(id) else { activity[id] = nil; if isChat { settleChatStatus(id) }; return }   // ждём worktree, env и пакеты
                // папку беру после ожидания: worktree создаётся в фоне и до этого момента его может ещё не быть
                let cwd = task(id).map { $0.worktree.isEmpty ? (project($0.projectId)?.path ?? Paths.home) : $0.worktree } ?? Paths.home
                if s == nil || s?.engine != engine {
                    setActivity(id, "Запускаю \(engine.title)")
                    s?.close()
                    let ns = AgentSession(engine: engine, model: model, roleId: "chat", cwd: cwd, env: taskEnv(id))
                    try await ns.open(cwd: cwd)
                    chats[id] = ns
                    s = ns
                    first = true
                    registerLive(ns, taskId: id, roleName: "Чат")
                } else if s?.model != model {
                    try? await s?.setModel(model)
                }
                guard let session = s else { return }
                session.onChunk = { [weak self] c in Task { @MainActor in self?.stream(id, role: "chat", c) } }
                session.onTool = { [weak self] title in Task { @MainActor in
                    self?.append(id, FeedEvent(kind: .tool, role: "chat", text: title))
                    self?.setActivity(id, title)
                    self?.breakStream(id)
                } }
                setActivity(id, "Думает")
                let mk = Self.tkey(id, "")
                let since = lastTurnAt[mk]
                lastTurnAt[mk] = Date()
                CaseFile.write(store: self, taskId: id)
                let prompt = first
                    ? CaseFile.context(store: self, taskId: id, forRole: "chat") + "\n\n---\nСообщение человека:\n" + text
                    : CaseFile.updates(store: self, taskId: id, since: since, thread: "") + text
                let reply = try await session.prompt(prompt, images: images)
                streaming[id] = nil
                activity[id] = nil
                append(id, FeedEvent(kind: .chat, role: "chat", engine: engine.rawValue, model: session.model, text: Self.cleanAgentText(reply), usage: session.lastUsage))
                if first { autoTitle(id) }
                if let t = task(id), t.request != nil { notify(t, "Разбор готов: " + String(Self.cleanAgentText(reply).prefix(140))) }
                if isChat { settleChatStatus(id) }
                CaseFile.write(store: self, taskId: id)
            } catch {
                streaming[id] = nil
                activity[id] = nil
                append(id, FeedEvent(kind: .error, text: "Чат: \(error.localizedDescription)"))
                if isChat { settleChatStatus(id) }
            }
        }
    }

    // MARK: - Mutations used by the runner

    func update(_ id: Int, _ f: (inout TaskItem) -> Void) {
        guard let i = taskIndex(id) else { return }
        let before = (tasks[i].status, tasks[i].waitReason)
        var t = tasks[i]
        f(&t)
        // ничего не поменялось — tasks не трогаю: каждая запись перерисовывает все экраны со списками задач
        // (чат зовёт update на каждом сообщении, переписывая те же движок и модель)
        guard t != tasks[i] else { return }
        t.updatedAt = Date()
        tasks[i] = t
        save()
        if t.status == .waiting && (before.0 != .waiting || before.1 != t.waitReason) {
            // у запросов своё событие «кто и что спросил» — дублировать не нужно
            if !t.isExternal { append(id, FeedEvent(kind: .system, text: "Ждёт тебя: \(t.waitText.prefix(300))")) }
            notify(t, t.waitText)
        }
        if before.0 != t.status { updateDockBadge() }
        if before.0 != .done && t.status == .done { enqueueJudge(id) }   // задача закончена — судья оценит шаги моделей
    }

    /// Комментарий к задаче. thread — комментарий в конкретный разговор (обсуждение агентов);
    /// идущие обсуждения получают его в следующем раунде, законченное — начинает новый круг с этим комментарием.
    func addComment(_ id: Int, _ text: String, thread: String? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let t = task(id) else { return }
        if let th = thread, isCouncil(t, th) || councils[Self.tkey(id, th)] != nil {
            let k = Self.tkey(id, th)
            if councils[k] != nil {
                councilInbox[k, default: []].append(text)
                append(id, FeedEvent(kind: .comment, role: "me", text: text, thread: th))
                append(id, FeedEvent(kind: .system, text: "Комментарий получат все участники в следующем раунде", thread: th))
            } else {
                let lead = (th.isEmpty ? t.stageModels?["chat"].flatMap { String($0.split(separator: ":").first ?? "") }
                                       : t.threads?.first { $0.id == th }?.engine).flatMap(Engine.init(rawValue:)) ?? .claude
                startCouncil(id, topic: "Комментарий пользователя к обсуждению выше — учтите его и доведите работу:\n\n" + text, thread: th, author: lead)
            }
        } else {
            append(id, FeedEvent(kind: .comment, role: "me", text: text, thread: thread))
            // общий комментарий — во все идущие обсуждения задачи
            var sent = 0
            for k in councils.keys where k.hasPrefix("\(id)#") {
                councilInbox[k, default: []].append(text); sent += 1
            }
            if sent > 0 { append(id, FeedEvent(kind: .system, text: "Комментарий получат участники обсуждения в следующем раунде")) }
        }
        update(id) { $0.updatedAt = Date() }
        CaseFile.write(store: self, taskId: id)
    }

    func append(_ id: Int, _ e: FeedEvent) {
        var e = e
        if e.thread == "" { e.thread = nil }   // "" — это Чат 1, в ленте он без id
        feedBox(id).events.append(e)           // на месте, без копии всей ленты
        lastEventAt[id] = e.ts
        if e.kind != .tool && !Self.isHousekeeping(e) { stamps[id] = ActivityStamp(e) }
        if e.usage != nil || e.kind == .agent || e.kind == .chat { refreshStats() }   // расход и шаги — в сводки
        let url = Paths.events(id)
        Self.io.async {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            guard var d = try? enc.encode(e) else { return }
            d.append(0x0A)
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(d); try? h.close()
            } else {
                try? d.write(to: url)
            }
        }
    }

    func stream(_ id: Int, role: String, _ chunk: String) {
        let cur = streaming[id]
        var text = cur?.role == role ? cur!.text : ""
        if text.hasSuffix("\u{1}") { text.removeLast(); if !text.isEmpty { text += "\n\n" } }   // между кусками ответа был вызов инструмента
        streaming[id] = (role, text + chunk)
        if let a = activity[id], a.text != "Пишет ответ" { activity[id] = ("Пишет ответ", a.since) }
    }

    /// Идущий ответ чата для экрана: key — tkey(задача, чат), "" — Чат 1 (и этапы флоу).
    func streamBox(_ key: String) -> StreamBox {
        if let b = streamBoxes[key] { return b }
        let b = StreamBox()
        streamBoxes[key] = b
        return b
    }

    /// Ответ начался или закончился — на экран сразу; новые куски — пачкой, не чаще ~15 раз в секунду.
    private func streamsChanged(immediate: Bool) {
        if immediate { flushStreams(); return }
        guard !streamFlushPending else { return }
        streamFlushPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.066) { [weak self] in MainActor.assumeIsolated { self?.flushStreams() } }
    }

    private func flushStreams() {
        streamFlushPending = false
        var live: [String: (role: String, text: String)] = [:]
        for (id, s) in streaming { live[Self.tkey(id, "")] = s }
        for (k, t) in threadStreaming { live[k] = ("chat", t) }
        for (k, s) in live {
            let b = streamBox(k)
            // текст не менялся с прошлого раза (utf8.count — O(1)) — не пересобираю
            if b.active, b.role == s.role, flushedLen[k] == s.text.utf8.count { continue }
            flushedLen[k] = s.text.utf8.count
            let text = Self.cleanAgentText(s.text.replacingOccurrences(of: "\u{1}", with: ""))
            if b.text != text { b.text = text }
            if b.role != s.role { b.role = s.role }
            if !b.active { b.active = true }
        }
        for (k, b) in streamBoxes where b.active && live[k] == nil {
            b.active = false
            b.text = ""
            flushedLen[k] = nil
        }
    }

    /// Ответ модели идёт кусками между вызовами инструментов — следующий кусок начинаем с новой строки.
    func breakStream(_ id: Int) {
        guard let cur = streaming[id], !cur.text.isEmpty, !cur.text.hasSuffix("\u{1}") else { return }
        streaming[id] = (cur.role, cur.text + "\u{1}")
    }

    /// Новое состояние PR: пишем в ленту, что изменилось, и уведомляем о важном (создан, смёржен, упал CI, просят правки).
    /// Статус чужого PR на ревью — без updatedAt: обновление статуса не должно поднимать старую задачу на доске.
    func setReviewPR(_ id: Int, _ pr: PRInfo) {
        guard let i = taskIndex(id), tasks[i].reviewPR != pr else { return }
        let old = tasks[i].reviewPR
        tasks[i].reviewPR = pr
        save()
        if let old, old.state != pr.state || old.review != pr.review {
            append(id, FeedEvent(kind: .system, text: "PR #\(pr.number) на ревью: \(pr.stateTitle)\(pr.reviewTitle.map { " · " + $0 } ?? "")"))
        }
    }

    func setPR(_ id: Int, _ pr: PRInfo) {
        guard let t = task(id), t.pr != pr else { return }
        let old = t.pr ?? t.morePRs?.first { $0.url == pr.url }
        update(id) { $0.pr = pr; $0.morePRs?.removeAll { $0.url == pr.url } }
        prNote(id, old: old, pr: pr)
    }

    /// PR оказался не из ветки задачи (раньше цеплялся по коммиту из main) — убираем и его заметку «создан» из ленты.
    func dropPR(_ id: Int) {
        guard let t = task(id), let pr = t.pr else { return }
        update(id) { $0.pr = nil }
        let n = "PR " + pr.label(projectRepo: project(t.projectId).map { ($0.path as NSString).lastPathComponent })
        let wrong: (FeedEvent) -> Bool = { $0.kind == .system && ($0.text.hasPrefix(n + " ") || $0.text.hasPrefix(n + ":")) }
        let box = feedBox(id)
        guard box.events.contains(where: wrong) else { return }
        let ids = Set(box.events.filter(wrong).map(\.id))
        box.events.removeAll(where: wrong)
        stamps[id] = box.events.last { $0.kind != .tool && !Self.isHousekeeping($0) }.map(ActivityStamp.init)
        // в файле убираем только эти строки, остальное — байт в байт; в очереди записи — после уже начатых дописываний
        let url = Paths.events(id)
        Self.io.async {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            let kept = text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
                guard let e = try? dec.decode(FeedEvent.self, from: Data(line.utf8)) else { return true }
                return !ids.contains(e.id)
            }
            try? kept.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Остальные PR задачи (другие репозитории, другие ветки).
    func setMorePRs(_ id: Int, _ list: [PRInfo]) {
        guard let t = task(id), (t.morePRs ?? []) != list else { return }
        let old = t.morePRs ?? []
        update(id) { $0.morePRs = list.isEmpty ? nil : list }
        for pr in list { prNote(id, old: old.first { $0.url == pr.url }, pr: pr) }
    }

    private func prNote(_ id: Int, old: PRInfo?, pr: PRInfo) {
        guard let t = task(id) else { return }
        let n = "PR " + pr.label(projectRepo: project(t.projectId).map { ($0.path as NSString).lastPathComponent })
        var note: String?
        if old == nil { note = "\(n) создан — \(pr.stateTitle)" }
        else if old!.state != pr.state { note = "\(n) \(pr.stateTitle)" }
        else if old!.isDraft != pr.isDraft { note = "\(n) \(pr.isDraft ? "снова черновик" : "готов к ревью")" }
        else if old!.checksFail == 0 && pr.checksFail > 0 { note = "\(n): упал CI — \(pr.failedChecks.prefix(3).joined(separator: ", "))" }
        else if old!.checksPending > 0 && pr.checksPending == 0 && pr.checksFail == 0 && pr.checksPass > 0 { note = "\(n): CI зелёный" }
        else if old!.review != pr.review, let r = pr.reviewTitle { note = "\(n): \(r)" }
        if let note {
            append(id, FeedEvent(kind: .system, text: note))
            notify(t, note)
        }
    }

    func registerLive(_ s: AgentSession, taskId: Int, roleName: String) {
        liveAgents.append(LiveAgent(pid: s.pid, taskId: taskId, roleId: s.roleId, roleName: roleName,
                                    engine: s.engine, model: s.model, state: "работает"))
        s.client.onExit = { [weak self] _ in
            let pid = s.pid
            Task { @MainActor in self?.liveAgents.removeAll { $0.pid == pid } }
        }
    }

    func unregisterLive(pid: Int32) { liveAgents.removeAll { $0.pid == pid } }

    func agents(for taskId: Int) -> [LiveAgent] { liveAgents.filter { $0.taskId == taskId } }

    func killForeign(_ pid: Int32) { ProcessTree.killTree(root: pid) }

    // MARK: - Inbox: вход для внешних скриптов (bin/pult task create …)

    private func readInbox() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.inbox, includingPropertiesForKeys: nil)) ?? []
        // *.backlog — карточки бэклога; отдельное расширение, чтобы старая версия Пульта не завела из них задачи с worktree.
        // *.update — правка карточки бэклога ({task, lane?, title?, body?, done?}); старая версия такие файлы не трогает.
        for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where ["json", "backlog", "update"].contains(f.pathExtension) {
            defer { try? FileManager.default.removeItem(at: f) }
            guard let d = try? Data(contentsOf: f),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
            if f.pathExtension == "update" {
                if let tid = o["task"] as? Int { updateBacklog(tid, o) }
                continue
            }
            if let action = o["action"] as? String, action.hasPrefix("schedule-") || action == "retro-run" {
                let r: String
                if action == "retro-run" {
                    let d = DateFormatter()
                    d.dateFormat = "yyyy-MM-dd"
                    let from = (o["from"] as? String).flatMap(d.date(from:))
                    // --to 2026-12-08 — включая этот день
                    let to = (o["to"] as? String).flatMap(d.date(from:)).map { $0.addingTimeInterval(86400) }
                    let pname = o["project"] as? String ?? ""
                    let scope = projects.first { $0.name == pname || $0.path == pname }
                    let start = from ?? defaultRetroStart(to: to ?? Date(), project: scope?.name)
                    r = !pname.isEmpty && scope == nil ? "ERR: проект «\(pname)» не найден"
                        : retroRunning ? "ERR: ретро уже собирается"
                        : "OK: собираю ретро\(scope.map { " проекта \($0.name)" } ?? "") за \(Self.periodText(start, min(to ?? Date(), Date()))) — появится на экране «Ретро» и в Обсидиане"
                    if r.hasPrefix("OK") { Task { @MainActor in await self.runRetro(from: from, to: to, project: scope?.id) } }
                } else {
                    r = scheduleCommand(action, o)
                }
                if let reply = o["reply_to"] as? String { try? r.write(toFile: reply, atomically: true, encoding: .utf8) }
                continue
            }
            if let action = o["action"] as? String, action.hasPrefix("project-") {
                let r = projectCommand(action, o)
                if let reply = o["reply_to"] as? String { try? r.write(toFile: reply, atomically: true, encoding: .utf8) }
                continue
            }
            if let action = o["action"] as? String, let tid = o["task"] as? Int, task(tid) != nil {
                switch action {
                case "answer": answer(tid, text: o["text"] as? String ?? "")
                case "accept": accept(tid)
                case "stop": stop(tid)
                case "resume": resume(tid)
                case "launch":   // бэклог / незапущенная → флоу (по умолчанию — шаблон проекта)
                    let tpl = (o["template"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? task(tid).flatMap { project($0.projectId)?.defaultTemplate } ?? "chat"
                    launch(tid, templateId: tpl)
                default: break
                }
                continue
            }
            let pname = o["project"] as? String ?? ""
            let loose = pname == Self.looseName || pname.expandingTilde == Self.loosePath   // чат без проекта — заводится при первом
            guard let p = loose ? project(looseProjectId()) : projects.first(where: { $0.name == pname || $0.path == pname || $0.name.hasPrefix(pname) }) else {
                lastError = "Входящая задача: проект «\(pname)» не найден"
                continue
            }
            if f.pathExtension == "backlog" || (o["backlog"] as? Bool ?? false) {
                let id = createBacklog(projectId: p.id, title: o["title"] as? String ?? "Без названия", body: o["body"] as? String ?? "",
                                       lane: o["lane"] as? String, source: o["source"] as? String ?? "cli")
                if let reply = o["reply_to"] as? String { try? "\(id)".write(toFile: reply, atomically: true, encoding: .utf8) }
                continue
            }
            let id = createTask(projectId: p.id, title: o["title"] as? String ?? "Без названия",
                                body: o["body"] as? String ?? "", templateId: o["template"] as? String ?? p.defaultTemplate,
                                source: o["source"] as? String ?? "cli")
            if let reply = o["reply_to"] as? String {
                try? "\(id)".write(toFile: reply, atomically: true, encoding: .utf8)
            }
        }
    }
}
