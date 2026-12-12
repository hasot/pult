import SwiftUI

/// Колонка доски: статус Пульта, статус Linear (зеркало) или локальная колонка.
enum BoardColumn: Hashable, Identifiable {
    case status(TaskStatus)
    case linear(name: String, color: String)
    case requests
    case pult
    var id: String {
        switch self {
        case .status(let s): return "s-" + s.rawValue
        case .linear(let n, _): return "l-" + n
        case .requests: return "requests"
        case .pult: return "pult"
        }
    }
}

/// Карточка доски: задача Пульта или issue Linear, по которому разработка ещё не начата.
enum BoardEntry: Identifiable {
    case task(TaskItem)
    case issue(LinearIssue)
    var id: String {
        switch self {
        case .task(let t): return "t\(t.id)"
        case .issue(let i): return "i" + i.id
        }
    }
}

/// Одна доска на проект: если проект связан с Linear — колонки = статусы Linear, карточки = задачи Пульта
/// (те же сущности, что в работе у агентов), плюс свои колонки «Запросы ко мне» и «Только в Пульте».
struct BoardView: View {
    @Environment(AppStore.self) var store
    @Environment(ProcessMonitor.self) var monitor
    @Environment(LinearSync.self) var linear
    let projectId: UUID?
    var waitingOnly: Bool = false
    /// Доска папки: все её проекты вместе.
    var group: String? = nil
    @Binding var openTask: Int?
    @State private var showNew = false
    @State private var showBacklog = false
    @State private var newFrom: LinearIssue?
    @State private var preview: LinearIssue?
    private static let rel: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.locale = Locale(identifier: "ru"); return f }()

    private var project: Project? { projectId.flatMap { store.project($0) } }
    private var groupProjects: [Project] { group.map { g in store.projects.filter { $0.group == g } } ?? [] }
    /// Задача на этой доске: проекта, папки или любая (для «Все проекты»).
    private func inScope(_ t: TaskItem) -> Bool {
        if let projectId { return t.projectId == projectId }
        if group != nil { return groupProjects.contains { $0.id == t.projectId } }
        return true
    }
    /// Команды Linear этой доски: у проекта — свои, у папки — её проектов, у «Все проекты» — все связанные.
    private var allTeams: [String] {
        if let p = project { return p.linearTeams }
        guard projectId == nil else { return [] }
        var seen = Set<String>()
        return (group != nil ? groupProjects : store.projects).flatMap(\.linearTeams).filter { seen.insert($0).inserted }
    }
    /// Режим доски: «Linear» — колонки как в Linear (по умолчанию, если есть связь), «Пульт» — по статусам работы агентов.
    @AppStorage("pult.board.pultMode") private var pultModeRaw = ""
    private var boardKey: String { projectId?.uuidString ?? group.map { "g:" + $0 } ?? "all" }
    private var pultMode: Bool { pultModeRaw.split(separator: ",").contains { $0 == boardKey } }
    private func setPultMode(_ on: Bool) {
        var s = Set(pultModeRaw.split(separator: ",").map(String.init))
        if on { s.insert(boardKey) } else { s.remove(boardKey) }
        pultModeRaw = s.sorted().joined(separator: ",")
    }
    private var teams: [String] { pultMode || waitingOnly ? [] : allTeams }

    private var title: String {
        if waitingOnly { return "Ждёт меня" }
        if let p = project { return p.name }
        if let group { return group }
        return "Все проекты"
    }

    /// Что видно на доске: закрытые давно / незапущенные закрытые в Linear — не шумят.
    private var tasks: [TaskItem] {
        let week = Date().addingTimeInterval(-7 * 86400)
        return store.tasks.filter { t in
            guard inScope(t), !t.isExternal else { return false }   // запросы — в «Запросах ко мне»
            if waitingOnly { return t.status == .waiting }
            if let r = t.request, t.status == .done, r.createdAt < Date().addingTimeInterval(-3 * 86400) { return false }
            if t.status == .done && t.updatedAt < week && ((projectId == nil && group == nil) || teams.isEmpty) { return false }
            return true
        }.sorted { a, b in
            let pa = a.linear?.priority ?? 0, pb = b.linear?.priority ?? 0
            if a.status == .waiting, b.status != .waiting { return true }
            if (pa == 0 ? 9 : pa) != (pb == 0 ? 9 : pb) { return (pa == 0 ? 9 : pa) < (pb == 0 ? 9 : pb) }
            return a.updatedAt > b.updatedAt
        }
    }

    private func columns(_ tasks: [TaskItem]) -> [BoardColumn] {
        if waitingOnly { return [.status(.waiting)] }
        if !teams.isEmpty {
            var cols: [BoardColumn] = []
            cols.append(.pult)
            cols += linear.columns(teamKeys: teams).map { .linear(name: $0.name, color: $0.color) }
            return cols
        }
        var cols: [BoardColumn] = [.status(.queue), .status(.running), .status(.waiting), .status(.done)]
        if tasks.contains(where: { $0.status == .idle }) { cols.insert(.status(.idle), at: 0) }
        if projectId != nil || tasks.contains(where: { $0.status == .backlog }) { cols.insert(.status(.backlog), at: 0) }
        return cols
    }

    private func items(_ c: BoardColumn, _ tasks: [TaskItem]) -> [BoardEntry] {
        switch c {
        case .status(.backlog): return Self.backlogOrder(tasks.filter { $0.status == .backlog }).map { .task($0) }
        case .status(let s): return tasks.filter { $0.status == s || (s == .waiting && $0.status == .stuck) }.map { .task($0) }
        case .requests: return tasks.filter { $0.request != nil && $0.linear == nil }.map { .task($0) }
        case .pult: return tasks.filter { $0.request == nil && $0.linear == nil }.map { .task($0) }
        case .linear(let n, _):
            // колонка повторяет Linear: issue как есть, а если по нему идёт разработка — карточка задачи Пульта
            let issues = linear.issues(teamKeys: teams).filter { $0.state.name == n }
            let ids = Set(issues.map(\.id))
            var out: [BoardEntry] = issues.sorted { ($0.priority == 0 ? 9 : $0.priority) < ($1.priority == 0 ? 9 : $1.priority) }
                .map { i in store.task(forIssue: i.id).map { .task($0) } ?? .issue(i) }
            out += tasks.filter { $0.linear?.stateName == n && !ids.contains($0.linear!.id) }.map { .task($0) }
            return out
        }
    }

    var body: some View {
        let tasks = tasks   // фильтр и сортировка всех задач — один раз за проход, а не в каждой колонке и в подзаголовке
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(title).font(.system(size: 17, weight: .semibold))
                if !teams.isEmpty {
                    Chip(text: "Linear " + teams.joined(separator: " · "), fg: Color(hex: 0x8B93F8), bg: Color(hex: 0x23253A))
                }
                Text(subtitle(tasks)).font(.system(size: 12)).foregroundStyle(linear.error != nil && !teams.isEmpty ? Palette.danger : Palette.muted).lineLimit(1)
                Spacer()
                if !allTeams.isEmpty && !waitingOnly {
                    Picker("", selection: Binding(get: { pultMode ? 1 : 0 }, set: { setPultMode($0 == 1) })) {
                        Text("Linear").tag(0)
                        Text("По работе агентов").tag(1)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("Linear — колонки и задачи как в Linear (только чтение), задачи без Linear — в «Только в Пульте». По работе агентов — открытые чаты, очередь, в работе, ждёт меня, готово.")
                }
                if !teams.isEmpty {
                    if linear.syncing { ProgressView().controlSize(.small) }
                    Button("Обновить из Linear") { Task { await linear.sync() } }.disabled(linear.syncing)
                }
                if let pid = projectId {
                    Button("+ В бэклог") { showBacklog = true }
                        .help("Карточка на потом: без worktree и агентов, пока не нажмёшь «Запустить агентов» или не напишешь в неё")
                        .popover(isPresented: $showBacklog, arrowEdge: .bottom) {
                            BacklogForm(lanes: Array(NSOrderedSet(array: store.tasks.filter { $0.projectId == pid }.compactMap(\.lane))) as? [String] ?? []) { title, lane, body in
                                store.createBacklog(projectId: pid, title: title, body: body, lane: lane)
                            }
                        }
                }
                Button { showNew = true } label: {
                    Text("+ Новый чат").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.bg)
                        .padding(.horizontal, 14).padding(.vertical, 8).background(Palette.text, in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).disabled(store.projects.isEmpty)
            }
            .padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            AgentsNowStrip(openTask: $openTask)
            if store.projects.isEmpty {
                emptyState
            } else {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(columns(tasks)) { c in column(c, items(c, tasks)) }
                    }.padding(.horizontal, 24).padding(.vertical, 20)
                }
            }
        }
        .sheet(isPresented: $showNew) { NewTaskSheet(defaultProject: projectId ?? groupProjects.first?.id, onCreated: { openTask = $0 }) }
        .sheet(item: $newFrom) { i in NewTaskSheet(defaultProject: projectId ?? groupProjects.first?.id, preset: i, onCreated: { openTask = $0 }) }
        .sheet(item: $preview) { i in IssuePreviewSheet(issue: i, start: { preview = nil; DispatchQueue.main.async { newFrom = i } }) }
    }

    private func subtitle(_ tasks: [TaskItem]) -> String {
        let base = teams.isEmpty ? "\(tasks.count) задач · \(store.liveAgents.count) агентов работают"
            : "\(linear.issues(teamKeys: teams).count) в Linear · \(tasks.filter { $0.linear != nil }.count) в разработке · \(store.liveAgents.count) агентов"
        guard !teams.isEmpty else { return base }
        if let e = linear.error { return base + " · ⚠︎ Linear: \(e)" }
        guard let d = linear.lastSync else { return base }
        return base + " · Linear \(Self.rel.localizedString(for: d, relativeTo: Date())), только чтение"
    }

    /// Направление карточки бэклога, если оно сменилось по сравнению с предыдущей карточкой.
    private func laneHeader(_ list: [BoardEntry], _ i: Int) -> String? {
        func lane(_ e: BoardEntry) -> String? { if case .task(let t) = e { return t.lane } else { return nil } }
        let cur = lane(list[i])
        guard i == 0 || lane(list[i - 1]) != cur else { return nil }
        return cur ?? "Без направления"
    }

    /// Бэклог: направления с номером в начале («1 · Трафик») — по номеру, остальные следом в порядке появления;
    /// внутри — 🔥 сверху, 💭 вниз, дальше по номеру.
    static func backlogOrder(_ list: [TaskItem]) -> [TaskItem] {
        var lanes: [String] = []
        for t in list.sorted(by: { $0.id < $1.id }) where !lanes.contains(t.lane ?? "") { lanes.append(t.lane ?? "") }
        func num(_ l: String) -> Int { Int(l.prefix(while: \.isNumber)) ?? Int.max }
        lanes = lanes.enumerated().sorted { (num($0.element), $0.offset) < (num($1.element), $1.offset) }.map(\.element)
        func heat(_ t: TaskItem) -> Int { t.title.hasPrefix("🔥") ? 0 : (t.title.hasPrefix("💭") ? 2 : 1) }
        return list.sorted { a, b in
            let la = lanes.firstIndex(of: a.lane ?? "") ?? 0, lb = lanes.firstIndex(of: b.lane ?? "") ?? 0
            if la != lb { return la < lb }
            if heat(a) != heat(b) { return heat(a) < heat(b) }
            return a.id < b.id
        }
    }

    private func column(_ c: BoardColumn, _ list: [BoardEntry]) -> some View {
        let (name, dot, color): (String, Color?, Color) = {
            switch c {
            case .status(let s): return (s.title, nil, s == .waiting ? Palette.waiting : Color(hex: 0xB4B9C0))
            case .requests: return ("Запросы ко мне", Palette.waiting, Palette.waiting)
            case .pult: return ("Только в Пульте", Palette.running, Color(hex: 0xB4B9C0))
            case .linear(let n, let col): return (n, Color(linearHex: col), Color(hex: 0xB4B9C0))
            }
        }()
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let dot { Circle().fill(dot).frame(width: 8, height: 8) }
                Text(name).font(.system(size: 12, weight: .semibold)).foregroundStyle(color)
                Spacer()
                Text("\(list.count)").font(.system(size: 12)).foregroundStyle(Palette.faint)
            }.padding(.horizontal, 4)
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, e in
                        switch e {
                        case .task(let t):
                            // бэклог: заголовок направления над первой карточкой каждого направления
                            if t.status == .backlog, let lane = laneHeader(list, i) {
                                Text(lane.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.5).foregroundStyle(Palette.faint)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4).padding(.top, i == 0 ? 0 : 8)
                            }
                            TaskCard(task: t, showLinearState: teams.isEmpty).onTapGesture { store.openAsPage = true; openTask = t.id }
                        case .issue(let i): IssueCard(issue: i).onTapGesture { preview = i }
                        }
                    }
                }
            }
        }
        .frame(width: 290)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Text("Добавь первый проект").font(.system(size: 18, weight: .semibold))
            Text("Слева «Добавить проект» → папка git-репозитория. Каждая задача получит своё worktree и ветку.")
                .font(.system(size: 13)).foregroundStyle(Palette.muted)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct TaskCard: View {
    @Environment(AppStore.self) var store
    @Environment(ProcessMonitor.self) var monitor
    let task: TaskItem
    var showLinearState = true

    var body: some View {
        let tpl = store.template(task.templateId)
        let p = store.project(task.projectId)
        let live = store.agents(for: task.id)
        let roles = store.roles(for: task)
        let load = monitor.totals(roots: live.map(\.pid))
        let waiting = task.status == .waiting
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let l = task.linear {
                    PriorityIcon(priority: l.priority)
                    Text(l.identifier).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
                    if showLinearState { Chip(text: l.stateName, fg: Color(linearHex: l.stateColor)) }
                } else if let r = task.request {
                    Image(systemName: r.kind == "review-pr" ? "arrow.triangle.pull" : (r.kind == "analysis" ? "doc.text.magnifyingglass" : "questionmark.bubble"))
                        .font(.system(size: 11)).foregroundStyle(Palette.waiting)
                    Text(r.kindTitle).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.muted).lineLimit(1)
                } else {
                    RoundedRectangle(cornerRadius: 2).fill(Palette.projects[(p?.colorIndex ?? 0) % Palette.projects.count]).frame(width: 8, height: 8)
                    Text("\(p?.name ?? "?") · #\(task.id)").font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(1)
                }
                Spacer()
                if task.status != .idle && task.status != .backlog && !task.isExternal { Chip(text: tpl?.name ?? task.templateId) }
                if store.isUnread(task) { Circle().fill(Palette.running).frame(width: 7, height: 7) }
            }
            Text(task.linear != nil ? String(task.title.dropFirst((task.linear?.identifier.count ?? 0) + 1)) : (task.request?.summary ?? task.title))
                .font(.system(size: 13, weight: .medium)).lineLimit(3)
            if let r = task.request {
                Text("\(r.author) · \(r.where_)").font(.system(size: 11)).foregroundStyle(Palette.faint).lineLimit(1)
            }
            if let l = task.linear, !l.labels.isEmpty {
                FlowRow(spacing: 4) {
                    ForEach(l.labels, id: \.name) { lb in
                        HStack(spacing: 4) { Circle().fill(Color(linearHex: lb.color)).frame(width: 6, height: 6); Text(lb.name) }
                            .font(.system(size: 10)).padding(.horizontal, 6).padding(.vertical, 2)
                            .overlay(Capsule().stroke(Palette.border)).foregroundStyle(Palette.muted)
                    }
                }
            }
            if let n = task.note, !n.isEmpty {
                Text("✎ \(n)").font(.system(size: 11)).foregroundStyle(Color(hex: 0xC9B98A)).lineLimit(2)
            }
            if task.status != .idle && task.status != .backlog && !task.isExternal && !task.stages.isEmpty {
                HStack(spacing: 3) {
                    ForEach(Array(task.stages.enumerated()), id: \.offset) { i, s in
                        RoundedRectangle(cornerRadius: 2).fill(stageColor(i, s)).frame(width: 16, height: 4)
                    }
                }
            }
            statusLine(tpl)
            if !live.isEmpty {
                HStack(spacing: 6) {
                    ForEach(live) { a in
                        HStack(spacing: 5) {
                            Avatar(seed: "pult-\(a.roleId)", size: 20)
                            Text("\(roles[a.roleId]?.name.lowercased() ?? a.roleName) · \(a.model)").font(.system(size: 11, weight: .semibold))
                        }
                        .padding(.leading, 2).padding(.trailing, 8).padding(.vertical, 2)
                        .foregroundStyle(a.engine.color)
                        .background(a.engine.bg, in: Capsule())
                    }
                }
            }
            if !task.branch.isEmpty || !live.isEmpty {
                HStack {
                    Text(task.branch).lineLimit(1)
                    Spacer()
                    if !live.isEmpty { Text(String(format: "CPU %.0f%%", load.cpu)) }
                }.font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
            }
        }
        .padding(12)
        .background(waiting ? Color(hex: 0x221E17) : Palette.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(waiting ? Color(hex: 0x5A4520) : (task.status == .running ? Color(hex: 0x3A4A66) : Palette.border)))
        .opacity(task.status == .done ? 0.75 : 1)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func statusLine(_ tpl: FlowTemplate?) -> some View {
        switch task.status {
        case .idle:
            Text("агенты не запущены").font(.system(size: 11)).foregroundStyle(Palette.faint)
        case .backlog:
            if !task.body.isEmpty { Text(task.body).font(.system(size: 11)).foregroundStyle(Palette.faint).lineLimit(2) }
        case .running where task.isExternal:
            Text(task.waitText).font(.system(size: 12)).foregroundStyle(Palette.running).lineLimit(2)
        case .running:
            if let tpl, task.currentStage < tpl.stages.count, task.currentStage < task.stages.count {
                let st = tpl.stages[task.currentStage]
                let round = task.stages[task.currentStage].round
                Text("\(st.name)\(round > 0 ? " · раунд \(round) из \(st.maxRounds)" : "")").font(.system(size: 12)).foregroundStyle(Palette.running)
            }
        case .queue:
            Text("в очереди").font(.system(size: 12)).foregroundStyle(Palette.muted)
        case .waiting, .stuck:
            Text(task.waitText).font(.system(size: 12)).foregroundStyle(Palette.waiting).lineLimit(3)
        case .done:
            Text(task.summary.isEmpty ? (task.waitText.isEmpty ? "готово" : task.waitText) : task.summary)
                .font(.system(size: 12)).foregroundStyle(Palette.done.opacity(0.8)).lineLimit(2)
        }
    }

    private func stageColor(_ i: Int, _ s: StageState) -> Color {
        if s.status == "done" { return Palette.done }
        if i == task.currentStage {
            if task.status == .running { return Palette.running }
            if task.status == .waiting { return Palette.waiting }
        }
        return Color(hex: 0x33383F)
    }
}

/// Полоса «Агенты сейчас»: кто чем занят. Цвет обводки = состояние.
struct AgentsNowStrip: View {
    @Environment(AppStore.self) var store
    @Environment(ProcessMonitor.self) var monitor
    @Binding var openTask: Int?

    var body: some View {
        let waiting = store.tasks.filter { $0.status == .waiting && !$0.isExternal }
        if store.liveAgents.isEmpty && waiting.isEmpty { EmptyView() } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    Text("АГЕНТЫ\nСЕЙЧАС").font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(Palette.faint).frame(width: 60, alignment: .leading)
                    ForEach(store.liveAgents) { a in
                        let cpu = monitor.totals(roots: [a.pid]).cpu
                        pill(seed: "pult-\(a.roleId)", name: a.roleName, state: String(format: "работает · CPU %.0f%%", cpu), color: Palette.running, sub: "#\(a.taskId) · \(a.model)")
                            .onTapGesture { openTask = a.taskId }
                    }
                    ForEach(waiting) { t in
                        let role = store.template(t.templateId).flatMap { tpl in t.currentStage < tpl.stages.count ? tpl.stages[t.currentStage].role : "scribe" } ?? "scribe"
                        pill(seed: "pult-\(role)", name: store.roles(for: t)[role]?.name ?? role, state: "ждёт тебя", color: Palette.waiting, sub: "#\(t.id) · погашен")
                            .onTapGesture { openTask = t.id }
                    }
                }.padding(.horizontal, 24).padding(.vertical, 12)
            }
            Divider().overlay(Palette.border)
        }
    }

    private func pill(seed: String, name: String, state: String, color: Color, sub: String) -> some View {
        HStack(spacing: 10) {
            Avatar(seed: seed, size: 38, ring: color)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 13, weight: .semibold))
                Text(state).font(.system(size: 11)).foregroundStyle(color)
                Text(sub).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.faint)
            }
        }
        .padding(.leading, 8).padding(.trailing, 12).padding(.vertical, 8)
        .background(Color(hex: 0x1A1C20), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x262A30)))
        .contentShape(Rectangle())
    }
}

/// Карточка issue Linear без задачи Пульта — чистое повторение Linear.
struct IssueCard: View {
    let issue: LinearIssue
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                PriorityIcon(priority: issue.priority)
                Text(issue.identifier).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
                Spacer()
                if let e = issue.estimate, e > 0 { Chip(text: "\(Int(e))") }
            }
            Text(issue.title).font(.system(size: 13)).foregroundStyle(Color(hex: 0xC9CDD3)).lineLimit(3)
            if !issue.labels.isEmpty {
                FlowRow(spacing: 4) {
                    ForEach(issue.labels, id: \.name) { lb in
                        HStack(spacing: 4) { Circle().fill(Color(linearHex: lb.color)).frame(width: 6, height: 6); Text(lb.name) }
                            .font(.system(size: 10)).padding(.horizontal, 6).padding(.vertical, 2)
                            .overlay(Capsule().stroke(Palette.border)).foregroundStyle(Palette.muted)
                    }
                }
            }
        }
        .padding(12)
        .background(Color(hex: 0x191B1F), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0x24272C)))
        .contentShape(Rectangle())
    }
}

/// Просмотр issue (только чтение) + «Начать разработку».
struct IssuePreviewSheet: View {
    @Environment(\.dismiss) var dismiss
    let issue: LinearIssue
    let start: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                PriorityIcon(priority: issue.priority)
                Text(issue.identifier).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.muted)
                Chip(text: issue.state.name, fg: Color(linearHex: issue.state.color))
                if !issue.cycle.isEmpty { Chip(text: issue.cycle) }
                Spacer()
                Button("Открыть в Linear") { if let u = URL(string: issue.url) { NSWorkspace.shared.open(u) } }
            }
            Text(issue.title).font(.system(size: 18, weight: .semibold)).textSelection(.enabled)
            ScrollView {
                Text((try? AttributedString(markdown: issue.description.isEmpty ? "_Описания нет_" : issue.description,
                                            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(issue.description))
                    .font(.system(size: 13)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 320).padding(12).background(Palette.card, in: RoundedRectangle(cornerRadius: 8))
            Text("Повторяется из Linear, здесь только чтение. Разработка — отдельная задача Пульта со своим worktree и веткой.")
                .font(.system(size: 11)).foregroundStyle(Palette.faint)
            HStack {
                Spacer()
                Button("Закрыть") { dismiss() }
                Button("Начать разработку") { start() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 640)
    }
}

/// «+» у проекта: новый чат/задача в своём worktree.
/// Можно сразу написать модели, выбрать движок и модель, флоу (по умолчанию — просто чат) и привязать задачу Linear.
struct NewTaskSheet: View {
    @Environment(AppStore.self) var store
    @Environment(LinearSync.self) var linear
    @Environment(\.dismiss) var dismiss
    let defaultProject: UUID?
    var preset: LinearIssue? = nil
    var onCreated: ((Int) -> Void)? = nil
    @State private var projectId: UUID?
    @State private var withLinear = false
    @State private var issue: LinearIssue?
    @State private var link = ""
    @State private var lookupError: String?
    @State private var looking = false
    @State private var found: [LinearIssue] = []
    @State private var text = ""
    @State private var templateId = "chat"
    @State private var engine: Engine = .claude
    @State private var model = ""

    private var isChat: Bool { store.template(templateId)?.stages.isEmpty ?? true }

    /// «Без проекта» в списке, пока такого проекта ещё нет: заводится при создании чата (AppStore.looseProjectId).
    static let looseTag = UUID(uuidString: "00000000-0000-0000-0000-00000000D0A1")!
    private var looseId: UUID { store.looseProject?.id ?? Self.looseTag }
    private var isLoose: Bool { projectId == looseId }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Новый чат").font(.system(size: 17, weight: .semibold))
                Picker("", selection: $projectId) {
                    Text("Без проекта · ~/Downloads").tag(Optional(looseId))
                    Divider()
                    ForEach(store.projects.filter { $0.path != AppStore.loosePath }) { p in Text(p.name).tag(Optional(p.id)) }
                }.labelsHidden().frame(width: 240)
                Spacer()
                Toggle("Задача из Linear", isOn: $withLinear).toggleStyle(.switch).controlSize(.small)
            }
            if withLinear { linearPicker }
            TextEditor(text: $text).font(.system(size: 14)).frame(height: 130)
                .scrollContentBackground(.hidden).padding(8).background(Palette.card, in: RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(isLoose ? "Что делаем? Первое сообщение модели — она работает в папке «Загрузки», без проекта"
                             : isChat ? "Что делаем? Первое сообщение модели — она работает в своём worktree этого проекта"
                                    : "Задание агентам (необязательно, если выбрана задача из Linear)")
                            .font(.system(size: 14)).foregroundStyle(Palette.faint).padding(14).allowsHitTesting(false)
                    }
                }
            HStack(spacing: 10) {
                Picker("Флоу", selection: $templateId) {
                    ForEach(store.templates) { t in Text(t.name).tag(t.id) }
                }.frame(width: 240)
                if isChat {
                    Picker("", selection: $engine) { ForEach(Engine.allCases) { Text($0.title).tag($0) } }
                        .labelsHidden().frame(width: 130)
                        .onChange(of: engine) { _, _ in model = "" }
                    ModelPicker(engine: engine, model: $model).fixedSize()
                }
                Spacer()
            }
            Text((store.template(templateId)?.summary ?? "") + (isLoose ? " · папка ~/Downloads, без git и worktree: файлы, которые модель создаст, окажутся в «Загрузках»." : " · своё worktree и ветка, env и пакеты ставятся сами, свой порт для dev-сервера."))
                .font(.system(size: 11)).foregroundStyle(Palette.faint)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                Button("Начать") { create() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(projectId == nil || (withLinear ? issue == nil : text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(22).frame(width: 680)
        .onAppear {
            projectId = defaultProject == Self.looseTag ? looseId : (defaultProject ?? store.projects.first?.id)
            if let p = preset { withLinear = true; pick(p); templateId = store.suggestedTemplate(estimate: p.estimate, projectId: projectId ?? UUID()) }
        }
    }

    private var teamKeys: [String] { projectId.flatMap { store.project($0)?.linearTeams } ?? [] }

    /// Что показать под полем: без запроса — мои открытые без чата; с запросом — совпадения из загруженных и ответ Linear.
    private var shown: [LinearIssue] {
        let q = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return store.suggestedIssues(projectId: projectId) }
        var seen = Set<String>()
        return (linear.localMatches(q, teamKeys: teamKeys) + found).filter { seen.insert($0.id).inserted }
    }

    private var linearPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Номер (892), ключ (\(teamKeys.first ?? "PRO")-892), ссылка или слова из названия", text: $link)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if let f = shown.first { pick(f) } }
                if looking { ProgressView().controlSize(.small) }
            }
            if let e = lookupError { Text(e).font(.system(size: 12)).foregroundStyle(Palette.danger) }
            if let i = issue {
                HStack(spacing: 8) {
                    PriorityIcon(priority: i.priority)
                    Text(i.identifier).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.muted)
                    Chip(text: i.state.name, fg: Color(linearHex: i.state.color))
                    Text(i.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    Spacer()
                    Button("Другая") { issue = nil }.buttonStyle(.plain).foregroundStyle(Palette.running).font(.system(size: 12))
                }
                .padding(10).background(Color(hex: 0x1B1D2B), in: RoundedRectangle(cornerRadius: 8))
            } else {
                let list = shown
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(list) { i in
                            HStack(spacing: 8) {
                                PriorityIcon(priority: i.priority)
                                Text(i.identifier).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted).frame(width: 74, alignment: .leading)
                                Text(i.title).font(.system(size: 12)).lineLimit(1)
                                Spacer()
                                if let t = store.task(forIssue: i.id) { Chip(text: "чат #\(t.id)", fg: Palette.muted) }
                                Chip(text: i.state.name, fg: Color(linearHex: i.state.color))
                            }
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .background(Palette.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                            .onTapGesture { pick(i) }
                        }
                        if list.isEmpty {
                            Text(!linear.hasKey ? "Linear не подключён" : (link.isEmpty ? "Открытых задач без чата нет — найди по номеру или названию" : (looking ? "ищу в Linear…" : "ничего не нашлось")))
                                .font(.system(size: 12)).foregroundStyle(Palette.faint).padding(8)
                        }
                    }
                }.frame(height: 160)
            }
        }
        .task(id: link + "|" + teamKeys.joined(separator: ",")) { await search() }
    }

    private func pick(_ i: LinearIssue) {
        issue = i
        lookupError = nil
        if let p = store.project(forTeam: i.teamKey) { projectId = p.id }
    }

    /// Поиск в Linear по мере ввода (с паузой 0,35 с): номер — во всех командах проекта, слова — полнотекстовый поиск Linear.
    private func search() async {
        found = []
        lookupError = nil
        let q = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, linear.hasKey else { return }
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        looking = true
        defer { looking = false }
        do {
            let r = try await linear.search(q, teamKeys: teamKeys)
            guard !Task.isCancelled else { return }
            found = r
        } catch {
            if !Task.isCancelled { lookupError = error.localizedDescription }
        }
    }

    private func create() {
        guard var pid = projectId else { return }
        if pid == Self.looseTag { pid = store.looseProjectId() }
        let msg = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = msg.split(separator: "\n").first.map(String.init) ?? "Чат"
        let id: Int
        if withLinear, let i = issue {
            id = store.createTask(projectId: pid, title: "\(i.identifier) \(i.title)", body: isChat ? "" : msg,
                                  templateId: templateId, source: "linear", linear: i.ref)
        } else {
            id = store.createTask(projectId: pid, title: String(firstLine.prefix(80)), body: isChat ? "" : msg, templateId: templateId)
        }
        if isChat {
            let first = msg.isEmpty ? "Начинаем работу над задачей из Linear. Изучи её и код, предложи план и задай вопросы, если нужно." : msg
            store.chat(id, text: first, engine: engine, model: model)
        }
        onCreated?(id)
        dismiss()
    }
}

/// Новая карточка бэклога: название, направление, подробности.
struct BacklogForm: View {
    let lanes: [String]
    let add: (String, String, String) -> Void
    @State private var title = ""
    @State private var lane = ""
    @State private var body_ = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("В бэклог").font(.system(size: 14, weight: .semibold))
            TextField("Что сделать · 🔥 срочно, 💭 потом", text: $title).textFieldStyle(.roundedBorder)
            HStack {
                TextField("Направление", text: $lane).textFieldStyle(.roundedBorder)
                if !lanes.isEmpty {
                    Menu("Из списка") { ForEach(lanes, id: \.self) { l in Button(l) { lane = l } } }.fixedSize()
                }
            }
            TextEditor(text: $body_).font(.system(size: 12)).frame(height: 70)
                .scrollContentBackground(.hidden).padding(4).background(Palette.card, in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Text("Без worktree и агентов").font(.system(size: 11)).foregroundStyle(Palette.faint)
                Spacer()
                Button("Добавить") {
                    add(title.trimmingCharacters(in: .whitespacesAndNewlines), lane, body_.trimmingCharacters(in: .whitespacesAndNewlines))
                    title = ""; body_ = ""
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14).frame(width: 380)
    }
}
