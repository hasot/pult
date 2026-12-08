import SwiftUI
import AppKit

/// «Запросы ко мне» — срочное от людей: ревью PR, ревью анализа, вопросы. Отдельно от моих чатов и досок.
struct RequestsView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var requests: RequestsSync
    @Binding var openTask: Int?
    @State private var showDone = false
    @AppStorage("pult.requests.autoRun") private var autoRun = true
    private static let rel: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.locale = Locale(identifier: "ru"); return f }()

    private let kinds: [(String, String, String)] = [
        ("review-pr", "Ревью PR", "arrow.triangle.pull"),
        ("analysis", "Ревью анализа", "doc.text.magnifyingglass"),
        ("question", "Вопросы ко мне", "questionmark.bubble"),
    ]

    private var items: [TaskItem] {
        let twoWeeks = Date().addingTimeInterval(-14 * 86400)
        return store.tasks.filter { t in
            guard let r = t.request else { return false }
            return showDone ? r.createdAt > twoWeeks : t.status != .done
        }.sorted { ($0.status == .waiting ? 0 : 1, $1.request!.createdAt) < ($1.status == .waiting ? 0 : 1, $0.request!.createdAt) }
    }

    var body: some View {
        let list = items
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Запросы ко мне").font(.system(size: 17, weight: .semibold))
                Text("\(list.filter { $0.status == .waiting }.count) ждут тебя · \(list.filter { $0.status == .running }.count) идут")
                    .font(.system(size: 12)).foregroundStyle(Palette.muted)
                Spacer()
                Toggle("Разбирать запросы автоматически (ревью PR, анализы, вопросы)", isOn: $autoRun).toggleStyle(.checkbox).font(.system(size: 12))
                    .help("Новый тег в Slack на анализ или вопрос сразу запускается чатом в Пульте: промпт слушателя, тред, задача Linear, твоя память по проекту")
                Toggle("Показать разобранные (2 недели)", isOn: $showDone).toggleStyle(.checkbox).font(.system(size: 12))
                Button("Обновить") { Task { await requests.sync() } }
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            HStack(alignment: .top, spacing: 16) {
                ForEach(kinds, id: \.0) { k in
                    let group = list.filter { $0.request?.kind == k.0 }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: k.2).foregroundStyle(Palette.waiting)
                            Text(k.1).font(.system(size: 13, weight: .semibold))
                            Spacer()
                            Text("\(group.count)").font(.system(size: 12)).foregroundStyle(Palette.faint)
                        }
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                ForEach(group) { t in card(t) }
                                if group.isEmpty {
                                    Text("пусто").font(.system(size: 12)).foregroundStyle(Palette.faint).padding(20)
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity)
                }
            }.padding(20)
            Text("Источник — слушатель запросов (\(RequestsSync.dir)): что поймал, вердикты ревью, состояние PR через gh. Ревью PR, анализы и вопросы разбирают агенты Пульта.")
                .font(.system(size: 11)).foregroundStyle(Palette.faint).padding(.horizontal, 24).padding(.bottom, 12)
        }
    }

    private func card(_ t: TaskItem) -> some View {
        let r = t.request!
        let (label, color): (String, Color) = {
            switch t.status {
            case .waiting: return ("ждёт тебя", Palette.waiting)
            case .running: return (t.isExternal ? "не взято" : "агенты Пульта", Palette.running)
            case .done: return (t.waitText.isEmpty ? "разобрано" : t.waitText.lowercased(), Palette.done)
            default: return (t.status.title.lowercased(), Palette.muted)
            }
        }()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(r.pr.map { "#\($0)" } ?? r.issue ?? "").font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
                Chip(text: label, fg: color)
                Spacer()
                Text(Self.rel.localizedString(for: r.createdAt, relativeTo: Date())).font(.system(size: 11)).foregroundStyle(Palette.faint)
            }
            Text(r.summary).font(.system(size: 13, weight: .medium)).lineLimit(4)
            Text("\(r.author) · \(r.where_)").font(.system(size: 11)).foregroundStyle(Palette.faint)
            if let pr = t.reviewPR {
                Text("PR #\(pr.number): \(pr.shortStatus)\(pr.state == "OPEN" ? pr.checksTitle.map { " · " + $0 } ?? "" : "")")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(pr.state == "OPEN" && pr.checksFail > 0 ? Palette.danger : pr.color)
            } else if let st = r.prState {
                Text("PR: \(st == "OPEN" ? "открыт" : st == "MERGED" ? "смёржен" : "закрыт")").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.muted)
            }
            if let v = r.verdict {
                Text(v == "approved" ? "ревью: автоапрув ✅" : "ревью: автоапрува нет").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(v == "approved" ? Palette.done : Palette.waiting)
            }
            HStack(spacing: 6) {
                if !r.slackUrl.isEmpty { Button("Slack") { open(r.slackUrl) }.controlSize(.small) }
                if let u = r.prUrl { Button("PR") { open(u) }.controlSize(.small) }
                Spacer()
                if t.status != .done {
                    Button("Разобрано") { store.resolve(t.id) }.controlSize(.small)
                }
            }
            if t.isExternal && t.status != .done {
                Button(r.kind == "review-pr" ? "Взять агентами Пульта" : "Разобрать в Пульте") {
                    store.runRequestAnalysis(t.id)   // ревью PR — /techreview с промптом слушателя
                    openTask = t.id
                }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Palette.running)
            }
        }
        .padding(12)
        .background(t.status == .waiting ? Color(hex: 0x221E17) : Palette.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(t.status == .waiting ? Color(hex: 0x5A4520) : Palette.border))
        .opacity(t.status == .done ? 0.7 : 1)
        .contentShape(Rectangle())
        .onTapGesture { openTask = t.id }
    }

    private func open(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }
}
