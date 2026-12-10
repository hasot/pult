import SwiftUI

/// Страница задачи как в Jira: описание и общая лента «Активность» — переписка всех чатов, ответы агентов,
/// оценки из обсуждений, комментарии и история (этапы, PR, системные отметки), у каждой записи — кто и в каком чате.
struct TaskActivityPage: View {
    @Environment(AppStore.self) var store
    let task: TaskItem
    let template: FlowTemplate
    let roles: [String: AgentRole]
    /// Открыть запись в её чате: id вкладки ("" — основной).
    let openChat: (String) -> Void

    enum Filter: String, CaseIterable { case all = "Все", comments = "Комментарии", chats = "Переписка", history = "История" }
    @State private var filter: Filter = .all
    @State private var expanded: Set<UUID> = []
    @State private var replyTo: UUID?

    var body: some View {
        let t = task
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                titleBlock(t)
                SectionTitle(text: "Описание").padding(.top, 6)
                description(t)
                HStack(spacing: 10) {
                    SectionTitle(text: "Активность")
                    Picker("", selection: $filter) { ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                    Spacer()
                }.padding(.top, 14)
                commentBox(t)
                let list = entries(t)
                if list.isEmpty {
                    Text(filter == .comments ? "Комментариев пока нет" : "Пока пусто").font(.system(size: 12)).foregroundStyle(Palette.faint).padding(.top, 8)
                }
                ForEach(list) { e in entry(e, t) }
            }
            .padding(.horizontal, 32).padding(.vertical, 24)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: шапка и описание

    private func titleBlock(_ t: TaskItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(t.status.title).font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .foregroundStyle(statusColor(t.status)).background(statusColor(t.status).opacity(0.14), in: Capsule())
                Text("\(store.project(t.projectId)?.name ?? "") · #\(t.id)").font(.system(size: 12)).foregroundStyle(Palette.muted)
                if let l = t.linear { Text(l.identifier).font(.system(size: 12, design: .monospaced)).foregroundStyle(Color(hex: 0x8B93F8)) }
                TaskBadges(task: t).fixedSize()
            }
            Text(t.title).font(.system(size: 22, weight: .semibold)).textSelection(.enabled)
        }
    }

    @ViewBuilder private func description(_ t: TaskItem) -> some View {
        let text = t.linear.map { AppStore.linearBody($0) + (t.body.isEmpty ? "" : "\n\n**Задание агентам:** " + t.body) } ?? t.body
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("Описания нет").font(.system(size: 13)).foregroundStyle(Palette.faint)
        } else {
            MarkdownText(text: text.count > 8000 ? String(text.prefix(8000)) + "…" : text)
        }
    }

    // MARK: комментарий

    private func commentBox(_ t: TaskItem) -> some View {
        CommentBox(placeholder: runningCouncil(t) ? "Комментарий — участники обсуждения получат его в следующем раунде и ответят"
                                                  : "Комментарий к задаче — агенты увидят его в деле задачи; ответить конкретному агенту — «Ответить» у его сообщения") {
            store.addComment(t.id, $0)
        }
    }

    private func runningCouncil(_ t: TaskItem) -> Bool {
        (t.threads ?? []).contains { $0.council == true && store.councils[AppStore.tkey(t.id, $0.id)] != nil }
    }

    /// Ответ на запись: в обсуждение — комментарием (учтут в раунде или начнут новый круг), в обычный чат — сообщением модели.
    private func sendReply(_ e: FeedEvent, _ t: TaskItem, _ reply: String) {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let th = e.thread ?? ""
        let chat = t.threads?.first { $0.id == th }
        let quote = "Комментарий к ответу «\(FeedRow.author(e, roles))» (\(time(e.ts))): «\(String(AppStore.cleanAgentText(e.text).prefix(300)))…»\n\n" + text
        if chat?.council == true {
            store.addComment(t.id, "К ответу «\(FeedRow.author(e, roles))»: " + text, thread: th)
        } else if th.isEmpty && !template.stages.isEmpty {
            store.addComment(t.id, quote)   // флоу идёт по этапам — агенты увидят в деле задачи
        } else {
            let engine = chat.flatMap { Engine(rawValue: $0.engine) }
                ?? t.stageModels?["chat"].flatMap { Engine(rawValue: String($0.split(separator: ":").first ?? "")) } ?? .claude
            let model = chat?.model ?? t.stageModels?["chat"].map { $0.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? "" } ?? ""
            store.chat(t.id, text: quote, engine: engine, model: model, thread: th, display: "↪ \(FeedRow.author(e, roles)): " + text)
        }
        replyTo = nil
    }

    // MARK: лента

    private enum Category { case comment, chat, history }

    private func category(_ e: FeedEvent) -> Category {
        switch e.kind {
        case .comment: .comment
        case .human, .agent, .chat, .question, .verdict: .chat
        default: .history
        }
    }

    private func entries(_ t: TaskItem) -> [FeedEvent] {
        store.feed(t.id).filter { e in
            guard e.kind != .tool else { return false }
            switch filter {
            case .all: return true
            case .comments: return category(e) == .comment
            case .chats: return category(e) == .chat
            case .history: return category(e) == .history
            }
        }.reversed()
    }

    private func chatName(_ e: FeedEvent, _ t: TaskItem) -> String {
        guard let th = e.thread else { return template.stages.isEmpty ? (t.mainTitle ?? "Чат 1") : (e.stageId.isEmpty ? "Флоу" : stageName(e.stageId)) }
        return t.threads?.first { $0.id == th }?.title ?? th
    }

    private func stageName(_ id: String) -> String { template.stages.first { $0.id == id }.map { "Этап «\($0.name)»" } ?? "Флоу" }

    @ViewBuilder private func entry(_ e: FeedEvent, _ t: TaskItem) -> some View {
        switch category(e) {
        case .history:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: e.kind == .error ? "exclamationmark.triangle" : (e.kind == .stage ? "flag" : "clock.arrow.circlepath"))
                    .font(.system(size: 10)).foregroundStyle(e.kind == .error ? Palette.danger : Palette.faint).frame(width: 26)
                Text(e.text).font(.system(size: 12)).foregroundStyle(e.kind == .error ? Palette.danger : Palette.muted)
                    .lineLimit(3).textSelection(.enabled)
                Spacer(minLength: 8)
                Text(time(e.ts)).font(.system(size: 10)).foregroundStyle(Palette.faint)
            }.padding(.vertical, 2)
        case .comment, .chat:
            let open = expanded.contains(e.id)
            let text = AppStore.cleanAgentText(e.text)
            let long = text.count > 600 || text.filter { $0 == "\n" }.count > 8
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Avatar(seed: avatarSeed(e), size: 26)
                    Text(FeedRow.author(e, roles)).font(.system(size: 13, weight: .semibold))
                    if e.kind == .comment {
                        Text("комментарий").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.waiting)
                            .padding(.horizontal, 6).padding(.vertical, 1).background(Palette.waiting.opacity(0.12), in: Capsule())
                    } else {
                        Text("в «\(chatName(e, t))»").font(.system(size: 11)).foregroundStyle(Palette.muted)
                    }
                    if e.round > 0 { Text("раунд \(e.round)").font(.system(size: 11)).foregroundStyle(Palette.faint) }
                    if let eng = Engine(rawValue: e.engine), e.kind != .human, e.kind != .comment {
                        EngineBadge(engine: eng, label: e.model.isEmpty ? eng.rawValue : ModelCatalog.label(eng, e.model))
                    }
                    Spacer(minLength: 8)
                    Text(time(e.ts)).font(.system(size: 10)).foregroundStyle(Palette.faint)
                    if e.kind != .comment {
                        Button { openChat(e.thread ?? "") } label: {
                            Image(systemName: "arrow.up.right.square").font(.system(size: 11))
                        }.buttonStyle(.plain).foregroundStyle(Palette.muted).help("Открыть в чате")
                    }
                }
                Group {
                    if open || !long {
                        MarkdownText(text: text.count > 12000 ? String(text.prefix(12000)) + "…" : text)
                    } else {
                        Text(text).font(.system(size: 13)).foregroundStyle(Palette.text).lineLimit(6)
                    }
                }.padding(.leading, 34)
                HStack(spacing: 14) {
                    if long {
                        Button(open ? "Свернуть" : "Показать полностью") {
                            if open { expanded.remove(e.id) } else { expanded.insert(e.id) }
                        }
                    }
                    if e.kind != .comment && e.kind != .human {
                        Button(replyTo == e.id ? "Отмена" : "Ответить") { replyTo = replyTo == e.id ? nil : e.id }
                    }
                }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Palette.running).padding(.leading, 34)
                if replyTo == e.id {
                    ReplyBox(placeholder: t.threads?.first(where: { $0.id == e.thread })?.council == true
                             ? "Комментарий в обсуждение — все участники учтут и ответят"
                             : "Ответ — уйдёт в «\(chatName(e, t))», модель ответит там") { sendReply(e, t, $0) }
                        .padding(.leading, 34)
                }
            }
            .padding(12)
            .background(e.kind == .comment ? Color(hex: 0x221E17) : Palette.card.opacity(e.kind == .human ? 0.5 : 1), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border))
        }
    }

    private func avatarSeed(_ e: FeedEvent) -> String {
        if e.kind == .human || e.kind == .comment { return "pult-me" }
        return e.role.hasPrefix("council") && e.role != "council-summary" ? "pult-council-\(e.engine)" : "pult-\(e.role)"
    }

    private static let df: DateFormatter = { let d = DateFormatter(); d.locale = Locale(identifier: "ru"); d.dateFormat = "d MMM, HH:mm"; return d }()
    private func time(_ d: Date) -> String { Self.df.string(from: d) }

    private func statusColor(_ s: TaskStatus) -> Color {
        switch s {
        case .running: Palette.running
        case .waiting, .stuck: Palette.waiting
        case .done: Palette.done
        default: Palette.muted
        }
    }
}

/// Поле комментария со своим текстом: нажатие клавиши перерисовывает только его, не всю ленту «Активность».
private struct CommentBox: View {
    let placeholder: String
    let send: (String) -> Void
    @State private var comment = ""

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Avatar(seed: "pult-me", size: 26)
            TextField(placeholder, text: $comment, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...8)
                .padding(10).background(Palette.card, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border))
                .onSubmit { submit() }
            Button("Комментировать") { submit() }
                .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func submit() {
        guard !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        send(comment)
        comment = ""
    }
}

/// Ответ на запись ленты — тоже со своим текстом.
private struct ReplyBox: View {
    let placeholder: String
    let send: (String) -> Void
    @State private var reply = ""

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(placeholder, text: $reply, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...6)
                .padding(8).background(Palette.bg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.border))
                .onSubmit { send(reply) }
            Button("Отправить") { send(reply) }.disabled(reply.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }
}
