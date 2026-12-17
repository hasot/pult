import SwiftUI
import AppKit

@main
struct PultApp: App {
    @State private var store = AppStore()

    init() {
        HangCatcher.start()
        if CommandLine.arguments.contains("--acp-test") {
            let engine: Engine = CommandLine.arguments.compactMap(Engine.init(rawValue:)).first ?? .claude
            Task.detached {
                let cwd = ProcessInfo.processInfo.environment["PULT_TEST_CWD"] ?? Paths.home
                let s = AgentSession(engine: engine, model: engine.defaultModel, roleId: "test", cwd: cwd)
                do {
                    print("opening…"); try await s.open(cwd: cwd); print("session", s.sessionId)
                    let r = try await s.prompt("Reply with exactly: pong"); print("reply:", r)
                } catch { print("ERR", error) }
                s.close(); exit(0)
            }
        }
        if CommandLine.arguments.contains("--render-retro") {   // картинка ретро без окна (PULT_SUPPORT=копия, PULT_RETRO=имя файла без .md, PULT_OUT)
            Task { @MainActor in
                let st = AppStore()
                let env = ProcessInfo.processInfo.environment
                let docs = st.retroDocs()
                guard let out = env["PULT_OUT"], let d = docs.first(where: { $0.file == env["PULT_RETRO"] }) ?? docs.first,
                      let text = try? String(contentsOfFile: d.path, encoding: .utf8) else { print("PULT_RETRO/PULT_OUT?"); exit(1) }
                let v = RetroDocView(doc: d, text: text, data: st.loadRetroData(d))
                    .padding(24).frame(width: 1100).background(Palette.bg).environment(st).environment(\.colorScheme, .dark)
                let r = ImageRenderer(content: v)
                r.scale = 1.5
                if let img = r.nsImage, let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: out)); print("ok", out)
                } else { print("render failed") }
                exit(0)
            }
        }
        if CommandLine.arguments.contains("--render-scores") {   // картинка панелей оценок без окна (PULT_SUPPORT=копия, PULT_TASK, PULT_OUT)
            Task { @MainActor in
                let st = AppStore()
                let env = ProcessInfo.processInfo.environment
                guard let id = env["PULT_TASK"].flatMap(Int.init), let t = st.task(id), let out = env["PULT_OUT"] else { print("PULT_TASK/PULT_OUT?"); exit(1) }
                let v = VStack(alignment: .leading, spacing: 24) {
                    RatingContent(openTask: .constant(nil)).frame(width: 1200)
                    TaskScoresPanel(task: t).frame(width: 360)
                    if let md = env["PULT_MD"].flatMap({ try? String(contentsOfFile: $0, encoding: .utf8) }) { MarkdownText(text: md).frame(width: env["PULT_MDW"].flatMap(Double.init).map { CGFloat($0) } ?? 900) }
                }.padding(20).background(Palette.bg).environment(st).environment(\.colorScheme, .dark)
                let r = ImageRenderer(content: v)
                r.scale = 2
                if let img = r.nsImage, let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: out)); print("ok", out)
                } else { print("render failed") }
                exit(0)
            }
        }
        if CommandLine.arguments.contains("--render-task") {   // лента задачи и идущий ответ без окна (PULT_SUPPORT=копия, PULT_TASK, PULT_OUT — префикс файлов)
            Task { @MainActor in
                let st = AppStore()
                let env = ProcessInfo.processInfo.environment
                guard let id = env["PULT_TASK"].flatMap(Int.init), let t = st.task(id), let out = env["PULT_OUT"] else { print("PULT_TASK/PULT_OUT?"); exit(1) }
                await st.preloadFeeds([id])
                let roles = st.roles(for: t)
                let box = st.streamBox(AppStore.tkey(id, ""))
                @MainActor func shot(_ name: String) {
                    let v = VStack(alignment: .leading, spacing: 14) {
                        ForEach(st.feed(id).suffix(6)) { e in FeedRow(event: e, roles: roles).equatable() }
                        if box.active { StreamingMessage(box: box, name: "Чат") }
                    }.padding(20).frame(width: 900).background(Palette.bg).environment(st).environment(\.colorScheme, .dark)
                    let r = ImageRenderer(content: v)
                    r.scale = 1.5
                    if let img = r.nsImage, let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: out + "-\(name).png")); print("ok", out + "-\(name).png", "stream", box.text.count)
                    } else { print("render failed", name) }
                }
                shot("feed")
                // ответ идёт: куски текста как от агента, стрим сливается в StreamBox раз в ~66 мс
                let words = "Проверил компонент: **PurchaseWidget** монтируется дважды, потому что `useMediaQuery` на сервере отдаёт false.\n\n- первый пункт с `кодом`\n- второй пункт\n\n| файл | строк |\n|---|---:|\n| widget.tsx | 120 |\n".split(separator: " ")
                for (i, w) in words.enumerated() {
                    st.stream(id, role: "chat", String(w) + " ")
                    try? await Task.sleep(nanoseconds: 33_000_000)
                    if i == words.count / 3 { try? await Task.sleep(nanoseconds: 150_000_000); shot("stream1") }
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
                shot("stream2")
                exit(0)
            }
        }
        if CommandLine.arguments.contains("--render-bench") {   // цена раскладки последних ответов ленты без окна (PULT_SUPPORT=копия, PULT_TASK; PULT_SWIFTUI_TEXT=1 — прежний текст)
            Task { @MainActor in
                let st = AppStore()
                guard let id = ProcessInfo.processInfo.environment["PULT_TASK"].flatMap(Int.init), let t = st.task(id) else { print("PULT_TASK?"); exit(1) }
                await st.preloadFeeds([id], warmText: false)
                let roles = st.roles(for: t)
                let evs = Array(st.feed(id).filter { $0.kind == .chat || $0.kind == .agent }.suffix(12))
                let chars = evs.reduce(0) { $0 + $1.text.count }
                @MainActor func time<V: View>(_ v: V) -> (ms: Double, h: CGFloat) {
                    let hv = NSHostingView(rootView: v.frame(width: 824).environment(st).environment(\.colorScheme, .dark))
                    let t0 = Date()
                    let h = hv.fittingSize.height
                    hv.frame = NSRect(x: 0, y: 0, width: 824, height: h)
                    hv.layoutSubtreeIfNeeded()
                    return (Date().timeIntervalSince(t0) * 1000, h)
                }
                let variants: [(String, (FeedEvent) -> AnyView)] = [
                    ("строка", { AnyView(FeedRow(event: $0, roles: roles)) }),
                    ("markdown", { AnyView(MarkdownText(text: AppStore.cleanAgentText($0.text))) }),
                ]
                if ProcessInfo.processInfo.environment["PULT_BENCH_SIDEBAR"] != nil {   // боковая панель целиком: первый раз и повторно
                    @MainActor func side() -> some View {
                        Sidebar(screen: .constant(.home), openTask: .constant(id)).frame(width: 272, height: 900)
                            .environment(st.services).environment(st.linear).environment(st.signals).environment(st.monitor).environment(st.requests).environment(st.ext)
                    }
                    let a = time(side()).ms, b = time(side()).ms, c = (0..<5).map { _ in time(side()).ms }.min() ?? 0
                    print(String(format: "BENCH боковая панель: первый %.1f, второй %.1f, лучший %.1f мс; задач %d, проектов %d", a, b, c, st.tasks.count, st.projects.count))
                    exit(0)
                }
                for (name, make) in variants {
                    let cold = evs.map { time(make($0)) }   // первый раз: разбор разметки и сборка текста
                    let warm = evs.map { time(make($0)) }
                    print(String(format: "BENCH %@ (%@): %d ответов, %d знаков: первый раз %.1f мс, потом %.1f мс; высота %.0f", name, RichText.on ? "AppKit" : "SwiftUI",
                                 evs.count, chars, cold.reduce(0) { $0 + $1.ms }, warm.reduce(0) { $0 + $1.ms }, warm.reduce(0) { $0 + $1.h }))
                }
                exit(0)
            }
        }
        if CommandLine.arguments.contains("--setup-test") {   // настройщик без окна (PULT_SUPPORT=пустая папка, PULT_ANSWER — ответ пользователя)
            Task { @MainActor in
                let st = AppStore()   // разбирает входящие: туда приходят `pult project add`
                let c = SetupChat()
                c.start(Detect.engines(Detect.scanTools()).first ?? .claude)
                @MainActor func wait() async { try? await Task.sleep(nanoseconds: 3_000_000_000); while c.busy { try? await Task.sleep(nanoseconds: 1_000_000_000) } }
                await wait()
                print("=== настройщик\n" + (c.msgs.last?.text ?? "") + "\nERROR: " + (c.error ?? "-"))
                if let a = ProcessInfo.processInfo.environment["PULT_ANSWER"] {
                    c.send(a); await wait()
                    print("=== после ответа\n" + (c.msgs.last?.text ?? "") + "\nERROR: " + (c.error ?? "-"))
                }
                print("PROJECTS", st.projects.map { "\($0.name) [\($0.group ?? "-")]" })
                c.close(); exit(0)
            }
        }
        if CommandLine.arguments.contains("--judge-test") {   // слепой судья по задаче PULT_TASK (PULT_SUPPORT=копия, PULT_VAULT=тестовый волт)
            Task { @MainActor in
                let st = AppStore()
                guard let id = ProcessInfo.processInfo.environment["PULT_TASK"].flatMap(Int.init) else { print("PULT_TASK?"); exit(1) }
                print("steps:", st.unjudgedSteps(id).map { "\($0.event.engine) \($0.kind) \($0.label)" })
                await st.judgeTask(id)
                for s in st.task(id)?.scores ?? [] { print(String(format: "%.1f", s.value), s.engine, s.kind, s.label, "|", s.judge, "|", s.why) }
                print("ERROR:", st.task(id)?.judgeError ?? "-")
                exit(0)
            }
        }
        if CommandLine.arguments.contains("--schedule-test") {   // команды расписаний на копии (PULT_SUPPORT=…, PULT_JOBS — JSON-массив команд)
            Task { @MainActor in
                let st = AppStore()
                let jobs = (try? JSONSerialization.jsonObject(with: Data((ProcessInfo.processInfo.environment["PULT_JOBS"] ?? "[]").utf8))) as? [[String: Any]] ?? []
                for j in jobs { print(">", j["action"] as? String ?? "", "→", st.scheduleCommand(j["action"] as? String ?? "", j)) }
                exit(0)
            }
        }
        if CommandLine.arguments.contains("--retro-test") {   // ретро недели на копии данных (PULT_SUPPORT=копия, PULT_VAULT=тестовый волт)
            Task { @MainActor in
                let st = AppStore()
                st.schedules = []   // в тесте — без расписаний
                let env = ProcessInfo.processInfo.environment
                let d = DateFormatter(); d.dateFormat = "yyyy-MM-dd"
                let pFrom = env["PULT_FROM"].flatMap(d.date(from:)), pTo = env["PULT_TO"].flatMap(d.date(from:))
                let to = pTo ?? Date(), from = pFrom ?? st.defaultRetroStart(to: to)
                let rt = st.retroTasks(from: from, to: to)
                print("period:", AppStore.periodText(from, to), "tasks:", rt.count, "previous:", st.previousRetro(before: to)?.file ?? "-")
                if env["PULT_STATS_ONLY"] != nil {
                    if let p = st.previousRetro(before: to) {
                        print(st.retroComparison(prev: st.retroMetrics(from: p.from ?? p.end.addingTimeInterval(-7 * 86400), to: p.end), cur: st.retroMetrics(from: from, to: to)))
                    }
                    print(st.retroStats(rt, from: from, to: to).prefix(900)); exit(0)
                }
                let pid = env["PULT_PROJECT"].flatMap { n in st.projects.first { $0.name == n }?.id }
                if env["PULT_PROMPT_ONLY"] != nil {   // промпт разбора без модели — проверить, что в него попадает
                    let rt2 = st.retroTasks(from: from, to: to, project: pid)
                    let data = st.retroData(rt2, from: from, to: to, prev: nil)
                    print(st.retroPrompt(rt2, stats: st.retroStats(rt2, from: from, to: to, project: pid), from: from, to: to, prev: nil,
                                         scope: pid.flatMap(st.project), data: data)); exit(0)
                }
                let r = await st.runRetro(from: pFrom, to: pTo, project: pid)
                print(r.ok, r.text, AppStore.retroDir.path)
                exit(0)
            }
        }
        if CommandLine.arguments.contains("--council-test") {   // прогон обсуждения на пустых данных (PULT_SUPPORT=…)
            Task { @MainActor in
                let st = AppStore()
                let env = ProcessInfo.processInfo.environment
                let team = env["PULT_TEAM"]   // id флоу «Команда» — задание идёт через Чат 1, как у человека
                st.tasks.append(TaskItem(id: 9001, projectId: UUID(), title: "Проверка обсуждения", body: "", templateId: team ?? "chat"))
                let topic = env["PULT_TOPIC"] ?? "Вывод: в Swift Array — значимый тип, поэтому `let b = a` сразу копирует весь буфер элементов."
                let th: String
                if team != nil {   // флоу «Команда»: Чат 1 в режиме обсуждения
                    st.update(9001) { $0.mainCouncil = true; $0.mainThree = team == "team-three" ? true : nil }
                    st.chat(9001, text: topic, engine: .claude, model: "")
                    th = ""
                } else {
                    guard let x = st.startCouncil(9001, topic: topic, work: env["PULT_WORK"]) else { print("no thread"); exit(1) }
                    th = x
                }
                if let c = env["PULT_COMMENT"] {
                    Task { @MainActor in try? await Task.sleep(nanoseconds: 15_000_000_000); st.addComment(9001, c, thread: th); print("COMMENT SENT") }
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                while st.threadActivity[AppStore.tkey(9001, th)] != nil { try? await Task.sleep(nanoseconds: 2_000_000_000) }
                for e in st.feed(9001) where (e.thread ?? "") == th && e.kind != .tool {
                    print("=== \(e.kind) \(e.role) \(e.engine) r\(e.round)\n\(e.text)\n")
                }
                print("DECISIONS", st.task(9001)?.decisions.map { "[\($0.status)] \($0.text)" } ?? [])
                exit(0)
            }
        }
        // картинки без окна: приложение не активируется и не забирает фокус у того, кто работает за Маком
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--render-") }) {
            NSApplication.shared.setActivationPolicy(.prohibited)
            return
        }
        // замер, пока человек работает за Маком: фокус не забирает, окно — на экране без курсора;
        // в stealth ещё и прозрачное, сквозь него кликается (Perf.stealth)
        if PerfHarness.on {
            NSApplication.shared.setActivationPolicy(.accessory)
            PerfHarness.placeWindows()
            return
        }
        // запуск через `swift run` — делаем из процесса нормальное оконное приложение
        NSApplication.shared.setActivationPolicy(.regular)
        DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true) }
    }

    var body: some Scene {
        WindowGroup("Пульт") {
            if CommandLine.arguments.contains(where: { $0.hasPrefix("--render-") }) {
                Color.clear.frame(width: 1, height: 1)
                    .onAppear { NSApp.windows.forEach { $0.alphaValue = 0; $0.orderOut(nil) } }
            } else {
            RootView()
                .environment(store)
                .environment(store.monitor)
                .environment(store.services)
                .environment(store.linear)
                .environment(store.requests)
                .environment(store.ext)
                .environment(store.signals)
                .preferredColorScheme(.dark)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .commands { LayoutCommands() }
        .defaultSize(width: 1440, height: 900)
    }
}

struct IdBox: Identifiable { let id: UUID }

/// Какие доски показывать. Папка: одна общая доска на все её проекты (по умолчанию), по доске на проект или без доски.
/// Проект вне папки (или в папке «по доске на проект»): своя доска (по умолчанию) или без доски. Хранится в UserDefaults.
enum BoardLayout {
    static let key = "pult.boards.layout"
    enum FolderMode: String, CaseIterable { case one, each, off
        var title: String { switch self { case .one: "Одна доска на папку"; case .each: "По доске на каждый проект"; case .off: "Без доски" } }
    }
    static func parse(_ raw: String) -> [String: String] {
        Dictionary(raw.split(separator: "\n").compactMap { l -> (String, String)? in
            let p = l.split(separator: "=", maxSplits: 1); return p.count == 2 ? (String(p[0]), String(p[1])) : nil
        }, uniquingKeysWith: { $1 })
    }
    static func dump(_ d: [String: String]) -> String { d.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n") }
    static func folder(_ g: String, _ raw: String) -> FolderMode { FolderMode(rawValue: parse(raw)["g:" + g] ?? "") ?? .one }
    static func projectOn(_ id: UUID, _ raw: String) -> Bool { parse(raw)["p:" + id.uuidString] != "off" }
    static func set(_ k: String, _ v: String?, _ raw: inout String) { var d = parse(raw); d[k] = v; raw = dump(d) }

    enum Entry: Identifiable { case group(String, [Project]), project(Project, indent: Bool)
        var id: String { switch self { case .group(let g, _): "g:" + g; case .project(let p, _): "p:" + p.id.uuidString } }
    }
    /// Доски в порядке сайдбара.
    @MainActor static func entries(_ store: AppStore, _ raw: String) -> [Entry] {
        var out: [Entry] = []
        for g in store.groups {
            let inside = store.projects.filter { $0.group == g }
            guard !inside.isEmpty else { continue }
            switch folder(g, raw) {
            case .one: out.append(.group(g, inside))
            case .each: out += inside.filter { projectOn($0.id, raw) }.map { .project($0, indent: true) }
            case .off: break
            }
        }
        out += store.projects.filter { ($0.group == nil || !store.groups.contains($0.group!)) && projectOn($0.id, raw) }.map { .project($0, indent: false) }
        return out
    }
}

enum Screen: Hashable {
    case home, all, inbox, requests, map, history, extensions, project(UUID), group(String), processes, agents, templates, memory, services, settings, rating, schedules, retro
}

struct RootView: View {
    @Environment(AppStore.self) var store
    @State private var screen: Screen = .home
    @State private var openTask: Int?
    @AppStorage(LayoutKeys.sidebarWidth) private var sidebarWidth = 272.0
    @AppStorage(LayoutKeys.sidebarHidden) private var sidebarHidden = false
    @AppStorage(LayoutKeys.inspectorWidth) private var inspectorWidth = 360.0
    @AppStorage(LayoutKeys.inspectorHidden) private var inspectorHidden = false

    var body: some View {
        Group {
            if store.settings.onboarded != true {
                SetupView(finish: { screen = .home }).foregroundStyle(Palette.text)
            } else {
                main
            }
        }
        .modifier(WindowRoot(minWidth: minWidth, minHeight: 600))
    }

    /// Минимум окна из ширин панелей (боковая, правая панель задачи) и места под ленту — без измерения содержимого.
    private var minWidth: CGFloat {
        let side = sidebarHidden ? 56 : sidebarWidth + 6
        let inspector = openTask != nil && !inspectorHidden ? inspectorWidth + 6 : 0
        return max(860, side + inspector + 420)
    }

    private var main: some View {
        HStack(spacing: 0) {
            if sidebarHidden {
                SidebarRail(screen: $screen, openTask: $openTask)
                Divider().overlay(Palette.border)
            } else {
                Sidebar(screen: $screen, openTask: $openTask).frame(width: sidebarWidth)
                ResizeHandle(width: $sidebarWidth, range: 200...460, grows: 1)
            }
            Group {
                if let id = openTask, store.task(id) != nil {
                    // своя вью на каждую задачу: состояние (чат, вкладка, черновик) не переезжает в другую задачу
                    TaskDetailView(taskId: id, start: store.startView(id), close: { openTask = nil }).id(id)
                } else {
                    switch screen {
                    case .all: BoardView(projectId: nil, openTask: $openTask)
                    case .home: HomeView(screen: $screen, openTask: $openTask)
                    case .requests: RequestsView(openTask: $openTask)
                    case .map: AgentMapView(openTask: $openTask)
                    case .inbox: InboxView(openTask: $openTask)
                    case .history: HistoryView(openTask: $openTask)
                    case .extensions: ExtensionsView()
                    case .project(let id): BoardView(projectId: id, openTask: $openTask).id(id)
                    case .group(let g): BoardView(projectId: nil, group: g, openTask: $openTask).id("g:" + g)
                    case .processes: LoadView(openTask: $openTask)
                    case .agents: AgentsView()
                    case .templates: TemplatesView()
                    case .memory: MemoryView()
                    case .services: ServicesView()
                    case .settings: SettingsView()
                    case .rating: RatingView(openTask: $openTask)
                    case .schedules: SchedulesView(openTask: $openTask, screen: $screen)
                    case .retro: RetroView()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.bg)
        }
        .onAppear { PerfHarness.start(store) { openTask = $0 } }
        .background(Palette.bg)
        .foregroundStyle(Palette.text)
        .overlay(alignment: .bottom) {
            if let e = store.lastError {
                HStack {
                    Text(e).font(.system(size: 12))
                    Button("OK") { store.lastError = nil }
                }
                .padding(10).background(Color(hex: 0x3A1F1F), in: RoundedRectangle(cornerRadius: 8)).padding()
            }
        }
    }
}

struct Sidebar: View {
    @Environment(AppStore.self) var store
    @Environment(ServicesModel.self) var services
    @Environment(LinearSync.self) var linear
    @Binding var screen: Screen
    @Binding var openTask: Int?

    @AppStorage("pult.collapsedProjects") private var collapsedRaw = ""
    @AppStorage(BoardLayout.key) private var boardsRaw = ""
    @AppStorage(LayoutKeys.sidebarHidden) private var sidebarHidden = false
    @State private var renaming: Int?
    @State private var renameText = ""
    @State private var confirmArchive: (Int, [String])?
    @State private var closedChatsNote: String?
    @State private var dropTarget: String?          // подсветка, куда упадёт перетаскиваемое
    @State private var askGroup: GroupAsk?
    @State private var groupName = ""
    struct GroupAsk: Identifiable {
        enum Mode { case create, rename(String) }
        let id = UUID()
        let mode: Mode
        var moveProject: UUID? = nil                 // «Новая папка…» из меню проекта — сразу переложить его туда
    }
    @State private var newChatFor: UUID?
    @State private var showAllFor: Set<UUID> = []

    private var collapsed: Set<String> { Set(collapsedRaw.split(separator: ",").map(String.init)) }
    private func toggleCollapsed(_ id: UUID) {
        var c = collapsed
        if c.contains(id.uuidString) { c.remove(id.uuidString) } else { c.insert(id.uuidString) }
        collapsedRaw = c.joined(separator: ",")
    }

    var body: some View {
        let _ = PerfHarness.count("sidebar")
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Пульт").font(.system(size: 15, weight: .bold))
                Spacer()
                PanelToggle(systemImage: "sidebar.left", help: "Скрыть левую панель (⌃⌘S)") { withAnimation(.easeOut(duration: 0.15)) { sidebarHidden = true } }
            }.padding(.leading, 12).padding(.trailing, 4).padding(.top, 34).padding(.bottom, 10)
            item(.home, "Рабочее место", "house")
            item(.inbox, "Ждут меня", "tray", badge: store.tasks.filter { $0.status == .waiting && !$0.isExternal }.count, badgeColor: Palette.waiting,
                 dot: store.tasks.contains { !$0.isExternal && store.isUnread($0) } ? Palette.running : nil)
            if store.settings.requestsDir != nil { item(.requests, "Запросы ко мне", "exclamationmark.bubble", badge: store.tasks.filter { $0.isExternal && $0.status == .waiting }.count, badgeColor: Color(hex: 0xF06B6B)) }
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    HStack {
                        SectionTitle(text: "Проекты и чаты")
                        Spacer()
                        Menu {
                            Button("Чат без проекта (в «Загрузках»)…") { newChatFor = NewTaskSheet.looseTag }
                            Button("Добавить проект…") { addProject() }
                            Button("Новая папка…") { askGroup = GroupAsk(mode: .create) }
                        } label: { Image(systemName: "plus.circle").font(.system(size: 12)) }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .foregroundStyle(Palette.muted).help("Добавить проект или папку")
                    }.padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 4)
                    // папки (перетаскиваются, в них перетаскиваются проекты), потом проекты без папки
                    ForEach(store.groups, id: \.self) { g in groupTree(g) }
                    ForEach(store.projects.filter { $0.group == nil || !store.groups.contains($0.group!) }) { p in projectTree(p, indent: 0) }
                    if !store.groups.isEmpty {
                        Text(dropTarget == "loose" ? "отпусти — проект будет без папки" : "перетащи проект сюда — без папки")
                            .font(.system(size: 10)).foregroundStyle(dropTarget == "loose" ? Palette.running : Palette.faint)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 26).padding(.vertical, 6)
                            .background(dropTarget == "loose" ? Palette.running.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .dropDestination(for: String.self) { items, _ in
                                guard let id = items.first.flatMap(UUID.init(uuidString:)) else { return false }
                                store.moveProject(id, toGroup: nil); return true
                            } isTargeted: { dropTarget = $0 ? "loose" : (dropTarget == "loose" ? nil : dropTarget) }
                    }
                    SectionTitle(text: "Обзор").padding(.horizontal, 12).padding(.top, 16).padding(.bottom, 4)
                    boards
                    item(.history, "История", "clock.arrow.circlepath")
                    item(.map, "Карта агентов", "point.3.filled.connected.trianglepath.dotted")
                    item(.rating, "Рейтинг моделей", "chart.bar.xaxis")
                    item(.retro, "Ретро недели", "text.badge.checkmark")
                    item(.schedules, "Расписание", "calendar.badge.clock", dot: store.schedules.contains { !$0.paused && $0.runs.first?.ok == false } ? Palette.danger : nil)
                    SectionTitle(text: "Система").padding(.horizontal, 12).padding(.top, 16).padding(.bottom, 4)
                    item(.agents, "Агенты", "person.2")
                    item(.extensions, "Плагины и навыки", "puzzlepiece.extension")
                    item(.templates, "Флоу-шаблоны", "arrow.triangle.branch")
                    item(.settings, "Настройки Пульта", "gearshape")
                    item(.memory, "Память агентов", "doc.text")
                    item(.processes, "Нагрузка", "cpu")
                    item(.services, "Фоновые службы", "dot.radiowaves.left.and.right",
                         dot: linear.error != nil ? Palette.danger : (services.items.contains { $0.mine && $0.loaded } ? Palette.done : Palette.faint))
                }
            }
            SidebarLoad(screen: $screen, openTask: $openTask).padding(.top, 8)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(Palette.side)
        .sheet(item: Binding(get: { newChatFor.map { IdBox(id: $0) } }, set: { newChatFor = $0?.id })) { b in
            NewTaskSheet(defaultProject: b.id, onCreated: { openTask = $0 })
        }
        .alert("Название чата", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Название", text: $renameText)
            Button("Готово") { if let id = renaming { store.renameTask(id, renameText) }; renaming = nil }
            Button("Отмена", role: .cancel) { renaming = nil }
        }
        .alert(closedChatsNote ?? "", isPresented: Binding(get: { closedChatsNote != nil }, set: { if !$0 { closedChatsNote = nil } })) {
            Button("OK") { closedChatsNote = nil }
        }
        .alert("Закрыть задачу?", isPresented: Binding(get: { confirmArchive != nil }, set: { if !$0 { confirmArchive = nil } })) {
            Button("Закрыть и удалить правки", role: .destructive) {
                if let c = confirmArchive { store.archive(c.0); if openTask == c.0 { openTask = nil } }
                confirmArchive = nil
            }
            Button("Отмена", role: .cancel) { confirmArchive = nil }
        } message: {
            let files = confirmArchive?.1 ?? []
            Text("В worktree \(files.count) незакоммиченных файлов — они пропадут: \(files.prefix(5).joined(separator: ", "))\(files.count > 5 ? "…" : ""). Закоммиченное останется в ветке, история задачи — в «Истории» и Обсидиане.")
        }
        .alert(askGroupTitle, isPresented: Binding(get: { askGroup != nil }, set: { if !$0 { askGroup = nil } })) {
            TextField("Например, Работа", text: $groupName)
            Button("Готово") {
                if let a = askGroup {
                    switch a.mode {
                    case .create:
                        store.addGroup(groupName)
                        if let pid = a.moveProject { store.moveProject(pid, toGroup: groupName.trimmingCharacters(in: .whitespaces)) }
                    case .rename(let old):
                        store.renameGroup(old, to: groupName)
                        if let m = BoardLayout.parse(boardsRaw)["g:" + old] { BoardLayout.set("g:" + old, nil, &boardsRaw); BoardLayout.set("g:" + groupName, m, &boardsRaw) }
                    }
                }
                askGroup = nil; groupName = ""
            }
            Button("Отмена", role: .cancel) { askGroup = nil; groupName = "" }
        }
    }

    private var askGroupTitle: String {
        if case .rename(let g) = askGroup?.mode { return "Переименовать папку «\(g)»" }
        return "Новая папка"
    }

    /// Папка: заголовок со стрелкой, в неё перетаскиваются проекты и другие папки (порядок).
    @ViewBuilder private func groupTree(_ g: String) -> some View {
        let key = "g:" + g
        let isCollapsed = collapsedRaw.split(separator: ",").contains { $0 == key }
        let inside = store.projects.filter { $0.group == g }
        let waiting = store.tasks.filter { t in inside.contains { $0.id == t.projectId } && t.status == .waiting && !t.isExternal }.count
        HStack(spacing: 6) {
            Image(systemName: isCollapsed ? "chevron.right" : "chevron.down").font(.system(size: 9, weight: .bold)).frame(width: 12).foregroundStyle(Palette.faint)
            Image(systemName: isCollapsed ? "folder" : "folder.fill").font(.system(size: 11)).foregroundStyle(Palette.muted)
            Text(g).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.muted).lineLimit(1)
            Text("\(inside.count)").font(.system(size: 10)).foregroundStyle(Palette.faint)
            if waiting > 0 && isCollapsed { Circle().fill(Palette.waiting).frame(width: 6, height: 6) }
            Spacer(minLength: 0)
        }
        .padding(.leading, 6).padding(.trailing, 8).padding(.vertical, 5)
        .background(dropTarget == key ? Palette.running.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(dropTarget == key ? Palette.running.opacity(0.6) : .clear))
        .contentShape(Rectangle())
        .onTapGesture { toggleKey(key) }
        .draggable("group:" + g)
        .dropDestination(for: String.self) { items, _ in
            guard let it = items.first else { return false }
            if it.hasPrefix("group:") { store.moveGroup(String(it.dropFirst(6)), before: g); return true }
            guard let id = UUID(uuidString: it) else { return false }
            store.moveProject(id, toGroup: g); return true
        } isTargeted: { dropTarget = $0 ? key : (dropTarget == key ? nil : dropTarget) }
        .contextMenu {
            Button("Переименовать…") { groupName = g; askGroup = GroupAsk(mode: .rename(g)) }
            Button("Новая папка…") { askGroup = GroupAsk(mode: .create) }
            Divider()
            boardMenu(folder: g)
            Divider()
            Button("Удалить папку (проекты останутся)") { store.removeGroup(g) }
        }
        if !isCollapsed {
            ForEach(inside) { p in projectTree(p, indent: 14) }
            if inside.isEmpty {
                Text("пусто — перетащи сюда проект").font(.system(size: 11)).foregroundStyle(Palette.faint).padding(.leading, 40).padding(.bottom, 4)
            }
        }
    }

    private func toggleKey(_ key: String) {
        var c = Set(collapsedRaw.split(separator: ",").map(String.init))
        if c.contains(key) { c.remove(key) } else { c.insert(key) }
        collapsedRaw = c.sorted().joined(separator: ",")
    }

    /// Проект: строка проекта с «+» и доской, под ней — его чаты (открытые и недавние).
    @ViewBuilder private func projectTree(_ p: Project, indent: CGFloat) -> some View {
        let isCollapsed = collapsed.contains(p.id.uuidString)
        let chats = store.tasks.filter { $0.projectId == p.id && !$0.isExternal && $0.archivedAt == nil && $0.status != .backlog }
            .sorted { a, b in
                let ra = a.status == .done ? 1 : 0, rb = b.status == .done ? 1 : 0
                return ra != rb ? ra < rb : lastTouch(a) > lastTouch(b)
            }
        let open = chats.filter { $0.status != .done }
        let recent = chats.filter { $0.status != .done || lastTouch($0) > Date().addingTimeInterval(-3 * 86400) }
        // запросы (ревью PR, анализ, вопросы) — своими подгруппами, не вперемешку с задачами
        let own = recent.filter { Self.requestKind($0) == nil }
        let shown = showAllFor.contains(p.id) ? own : Array(own.prefix(6))
        HStack(spacing: 6) {
            Button { toggleCollapsed(p.id) } label: {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down").font(.system(size: 9, weight: .bold)).frame(width: 12)
            }.buttonStyle(.plain).foregroundStyle(Palette.faint)
            Button { screen = .project(p.id); openTask = nil } label: {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 2).fill(Palette.projects[p.colorIndex % Palette.projects.count]).frame(width: 8, height: 8)
                    Text(p.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    if !open.isEmpty { Text("\(open.count)").font(.system(size: 11)).foregroundStyle(Palette.faint) }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { newChatFor = p.id } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).frame(width: 20, height: 20)
                    .background(Color(hex: 0x262A30), in: RoundedRectangle(cornerRadius: 5))
            }.buttonStyle(.plain).foregroundStyle(Palette.text).help("Новый чат в \(p.name)")
        }
        .padding(.leading, 6 + indent).padding(.trailing, 8).padding(.vertical, 6)
        .background(screen == .project(p.id) && openTask == nil ? Color(hex: 0x262A30) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .top) {   // куда встанет перетаскиваемый проект
            if dropTarget == "p:" + p.id.uuidString { Rectangle().fill(Palette.running).frame(height: 2).padding(.leading, indent) }
        }
        .draggable(p.id.uuidString) {
            Label(p.name, systemImage: "folder").font(.system(size: 12)).padding(6).background(Palette.card, in: RoundedRectangle(cornerRadius: 6))
        }
        .dropDestination(for: String.self) { items, _ in
            guard let it = items.first, let id = UUID(uuidString: it) else { return false }
            store.moveProject(id, toGroup: p.group, before: p.id); return true
        } isTargeted: { let k = "p:" + p.id.uuidString; dropTarget = $0 ? k : (dropTarget == k ? nil : dropTarget) }
        .contextMenu {
            Button("Новый чат") { newChatFor = p.id }
            Button("Доска проекта") { screen = .project(p.id); openTask = nil }
            boardMenu(project: p)
            Divider()
            Button("Закрыть все чаты (задачи останутся)") {
                let r = store.closeAllChats(project: p.id)
                closedChatsNote = r.chats == 0 && r.skipped == 0 ? "Открытых чатов в «\(p.name)» нет"
                    : "Закрыл \(r.chats) чатов в \(r.tasks) задачах — отчёты пишутся в сами задачи."
                      + (r.skipped > 0 ? " Не тронул \(r.skipped) — там агент сейчас работает." : "")
            }
            Divider()
            Menu("Переместить в папку") {
                ForEach(store.groups.filter { $0 != p.group }, id: \.self) { g in Button(g) { store.moveProject(p.id, toGroup: g) } }
                Button("Новая папка…") { askGroup = GroupAsk(mode: .create, moveProject: p.id) }
                if p.group != nil { Divider(); Button("Без папки") { store.moveProject(p.id, toGroup: nil) } }
            }
            Divider()
            Button("Убрать из Пульта") { store.removeProject(p) }
        }
        if !isCollapsed {
            ForEach(shown) { t in chatRow(t).padding(.leading, indent) }
            if own.count > 6 {
                Button(showAllFor.contains(p.id) ? "свернуть" : "ещё \(own.count - shown.count)") {
                    if showAllFor.contains(p.id) { showAllFor.remove(p.id) } else { showAllFor.insert(p.id) }
                }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Palette.muted).padding(.leading, 40 + indent).padding(.vertical, 2)
            }
            ForEach(Self.requestKinds, id: \.0) { k in
                let items = recent.filter { Self.requestKind($0) == k.0 }
                if !items.isEmpty { requestGroup(p, k, items, indent: indent) }
            }
            if chats.isEmpty {
                Text("нет чатов — «+» справа").font(.system(size: 11)).foregroundStyle(Palette.faint).padding(.leading, 40 + indent).padding(.bottom, 4)
            }
        }
    }

    static let requestKinds: [(String, String, String)] = [
        ("review-pr", "Ревью PR", "arrow.triangle.pull"),
        ("analysis", "Ревью анализа", "doc.text.magnifyingglass"),
        ("question", "Вопросы", "questionmark.bubble"),
    ]

    /// Вид запроса, если задача пришла запросом (слушатель Slack) или заведена по флоу ревью/анализа; nil — обычная задача.
    static func requestKind(_ t: TaskItem) -> String? {
        if let k = t.request?.kind { return k }
        return ["review-pr", "analysis", "question"].contains(t.templateId) ? t.templateId : nil
    }

    /// Подгруппа запросов под проектом: «Ревью PR 2» со свёрткой, внутри — сами задачи.
    @ViewBuilder private func requestGroup(_ p: Project, _ k: (String, String, String), _ items: [TaskItem], indent: CGFloat) -> some View {
        let key = "rq:\(p.id.uuidString):\(k.0)"
        let isCollapsed = collapsed.contains(key)
        let open = items.filter { $0.status != .done }.count
        let waiting = items.filter { $0.status == .waiting || $0.status == .stuck }.count
        Button { toggleKey(key) } label: {
            HStack(spacing: 6) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down").font(.system(size: 8, weight: .bold)).frame(width: 10)
                    .foregroundStyle(Palette.faint)
                Image(systemName: k.2).font(.system(size: 10)).foregroundStyle(Palette.muted)
                Text(k.1).font(.system(size: 12)).foregroundStyle(Palette.muted)
                Text("\(open > 0 ? open : items.count)").font(.system(size: 11)).foregroundStyle(Palette.faint)
                if waiting > 0 { Circle().fill(Palette.waiting).frame(width: 6, height: 6) }
                if isCollapsed, items.contains(where: { store.isUnread($0) }) { Circle().fill(Palette.running).frame(width: 6, height: 6) }
                Spacer(minLength: 0)
            }
            .padding(.leading, 30 + indent).padding(.trailing, 8).padding(.vertical, 4)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
        if !isCollapsed {
            ForEach(items) { t in chatRow(t).padding(.leading, indent + 14) }
        }
    }

    private func lastTouch(_ t: TaskItem) -> Date { max(store.lastActivity(t.id)?.ts ?? t.updatedAt, t.createdAt) }

    static let rel: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.locale = Locale(identifier: "ru"); f.unitsStyle = .short; return f }()

    private func chatRow(_ t: TaskItem) -> some View {
        ChatRow(task: t, selected: openTask == t.id,
                facts: .init(unread: store.isUnread(t), touched: lastTouch(t), live: !store.agents(for: t.id).isEmpty,
                             settingUp: store.settingUp.contains(t.id), template: store.template(t.templateId)),
                open: { openTask = t.id; store.markSeen(t.id) },
                archive: { store.archiveAsking(t.id, ask: { confirmArchive = (t.id, $0) }, done: { if openTask == t.id { openTask = nil } }) },
                rename: { renameText = t.title; renaming = t.id },
                note: { closedChatsNote = $0 })
            .equatable()
    }


    /// Доски по структуре сайдбара: папка — одна общая доска (или по доске на проект, или никакой), проект вне папки — своя.
    /// Что где — настраивается правым кликом по папке, проекту или доске.
    @ViewBuilder private var boards: some View {
        let entries = BoardLayout.entries(store, boardsRaw)
        let open = !collapsed.contains("boards")
        let onBoard = screen == .all || entries.contains { e in
            switch e { case .group(let g, _): screen == .group(g); case .project(let p, _): screen == .project(p.id) }
        }
        Button {
            var c = collapsed
            if open { c.insert("boards") } else { c.remove("boards") }
            collapsedRaw = c.joined(separator: ",")
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.split.3x1").frame(width: 16)
                Text("Доски")
                Text("\(entries.count + 1)").font(.system(size: 11)).foregroundStyle(Palette.faint)
                Spacer()
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(Palette.faint)
            }
            .font(.system(size: 13)).padding(.horizontal, 12).padding(.vertical, 7)
            .background(!open && onBoard && openTask == nil ? Color(hex: 0x262A30) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help(open ? "Свернуть доски" : "Показать доски")
        .contextMenu { boardsSettingsMenu }
        if open {
            boardRow(.all, "Все проекты", icon: "square.grid.2x2", color: nil, sub: nil)
            ForEach(entries) { e in
                switch e {
                case .group(let g, let ps):
                    boardRow(.group(g), g, icon: "folder", color: nil, sub: ps.map(\.name).joined(separator: " · "))
                        .contextMenu { boardMenu(folder: g) }
                case .project(let p, _):
                    boardRow(.project(p.id), p.name, icon: nil, color: Palette.projects[p.colorIndex % Palette.projects.count],
                             sub: p.group.flatMap { store.groups.contains($0) ? $0 : nil })
                        .contextMenu { boardMenu(project: p) }
                }
            }
        }
    }

    /// Все настройки досок в одном меню (правый клик по «Доски»).
    @ViewBuilder private var boardsSettingsMenu: some View {
        ForEach(store.groups, id: \.self) { g in
            if store.projects.contains(where: { $0.group == g }) { Menu("Папка «\(g)»") { boardMenu(folder: g) } }
        }
        ForEach(store.projects.filter { p in
            p.group == nil || !store.groups.contains(p.group!) || BoardLayout.folder(p.group!, boardsRaw) == .each
        }) { p in
            Toggle("Доска «\(p.name)»", isOn: Binding(get: { BoardLayout.projectOn(p.id, boardsRaw) },
                                                     set: { BoardLayout.set("p:" + p.id.uuidString, $0 ? nil : "off", &boardsRaw) }))
        }
    }

    /// Доска папки: одна общая, по проекту или никакой.
    @ViewBuilder private func boardMenu(folder g: String) -> some View {
        Picker("Доска папки", selection: Binding(get: { BoardLayout.folder(g, boardsRaw) },
                                                 set: { BoardLayout.set("g:" + g, $0 == .one ? nil : $0.rawValue, &boardsRaw) })) {
            ForEach(BoardLayout.FolderMode.allCases, id: \.self) { m in Text(m.title).tag(m) }
        }
    }

    /// Своя доска у проекта — если он не входит в общую доску папки.
    @ViewBuilder private func boardMenu(project p: Project) -> some View {
        if let g = p.group, store.groups.contains(g), BoardLayout.folder(g, boardsRaw) != .each {
            Text(BoardLayout.folder(g, boardsRaw) == .one ? "В общей доске папки «\(g)»" : "У папки «\(g)» доски нет")
            Button("Своя доска для каждого проекта папки") { BoardLayout.set("g:" + g, BoardLayout.FolderMode.each.rawValue, &boardsRaw) }
        } else {
            Toggle("Своя доска в «Досках»", isOn: Binding(get: { BoardLayout.projectOn(p.id, boardsRaw) },
                                                          set: { BoardLayout.set("p:" + p.id.uuidString, $0 ? nil : "off", &boardsRaw) }))
        }
    }

    private func boardRow(_ s: Screen, _ title: String, icon: String?, color: Color?, sub: String?) -> some View {
        Button { screen = s; openTask = nil } label: {
            HStack(spacing: 8) {
                Group {
                    if let color { RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8) }
                    else if let icon { Image(systemName: icon).font(.system(size: 10)) }
                }.frame(width: 12)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1)
                    if let sub, !sub.isEmpty { Text(sub).font(.system(size: 10)).foregroundStyle(Palette.faint).lineLimit(1) }
                }
                Spacer()
            }
            .font(.system(size: 12.5)).padding(.leading, 38).padding(.trailing, 12).padding(.vertical, 5)
            .background(screen == s && openTask == nil ? Color(hex: 0x262A30) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func item(_ s: Screen, _ title: String, _ icon: String, badge: Int = 0, badgeColor: Color = .clear, dot: Color? = nil) -> some View {
        Button { screen = s; openTask = nil } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 16)
                Text(title)
                Spacer()
                if badge > 0 {
                    Text("\(badge)").font(.system(size: 11, weight: .bold)).foregroundStyle(.black)
                        .padding(.horizontal, 7).padding(.vertical, 1).background(badgeColor, in: Capsule())
                }
                if let dot { Circle().fill(dot).frame(width: 8, height: 8) }
            }
            .font(.system(size: 13)).padding(.horizontal, 12).padding(.vertical, 7)
            .background(screen == s && openTask == nil ? Color(hex: 0x262A30) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func addProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Добавить"
        panel.directoryURL = URL(fileURLWithPath: Paths.home + "/projects")
        if panel.runModal() == .OK, let u = panel.url { store.addProject(path: u.path) }
    }
}

/// Строка чата в сайдбаре. Отдельная вью со своим наведением: раньше наведение было состоянием всего сайдбара,
/// и каждое движение мыши по списку перерисовывало его целиком. Equatable — при выборе другой задачи
/// пересчитываются только две строки, у которых сменилось выделение.
struct ChatRow: View, Equatable {
    @Environment(AppStore.self) var store
    let task: TaskItem
    let selected: Bool
    /// Всё, что строка берёт из хранилища, — значениями от сайдбара. Если бы body читал store сам, Observation
    /// перерисовывал бы каждую строку на любое событие в любой задаче, и Equatable ничего бы не давал.
    struct Facts: Equatable { var unread: Bool; var touched: Date; var live: Bool; var settingUp: Bool; var template: FlowTemplate? }
    let facts: Facts
    let open: () -> Void
    let archive: () -> Void
    let rename: () -> Void
    let note: (String) -> Void
    @State private var hover = false

    nonisolated static func == (a: ChatRow, b: ChatRow) -> Bool { a.task == b.task && a.selected == b.selected && a.facts == b.facts }

    var body: some View {
        let _ = PerfHarness.count("chatRow")
        let t = task
        let tpl = facts.template
        let stage = tpl.flatMap { t.currentStage < $0.stages.count ? $0.stages[t.currentStage].name : nil }
        let state: (String, Color) = {
            if facts.settingUp { return ("готовлю worktree…", Palette.muted) }
            switch t.status {
            case .waiting, .stuck: return ("ждёт тебя", Palette.waiting)
            case .running: return (tpl?.stages.isEmpty ?? true ? "отвечает…" : (stage ?? "работает"), Palette.running)
            case .queue: return ("в очереди", Palette.muted)
            case .done: return ("готово", Palette.done)
            case .idle, .backlog: return (Sidebar.rel.localizedString(for: facts.touched, relativeTo: Date()), Palette.faint)
            }
        }()
        return Button(action: open) {
            HStack(spacing: 7) {
                Circle().fill(state.1).frame(width: 6, height: 6)
                VStack(alignment: .leading, spacing: 0) {
                    (Text(t.linear.map { $0.identifier + " " } ?? "").foregroundColor(Color(hex: 0x8B93F8))
                     + Text(t.linear.flatMap { l in t.customTitle == true || !t.title.hasPrefix(l.identifier + " ") ? nil : String(t.title.dropFirst(l.identifier.count + 1)) } ?? t.title))
                        .font(.system(size: 12, weight: selected || facts.unread ? .semibold : .regular))
                        .foregroundStyle(t.status == .done ? Palette.muted : Palette.text).lineLimit(1)
                    HStack(spacing: 4) {
                        if let tpl, !tpl.stages.isEmpty { Text(tpl.name).font(.system(size: 10)).foregroundStyle(Palette.faint) }
                        if let n = t.threads?.filter(\.isOpen).count, n > 0 { Text("\(n + 1) \(n + 1 < 5 ? "чата" : "чатов")").font(.system(size: 10)).foregroundStyle(Palette.faint) }
                        if t.status == .idle || t.status == .backlog, !facts.settingUp {
                            // «5 минут назад» само не обновлялось — пересчитываю раз в минуту только эту надпись
                            let at = facts.touched
                            TimelineView(.everyMinute) { ctx in
                                Text(Sidebar.rel.localizedString(for: at, relativeTo: ctx.date)).font(.system(size: 10)).foregroundStyle(state.1).lineLimit(1)
                            }
                        } else {
                            Text(state.0).font(.system(size: 10)).foregroundStyle(state.1).lineLimit(1)
                        }
                        if let pr = t.reviewPR ?? t.pr ?? t.morePRs?.first {   // есть PR — видно, открыт он, смёржен или закрыт
                            Text("PR #\(pr.number) \(pr.shortStatus)").font(.system(size: 10))
                                .foregroundStyle(pr.state == "OPEN" && pr.checksFail > 0 ? Palette.danger : pr.color).lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 0)
                if hover {
                    Button(action: archive) {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).frame(width: 18, height: 18)
                            .background(Color(hex: 0x3A3F47), in: RoundedRectangle(cornerRadius: 4))
                    }.buttonStyle(.plain).foregroundStyle(Palette.text)
                    .help("Закрыть задачу: удалить worktree, остановить модели и сервер. История, ветка и PR останутся — задача будет в «Истории»")
                } else {
                    TaskBadges(task: t, compact: true)
                    if facts.live { Image(systemName: "bolt.fill").font(.system(size: 9)).foregroundStyle(Palette.running) }
                    if facts.unread { Circle().fill(Palette.running).frame(width: 6, height: 6) }
                }
            }
            .padding(.leading, 34).padding(.trailing, 8).padding(.vertical, 4)
            .background(selected ? Color(hex: 0x2A3040) : (hover ? Color(hex: 0x22262C) : .clear), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
        .onHover { hover = $0 }
        .contextMenu {
            Button("Переименовать…", action: rename)
            Button("Закрыть все чаты задачи (отчёты останутся)") {
                if !store.closeAllChats(t.id) { note(store.chatBusy(t.id) ? "Агент сейчас работает — дождись или останови" : "Открытых чатов нет") }
            }
            Button("Закрыть задачу (удалить worktree, оставить историю)", action: archive)
        }
    }
}

/// Низ сайдбара: нагрузка агентов и Пульта, серверы задач. Отдельная вью — замер процессов раз в 3 с
/// перерисовывает только её, а не весь сайдбар с деревом проектов.
struct SidebarLoad: View {
    @Environment(AppStore.self) var store
    @Environment(ProcessMonitor.self) var monitor
    @Binding var screen: Screen
    @Binding var openTask: Int?
    @State private var serverPolicy = ServerPolicy()

    var body: some View {
        let roots = store.liveAgents.map(\.pid)
        let t = monitor.totals(roots: roots)
        let me = monitor.pultSelf
        return VStack(alignment: .leading, spacing: 6) {
            Button { screen = .processes; openTask = nil } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack { SectionTitle(text: "Нагрузка"); Spacer(); Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.faint) }
                    row("агенты", String(format: "%.0f%% · %@", t.cpu, formatBytes(t.rss)))
                    row("сам Пульт", String(format: "%.1f%% · %@", me.cpu, formatBytes(me.rss)))
                    row("агентов", "\(store.liveAgents.count)")
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("Подробно: графики, процессы каждой задачи, убить лишнее")
            serversRow
        }
        .padding(12).background(Palette.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border))
    }

    /// Серверы задач: сколько поднято и настройки «один сервер на задачу».
    private var serversRow: some View {
        let n = store.signals.servers.values.filter { !$0.isEmpty }.count
        return Menu {
            Toggle("Один сервер на задачу — агенты берут общий у Пульта", isOn: Binding(
                get: { serverPolicy.enabled }, set: { serverPolicy.enabled = $0; serverPolicy.save() }))
            Picker("Одновременно серверов", selection: Binding(get: { serverPolicy.max }, set: { serverPolicy.max = $0; serverPolicy.save() })) {
                ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
            }
            Picker("Гасить при простое", selection: Binding(get: { serverPolicy.idleMinutes }, set: { serverPolicy.idleMinutes = $0; serverPolicy.save() })) {
                ForEach([10, 20, 30, 60], id: \.self) { Text("через \($0) мин").tag($0) }
                Text("не гасить").tag(0)
            }
        } label: {
            HStack {
                Text("серверы").foregroundStyle(Palette.muted)
                Image(systemName: "gearshape").font(.system(size: 9)).foregroundStyle(Palette.faint)
                Spacer()
                Text(serverPolicy.enabled ? "\(n) из \(serverPolicy.max)" : "\(n) · свои у агентов")
            }.font(.system(size: 11, design: .monospaced)).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .help("Один dev-сервер на задачу, общий для всех её чатов: лимит одновременно и гашение при простое")
        .onAppear { serverPolicy = ServerPolicy.load() }
    }

    private func row(_ a: String, _ b: String) -> some View {
        HStack { Text(a).foregroundStyle(Palette.muted); Spacer(); Text(b) }.font(.system(size: 11, design: .monospaced))
    }
}

/// Левая панель, свёрнутая в полоску иконок: главное остаётся под рукой.
struct SidebarRail: View {
    @Environment(AppStore.self) var store
    @Binding var screen: Screen
    @Binding var openTask: Int?
    @AppStorage(LayoutKeys.sidebarHidden) private var sidebarHidden = false

    var body: some View {
        VStack(spacing: 6) {
            PanelToggle(systemImage: "sidebar.left", help: "Показать левую панель (⌃⌘S)") { withAnimation(.easeOut(duration: 0.15)) { sidebarHidden = false } }
                .padding(.bottom, 8)
            icon(.home, "house", "Рабочее место")
            icon(.inbox, "tray", "Ждут меня", count: store.tasks.filter { $0.status == .waiting && !$0.isExternal }.count, color: Palette.waiting)
            if store.settings.requestsDir != nil { icon(.requests, "exclamationmark.bubble", "Запросы ко мне", count: store.tasks.filter { $0.isExternal && $0.status == .waiting }.count, color: Color(hex: 0xF06B6B)) }
            Divider().overlay(Palette.border).padding(.vertical, 4)
            icon(.all, "rectangle.split.3x1", "Доска · все проекты")
            icon(.map, "point.3.filled.connected.trianglepath.dotted", "Карта агентов")
            icon(.rating, "chart.bar.xaxis", "Рейтинг моделей")
            icon(.extensions, "puzzlepiece.extension", "Плагины и навыки")
            Spacer()
        }
        .padding(.top, 40).frame(width: 48).frame(maxHeight: .infinity).background(Palette.side)
    }

    private func icon(_ s: Screen, _ name: String, _ help: String, count: Int = 0, color: Color = .clear) -> some View {
        Button { screen = s; openTask = nil } label: {
            Image(systemName: name).font(.system(size: 14)).frame(width: 34, height: 30)
                .background(screen == s && openTask == nil ? Color(hex: 0x262A30) : .clear, in: RoundedRectangle(cornerRadius: 7))
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Text("\(count)").font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                            .padding(.horizontal, 4).background(color, in: Capsule()).offset(x: 2, y: -2)
                    }
                }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(Palette.text).help(help)
    }
}

extension View {
    /// Граница раскладки: размер — ровно предложенный, содержимое не спрашивается. Ленивая лента сама уточняет высоты строк;
    /// без границы каждое уточнение заново меряло всё окно (боковая панель, шапка, правая панель) — в снимках зависаний 17.12
    /// главный поток минутами крутил раскладку от корня окна.
    func layoutBoundary() -> some View { modifier(WindowRoot(minWidth: 0, minHeight: 0)) }
}

/// Корень окна (RootView). NSHostingView при каждом обновлении экрана спрашивает у содержимого минимальный размер окна,
/// а `.frame(minWidth:minHeight:)` отвечает на это, измеряя всё дерево целиком — лишний полный проход раскладки
/// (на открытии большой задачи ~20 мс). Здесь ответ сразу: минимум окна известен, содержимое просто занимает окно.
struct WindowRoot: ViewModifier {
    let minWidth: CGFloat, minHeight: CGFloat

    func body(content: Content) -> some View {
        FillLayout(minWidth: minWidth, minHeight: minHeight) { content }
    }

    private struct FillLayout: Layout {
        let minWidth: CGFloat, minHeight: CGFloat
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            CGSize(width: max(minWidth, proposal.width ?? minWidth), height: max(minHeight, proposal.height ?? minHeight))
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            PerfHarness.count(minWidth > 0 ? "rootLayout" : "boundaryLayout")
            // от левого верхнего угла: если содержимое всё же шире окна, уезжает за правый край, а не в обе стороны (боковая панель видна)
            for v in subviews { v.place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading, proposal: ProposedViewSize(bounds.size)) }
        }
        // по умолчанию линии выравнивания собираются из детей — то есть всё содержимое раскладывается ради вопроса о размере окна
        func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
        func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    }
}
