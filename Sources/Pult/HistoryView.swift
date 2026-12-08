import SwiftUI

/// «История»: все задачи-разработки — что было, чем кончилось, по дням. Клик — дело задачи.
struct HistoryView: View {
    @Environment(AppStore.self) var store
    @Binding var openTask: Int?
    @State private var query = ""
    @State private var projectId: UUID?
    @State private var withRequests = false
    private static let day: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "ru"); f.dateFormat = "d MMMM, EEEE"; return f }()
    private static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()

    private var items: [TaskItem] {
        store.tasks.filter { t in
            (withRequests || !t.isExternal)
                && t.status != .backlog
                && (projectId == nil || t.projectId == projectId)
                && (query.isEmpty || [t.title, t.summary, t.body, t.branch].contains { $0.localizedCaseInsensitiveContains(query) })
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        let list = items
        let groups = Dictionary(grouping: list) { Calendar.current.startOfDay(for: $0.updatedAt) }.sorted { $0.key > $1.key }
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("История").font(.system(size: 17, weight: .semibold))
                Text("\(list.count) задач · \(list.filter { $0.status == .done }.count) завершено").font(.system(size: 12)).foregroundStyle(Palette.muted)
                Spacer()
                Toggle("Запросы из Slack", isOn: $withRequests).toggleStyle(.checkbox).font(.system(size: 12))
                Picker("", selection: $projectId) {
                    Text("Все проекты").tag(UUID?.none)
                    ForEach(store.projects) { p in Text(p.name).tag(Optional(p.id)) }
                }.labelsHidden().frame(width: 200)
                TextField("Поиск по названию, итогу, ветке", text: $query).textFieldStyle(.roundedBorder).frame(width: 280)
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if list.isEmpty {
                        Text("Пока пусто — начни разработку на доске проекта.").font(.system(size: 13)).foregroundStyle(Palette.muted).padding(30)
                    }
                    ForEach(groups, id: \.key) { day, tasks in
                        SectionTitle(text: Self.day.string(from: day)).padding(.top, 10)
                        ForEach(tasks) { t in row(t).onTapGesture { openTask = t.id } }
                    }
                }.padding(.horizontal, 24).padding(.vertical, 12)
            }
        }
    }

    private func row(_ t: TaskItem) -> some View {
        let p = store.project(t.projectId)
        let tpl = store.template(t.templateId)
        return HStack(alignment: .top, spacing: 12) {
            ThreadAvatar(task: t, size: 30)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(t.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Chip(text: t.status.title.lowercased(), fg: Palette.status(t.status))
                    if !t.isExternal { Chip(text: tpl?.name ?? t.templateId) }
                }
                Text(t.summary.isEmpty ? (t.waitText.isEmpty ? "итога пока нет" : t.waitText) : t.summary)
                    .font(.system(size: 12)).foregroundStyle(t.summary.isEmpty ? Palette.faint : Palette.muted).lineLimit(2)
                HStack(spacing: 10) {
                    Text(p?.name ?? "")
                    if !t.branch.isEmpty { Text(t.branch).font(.system(size: 11, design: .monospaced)) }
                    if !t.decisions.isEmpty { Text("решений \(t.decisions.count)") }
                    if let n = store.stats.replies[t.id] { Text("\(n) реплик") }   // из фоновой сводки, без чтения ленты
                }.font(.system(size: 11)).foregroundStyle(Palette.faint)
            }
            Spacer()
            Text(Self.time.string(from: t.updatedAt)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.faint)
        }
        .padding(12).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0x262A30)))
        .contentShape(Rectangle())
    }
}
