import SwiftUI

/// «Рабочее место» — с чего начинается Пульт: что у меня есть (проекты, агенты, флоу, навыки, MCP),
/// что идёт прямо сейчас (ждут меня, работают, открытые чаты) и сколько тратят модели. Только реальные данные.
struct HomeView: View {
    @Environment(AppStore.self) var store
    @Environment(ExtensionsModel.self) var ext
    @Binding var screen: Screen
    @Binding var openTask: Int?
    @State private var newChatFor: UUID?
    private static let rel: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.locale = Locale(identifier: "ru"); f.unitsStyle = .short; return f }()

    var body: some View {
        let mine = store.tasks.filter { !$0.isExternal }
        let waiting = mine.filter { $0.status == .waiting }
        let running = mine.filter { $0.status == .running || $0.status == .queue }
        let open = mine.filter { $0.status == .idle }.sorted { lastTouch($0) > lastTouch($1) }
        let requests = store.tasks.filter { $0.isExternal && $0.status == .waiting }
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Text("Рабочее место").font(.system(size: 22, weight: .semibold))
                    Spacer()
                    Menu {
                        Button("Без проекта · в «Загрузках»") { newChatFor = NewTaskSheet.looseTag }
                        Divider()
                        ForEach(store.projects.filter { $0.path != AppStore.loosePath }) { p in Button(p.name) { newChatFor = p.id } }
                    } label: {
                        Label("Новый чат", systemImage: "plus").font(.system(size: 13, weight: .semibold))
                    }.menuStyle(.borderedButton).fixedSize()
                }

                // что у меня есть
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle(text: "Что у меня есть")
                    HStack(spacing: 10) {
                        tile("\(store.projects.count)", "проектов", "\(store.projects.filter { !$0.linearTeams.isEmpty }.count) связаны с Linear", .all)
                        tile("\(roleCount)", "ролей харнеса", "+ \(ext.allComponents.filter { $0.kind == "agent" }.count) агентов в Claude Code", .agents)
                        tile("\(store.templates.filter { !$0.stages.isEmpty }.count)", "флоу", store.templates.filter { !$0.stages.isEmpty }.map(\.name).prefix(3).joined(separator: ", "), .templates)
                        tile(ext.plugins.isEmpty ? "…" : "\(ext.allComponents.filter { $0.kind == "skill" }.count)", "скилов", "\(ext.allComponents.filter { $0.kind == "command" }.count) команд · \(ext.plugins.filter(\.enabled).count) плагинов", .extensions)
                        tile(ext.plugins.isEmpty ? "…" : "\(ext.mcp.count)", "MCP-серверов", "\(ext.hooks.count) хуков", .extensions)
                        tile(ext.totalAlwaysOn > 0 ? "~\(ext.totalAlwaysOn / 1000)k" : "…", "токенов", "плагины в каждой сессии", .extensions)
                    }
                }

                if !requests.isEmpty {
                    Button { screen = .requests; openTask = nil } label: {
                        HStack {
                            Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(Palette.waiting)
                            Text("Запросы ко мне: \(requests.count) ждут — ревью и анализы от людей").font(.system(size: 13, weight: .medium))
                            Spacer()
                            Text("открыть →").font(.system(size: 12)).foregroundStyle(Palette.muted)
                        }
                        .padding(12).background(Color(hex: 0x221E17), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0x5A4520)))
                    }.buttonStyle(.plain)
                }

                // что идёт сейчас
                HStack(alignment: .top, spacing: 16) {
                    column("Ждут меня", waiting, Palette.waiting, empty: "никто не ждёт")
                    column("Работают агенты", running, Palette.running, empty: "агенты не запущены")
                    column("Открытые чаты", Array(open.prefix(8)), Palette.muted, empty: "«Новый чат» или «+» у проекта")
                }

                RatingSection(open: { screen = .rating })
                usage
            }.padding(24)
        }
        .task { store.refreshStats(); if ext.plugins.isEmpty { await ext.load(projects: store.projects) } }
        .sheet(item: Binding(get: { newChatFor.map { IdBox(id: $0) } }, set: { newChatFor = $0?.id })) { b in
            NewTaskSheet(defaultProject: b.id, onCreated: { openTask = $0 })
        }
    }

    private var roleCount: Int { Catalog.roles(projectPath: nil).count }

    private func lastTouch(_ t: TaskItem) -> Date { store.lastActivity(t.id)?.ts ?? t.updatedAt }

    private func tile(_ value: String, _ label: String, _ sub: String, _ target: Screen) -> some View {
        Button { screen = target; openTask = nil } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(value).font(.system(size: 22, weight: .semibold, design: .rounded))
                    Text(label).font(.system(size: 12)).foregroundStyle(Palette.muted)
                }
                Text(sub).font(.system(size: 11)).foregroundStyle(Palette.faint).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0x262A30)))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func column(_ title: String, _ list: [TaskItem], _ color: Color, empty: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(list.count)").font(.system(size: 12)).foregroundStyle(Palette.faint)
            }
            if list.isEmpty { Text(empty).font(.system(size: 12)).foregroundStyle(Palette.faint).padding(.vertical, 8) }
            ForEach(list) { t in row(t, color) }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func row(_ t: TaskItem, _ color: Color) -> some View {
        let live = store.agents(for: t.id)
        let tpl = store.template(t.templateId)
        let stage = tpl.flatMap { t.currentStage < $0.stages.count ? $0.stages[t.currentStage].name : nil }
        return Button { openTask = t.id; store.markSeen(t.id) } label: {
            HStack(alignment: .top, spacing: 10) {
                ThreadAvatar(task: t, size: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(t.title).font(.system(size: 13, weight: .medium)).lineLimit(2)
                    Text("\(store.project(t.projectId)?.name ?? "") · \(tpl?.stages.isEmpty ?? true ? "чат" : (stage ?? tpl?.name ?? ""))")
                        .font(.system(size: 11)).foregroundStyle(Palette.faint)
                    if t.status == .waiting { Text(t.waitText).font(.system(size: 11)).foregroundStyle(Palette.waiting).lineLimit(2) }
                    if !live.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(live) { a in EngineBadge(engine: a.engine, label: "\(a.roleName.lowercased()) · \(a.model)") }
                            CPUText(pids: live.map(\.pid))
                        }
                    } else if t.status == .idle {
                        Text(Self.rel.localizedString(for: lastTouch(t), relativeTo: Date())).font(.system(size: 11)).foregroundStyle(Palette.faint)
                    }
                }
                Spacer(minLength: 0)
                if store.isUnread(t) { Circle().fill(Palette.running).frame(width: 7, height: 7) }
            }
            .padding(10).background(Palette.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    /// Расход за 7 дней — по данным самих движков (ACP usage), по движку и модели.
    private var usage: some View {
        let rows = store.stats.usage7d   // считается в фоне (Stats.swift), а не чтением всех лент здесь
        let byModel = Dictionary(grouping: rows) { (r: AppStore.UsageRow) -> String in
            let name = Engine(rawValue: r.engine).map { ModelCatalog.label($0, r.model) } ?? r.model
            return "\(r.engine) · \(name)"
        }
            .map { (k, v) in (k, v.reduce(0) { $0 + $1.turns }, v.reduce(TurnUsage()) { $0 + $1.usage }) }
            .sorted { $0.2.total > $1.2.total }
        return VStack(alignment: .leading, spacing: 8) {
            SectionTitle(text: "Расход моделей за 7 дней")
            if byModel.isEmpty {
                Text("Пока нет данных: расход пишется с каждого нового хода агента или чата (движки сообщают токены и стоимость).")
                    .font(.system(size: 12)).foregroundStyle(Palette.faint)
            }
            ForEach(byModel, id: \.0) { m in
                HStack(spacing: 14) {
                    Text(m.0).font(.system(size: 13, weight: .medium)).frame(width: 260, alignment: .leading)
                    Text("\(m.1) ходов").frame(width: 90, alignment: .leading)
                    Text(fmt(m.2.total) + " ток.").frame(width: 120, alignment: .leading)
                    Text("вход \(fmt(m.2.input)) · выход \(fmt(m.2.output)) · кэш \(fmt(m.2.cacheRead + m.2.cacheWrite))").foregroundStyle(Palette.muted)
                    Spacer()
                    if let c = m.2.costUsd { Text(String(format: "$%.2f", c)).foregroundStyle(Palette.muted) }
                    Text(String(format: "%.0f мин", m.2.seconds / 60)).foregroundStyle(Palette.faint)
                }.font(.system(size: 12))
                .padding(10).background(Palette.panel, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

func fmt(_ n: Int) -> String {
    n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1e6) : (n >= 1000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)")
}

/// CPU агентов — отдельной вью: монитор обновляется каждые 3 с, и перерисовываться должна эта надпись, а не весь главный экран.
private struct CPUText: View {
    @Environment(ProcessMonitor.self) var monitor
    let pids: [Int32]
    var body: some View {
        Text(String(format: "CPU %.0f%%", monitor.totals(roots: pids).cpu)).font(.system(size: 10, design: .monospaced)).foregroundStyle(Palette.muted)
    }
}
