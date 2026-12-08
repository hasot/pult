import SwiftUI
import AppKit

/// Откуда задача (Linear / запрос из Slack), запуск агентов и моя пометка — в боковой панели задачи и во «Входящих».
struct TaskSourcePanel: View {
    @EnvironmentObject var store: AppStore
    let task: TaskItem
    var compact = false
    @State private var templateId = ""
    @State private var brief = ""
    @State private var editing = false
    @State private var showDescription = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let l = task.linear { linearBlock(l) }
            if let r = task.request { requestBlock(r) }
            if task.status == .idle || task.status == .backlog || task.isExternal { launchBlock }
            if task.request == nil { briefBlock }
        }
        .onAppear { templateId = task.templateId; brief = task.body }
        .onChange(of: task.id) { _, _ in templateId = task.templateId; brief = task.body }
    }

    /// Единственное, что в задаче моё: задание агентам (в Linear не уходит).
    private var briefBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionTitle(text: task.linear == nil ? "Задание агентам" : "Задание агентам — только в Пульте")
                Spacer()
                Button(editing ? "Сохранить" : "Изменить") {
                    if editing { store.update(task.id) { $0.body = brief.trimmingCharacters(in: .whitespacesAndNewlines) } }
                    else { brief = task.body }
                    editing.toggle()
                }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Palette.running)
            }
            if editing {
                TextEditor(text: $brief).font(.system(size: 12)).frame(minHeight: 90)
                    .scrollContentBackground(.hidden).padding(6).background(Palette.card, in: RoundedRectangle(cornerRadius: 8))
                Text("Агенты увидят на следующем этапе.").font(.system(size: 11)).foregroundStyle(Palette.faint)
            } else {
                Text(task.body.isEmpty ? (task.linear == nil ? "—" : "нет — агенты работают по задаче из Linear") : task.body)
                    .font(.system(size: 12)).foregroundStyle(task.body.isEmpty ? Palette.faint : Palette.text).textSelection(.enabled)
            }
        }
    }

    private func linearBlock(_ l: LinearRef) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                SectionTitle(text: "Linear · только чтение")
                Spacer()
                Button("Открыть в Linear") { open(l.url) }.controlSize(.small)
            }
            HStack(spacing: 6) {
                PriorityIcon(priority: l.priority)
                Text(l.identifier).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.muted)
                Chip(text: l.stateName, fg: Color(linearHex: l.stateColor))
                if !l.cycle.isEmpty { Chip(text: l.cycle) }
                if let e = l.estimate, e > 0 { Chip(text: "оценка \(Int(e))") }
            }
            if !l.projectName.isEmpty || !l.assigned {
                Text([l.projectName, l.assigned ? "" : "больше не назначена на тебя"].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(Palette.faint)
            }
            Text(String(task.title.dropFirst(l.identifier.count + 1))).font(.system(size: 13, weight: .semibold)).textSelection(.enabled)
            if !l.labels.isEmpty {
                FlowRow(spacing: 4) {
                    ForEach(l.labels, id: \.name) { lb in
                        HStack(spacing: 4) { Circle().fill(Color(linearHex: lb.color)).frame(width: 6, height: 6); Text(lb.name) }
                            .font(.system(size: 10)).padding(.horizontal, 6).padding(.vertical, 2)
                            .overlay(Capsule().stroke(Palette.border)).foregroundStyle(Palette.muted)
                    }
                }
            }
            if !l.description.isEmpty {
                MarkdownText(text: showDescription || l.description.count <= 400 ? l.description : String(l.description.prefix(400)) + "…", size: 12)
                if l.description.count > 400 {
                    Button(showDescription ? "Свернуть" : "Всё описание") { showDescription.toggle() }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Palette.running)
                }
            }
        }
        .padding(12).background(Color(hex: 0x1B1D2B), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0x2E3150)))
    }

    private func requestBlock(_ r: RequestRef) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(text: "Запрос ко мне · \(r.kindTitle)")
            Text(r.summary).font(.system(size: 12)).textSelection(.enabled)
            Text("\(r.author) · \(r.where_) · \(r.createdAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.system(size: 11)).foregroundStyle(Palette.faint)
            if let v = r.verdict {
                Text(v == "approved" ? "Ревью: автоапрув ✅" : "Ревью готово, автоапрува нет")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(v == "approved" ? Palette.done : Palette.waiting)
            }
            if let st = r.prState { Text("PR: \(st == "OPEN" ? "открыт" : st == "MERGED" ? "смёржен" : "закрыт")").font(.system(size: 11)).foregroundStyle(Palette.muted) }
            HStack {
                if !r.slackUrl.isEmpty { Button("Тред в Slack") { open(r.slackUrl) }.controlSize(.small) }
                if let u = r.prUrl { Button("PR") { open(u) }.controlSize(.small) }
            }
            if task.status != .done {
                Button("Разобрано") { store.resolve(task.id) }.buttonStyle(.borderedProminent).tint(Palette.done).controlSize(.small)
            }
        }
        .padding(12).background(Color(hex: 0x221E17), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0x5A4520)))
    }

    private var launchBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(text: task.isExternal ? "Сделать агентами Пульта" : "Запустить агентов")
            Picker("Флоу", selection: $templateId) {
                ForEach(store.templates) { t in Text(t.name).tag(t.id) }
            }.labelsHidden()
            Text("Своё worktree и ветка; описание — вход для первого этапа. В Linear и Slack ничего не уходит.")
                .font(.system(size: 11)).foregroundStyle(Palette.faint)
            Button("Запустить агентов") { store.launch(task.id, templateId: templateId) }
                .buttonStyle(.borderedProminent).controlSize(.small)
        }
    }

    private func open(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}
