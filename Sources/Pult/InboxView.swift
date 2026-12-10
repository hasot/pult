import SwiftUI

/// «Входящие» — общий чат: все задачи-разговоры в одном списке, сверху то, где ждут меня, и непрочитанное.
/// Справа — переписка задачи: ответить агентам, принять работу, разобрать запрос, поговорить с моделью.
struct InboxView: View {
    @Environment(AppStore.self) var store
    @Binding var openTask: Int?
    @State private var selected: Int?
    @State private var filter = 0   // 0 все, 1 ждут меня, 2 непрочитанные
    private static let rel: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter(); f.locale = Locale(identifier: "ru"); f.unitsStyle = .short; return f
    }()

    private var threads: [TaskItem] {
        let recent = Date().addingTimeInterval(-3 * 86400)
        return store.tasks.filter { t in
            guard !t.isExternal, t.status != .backlog else { return false }   // запросы от людей — отдельно; бэклог — на доске
            let waiting = t.status == .waiting
            let unread = store.isUnread(t)
            let active = (store.lastActivity(t.id)?.ts ?? .distantPast) > recent || t.status == .running || t.status == .queue
            switch filter {
            case 1: return waiting
            case 2: return unread
            default: return waiting || unread || (active && t.status != .idle)
            }
        }.sorted { a, b in
            let ka = (a.status == .waiting ? 0 : 1, store.isUnread(a) ? 0 : 1)
            let kb = (b.status == .waiting ? 0 : 1, store.isUnread(b) ? 0 : 1)
            if ka != kb { return ka < kb }
            return lastTs(a) > lastTs(b)
        }
    }

    private func lastTs(_ t: TaskItem) -> Date { store.lastActivity(t.id)?.ts ?? t.request?.createdAt ?? t.updatedAt }

    var body: some View {
        let list = threads
        let unread = store.tasks.filter { store.isUnread($0) }.count
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Ждут меня").font(.system(size: 17, weight: .semibold))
                Text("ждут тебя \(store.waitingCount) · непрочитано \(unread)").font(.system(size: 12)).foregroundStyle(Palette.muted)
                Spacer()
                Picker("", selection: $filter) {
                    Text("Все").tag(0); Text("Ждут меня").tag(1); Text("Непрочитанные").tag(2)
                }.pickerStyle(.segmented).frame(width: 320)
                Button("Прочитать всё") { for t in store.tasks where store.isUnread(t) { store.markSeen(t.id) } }.disabled(unread == 0)
            }
            .padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            HStack(spacing: 0) {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(list) { t in row(t, isSel: (selected ?? list.first?.id) == t.id).onTapGesture { selected = t.id } }
                        if list.isEmpty {
                            Text("Тишина: никто тебя не ждёт").font(.system(size: 13)).foregroundStyle(Palette.muted).padding(40)
                        }
                    }.padding(8)
                }
                .frame(width: 380)
                Divider().overlay(Palette.border)
                if let id = selected ?? list.first?.id, store.task(id) != nil {
                    ThreadView(taskId: id, openTask: $openTask).id(id)
                } else {
                    Text("Выбери разговор слева").foregroundStyle(Palette.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    /// isSel — считается один раз в body: threads фильтрует и сортирует все задачи, звать его на каждую строку — N² работы.
    private func row(_ t: TaskItem, isSel: Bool) -> some View {
        let unread = store.isUnread(t)
        let last = store.lastActivity(t.id)
        let preview: String = t.status == .waiting ? t.waitText : (last.map { ($0.role == "me" ? "я: " : "") + $0.text } ?? t.waitText)
        return HStack(alignment: .top, spacing: 10) {
            ThreadAvatar(task: t)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(t.linear?.identifier ?? t.request?.kindTitle ?? "#\(t.id)")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.faint).lineLimit(1)
                    Spacer()
                    Text(Self.rel.localizedString(for: lastTs(t), relativeTo: Date())).font(.system(size: 11)).foregroundStyle(Palette.faint)
                }
                Text(t.linear != nil ? String(t.title.dropFirst((t.linear?.identifier.count ?? 0) + 1)) : (t.request?.summary ?? t.title))
                    .font(.system(size: 13, weight: unread ? .semibold : .regular)).lineLimit(1)
                HStack(spacing: 6) {
                    if t.status == .waiting {
                        Text(reason(t)).font(.system(size: 10, weight: .bold)).foregroundStyle(.black)
                            .padding(.horizontal, 5).padding(.vertical, 1).background(Palette.waiting, in: Capsule())
                    } else if t.status == .running {
                        Text("работает").font(.system(size: 10, weight: .bold)).foregroundStyle(Palette.running)
                    }
                    Text(preview.replacingOccurrences(of: "\n", with: " ")).font(.system(size: 12)).foregroundStyle(Palette.muted).lineLimit(2)
                }
            }
            if unread { Circle().fill(Palette.running).frame(width: 8, height: 8).padding(.top, 4) }
        }
        .padding(10)
        .background(isSel ? Color(hex: 0x262A30) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }

    private func reason(_ t: TaskItem) -> String {
        switch t.waitReason {
        case .question: return "вопрос"
        case .dispute: return "спор"
        case .acceptance: return "приёмка"
        case .error: return "упало"
        case .stopped: return "пауза"
        case .external: return t.request?.kind == "review-pr" ? "ревью" : (t.request?.kind == "analysis" ? "анализ" : "вопрос")
        case nil: return "ждёт"
        }
    }
}

/// Аватарка разговора: агент текущего этапа, запрос из Slack или задача Linear.
struct ThreadAvatar: View {
    @Environment(AppStore.self) var store
    let task: TaskItem
    var size: CGFloat = 36

    var body: some View {
        let ring: Color? = task.status == .waiting ? Palette.waiting : (task.status == .running && !task.isExternal ? Palette.running : nil)
        if task.isExternal, let r = task.request {
            ZStack {
                Circle().fill(Color(hex: 0x2A2418))
                Image(systemName: r.kind == "review-pr" ? "arrow.triangle.pull" : (r.kind == "analysis" ? "doc.text.magnifyingglass" : "questionmark.bubble"))
                    .font(.system(size: size * 0.4)).foregroundStyle(Palette.waiting)
            }.frame(width: size, height: size).overlay(Circle().stroke(ring ?? .clear, lineWidth: 2).padding(-2))
        } else if task.status == .idle {
            ZStack {
                Circle().fill(Color(hex: 0x23253A))
                Text(task.linear?.teamKey ?? "·").font(.system(size: size * 0.3, weight: .bold)).foregroundStyle(Color(hex: 0x8B93F8))
            }.frame(width: size, height: size)
        } else {
            let role = store.template(task.templateId).flatMap { tpl in
                task.currentStage < tpl.stages.count ? tpl.stages[task.currentStage].role : "scribe"
            } ?? "scribe"
            Avatar(seed: "pult-\(role)", size: size, ring: ring)
        }
    }
}

/// Переписка одной задачи во «Входящих».
struct ThreadView: View {
    @Environment(AppStore.self) var store
    let taskId: Int
    @Binding var openTask: Int?
    var body: some View {
        if let t = store.task(taskId) {
            let roles = store.roles(for: t)
            let loaded = store.feedIfLoaded(t.id)   // нет в памяти — дочитывается в фоне (.task ниже), а не в body
            let items = (loaded ?? []).filter { $0.kind != .tool }
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        ThreadAvatar(task: t, size: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            Text("\(store.project(t.projectId)?.name ?? "") · #\(t.id) · \(t.status.title.lowercased())")
                                .font(.system(size: 11)).foregroundStyle(Palette.muted)
                        }
                        Spacer()
                        Button("Открыть задачу") { openTask = t.id }
                    }.padding(.horizontal, 20).frame(height: 52)
                    Divider().overlay(Palette.border)
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                if loaded == nil {
                                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                                } else if items.isEmpty {
                                    Text("В деле пока пусто. Напиши модели — она увидит всё, что есть по задаче.")
                                        .font(.system(size: 12)).foregroundStyle(Palette.faint)
                                }
                                ForEach(items) { e in FeedRow(event: e, roles: roles).equatable().id(e.id) }
                                if store.streamBox(AppStore.tkey(t.id, "")).active {
                                    InboxStreamPreview(box: store.streamBox(AppStore.tkey(t.id, ""))).id("stream")
                                }
                                Color.clear.frame(height: 1).id("bottom")
                            }.padding(20)
                        }
                        .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                        .onChange(of: items.count) { old, _ in
                            if old == 0 { proxy.scrollTo("bottom", anchor: .bottom) } else { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
                        }
                        .task(id: taskId) { await store.preloadFeeds([taskId]) }
                    }
                    Divider().overlay(Palette.border)
                    InboxComposer(task: t)
                }
                Divider().overlay(Palette.border)
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if t.status == .waiting && t.waitReason != .external { waitBox(t) }
                        TaskSourcePanel(task: t, compact: true).id(t.id)
                        if !t.summary.isEmpty {
                            SectionTitle(text: "Итог")
                            Text(t.summary).font(.system(size: 12)).textSelection(.enabled)
                        }
                    }.padding(16)
                }.frame(width: 300)
            }
            .onAppear { store.markSeen(t.id) }
            .onChange(of: items.count) { _, _ in store.markSeen(t.id) }
        }
    }

    private func waitBox(_ t: TaskItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(text: "Ждёт тебя")
            Text(t.waitText).font(.system(size: 12)).foregroundStyle(Palette.waiting).textSelection(.enabled)
            HStack {
                if t.waitReason == .acceptance {
                    Button("Принять работу") { store.accept(t.id) }.buttonStyle(.borderedProminent).tint(Palette.waiting).controlSize(.small)
                }
                if t.waitReason == .stopped || t.waitReason == .error {
                    Button("Продолжить") { store.resume(t.id) }.controlSize(.small)
                }
            }
        }
        .padding(12).background(Color(hex: 0x221E17), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0x5A4520)))
    }
}

/// Поле ответа во входящих со своим черновиком: нажатие клавиши перерисовывает только его, а не ленту и правую колонку.
private struct InboxComposer: View {
    @Environment(AppStore.self) var store
    let task: TaskItem
    @State private var message = ""
    @State private var engine: Engine = .claude
    @State private var model = ""

    var body: some View {
        let t = task
        let answering = t.status == .waiting && [.question, .dispute, .stopped, .error].contains(t.waitReason)
        HStack(alignment: .bottom, spacing: 8) {
            TextField(answering ? "Ответ агентам — флоу продолжится…" : "Сообщение модели — она видит всё дело…", text: $message, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...6)
                .padding(10).background(Palette.card, in: RoundedRectangle(cornerRadius: 10))
                .onSubmit { send(t, answering) }
            if !answering {
                Picker("", selection: $engine) { ForEach(Engine.allCases) { Text($0.title).tag($0) } }
                    .labelsHidden().frame(width: 110)
                    .onChange(of: engine) { _, e in model = e.defaultModel }
                ModelPicker(engine: engine, model: $model).frame(width: 140)
            }
            Button(answering ? "Ответить" : "Отправить") { send(t, answering) }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.padding(14)
    }

    private func send(_ t: TaskItem, _ answering: Bool) {
        let m = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty else { return }
        if answering { store.answer(t.id, text: m) } else { store.chat(t.id, text: m, engine: engine, model: model) }
        message = ""
    }
}

/// Хвост идущего ответа во входящих — читает текст стрима сам, чтобы список не перерисовывался на каждый кусок.
struct InboxStreamPreview: View {
    let box: StreamBox
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Avatar(seed: "pult-\(box.role)", size: 32, ring: Palette.running)
            Text(String(box.text.suffix(2000))).font(.system(size: 13)).foregroundStyle(Color(hex: 0xD6DAE0))
        }
    }
}
