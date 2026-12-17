import SwiftUI
import UniformTypeIdentifiers

struct TaskDetailView: View {
    @Environment(AppStore.self) var store
    let taskId: Int
    let close: () -> Void
    @State private var filterStage: String? = nil
    @State private var chatEngine: Engine = .claude
    @State private var chatModel = ""
    @State private var thread = ""
    /// Лента внизу — тогда новые сообщения её докручивают; пролистал вверх почитать — не дёргаю.
    @State private var stickToBottom = true
    /// Сколько последних сообщений ленты показывать: длинная задача целиком (сотни шагов, ответы по 10 тыс. символов)
    /// вешала Пульт на раскладке при каждом новом шаге агента.
    @State private var shown = Self.feedPage
    static let feedPage = 40
    @MainActor static var followPending = false
    @State private var scroller = FeedScroller()
    /// Страница задачи (как в Jira) вместо чатов; с доски открывается она.
    @State private var page = false
    /// Открытие в три кадра: сначала шапка и лента (за ними задачу и открывают), потом поле ввода, потом правая колонка.
    /// Целиком экран SwiftUI строит одним блоком 100–150 мс; так ни один кадр не дольше ~100 мс, лента видна сразу.
    /// 0 — шапка и лента, 1 — плюс поле ввода, 2 — плюс правая колонка.
    @State private var stage = 0
    private var restReady: Bool { stage >= 1 }
    private var sideReady: Bool { stage >= 2 }
    /// Последняя высота поля ввода — для заглушки на первый кадр.
    static var composerHeight: CGFloat = 120
    @State private var confirmRemove: [String]? = nil
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @State private var renamingThread: String?
    @State private var threadDraft = ""          // "" — основной чат, иначе id дополнительного
    @AppStorage(LayoutKeys.inspectorWidth) private var inspectorWidth = 360.0
    @AppStorage(LayoutKeys.inspectorHidden) private var inspectorHidden = false

    /// start — чат и вкладка, с которых открыть (AppStore.startView): выставлены до первого прохода, иначе первый кадр
    /// раскладывает ленту основного чата, а onAppear тут же переключает на нужный — вся лента раскладывается дважды.
    init(taskId: Int, start: (thread: String, page: Bool) = ("", false), close: @escaping () -> Void) {
        self.taskId = taskId
        self.close = close
        _thread = State(initialValue: start.thread)
        _page = State(initialValue: start.page)
    }

    var body: some View {
        let _ = PerfHarness.count("taskView")
        if let t = store.task(taskId), let tpl = store.template(t.templateId), !store.peekFeedBox(taskId).loaded {
            // лента ещё не прочитана — экран открывается сразу, лента дочитывается в фоне (большие задачи — мегабайт и больше)
            VStack(spacing: 0) {
                header(t, tpl)
                Divider().overlay(Palette.border)
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .task(id: taskId) { await store.preloadFeeds([taskId]) }
        } else if let t = store.task(taskId), let tpl = store.template(t.templateId) {
            let roles = store.roles(for: t)
            VStack(spacing: 0) {
                header(t, tpl)
                Divider().overlay(Palette.border)
                // по центру — работа (лента + ввод), справа — отчёт и всё по задаче
                HStack(spacing: 0) {
                    if page {
                        TaskActivityPage(task: t, template: tpl, roles: roles, openChat: { th in thread = th; page = false })
                            .frame(maxWidth: .infinity)
                    } else {
                    VStack(spacing: 0) {
                        feedColumn(t, tpl, roles)
                        Divider().overlay(Palette.border)
                        if restReady {
                            Composer(task: t, thread: thread, answering: thread.isEmpty && t.status == .waiting && t.waitReason != .acceptance && t.waitReason != .external,
                                     busy: threadBusy(t, thread), chatEngine: $chatEngine, chatModel: $chatModel)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { Self.composerHeight = $0 }
                        } else {
                            Color.clear.frame(height: Self.composerHeight)   // высота, какой поле ввода было в прошлый раз, — лента не сдвигается
                        }
                    }.frame(maxWidth: .infinity)
                    }
                    if !inspectorHidden {
                        ResizeHandle(width: $inspectorWidth, range: 280...720, grows: -1)
                        Group {
                            if sideReady { sideColumn(t, tpl, roles) } else { Color.clear }
                        }
                        .frame(width: inspectorWidth)
                        .transition(.move(edge: .trailing))
                    }
                }
            }
            .onAppear {
                shown = Self.feedPage   // в том числе после «загружаю ленту»: onChange(taskId) там не срабатывает
                store.markSeen(t.id)
                loadModel(t, thread)
                restoreView(t)
                deferRest()
            }
            .onChange(of: taskId) { _, id in
                shown = Self.feedPage
                if let nt = store.task(id) { restoreView(nt) }
                deferRest()
            }
            .onChange(of: page) { _, p in store.rememberView(taskId, thread: thread, page: p) }
            .onChange(of: t.threads?.count) { _, _ in if thread.isEmpty, let th = teamThread(t) { thread = th } }
            .onChange(of: store.lastActivity(t.id)?.ts) { _, _ in store.markSeen(t.id) }   // новое значимое событие в открытой задаче — прочитано
            .onChange(of: thread) { _, th in loadModel(t, th); store.rememberView(taskId, thread: th, page: page) }
            .alert("Название чата", isPresented: Binding(get: { renamingThread != nil }, set: { if !$0 { renamingThread = nil } })) {
                TextField("Название", text: $threadDraft)
                Button("Готово") { if let th = renamingThread { store.renameThread(t.id, th, threadDraft) }; renamingThread = nil }
                Button("Отмена", role: .cancel) { renamingThread = nil }
            }
            .alert("Удалить worktree?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } })) {
                Button("Удалить вместе с правками", role: .destructive) { store.removeWorktree(t.id); confirmRemove = nil }
                Button("Отмена", role: .cancel) { confirmRemove = nil }
            } message: {
                Text(removeMessage)
            }
        }
    }

    /// Поле ввода и правая колонка — следующими проходами главного цикла, после того как кадр с лентой отрисован.
    private func deferRest() {
        stage = 0
        // по таймеру, а не main.async: блок из очереди успевал выполниться до отрисовки первого кадра, и SwiftUI
        // строил всё одним блоком 100–120 мс; таймер срабатывает только в следующем проходе цикла, после коммита кадра
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            stage = 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { stage = 2 }
        }
    }

    /// Флоу «Команда»: работа идёт во вкладке обсуждения — открываем сразу её.
    private var removeMessage: String {
        let files = confirmRemove ?? []
        let list = files.prefix(5).joined(separator: ", ") + (files.count > 5 ? "…" : "")
        return "В worktree \(files.count) незакоммиченных файлов — они пропадут: \(list). Закоммиченное останется в ветке, история задачи — в Пульте и Обсидиане."
    }

    /// Вход в задачу: последний открытый в ней чат (и «Задача»/«Чаты», как было). Впервые — флоу «Команда» открывает
    /// вкладку обсуждения; все чаты закрыты или открыл с доски — страница «Задача».
    private func restoreView(_ t: TaskItem) {
        let v = store.startView(t.id)
        if thread != v.thread { thread = v.thread }
        if page != v.page { page = v.page }
        store.openAsPage = false
    }

    private func teamThread(_ t: TaskItem) -> String? { store.teamThread(t) }

    /// Каждый чат продолжается своей моделью.
    private func loadModel(_ t: TaskItem, _ th: String) {
        if th.isEmpty {
            guard let c = t.stageModels?["chat"] else { return }
            let p = c.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            chatEngine = Engine(rawValue: String(p[0])) ?? .claude
            chatModel = p.count > 1 ? String(p[1]) : ""
        } else if let x = t.threads?.first(where: { $0.id == th }) {
            chatEngine = Engine(rawValue: x.engine) ?? .claude
            chatModel = x.model
        }
    }

    private func threadBusy(_ t: TaskItem, _ th: String) -> Bool {
        store.isActive(t.id, th) || (th.isEmpty && store.streamBox(AppStore.tkey(t.id, "")).active)
    }

    /// Вкладки чатов задачи: Чат 1, Чат 2… — все в одном worktree, параллельно, любой можно закрыть и переключить в обсуждение.
    private func threadBar(_ t: TaskItem, _ tpl: FlowTemplate) -> some View {
        let threads = (t.threads ?? []).filter { $0.isOpen || $0.id == thread }
        let closed = (t.threads ?? []).filter { !$0.isOpen }
        let mainClosed = t.chatsClosedAt != nil && tpl.stages.isEmpty
        let mainName = tpl.stages.isEmpty ? store.chatTitle(t, "") : "Флоу · " + store.chatTitle(t, "")
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if !mainClosed || thread.isEmpty {
                    tab(t, "", mainName, engineOf(t, ""))
                        .contextMenu { chatMenu(t, "", open: !mainClosed) }
                }
                ForEach(threads) { th in
                    tab(t, th.id, th.title, Engine(rawValue: th.engine))
                        .contextMenu { chatMenu(t, th.id, open: th.isOpen) }
                }
                if !closed.isEmpty || mainClosed {
                    Menu {
                        if mainClosed { Button(store.chatTitle(t, "") + (t.mainReport == nil ? "" : " · есть отчёт")) { thread = "" } }
                        ForEach(closed) { th in
                            Button(th.title + (th.report == nil ? "" : " · есть отчёт")) { thread = th.id }
                        }
                    } label: {
                        Label("Закрытые · \(closed.count + (mainClosed ? 1 : 0))", systemImage: "archivebox").font(.system(size: 12))
                    }.menuStyle(.borderlessButton).fixedSize().foregroundStyle(Palette.muted)
                    .help("Закрытые чаты: переписка и отчёт остались в задаче. Открой, чтобы прочитать; напишешь в него — чат вернётся")
                }
                Button {
                    thread = store.addThread(t.id, engine: chatEngine, model: chatModel)
                } label: {
                    Label("Чат", systemImage: "plus").font(.system(size: 12))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .overlay(Capsule().stroke(Palette.border, style: StrokeStyle(lineWidth: 1, dash: [3])))
                        .contentShape(Capsule())
                }.buttonStyle(.plain).foregroundStyle(Palette.muted)
                .help("Ещё один чат в этой задаче: тот же worktree и ветка, своя модель, работает параллельно")
                Button {
                    thread = store.addCouncilThread(t.id)
                } label: {
                    Label("Обсуждение", systemImage: "person.3").font(.system(size: 12))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .overlay(Capsule().stroke(Palette.border, style: StrokeStyle(lineWidth: 1, dash: [3])))
                        .contentShape(Capsule())
                }.buttonStyle(.plain).foregroundStyle(Palette.muted)
                .help("Вкладка-обсуждение: выбранный движок делает задание, остальные оценивают и предлагают правки — пока все не согласятся")
            }.padding(.horizontal, 28).padding(.vertical, 8)
        }
    }

    /// Правый клик по вкладке чата — одинаково для всех чатов, включая первый.
    @ViewBuilder private func chatMenu(_ t: TaskItem, _ th: String, open: Bool) -> some View {
        Button("Переименовать…") { threadDraft = store.chatTitle(t, th); renamingThread = th }
        if store.isCouncil(t, th) { Button("Сделать обычным чатом") { store.setCouncil(t.id, th, false) } }
        if !store.isCouncil(t, th) || store.isThree(t, th) { Button("Сделать обсуждением втроём (ведёт один)") { store.setCouncil(t.id, th, true) } }
        if !store.isThree(t, th) { Button("Сделать «тремя мнениями»") { store.setCouncil(t.id, th, true, three: true) } }
        Divider()
        if open {
            Button("Закрыть чат (отчёт останется в задаче)") {
                if th.isEmpty { store.closeMainChat(t.id); if store.openChatCount(t.id) == 0, !store.chatBusy(t.id) { store.sweepTaskProcesses(t.id) } }
                else { if thread == th { thread = "" }; store.closeThread(t.id, th) }
            }
        } else if !th.isEmpty {
            Button("Вернуть чат") { store.reopenThread(t.id, th) }
        } else {
            Button("Вернуть чат") { store.update(t.id) { $0.chatsClosedAt = nil } }
        }
    }

    /// Режим чата: обычный или «обсуждение втроём» — переключается прямо у поля ввода.
    private func engineOf(_ t: TaskItem, _ th: String) -> Engine? {
        guard let c = t.stageModels?["chat"] else { return nil }
        return Engine(rawValue: String(c.split(separator: ":").first ?? ""))
    }

    private func tab(_ t: TaskItem, _ id: String, _ title: String, _ engine: Engine?) -> some View {
        let on = thread == id
        let busy = threadBusy(t, id)
        return Button { thread = id } label: {
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.mini) }
                else if store.isCouncil(t, id) { Image(systemName: "person.3.fill").font(.system(size: 9)).foregroundStyle(Palette.muted) }
                else { Circle().fill((engine ?? .claude).color).frame(width: 6, height: 6) }
                Text(title).font(.system(size: 12, weight: on ? .semibold : .regular))
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(on ? Color(hex: 0x2A3040) : Palette.card, in: Capsule())
            .overlay(Capsule().stroke(on ? Color(hex: 0x3A4A66) : Palette.border))
            .contentShape(Capsule())
        }.buttonStyle(.plain)
    }

    // MARK: Header

    private func header(_ t: TaskItem, _ tpl: FlowTemplate) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button("← Назад", action: close).buttonStyle(.plain).foregroundStyle(Palette.muted)
                Picker("", selection: $page) {
                    Text("Задача").tag(true)
                    Text("Чаты").tag(false)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("Задача — описание и вся история работы (как в Jira); Чаты — переписка с моделями")
                Text("\(store.project(t.projectId)?.name ?? "") · #\(t.id)").font(.system(size: 12)).foregroundStyle(Palette.muted)
                if editingTitle {
                    TextField("Название", text: $titleDraft)
                        .textFieldStyle(.plain).font(.system(size: 16, weight: .semibold))
                        .onSubmit { store.renameTask(t.id, titleDraft); editingTitle = false }
                        .onExitCommand { editingTitle = false }
                        .layoutPriority(-1)
                } else {
                    Text(t.title).font(.system(size: 16, weight: .semibold)).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                        .onTapGesture(count: 2) { titleDraft = t.title; editingTitle = true }
                        .help("Двойной клик — переименовать")
                }
                LazyMenu(items: { store.templates.map { x in MenuAction(title: x.name) { store.changeTemplate(t.id, to: x.id) } } }) {
                    Chip(text: tpl.name)
                }.fixedSize()
                Spacer(minLength: 8)
                TaskLoadLabel(taskId: t.id)
                if t.status == .running || t.status == .queue {
                    Button("Остановить задачу") { store.stop(t.id) }.tint(Palette.danger)
                } else if t.status == .waiting && (t.waitReason == .stopped || t.waitReason == .error) {
                    Button("Продолжить") { store.resume(t.id) }
                }
                LazyMenu(items: {
                    var m: [MenuAction] = []
                    if let wt = store.task(taskId)?.worktree, !wt.isEmpty {
                        m.append(MenuAction(title: "Открыть worktree в Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: wt)) })
                        m.append(MenuAction(title: "Удалить worktree…") {
                            Task { let d = await store.dirtyFiles(taskId); if d.isEmpty { store.removeWorktree(taskId) } else { confirmRemove = d } }
                        })
                    }
                    m.append(MenuAction(title: "Удалить задачу", destructive: true) { store.delete(taskId); close() })
                    return m
                }) {
                    Image(systemName: "ellipsis.circle").font(.system(size: 14)).foregroundStyle(Palette.muted).frame(width: 22, height: 22)
                }.fixedSize()
                PanelToggle(systemImage: "sidebar.right", help: inspectorHidden ? "Показать панель задачи (⌥⌘0)" : "Скрыть панель задачи (⌥⌘0)") {
                    withAnimation(.easeOut(duration: 0.15)) { inspectorHidden.toggle() }
                }
            }
            .frame(height: 56)
            TaskBadgesBar(task: t, bottom: 12)
        }
        .padding(.horizontal, 24)
    }

    // MARK: Flow

    private func flowColumn(_ t: TaskItem, _ tpl: FlowTemplate, _ roles: [String: AgentRole]) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(tpl.stages.enumerated()), id: \.offset) { i, st in
                    let s = i < t.stages.count ? t.stages[i] : StageState(stageId: st.id)
                    let isNow = i == t.currentStage && (t.status == .running || t.status == .waiting)
                    Button { filterStage = filterStage == st.id ? nil : st.id } label: {
                        HStack(spacing: 10) {
                            ZStack {
                                Circle().fill(s.status == "done" ? Color(hex: 0x1F3A2B) : (isNow ? (t.status == .waiting ? Palette.waiting : Palette.running) : Color(hex: 0x262A30)))
                                Text("\(i + 1)").font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(s.status == "done" ? Palette.done : (isNow ? Color.black : Palette.muted))
                            }.frame(width: 22, height: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(st.name).font(.system(size: 13)).foregroundStyle(isNow || s.status == "done" ? Palette.text : Palette.muted)
                                if s.round > 0 || !s.verdict.isEmpty {
                                    Text([s.round > 0 ? "раунд \(s.round)/\(st.maxRounds)" : "", s.verdict].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.system(size: 11)).foregroundStyle(Palette.faint)
                                }
                            }
                            Spacer()
                            stageModelMenu(t, st, roles)
                            Avatar(seed: "pult-\(st.role)", size: 22, ring: isNow && t.status == .running ? Palette.running : nil)
                                .opacity(s.status == "done" || isNow ? 1 : 0.45)
                        }
                        .padding(8)
                        .background(filterStage == st.id ? Color(hex: 0x262A30) : (isNow ? Color(hex: 0x1C2840) : .clear), in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if st.kind == "review", isNow, t.status == .running {
                        debateBox(st, tpl, roles, round: s.round)
                    }
                    if i < tpl.stages.count - 1 {
                        Rectangle().fill(Palette.border).frame(width: 2, height: 10).padding(.leading, 18)
                    }
                }
                if filterStage != nil {
                    Text("Лента отфильтрована по этапу — нажми ещё раз, чтобы снять").font(.system(size: 11)).foregroundStyle(Palette.faint).padding(.top, 10)
                }
            }
    }

    /// Движок и модель этапа в этой задаче: по умолчанию — из роли, можно смешивать Claude Code и Codex.
    private func stageModelMenu(_ t: TaskItem, _ st: FlowStage, _ roles: [String: AgentRole]) -> some View {
        let role = roles[st.role]
        let override = t.stageModels?[st.id]
        let parts = override?.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let engine = parts.flatMap { Engine(rawValue: String($0[0])) } ?? role?.engine ?? .claude
        let model = parts.map { $0.count > 1 ? String($0[1]) : "" } ?? role?.model ?? ""
        return Menu {
            Button("Как в роли: \(role.map { "\($0.engine.title) · \(ModelCatalog.label($0.engine, $0.model))" } ?? "—")") {
                store.setStageModel(t.id, stage: st.id, nil)
            }
            ForEach(Engine.allCases) { e in
                Section(e.title) {
                    Button("\(e.title) · по умолчанию") { store.setStageModel(t.id, stage: st.id, "\(e.rawValue):") }
                    ForEach(ModelCatalog.models(e), id: \.value) { m in
                        Button("\(e.title) · \(m.name)") { store.setStageModel(t.id, stage: st.id, "\(e.rawValue):\(m.value)") }
                    }
                }
            }
        } label: {
            EngineBadge(engine: engine, label: model.isEmpty ? "\(engine.rawValue) · " : model)
                .overlay(alignment: .topTrailing) { if override != nil { Circle().fill(Palette.waiting).frame(width: 5, height: 5).offset(x: 2, y: -2) } }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Модель этапа в этой задаче (точка — выбрана вручную)")
    }

    /// Расход задачи по агентам и моделям — как сообщили движки.
    @ViewBuilder private func usageBlock(_ t: TaskItem, _ roles: [String: AgentRole]) -> some View {
        let rows = store.usageRows(taskId: t.id)
        if !rows.isEmpty {
            let total = rows.reduce(TurnUsage()) { $0 + $1.usage }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("всего")
                        .font(.system(size: 11)).foregroundStyle(Palette.faint)
                    Spacer()
                    Text(fmt(total.total) + " ток." + (total.costUsd.map { String(format: " · $%.2f", $0) } ?? "") + String(format: " · %.0f мин", total.seconds / 60))
                        .font(.system(size: 11)).foregroundStyle(Palette.muted)
                }
                ForEach(rows) { r in
                    HStack(spacing: 6) {
                        Avatar(seed: "pult-\(r.role)", size: 16)
                        Text(roles[r.role]?.name ?? (r.role == "chat" ? "Чат" : r.role)).font(.system(size: 11)).frame(width: 90, alignment: .leading)
                        Text("\(r.engine) · \(Engine(rawValue: r.engine).map { ModelCatalog.label($0, r.model) } ?? r.model)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted).lineLimit(1)
                        Spacer()
                        Text("\(r.turns)× · \(fmt(r.usage.total))").font(.system(size: 11)).foregroundStyle(Palette.muted)
                    }
                }
            }
        }
    }

    private func debateBox(_ st: FlowStage, _ tpl: FlowTemplate, _ roles: [String: AgentRole], round: Int) -> some View {
        let author = tpl.stages.first { $0.id == st.reviews }?.role ?? "executor"
        return HStack {
            VStack(spacing: 4) { Avatar(seed: "pult-\(author)", size: 40, ring: Color(hex: 0x5A6069)); Text(roles[author]?.name.lowercased() ?? author).font(.system(size: 11)) }
            Spacer()
            VStack(spacing: 2) {
                Image(systemName: "arrow.left.arrow.right").foregroundStyle(Palette.running)
                Text("раунд \(max(round, 1))/\(st.maxRounds)").font(.system(size: 10)).foregroundStyle(Palette.muted)
            }
            Spacer()
            VStack(spacing: 4) { Avatar(seed: "pult-\(st.role)", size: 40, ring: Palette.running); Text(roles[st.role]?.name.lowercased() ?? st.role).font(.system(size: 11)) }
        }
        .padding(10).padding(.leading, 24)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(hex: 0x3A4A66), style: StrokeStyle(lineWidth: 1, dash: [4])).padding(.leading, 24))
        .padding(.vertical, 6)
    }

    // MARK: Feed — как обычный чат с моделью: мои сообщения справа, ответы слева, действия свёрнуты, внизу — что происходит сейчас

    private enum Item: Identifiable {
        case event(FeedEvent)
        case tools([FeedEvent])
        var id: UUID { switch self { case .event(let e): return e.id; case .tools(let l): return l[0].id } }
    }

    private func items(_ all: [FeedEvent]) -> [Item] {
        var out: [Item] = []
        for e in all where (e.thread ?? "") == thread && (filterStage == nil || e.stageId == filterStage || (e.stageId.isEmpty && e.kind == .human)) {
            if e.kind == .tool {
                if case .tools(let l) = out.last { out[out.count - 1] = .tools(l + [e]) } else { out.append(.tools([e])) }
            } else {
                out.append(.event(e))
            }
        }
        return out
    }

    private func feedColumn(_ t: TaskItem, _ tpl: FlowTemplate, _ roles: [String: AgentRole]) -> some View {
        let all = store.feed(t.id)
        let list = items(all)
        let k = AppStore.tkey(t.id, thread)
        let stream = store.streamBox(k)   // здесь читаю только active и role; текст читает сам пузырь ответа
        let streaming = stream.active
        let busy = threadBusy(t, thread)
        let threadTitle = t.threads?.first { $0.id == thread }?.title
        // события только этого чата: работа других чатов задачи не должна прокручивать открытый
        let mine = all.filter { ($0.thread ?? "") == thread }
        return VStack(spacing: 0) {
        if !(t.threads ?? []).isEmpty || tpl.stages.isEmpty {
            threadBar(t, tpl)
            Divider().overlay(Palette.border)
        }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if list.count > shown {
                        Button("Показать более ранние · ещё \(list.count - shown)") { shown += Self.feedPage }
                            .buttonStyle(.link).font(.system(size: 12)).frame(maxWidth: .infinity)
                    }
                    ForEach(list.suffix(shown)) { it in
                        switch it {
                        case .event(let e): FeedRow(event: e, roles: roles, onDiscuss: e.kind == .agent || e.kind == .chat ? { ev in
                            let text = AppStore.cleanAgentText(ev.text)
                            if let th = store.startCouncil(t.id, topic: text, author: Engine(rawValue: ev.engine) ?? .claude, work: text) { thread = th }
                        } : nil).equatable().id(e.id)
                        case .tools(let l): ToolGroup(events: l, live: !streaming && busy && l.last?.id == list.last?.id).id(l[0].id)
                        }
                    }
                    if streaming {
                        StreamingMessage(box: stream, name: threadTitle ?? roles[stream.role]?.name ?? (stream.role == "chat" ? "Чат" : stream.role)) {
                            follow(proxy)
                        }
                        .id("stream")
                    }
                    ActivityRow(task: t, roles: roles, thread: thread).id("activity")
                    if list.isEmpty && (!thread.isEmpty || store.isCouncil(t, thread)) {
                        Text(store.isThree(t, thread)
                             ? "Три мнения: напиши вопрос. Claude, Codex и Gemini ответят независимо (только чтение, друг друга не видят), потом каждый вслепую оценит чужие ответы — под буквами, без авторов. Лучший ответ дописывает итог с подтверждёнными находками остальных; оценки идут в «Рейтинг моделей», пункты — в «Решения»."
                             : store.isCouncil(t, thread)
                             ? "Обсуждение втроём: напиши задание. Исполнитель (движок в поле ввода) делает работу, остальные ставят оценку и предлагают правки, исполнитель их вносит или отклоняет с доводами, проверяющие разбирают и правки друг друга — пока все не примут работу. Итог и общие пункты попадут в «Решения»."
                             : "Новый чат в этой задаче: тот же worktree и ветка, что у остальных чатов. Модель получит всё дело задачи, включая то, что делают остальные чаты.")
                            .font(.system(size: 12)).foregroundStyle(Palette.faint).frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    // новая строка «что происходит» — вниз, если я внизу; её текст читает только этот якорь, не весь экран
                    BottomAnchor(box: store.activityBox(t.id, thread)) { follow(proxy) }
                        .id("bottom")
                }
                .padding(.horizontal, 28).padding(.vertical, 20)
                .frame(maxWidth: 880).frame(maxWidth: .infinity)
                .background(ScrollerFinder(scroller: scroller))
            }
            .trackBottom($stickToBottom)
            // открылась — сразу внизу, без прокрутки к якорю: прокрутка к «bottom» ленивой ленты с оценочными высотами строк
            // при открытии гоняла раскладку по кругу («OnScrollGeometryChange tried to update multiple times per frame»)
            .defaultScrollAnchor(.bottom)
            .onAppear { DispatchQueue.main.async { follow(proxy) } }
            .onChange(of: mine.count) { _, _ in
                // своё сообщение — всегда вниз; ответы и действия модели — только если я и так внизу
                guard stickToBottom || mine.last?.role == "me" else { return }
                stickToBottom = true
                follow(proxy)
            }
            .onChange(of: thread) { _, _ in stickToBottom = true; shown = Self.feedPage; DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { follow(proxy) } }
        }
        .layoutBoundary()   // лента сама уточняет высоты строк — окно из-за этого свои размеры не пересчитывает
        }
    }

    /// Докрутить ленту вниз, если я внизу, — следующим проходом и не больше раза за проход. Прокрутка прямо из обновления
    /// (новый кусок ответа, сдвиг геометрии) снова меняла геометрию ленивой ленты, и SwiftUI крутил это внутри одного кадра:
    /// «OnScrollGeometryChange tried to update multiple times per frame», а следом — зависания на минуты (17.12, при открытии задачи).
    private func follow(_ proxy: ScrollViewProxy) {
        guard stickToBottom, !Self.followPending else { return }
        Self.followPending = true
        DispatchQueue.main.async {
            Self.followPending = false
            guard stickToBottom else { return }
            PerfHarness.count("follow")
            // прямо в AppKit, в конец документа: scrollTo("bottom") в ленивой ленте не долетает — высоты строк оценочные
            if !scroller.settle(while: { stickToBottom }) { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    // MARK: Side: wait / summary / decisions / chat

    private static let detailsDate: DateFormatter = { let df = DateFormatter(); df.locale = Locale(identifier: "ru"); df.dateFormat = "d MMM yyyy, HH:mm"; return df }()

    /// «Детали» на странице задачи: поля как в Jira.
    private func details(_ t: TaskItem, _ tpl: FlowTemplate) -> some View {
        let df = Self.detailsDate
        let feed = store.feed(t.id)
        let chats = 1 + (t.threads?.filter(\.isOpen).count ?? 0)
        let closedChats = t.threads?.filter { !$0.isOpen }.count ?? 0
        let comments = feed.filter { $0.kind == .comment }.count
        let rows: [(String, String)] = [
            ("Статус", t.status.title + (tpl.stages.isEmpty || t.currentStage >= tpl.stages.count || t.status == .done ? "" : " · \(tpl.stages[t.currentStage].name)")),
            ("Проект", store.project(t.projectId)?.name ?? "—"),
            ("Флоу", tpl.name),
            ("Источник", t.linear.map { "Linear \($0.identifier)" } ?? t.source),
            ("Ветка", t.branch.isEmpty ? "—" : t.branch),
            ("Чатов", "\(chats)\(closedChats > 0 ? " · закрытых \(closedChats)" : "")\(comments > 0 ? " · комментариев \(comments)" : "")"),
            ("Создана", df.string(from: t.createdAt)),
            ("Обновлена", df.string(from: max(t.updatedAt, feed.last?.ts ?? t.updatedAt))),
        ]
        return VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "Детали")
            ForEach(rows, id: \.0) { r in
                HStack(alignment: .top) {
                    Text(r.0).font(.system(size: 12)).foregroundStyle(Palette.muted).frame(width: 90, alignment: .leading)
                    Text(r.1).font(.system(size: 12)).foregroundStyle(Palette.text).textSelection(.enabled).lineLimit(2)
                }
            }
        }
    }

    private func sideColumn(_ t: TaskItem, _ tpl: FlowTemplate, _ roles: [String: AgentRole]) -> some View {
        ScrollView {
            // ленивая: секции ниже экрана (решения, PR, источник) не собираются и не раскладываются при открытии задачи
            LazyVStack(alignment: .leading, spacing: 16) {
                if page { details(t, tpl) }
                if t.status == .waiting && t.waitReason != .external {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionTitle(text: waitTitle(t.waitReason))
                        Text(t.waitText).font(.system(size: 12)).foregroundStyle(Palette.waiting).textSelection(.enabled)
                        if t.waitReason == .acceptance {
                            Button("Принять работу") { store.accept(t.id) }.buttonStyle(.borderedProminent).tint(Palette.waiting)
                        }
                    }
                    .padding(12).background(Color(hex: 0x221E17), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0x5A4520)))
                }
                if !(t.scores ?? []).isEmpty || store.unjudgedCount(t.id) > 0 {
                    CollapsibleSection(id: "scores", title: "Оценки моделей") { TaskScoresPanel(task: t) }
                }
                CollapsibleSection(id: "report", title: "Отчёт") {
                    Text(t.summary.isEmpty ? "Появится после этапа «Итог». Задача не закроется без него." : t.summary)
                        .font(.system(size: 12)).foregroundStyle(t.summary.isEmpty ? Palette.muted : Palette.text).textSelection(.enabled)
                    if !t.decisions.isEmpty {
                        SectionTitle(text: "Решения").padding(.top, 4)
                        ForEach(t.decisions) { d in
                            (Text(d.status).foregroundColor(d.status == "спор" ? Palette.waiting : Palette.done) + Text(" · \(d.text) ") + Text("(\(d.source))").foregroundColor(Palette.faint))
                                .font(.system(size: 12)).lineLimit(5)
                        }
                    }
                }
                if !store.usageRows(taskId: t.id).isEmpty {
                    CollapsibleSection(id: "usage", title: "Расход") { usageBlock(t, roles) }
                }
                CollapsibleSection(id: "flow", title: tpl.stages.isEmpty ? "Флоу" : "Флоу «\(tpl.name)»") {
                    if tpl.stages.isEmpty {
                        Text("Чат без флоу — работаешь с моделью сам. Флоу можно запустить ниже.").font(.system(size: 12)).foregroundStyle(Palette.muted)
                    } else {
                        flowColumn(t, tpl, roles)
                    }
                }
                if !t.branch.isEmpty {
                    CollapsibleSection(id: "pr", title: "PR, стенд, сервер") { TaskPRServerPanel(task: t, onThread: { thread = $0 }) }
                }
                CollapsibleSection(id: "source", title: t.linear != nil ? "Задача · Linear" : (t.request != nil ? "Запрос" : "Задача")) {
                    TaskSourcePanel(task: t).id(t.id)
                }
                if !t.branch.isEmpty {
                    CollapsibleSection(id: "branch", title: "Ветка и worktree") {
                        Text(t.branch).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        Text(t.worktree).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.faint).textSelection(.enabled)
                    }
                }
            }.padding(18)
        }
    }

    private func waitTitle(_ r: WaitReason?) -> String {
        switch r {
        case .question: return "Агент спрашивает"
        case .dispute: return "Рассуди спор"
        case .acceptance: return "Приёмка"
        case .error: return "Упало"
        case .stopped: return "Остановлено"
        case .external: return "Запрос ко мне"
        case nil: return "Ждёт меня"
        }
    }

}

/// Поле ввода задачи — своя вью со своим черновиком: нажатие клавиши пересчитывает только её, а не весь экран задачи
/// (шапку, группировку ленты, правую колонку) — так было ~11 мс на каждую букву.
struct Composer: View {
    @Environment(AppStore.self) var store
    let task: TaskItem
    let thread: String
    let answering: Bool
    let busy: Bool
    @Binding var chatEngine: Engine
    @Binding var chatModel: String
    @State private var message = ""
    @State private var attachments: [URL] = []
    @State private var pasteMonitor: Any?
    @State private var dropHover = false
    @FocusState private var composerFocused: Bool

    /// Поле ввода как в чат-приложениях: ⏎ — отправить, ⇧⏎ — новая строка; движок и модель — прямо под текстом.
    var body: some View {
        let t = task
        let empty = message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            if answering {
                Label("Агенты ждут ответа — он уйдёт в задачу, флоу продолжится", systemImage: "arrowshape.turn.up.left.fill")
                    .font(.system(size: 11)).foregroundStyle(Palette.waiting)
            }
            VStack(spacing: 0) {
                if !attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(attachments, id: \.self) { u in
                                ImageThumb(path: u.path, height: 64) { attachments.removeAll { $0 == u } }
                            }
                        }.padding(.horizontal, 12).padding(.top, 10)
                    }
                }
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $message).font(.system(size: 14))
                        .focused($composerFocused)
                        .scrollContentBackground(.hidden)
                        .frame(height: composerHeight)
                        .padding(.horizontal, 10).padding(.top, 10)
                        .onKeyPress(keys: [.return]) { press in
                            if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { return .ignored }
                            send()
                            return .handled
                        }
                    if message.isEmpty {
                        Text(answering ? "Ответ агентам…" : (store.isThree(t, thread) ? "Вопрос — Claude, Codex и Gemini ответят независимо и вслепую оценят друг друга" : store.isCouncil(t, thread) ? "Задание — \(chatEngine.title) сделает, остальные оценят и предложат правки, пока все не согласятся" : (busy ? "Модель работает — можно написать следующее сообщение" : "Сообщение модели… скрин — ⌘V или перетащи сюда")))
                            .font(.system(size: 14)).foregroundStyle(Palette.faint).padding(.horizontal, 15).padding(.top, 10).allowsHitTesting(false)
                    }
                }
                HStack(spacing: 8) {
                    Button { attachments += Attachments.pick(taskId: t.id) } label: {
                        Image(systemName: "paperclip").font(.system(size: 13)).frame(width: 24, height: 24).contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(Palette.muted).help("Прикрепить картинку (или ⌘V скрин, или перетащи файл)")
                    if !answering {
                        LazyPicker(label: chatEngine.title, selection: $chatEngine) { Engine.allCases.map { ($0.title, $0) } }
                            .fixedSize()
                            .onChange(of: chatEngine) { _, e in if !ModelCatalog.models(e).contains(where: { $0.value == chatModel }) { chatModel = "" } }
                        ModelPicker(engine: chatEngine, model: $chatModel).fixedSize()
                        councilToggle(t)
                    }
                    Spacer()
                    Text("⏎ отправить · ⇧⏎ строка").font(.system(size: 10)).foregroundStyle(Palette.faint)
                    if busy && empty && (t.status == .running || t.status == .queue) {
                        Button { if thread.isEmpty { store.stop(t.id) } else { store.stopThread(t.id, thread) } } label: {
                            Image(systemName: "stop.fill").font(.system(size: 11)).frame(width: 28, height: 28)
                                .background(Palette.danger.opacity(0.85), in: Circle()).foregroundStyle(.white)
                        }.buttonStyle(.plain).help("Остановить")
                    } else {
                        Button { send() } label: {
                            Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold)).frame(width: 28, height: 28)
                                .background(empty ? Color(hex: 0x3A3F47) : Palette.running, in: Circle()).foregroundStyle(.white)
                        }.buttonStyle(.plain).disabled(empty).keyboardShortcut(.return, modifiers: .command).help("Отправить")
                    }
                }.padding(.horizontal, 10).padding(.bottom, 8).padding(.top, 2)
            }
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(dropHover ? Palette.running : (answering ? Color(hex: 0x5A4520) : Color(hex: 0x30353D)), lineWidth: dropHover ? 2 : 1))
            .onDrop(of: [.fileURL, .image], isTargeted: $dropHover) { handleDrop($0, t.id) }
        }
        .padding(.horizontal, 28).padding(.vertical, 14)
        .frame(maxWidth: 880).frame(maxWidth: .infinity)
        .onAppear { installPasteMonitor(t.id) }
        .onDisappear { if let m = pasteMonitor { NSEvent.removeMonitor(m); pasteMonitor = nil } }
    }


    /// Поле растёт вместе с текстом: от двух строк до ~8.
    private var composerHeight: CGFloat {
        let lines = message.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { $0 + 1 + $1.count / 90 }
        return min(170, max(44, CGFloat(lines) * 19 + 8))
    }

    private func send() {
        let t = task
        var m = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty || !attachments.isEmpty else { return }
        if m.isEmpty { m = attachments.count == 1 ? "Посмотри скрин" : "Посмотри скрины" }
        if answering && thread.isEmpty {
            // ответ флоу — текстом; скрины агенты откроют по путям (Read умеет картинки)
            let paths = attachments.map(\.path).joined(separator: "\n")
            store.answer(t.id, text: attachments.isEmpty ? m : m + "\n\nСкрины (открой Read):\n" + paths)
        } else if store.isCouncil(t, thread) {
            store.chat(t.id, text: m, engine: chatEngine, model: chatModel, thread: thread)   // chat() сам отдаст в обсуждение
        } else {
            store.chat(t.id, text: m, engine: chatEngine, model: chatModel, thread: thread, images: attachments)
        }
        message = ""
        attachments = []
    }

    /// ⌘V со скрином в буфере — прикрепить картинку (текст вставляется как обычно). keyCode 9 — клавиша V в любой раскладке.
    private func installPasteMonitor(_ taskId: Int) {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard composerFocused, e.keyCode == 9, e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return e }
            let imgs = Attachments.fromPasteboard(taskId: taskId)
            guard !imgs.isEmpty else { return e }
            attachments += imgs
            return nil
        }
    }

    private func handleDrop(_ providers: [NSItemProvider], _ taskId: Int) -> Bool {
        var used = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                used = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { if let a = Attachments.save(fileURL: url, taskId: taskId) { attachments.append(a) } }
                }
            } else if p.canLoadObject(ofClass: NSImage.self) {
                used = true
                _ = p.loadObject(ofClass: NSImage.self) { img, _ in
                    guard let img = img as? NSImage else { return }
                    DispatchQueue.main.async { if let a = Attachments.save(img, taskId: taskId) { attachments.append(a) } }
                }
            }
        }
        return used
    }

    private func councilToggle(_ t: TaskItem) -> some View {
        let on = store.isCouncil(t, thread), three = store.isThree(t, thread)
        return Button { store.setCouncil(t.id, thread, !on) } label: {
            Label(three ? "Три мнения" : (on ? "Обсуждение" : "Один"), systemImage: on ? "person.3.fill" : "person")
                .font(.system(size: 11, weight: on ? .semibold : .regular))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(on ? Color(hex: 0x2A3040) : Color.clear, in: Capsule())
                .overlay(Capsule().stroke(on ? Color(hex: 0x3A4A66) : Palette.border))
                .contentShape(Capsule())
        }.buttonStyle(.plain).foregroundStyle(on ? Palette.text : Palette.muted)
        .help(three ? "Три мнения: все отвечают сами, потом вслепую оценивают друг друга. Нажми — обычный чат с одной моделью (режимы — правый клик по вкладке)"
              : on ? "Обсуждение втроём: \(chatEngine.title) делает, остальные оценивают и правят. Нажми — обычный чат с одной моделью"
                 : "Обычный чат с одной моделью. Нажми — обсуждение втроём: \(chatEngine.title) делает, остальные модели оценивают и правят")
    }

}

/// Запись ленты. Equatable: событие после записи не меняется, поэтому при новом событии в ленте
/// SwiftUI не пересчитывает уже показанные записи (разбор Markdown, таблицы, ссылки на файлы).
struct FeedRow: View, Equatable {
    let event: FeedEvent
    let roles: [String: AgentRole]
    /// «Обсудить втроём» на ответе агента; nil — кнопки нет.
    var onDiscuss: ((FeedEvent) -> Void)? = nil
    /// Версия ролей (Catalog.rolesVersion): переименовали роль — запись перерисуется с новым именем.
    var rolesVersion = Catalog.rolesVersion

    nonisolated static func == (a: FeedRow, b: FeedRow) -> Bool {
        a.event.id == b.event.id && a.rolesVersion == b.rolesVersion && (a.onDiscuss == nil) == (b.onDiscuss == nil)
    }
    static let df: DateFormatter = { let d = DateFormatter(); d.dateFormat = "HH:mm"; return d }()

    var body: some View {
        let _ = PerfHarness.count("feedRow")
        switch event.kind {
        case .stage:
            HStack(spacing: 10) {
                Rectangle().fill(Palette.border).frame(height: 1)
                Text(event.text.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(Palette.faint).fixedSize()
                Rectangle().fill(Palette.border).frame(height: 1)
            }.padding(.top, 6)
        case .system:
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 10)).foregroundStyle(Palette.faint)
                Text(event.text).font(.system(size: 11)).foregroundStyle(Palette.faint).textSelection(.enabled).lineLimit(3)
            }.frame(maxWidth: .infinity, alignment: .center)
        case .error:
            Label(event.text, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Palette.danger)
                .textSelection(.enabled).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        case .tool:
            ToolGroup(events: [event], live: false)
        case .verdict:
            HStack(spacing: 8) {
                Avatar(seed: "pult-\(event.role)", size: 20)
                Text("вердикт · раунд \(event.round): \(event.text)").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(event.text == "ПРИНЯТО" ? Palette.done : Palette.waiting)
            }
        case .human:
            HStack {
                Spacer(minLength: 120)
                VStack(alignment: .trailing, spacing: 4) {
                    if let imgs = event.images, !imgs.isEmpty {
                        HStack(spacing: 6) { ForEach(imgs, id: \.self) { ImageThumb(path: $0, height: 160) } }
                    }
                    Text(event.text).font(.system(size: 14)).foregroundStyle(Palette.text).textSelection(.enabled)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Color(hex: 0x26324A), in: RoundedRectangle(cornerRadius: 16))
                    Text(Self.df.string(from: event.ts)).font(.system(size: 10)).foregroundStyle(Palette.faint)
                }
            }
        case .question:
            AgentMessage(seed: "pult-\(event.role)", name: "\(roles[event.role]?.name ?? event.role) спрашивает", badge: nil,
                         time: event.ts, text: event.text, live: false, tint: Palette.waiting)
        case .comment:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "text.bubble").font(.system(size: 11)).foregroundStyle(Palette.waiting)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Комментарий · \(Self.df.string(from: event.ts))").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.waiting)
                    Text(event.text).font(.system(size: 13)).foregroundStyle(Palette.text).textSelection(.enabled)
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(hex: 0x221E17), in: RoundedRectangle(cornerRadius: 10))
        case .agent, .chat:
            let name = Self.author(event, roles)
            AgentMessage(seed: event.role.hasPrefix("council") && event.role != "council-summary" ? "pult-council-\(event.engine)" : "pult-\(event.role)", name: name,
                         badge: (Engine(rawValue: event.engine) ?? .claude, event.model.isEmpty ? "" : (ModelCatalog.models(Engine(rawValue: event.engine) ?? .claude).first { $0.value == event.model }?.name ?? event.model)),
                         time: event.ts, text: AppStore.cleanAgentText(event.text), live: false, round: event.round, usage: event.usage,
                         onDiscuss: onDiscuss.map { f in { f(event) } })
        }
    }

    /// Кто написал запись: «Ты», роль флоу, «Чат», участник обсуждения.
    /// Все чаты задачи закрыты — открываем страницу «Задача» с отчётами, а не пустые чаты.
    static func allClosed(_ t: TaskItem) -> Bool {
        t.chatsClosedAt != nil && !(t.threads ?? []).contains(where: \.isOpen)
    }

    static func author(_ e: FeedEvent, _ roles: [String: AgentRole]) -> String {
        let eng = Engine(rawValue: e.engine) ?? .claude
        switch e.kind {
        case .human, .comment: return "Ты"
        case .question: return "\(roles[e.role]?.name ?? e.role) спрашивает"
        default: break
        }
        switch e.role {
        case "council": return eng.title
        case "council-author": return "\(eng.title) · исполнитель"
        case "council-review": return "\(eng.title) · оценка"
        case "council-answer": return "\(eng.title) · ответ"
        case "council-judge": return "\(eng.title) · оценка вслепую"
        case "council-summary": return "Итог обсуждения"
        case "chat-report": return "Отчёт чата"
        default: return e.kind == .chat ? "Чат · \(eng.title)" : (roles[e.role]?.name ?? e.role)
        }
    }

    private var icon: String {
        let t = event.text
        if t.hasPrefix("Worktree готово") { return "checkmark.circle" }
        if t.contains("worktree") || t.contains("Worktree") { return "arrow.triangle.branch" }
        if t.hasPrefix("Linear") { return "link" }
        return "circle.fill"
    }
}

/// CPU и память агентов задачи в шапке — отдельная вью: замер процессов раз в 3 с перерисовывает только её.
struct TaskLoadLabel: View {
    @Environment(AppStore.self) var store
    @Environment(ProcessMonitor.self) var monitor
    let taskId: Int

    var body: some View {
        let live = store.agents(for: taskId)
        if !live.isEmpty {
            let load = monitor.totals(roots: live.map(\.pid))
            Text(String(format: "CPU %.0f%% · %@", load.cpu, formatBytes(load.rss))).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
        }
    }
}

/// Идущий ответ модели. Единственная вью, которая читает текст стрима: новые куски перерисовывают только её,
/// а не ленту, шапку и правую панель задачи.
struct StreamingMessage: View {
    let box: StreamBox
    let name: String
    var onGrow: () -> Void = {}

    var body: some View {
        let _ = PerfHarness.count("stream")
        AgentMessage(seed: "pult-\(box.role)", name: name, badge: nil, time: nil, text: box.text, live: true)
            .onChange(of: box.text.count) { _, _ in onGrow() }
    }
}

/// Ответ модели: аватар и имя сверху, текст без карточки — как в чат-приложениях.
struct AgentMessage: View {
    let seed: String
    let name: String
    let badge: (Engine, String)?
    let time: Date?
    let text: String
    let live: Bool
    var tint: Color? = nil
    var round: Int = 0
    var usage: TurnUsage? = nil
    var onDiscuss: (() -> Void)? = nil
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Avatar(seed: seed, size: 24, ring: live ? Palette.running : nil)
                Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint ?? Palette.text)
                if let b = badge, !b.1.isEmpty { EngineBadge(engine: b.0, label: b.1) }
                if round > 0 { Text("раунд \(round)").font(.system(size: 11)).foregroundStyle(Palette.faint) }
                Spacer()
                if let onDiscuss, hover {
                    Button(action: onDiscuss) {
                        Label("Обсудить втроём", systemImage: "person.3").font(.system(size: 11))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color(hex: 0x262A30), in: Capsule())
                    }.buttonStyle(.plain).foregroundStyle(Palette.text)
                    .help("Остальные агенты оценят этот ответ и предложат правки, автор их внесёт или отклонит — пока все не согласятся")
                }
                if let u = usage {
                    Text("\(fmt(u.total)) ток.\(u.costUsd.map { String(format: " · $%.2f", $0) } ?? "") · \(Int(u.seconds)) с")
                        .font(.system(size: 10)).foregroundStyle(Palette.faint)
                }
                if let time { Text(FeedRow.df.string(from: time)).font(.system(size: 10)).foregroundStyle(Palette.faint) }
            }
            MarkdownText(text: Self.shown(text), cache: !live)   // идущий ответ меняется 15 раз в секунду — в кэш не кладу
                .padding(.leading, 32)
                .padding(tint == nil ? 0 : 10)
                .background(tint == nil ? Color.clear : Color(hex: 0x221E17), in: RoundedRectangle(cornerRadius: 10))
            if !live { MediaLinks(text: text).padding(.leading, 32) }
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

extension AgentMessage {
    /// Что из ответа показывается в ленте: очень длинный — обрезан.
    nonisolated static func shown(_ text: String) -> String { text.count > 12000 ? String(text.prefix(12000)) + "…" : text }
}

/// Файлы-медиа из ответа модели (скрины, видео, звук) — кнопками: открыть в Просмотре/QuickTime или показать в Finder.
/// Внутри Пульта не рисуем и не проигрываем: тяжёлые картинки и видео вешали ленту.
struct MediaLinks: View {
    let text: String

    static let exts = "png|jpe?g|gif|webp|heic|mp4|mov|m4v|webm|mp3|m4a|wav|aac|pdf"
    private static let re = try? NSRegularExpression(pattern: #"(?:~|/)[^\s`'"<>()\[\]*]+\.(?:"# + exts + ")\\b", options: .caseInsensitive)
    private static let cache = TextCache<[String]>(limit: 800)
    /// Пути к медиа в тексте, которые есть на диске. Регулярка и проверка файлов — один раз на текст, а не на каждую перерисовку.
    static func paths(_ text: String) -> [String] { cache.get(text) { findPaths(text) } }
    private static func findPaths(_ text: String) -> [String] {
        guard let re else { return [] }
        var seen = Set<String>()
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            guard let r = Range(m.range, in: text) else { return nil }
            let p = String(text[r]).expandingTilde
            guard seen.insert(p).inserted, FileManager.default.fileExists(atPath: p) else { return nil }
            return p
        }
    }

    var body: some View {
        let files = Self.paths(text)
        if !files.isEmpty {
            FlowLayout(spacing: 6) {
                ForEach(files.prefix(24), id: \.self) { p in
                    let ext = (p as NSString).pathExtension.lowercased()
                    let icon = ["mp4", "mov", "m4v", "webm"].contains(ext) ? "film" : ["mp3", "m4a", "wav", "aac"].contains(ext) ? "waveform" : ext == "pdf" ? "doc" : "photo"
                    Button { NSWorkspace.shared.open(URL(fileURLWithPath: p)) } label: {
                        Label((p as NSString).lastPathComponent, systemImage: icon).font(.system(size: 11)).lineLimit(1)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color(hex: 0x262A30), in: Capsule())
                    }
                    .buttonStyle(.plain).foregroundStyle(Palette.text)
                    .help(p.replacingOccurrences(of: Paths.home, with: "~") + " — открыть")
                    .contextMenu {
                        Button("Открыть") { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
                        Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
                    }
                }
            }
        }
    }
}

/// Подряд идущие действия модели (чтение файлов, команды) — одной свёрнутой строкой, раскрываются по клику.
struct ToolGroup: View {
    let events: [FeedEvent]
    let live: Bool
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                    Image(systemName: "wrench.and.screwdriver").font(.system(size: 10))
                    Text(events.count == 1 ? events[0].text : "\(events.count) действий · \(events.last!.text)")
                        .font(.system(size: 12)).lineLimit(1)
                }
                .foregroundStyle(Palette.muted)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Color(hex: 0x1C1F24), in: Capsule())
                .contentShape(Capsule())
            }.buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(events) { e in
                        Text(e.text).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted).lineLimit(2).textSelection(.enabled)
                    }
                }.padding(.leading, 30)
            }
        }.padding(.leading, 32)
    }
}

/// Якорь в самом низу ленты; когда меняется «что происходит», зовёт changed (прокрутить вниз).
private struct BottomAnchor: View {
    let box: ActivityBox
    let changed: () -> Void
    var body: some View {
        Color.clear.frame(height: 1).onChange(of: box.text ?? "") { _, _ in changed() }
    }
}

/// Внизу ленты — что происходит прямо сейчас, со временем: готовлю worktree → запускаю движок → думает → читает файл → пишет ответ.
struct ActivityRow: View {
    @Environment(AppStore.self) var store
    let task: TaskItem
    let roles: [String: AgentRole]
    var thread = ""

    var body: some View {
        let box = store.activityBox(task.id, thread)
        let a = box.text.map { (text: $0, since: box.since ?? Date()) }
        let setup = store.settingUp.contains(task.id) && (thread.isEmpty || a != nil)
        let isFlow = !(store.template(task.templateId)?.stages.isEmpty ?? true)
        let flowRunning = thread.isEmpty && isFlow && a == nil && (task.status == .running || task.status == .queue) && !store.streamBox(AppStore.tkey(task.id, "")).active
        if a != nil || setup || flowRunning {
            let text: String = {
                if let a { return a.text }
                if setup { return "Готовлю worktree: env-файлы и пакеты" }
                if task.status == .queue { return "В очереди" }
                let live = store.agents(for: task.id).first
                return live.map { "\($0.roleName) работает" } ?? "Агенты работают"
            }()
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(text).font(.system(size: 13)).foregroundStyle(Palette.running).lineLimit(1)
                    if let since = a?.since {
                        Text(Self.elapsed(ctx.date.timeIntervalSince(since))).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.faint)
                    }
                }
            }
            .padding(.leading, 32)
        }
    }

    static func elapsed(_ s: TimeInterval) -> String {
        let n = Int(s)
        return n < 60 ? "\(n) с" : "\(n / 60) мин \(n % 60) с"
    }
}

/// Markdown ответа модели: заголовки, списки, цитаты, блоки кода, таблицы; внутри строк — жирный, `код`, ссылки.
struct MarkdownText: View {
    let text: String
    var size: CGFloat = 14
    /// false — текст временный (идущий ответ): разбираю без кэша, чтобы не вытеснять из него готовые сообщения.
    var cache = true

    enum Align: Hashable { case leading, center, trailing }
    private enum Block: Hashable { case para(String), heading(String, Int), bullet(String, String), quote(String), code(String),
                                       table([String], [Align], [[String]]) }

    /// Строка таблицы → ячейки: `| a | b |` и `a | b`; `\|` — палка внутри ячейки.
    static func cells(_ line: String) -> [String] {
        var l = line.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("|") { l.removeFirst() }
        if l.hasSuffix("|") && !l.hasSuffix("\\|") { l.removeLast() }
        return l.replacingOccurrences(of: "\\|", with: "\u{1}").components(separatedBy: "|")
            .map { $0.replacingOccurrences(of: "\u{1}", with: "|").trimmingCharacters(in: .whitespaces) }
    }

    static func isTableSeparator(_ line: String) -> Bool {
        line.range(of: #"^\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)+\|?$"#, options: .regularExpression) != nil
    }

    private static let blockCache = TextCache<[Block]>(limit: 2000)
    private static let inlineCache = TextCache<AttributedString>(limit: 6000)

    /// Разбор — один раз на текст: лента перерисовывается часто, а ответы в ней не меняются.
    private var blocks: [Block] { cache ? Self.blockCache.get(text) { Self.parse(text) } : Self.parse(text) }

    /// Разбор и сборка текста заранее, в фоне (лента прочитана — ответы внизу откроются без разбора на главном потоке).
    nonisolated static func warm(_ text: String, size: CGFloat = 14) {
        _ = pieceCache.get("\(size)|\(text)") { pieces(blockCache.get(text) { parse(text) }, size: size) }
    }

    nonisolated private static func parse(_ text: String) -> [Block] {
        var out: [Block] = []
        var para: [String] = []
        var code: [String]? = nil
        func flush() { if !para.isEmpty { out.append(.para(para.joined(separator: "\n"))); para = [] } }
        let lines = text.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let raw = lines[i]
            i += 1
            let line = raw.trimmingCharacters(in: .whitespaces)
            // таблица: строка с палками, под ней |---|:---:|
            if code == nil, line.contains("|"), i < lines.count, Self.isTableSeparator(lines[i].trimmingCharacters(in: .whitespaces)) {
                flush()
                let head = Self.cells(line)
                let aligns: [Align] = Self.cells(lines[i]).map { c in
                    c.hasPrefix(":") && c.hasSuffix(":") ? .center : (c.hasSuffix(":") ? .trailing : .leading)
                }
                i += 1
                var rows: [[String]] = []
                while i < lines.count {
                    let l = lines[i].trimmingCharacters(in: .whitespaces)
                    guard !l.isEmpty, l.contains("|") else { break }
                    rows.append(Self.cells(l)); i += 1
                }
                let n = max(head.count, rows.map(\.count).max() ?? 0)
                func pad(_ r: [String]) -> [String] { Array((r + Array(repeating: "", count: n)).prefix(n)) }
                out.append(.table(pad(head), (aligns + Array(repeating: .leading, count: n)).prefix(n).map { $0 }, rows.map(pad)))
                continue
            }
            if line.hasPrefix("```") {
                if let c = code { out.append(.code(c.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code!.append(raw); continue }
            if line.isEmpty { flush(); continue }
            if let r = line.range(of: #"^#{1,4} "#, options: .regularExpression) {
                flush(); out.append(.heading(String(line[r.upperBound...]), line.distance(from: line.startIndex, to: r.upperBound) - 1)); continue
            }
            if let r = line.range(of: #"^([-*•]|\d+[.)]) "#, options: .regularExpression) {
                flush()
                let mark = String(line[r]).trimmingCharacters(in: .whitespaces)
                out.append(.bullet(mark == "-" || mark == "*" ? "•" : mark, String(line[r.upperBound...]))); continue
            }
            if line.hasPrefix(">") { flush(); out.append(.quote(String(line.dropFirst()).trimmingCharacters(in: .whitespaces))); continue }
            para.append(raw)
        }
        if let c = code { out.append(.code(c.joined(separator: "\n"))) }
        flush()
        return out
    }

    private func inline(_ s: String) -> Text {
        let parse = { (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s) }
        return Text(cache ? Self.inlineCache.get(s, parse) : parse())
    }

    // Не LazyVStack: сообщение лежит в ленивой ленте, а вложенный ленивый стек SwiftUI раскладывает по оценке —
    // высота ленты скачет (прокрутка прыгает вверх), а часть блоков не рисуется вовсе (пустое место вместо текста).
    var body: some View {
        Group {
            if RichText.on {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(pieces.enumerated()), id: \.offset) { _, p in
                        switch p {
                        case .rich(let s): RichText(text: s)
                        case .block(let b): block(b)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) { rows(blocks) }
            }
        }
        .foregroundStyle(Color(hex: 0xD6DAE0))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Подряд идущие абзацы, заголовки и пункты — один текст TextKit (RichText); код, таблицы и цитаты — вью SwiftUI.
    private enum Piece { case rich(NSAttributedString), block(Block) }
    private static let pieceCache = TextCache<[Piece]>(limit: 2000)
    private var pieces: [Piece] {
        let make = { Self.pieces(blocks, size: size) }   // в кэше обычно уже есть — MarkdownText.warm
        return cache ? Self.pieceCache.get("\(size)|\(text)", make) : make()
    }

    nonisolated private static func pieces(_ bs: [Block], size: CGFloat) -> [Piece] {
        var out: [Piece] = []
        var run: NSMutableAttributedString?
        func flush() {
            guard let r = run else { return }
            // отступ после последнего абзаца — уже промежуток колонки, не часть текста
            if r.length > 0, let ps = r.attribute(.paragraphStyle, at: r.length - 1, effectiveRange: nil) as? NSParagraphStyle {
                let m = ps.mutableCopy() as! NSMutableParagraphStyle
                m.paragraphSpacing = 0
                let para = (r.string as NSString).paragraphRange(for: NSRange(location: r.length - 1, length: 0))
                r.addAttribute(.paragraphStyle, value: m, range: para)
            }
            out.append(.rich(r)); run = nil
        }
        let color = NSColor(Color(hex: 0xD6DAE0)), muted = NSColor(Palette.muted)
        for b in bs {
            let style = NSMutableParagraphStyle()
            style.paragraphSpacing = 8
            let piece: NSMutableAttributedString
            switch b {
            case .para(let s):
                style.lineSpacing = 3
                style.paragraphSpacing = 5   // TextKit добавляет межстрочный интервал и после последней строки абзаца: 3 + 5 = промежуток 8, как в колонке
                piece = RichText.inline(s, font: .systemFont(ofSize: size), color: color)
            case .heading(let s, let level):
                if run != nil { style.paragraphSpacingBefore = 4 }
                piece = RichText.inline(s, font: .systemFont(ofSize: level <= 2 ? size + 2 : size, weight: .semibold), color: color)
            case .bullet(let mark, let s):
                style.lineSpacing = 3
                style.paragraphSpacing = 5
                style.tabStops = [NSTextTab(textAlignment: .right, location: 14), NSTextTab(textAlignment: .left, location: 22)]
                style.headIndent = 22
                piece = NSMutableAttributedString(string: "\t\(mark)\t", attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: muted])
                piece.append(RichText.inline(s, font: .systemFont(ofSize: size), color: color))
            case .table(let head, let aligns, let rows):
                _ = MarkdownTable.rich(head: head, aligns: aligns, rows: rows, size: size)   // заодно собрать таблицу
                flush(); out.append(.block(b)); continue
            default:
                flush(); out.append(.block(b)); continue
            }
            piece.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: piece.length))
            // у перевода строки — шрифт абзаца: без шрифта TextKit берёт Helvetica 12 и строка выходит выше
            if let r = run { r.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style, .font: NSFont.systemFont(ofSize: size)])); r.append(piece) } else { run = piece }
        }
        flush()
        return out
    }

    private func rows(_ bs: [Block]) -> some View {
            ForEach(Array(bs.enumerated()), id: \.offset) { _, b in block(b) }
    }

    @ViewBuilder private func block(_ b: Block) -> some View {
                switch b {
                case .para(let s):
                    inline(s).font(.system(size: size)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                case .heading(let s, let level):
                    inline(s).font(.system(size: level <= 2 ? size + 2 : size, weight: .semibold)).padding(.top, 4)
                case .bullet(let mark, let s):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(mark).font(.system(size: size)).foregroundStyle(Palette.muted).frame(minWidth: 14, alignment: .trailing)
                        inline(s).font(.system(size: size)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    }
                case .quote(let s):
                    inline(s).font(.system(size: size - 1)).foregroundStyle(Palette.muted)
                        .padding(.leading, 10).overlay(alignment: .leading) { Rectangle().fill(Palette.border).frame(width: 2) }
                case .code(let s):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(s).font(.system(size: size - 2, design: .monospaced)).padding(10)
                    }
                    .fixedSize(horizontal: false, vertical: true)   // горизонтальная прокрутка гибкая по высоте — без этого высота зависит от соседей
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(hex: 0x15171B), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.border))
                case .table(let head, let aligns, let rows):
                    MarkdownTable(head: head, aligns: aligns, rows: rows, size: size, inline: inline)
                }
    }
}

/// Таблица из Markdown: шапка, полосы через строку, числа — по правому краю и моноширинными цифрами.
/// Ширина колонки — по самому длинному тексту, но не шире 340 pt: длинный текст переносится, широкая таблица прокручивается вбок.
struct MarkdownTable: View {
    let head: [String]
    let aligns: [MarkdownText.Align]
    let rows: [[String]]
    let size: CGFloat
    let inline: (String) -> Text

    nonisolated private static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "__", with: "")
    }
    private static let numericCache = TextCache<Bool>(limit: 6000)
    private static let widthCache = TextCache<CGFloat>(limit: 6000)

    /// Число, процент, «64/518/252», «124 (16,2%)» — такие колонки выравниваю вправо.
    nonisolated private static func numeric(_ s: String) -> Bool { numericCache.get(s) { isNumeric(s) } }
    nonisolated private static func isNumeric(_ s: String) -> Bool {
        let p = plain(s).trimmingCharacters(in: .whitespaces)
        return !p.isEmpty && p.range(of: #"^[-+−~≈]?[\d\s.,/%()*×x+−-]+[a-zA-Zа-яА-Я%]{0,3}\*?$"#, options: .regularExpression) != nil
            && p.contains(where: \.isNumber)
    }

    /// Ширина текста ячейки тем же шрифтом (жирный — если в ячейке есть **), без переносов.
    /// Замер через AppKit дорогой, а таблица перерисовывается вместе с лентой — помню по тексту, размеру и жирности.
    nonisolated private static func measure(_ s: String, size: CGFloat, bold: Bool) -> CGFloat {
        widthCache.get("\(size)|\(bold || s.contains("**") ? 1 : 0)|\(s)") { measureNow(s, size: size, bold: bold) }
    }
    nonisolated private static func measureNow(_ s: String, size: CGFloat, bold: Bool) -> CGFloat {
        let base = NSFont.systemFont(ofSize: size, weight: bold || s.contains("**") ? .semibold : .regular)
        let font = NSFont(descriptor: base.fontDescriptor.addingAttributes([.featureSettings: [[
            NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
            NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]]), size: size) ?? base
        return ceil(NSAttributedString(string: plain(s), attributes: [.font: font]).size().width)
    }

    private var columns: [(width: CGFloat, align: Alignment)] { Self.columns(head: head, aligns: aligns, rows: rows, size: size) }

    nonisolated private static func columns(head: [String], aligns: [MarkdownText.Align], rows: [[String]], size: CGFloat) -> [(width: CGFloat, align: Alignment)] {
        head.indices.map { c in
            let longest = max(Self.measure(head[c], size: size - 1.5, bold: true),
                              rows.map { Self.measure($0[c], size: size - 1, bold: false) }.max() ?? 0)
            let body = rows.map { $0[c] }.filter { !$0.isEmpty }
            let num = !body.isEmpty && body.filter(Self.numeric).count * 10 >= body.count * 8
            let a: Alignment = switch aligns[c] {
            case .center: .center
            case .trailing: .trailing
            case .leading: num ? .trailing : .leading
            }
            return (min(340, max(16, longest + 2)) + 20, a)
        }
    }

    var body: some View {
        // помещается — без прокрутки; шире ленты — прокрутка вбок
        if RichText.on {
            let (t, w) = Self.rich(head: head, aligns: aligns, rows: rows, size: size)
            let table = RichText(text: t, fixedWidth: w)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.border))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .padding(.bottom, 2)
            ViewThatFits(in: .horizontal) {
                table
                ScrollView(.horizontal, showsIndicators: true) { table }.fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ViewThatFits(in: .horizontal) {
                grid
                ScrollView(.horizontal, showsIndicators: true) { grid }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private static let richCache = TextCache<(NSAttributedString, CGFloat)>(limit: 1000)

    /// Таблица текстом AppKit и её ширина — один раз на таблицу (можно в фоне: MarkdownText.warm).
    nonisolated static func rich(head: [String], aligns: [MarkdownText.Align], rows: [[String]], size: CGFloat) -> (NSAttributedString, CGFloat) {
        richCache.get("\(size)|\(head.joined(separator: "\u{1}"))|\(rows.map { $0.joined(separator: "\u{1}") }.joined(separator: "\u{2}"))") {
            let cols = columns(head: head, aligns: aligns, rows: rows, size: size)
            return (attributed(head: head, rows: rows, size: size, cols), cols.reduce(0) { $0 + $1.width })
        }
    }

    /// Таблица текстом AppKit (NSTextTable): ширины колонок те же, что у сетки; шапка, разделитель и полосы — атрибутами блоков.
    nonisolated private static func attributed(head: [String], rows: [[String]], size: CGFloat, _ cols: [(width: CGFloat, align: Alignment)]) -> NSAttributedString {
        let table = NSTextTable()
        table.numberOfColumns = head.count
        table.layoutAlgorithm = .fixedLayoutAlgorithm
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        let out = NSMutableAttributedString()
        let headFont = NSFont.systemFont(ofSize: size - 1.5, weight: .semibold)
        let cellFont = NSFont.monospacedDigitSystemFont(ofSize: size - 1, weight: .regular)
        let text = NSColor(Color(hex: 0xD6DAE0)), muted = NSColor(Palette.muted)
        for (r, cells) in ([head] + rows).enumerated() {
            for (c, cell) in cells.enumerated() where c < cols.count {
                let b = NSTextTableBlock(table: table, startingRow: r, rowSpan: 1, startingColumn: c, columnSpan: 1)
                b.setContentWidth(cols[c].width - 20, type: .absoluteValueType)
                b.setWidth(10, type: .absoluteValueType, for: .padding, edge: .minX)
                b.setWidth(10, type: .absoluteValueType, for: .padding, edge: .maxX)
                b.setWidth(r == 0 ? 7 : 6, type: .absoluteValueType, for: .padding, edge: .minY)
                b.setWidth(r == 0 ? 7 : 6, type: .absoluteValueType, for: .padding, edge: .maxY)
                b.verticalAlignment = r == 0 ? .bottomAlignment : .topAlignment
                if r == 0 {
                    b.backgroundColor = NSColor(Color(hex: 0x1E2127))
                    b.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
                    b.setBorderColor(NSColor(Palette.border), for: .maxY)
                } else if r % 2 == 0 {
                    b.backgroundColor = NSColor(white: 1, alpha: 0.035)
                }
                let ps = NSMutableParagraphStyle()
                ps.textBlocks = [b]
                ps.alignment = cols[c].align == .trailing ? .right : (cols[c].align == .center ? .center : .left)
                let s = RichText.inline(cell, font: r == 0 ? headFont : cellFont, color: r == 0 ? muted : text)
                if !(r == rows.count && c == cols.count - 1) { s.append(NSAttributedString(string: "\n")) }   // после последней ячейки — без пустой строки под таблицей
                s.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: s.length))
                out.append(s)
            }
        }
        return out
    }

    private var grid: some View {
        let cols = columns
        return Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(head.indices, id: \.self) { c in
                        inline(head[c]).font(.system(size: size - 1.5, weight: .semibold)).foregroundStyle(Palette.muted)
                            .multilineTextAlignment(cols[c].align == .trailing ? .trailing : (cols[c].align == .center ? .center : .leading))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .frame(width: cols[c].width, alignment: cols[c].align)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                            .background(Color(hex: 0x1E2127))
                    }
                }
                Rectangle().fill(Palette.border).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                ForEach(rows.indices, id: \.self) { r in
                    GridRow {
                        ForEach(head.indices, id: \.self) { c in
                            inline(rows[r][c]).font(.system(size: size - 1)).monospacedDigit()
                                .multilineTextAlignment(cols[c].align == .trailing ? .trailing : (cols[c].align == .center ? .center : .leading))
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .frame(width: cols[c].width, alignment: cols[c].align)
                                .frame(maxHeight: .infinity, alignment: .top)
                                .background(r % 2 == 1 ? Color.white.opacity(0.035) : Color.clear)
                        }
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.border))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(.bottom, 2)
    }
}

private extension View {
    /// Лента прокручена до низа (с запасом 80 pt)? На macOS 14 — считаем, что да (прежнее поведение).
    /// «Не внизу» — как только я сам листаю вверх (колесо или трекпад: фаза прокрутки interacting/decelerating), даже у
    /// самого низа. Раньше в зоне 80 pt лента оставалась «внизу», и каждый кусок идущего ответа возвращал её вниз — медленной
    /// прокруткой из этой зоны было не выбраться. Без меня смещение тоже меняется (ленивая лента уточняет высоты строк),
    /// поэтому по одной геометрии «я листаю» не определить. Вернуться «вниз» — докрутить до низа (последние 80 pt).
    /// Если контент вырос под нами (новая запись, кусок ответа), а лента была внизу, — её докручивает follow() через AppKit.
    @ViewBuilder func trackBottom(_ atBottom: Binding<Bool>) -> some View {
        if #available(macOS 15.0, *) {
            modifier(BottomTracker(atBottom: atBottom))
        } else {
            self
        }
    }
}

@available(macOS 15.0, *)
private struct BottomTracker: ViewModifier {
    @Binding var atBottom: Bool
    /// Обычный класс, не @State: фаза прокрутки и отложенная запись не перерисовывают ленту.
    @State private var s = ScrollTrack()

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in
                s.userScrolling = phase == .interacting || phase == .decelerating
                if s.userScrolling { s.userScrolledAt = Date(); PerfHarness.count("userScroll") }
            }
            // геометрию смотрю, только пока листаю сам (и полсекунды после — колесо двигает ленту уже после idle). Без меня
            // ленту двигают открытие задачи и идущий ответ: ленивая лента уточняет высоты, геометрия меняется по нескольку раз
            // за кадр, и на этом SwiftUI крутил раскладку минутами (зависания 17.12). Низ при росте держит follow() → FeedScroller.
            .onScrollGeometryChange(for: BottomGap?.self) { g in
                s.userScrolling || Date().timeIntervalSince(s.userScrolledAt) < 0.5
                    ? BottomGap(offset: g.contentOffset.y, gap: g.contentSize.height - g.contentOffset.y - g.containerSize.height) : nil
            } action: { old, new in
                guard let old, let new else { return }
                // внутри обновления геометрии ничего не меняю: atBottom — следующим проходом
                if new.offset < old.offset - 0.5 { set(false) }
                else if new.gap <= 80 { set(true) }
            }
    }

    private func set(_ v: Bool) {
        s.want = v
        guard !s.pending else { return }
        s.pending = true
        DispatchQueue.main.async {
            s.pending = false
            if atBottom != s.want { atBottom = s.want }
        }
    }
}

/// Прокрутка ленты в AppKit: докрутить в самый низ без поиска якоря в ленивой ленте и без слежки SwiftUI за геометрией.
@MainActor final class FeedScroller {
    weak var view: NSScrollView?
    private var until = Date.distantPast

    /// В конец сейчас и ещё полсекунды раз в 50 мс: ленивая лента дорисовывает нижние строки и уточняет высоту документа.
    /// false — ленту ещё не нашёл.
    func settle(while on: @escaping () -> Bool) -> Bool {
        guard view != nil else { return false }
        let settling = until > Date()
        until = Date().addingTimeInterval(0.5)
        toBottom()
        if !settling { tick(on) }
        return true
    }

    private func tick(_ on: @escaping () -> Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, on() else { return }
            self.toBottom()
            if self.until > Date() { self.tick(on) }
        }
    }

    private func toBottom() {
        guard let sv = view, let doc = sv.documentView else { return }
        let clip = sv.contentView
        let y = max(0, doc.frame.height - clip.bounds.height)
        guard abs(clip.bounds.origin.y - y) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        sv.reflectScrolledClipView(clip)
    }
}

/// Находит NSScrollView ленты: пустая вью внутри содержимого прокрутки.
private struct ScrollerFinder: NSViewRepresentable {
    let scroller: FeedScroller
    func makeNSView(context: Context) -> Finder { let v = Finder(); v.scroller = scroller; return v }
    func updateNSView(_ v: Finder, context: Context) {}
    final class Finder: NSView {
        weak var scroller: FeedScroller?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if let sv = enclosingScrollView { scroller?.view = sv } }
    }
}

private final class ScrollTrack {
    var userScrolling = false
    /// Колесо мыши (не трекпад) проходит фазы interacting → idle за одно событие — сдвиг ленты приходит уже после idle.
    var userScrolledAt = Date.distantPast
    var want = true
    var pending = false
}

private struct BottomGap: Equatable { let offset: CGFloat, gap: CGFloat }

/// Строки, переносящиеся по ширине (чипы файлов).
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: rows.map(\.width).max() ?? 0, height: rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for i in row.items {
                let s = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
                x += s.width + spacing
            }
            y += row.height + spacing
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [(items: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], width: CGFloat, height: CGFloat)] = []
        for (i, v) in subviews.enumerated() {
            let s = v.sizeThatFits(.unspecified)
            if let last = rows.last, last.width + spacing + s.width <= width {
                rows[rows.count - 1].items.append(i)
                rows[rows.count - 1].width += spacing + s.width
                rows[rows.count - 1].height = max(last.height, s.height)
            } else {
                rows.append(([i], s.width, s.height))
            }
        }
        return rows
    }
}
