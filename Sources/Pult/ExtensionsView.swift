import SwiftUI
import AppKit

/// «Плагины и навыки»: всё, что подключено к агентам Claude Code и Codex, — видно и управляется отсюда.
struct ExtensionsView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var ext: ExtensionsModel
    @AppStorage("pult.extensions.tab") private var tab = "map"
    @State private var query = ""
    @State private var source = "все"
    @State private var expanded: Set<String> = []
    @State private var confirmRemove: PluginInfo?
    private static let rel: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.locale = Locale(identifier: "ru"); return f }()

    private let tabs: [(String, String)] = [("map", "Карта"), ("plugins", "Плагины"), ("markets", "Маркетплейсы"), ("skill", "Скилы"),
                                             ("agent", "Агенты"), ("command", "Команды"), ("mcp", "MCP"), ("hooks", "Хуки")]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Плагины и навыки").font(.system(size: 17, weight: .semibold))
                Text("Claude Code и Codex — то, что получает каждый агент").font(.system(size: 12)).foregroundStyle(Palette.muted)
                Spacer()
                if ext.loading { ProgressView().controlSize(.small) }
                Button("Обновить") { Task { await ext.load(projects: store.projects) } }
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            summary
            HStack {
                Picker("", selection: $tab) { ForEach(tabs, id: \.0) { Text($0.1).tag($0.0) } }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 640)
                Spacer()
                if tab != "map" { TextField("Поиск", text: $query).textFieldStyle(.roundedBorder).frame(width: 240) }
            }.padding(.horizontal, 24).padding(.vertical, 10)
            if let l = ext.log {
                HStack(alignment: .top) {
                    Text(l).font(.system(size: 11, design: .monospaced)).foregroundStyle(l.hasPrefix("✓") ? Palette.done : Palette.waiting).textSelection(.enabled)
                    Spacer()
                    Button("×") { ext.log = nil }.buttonStyle(.plain)
                }.padding(10).background(Palette.card, in: RoundedRectangle(cornerRadius: 8)).padding(.horizontal, 24)
            }
            if tab == "map" { ExtensionsMapView() } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    switch tab {
                    case "plugins": pluginsTab
                    case "markets": marketsTab
                    case "mcp": mcpTab
                    case "hooks": hooksTab
                    default: componentsTab(tab)
                    }
                }.padding(.horizontal, 24).padding(.vertical, 12)
            }
            }
        }
        .task { if ext.plugins.isEmpty { await ext.load(projects: store.projects) } }
        .alert("Удалить плагин?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } })) {
            Button("Удалить", role: .destructive) {
                if let p = confirmRemove { Task { await ext.run(p.key, ["plugin", "uninstall", p.id] + (p.scope == "user" ? [] : ["--scope", p.scope]), projects: store.projects) } }
            }
            Button("Отмена", role: .cancel) {}
        } message: { Text(confirmRemove.map { "\($0.id) будет удалён из Claude Code (\($0.scope)). Поставить обратно можно из каталога." } ?? "") }
    }

    // MARK: Сводка

    private var summary: some View {
        let on = ext.plugins.filter(\.enabled)
        let comps = ext.allComponents
        return HStack(spacing: 10) {
            stat("\(on.count) из \(ext.plugins.count)", "плагинов включено")
            stat("\(comps.filter { $0.kind == "skill" }.count)", "скилов")
            stat("\(comps.filter { $0.kind == "agent" }.count)", "агентов")
            stat("\(comps.filter { $0.kind == "command" }.count)", "команд")
            stat("\(ext.mcp.count)", "MCP-серверов")
            stat("\(ext.hooks.count)", "хуков")
            stat(ext.totalAlwaysOn > 0 ? "~\(ext.totalAlwaysOn / 1000).\((ext.totalAlwaysOn % 1000) / 100)k" : "…", "токенов плагинов в каждой сессии")
        }.padding(.horizontal, 24).padding(.top, 14)
    }

    private func stat(_ v: String, _ l: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(v).font(.system(size: 18, weight: .semibold, design: .rounded))
            Text(l).font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0x262A30)))
    }

    private func match(_ s: String...) -> Bool {
        query.isEmpty || s.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    // MARK: Плагины

    @ViewBuilder private var pluginsTab: some View {
        Text("Включение и выключение — для всех сессий Claude Code (и для агентов Пульта); действует с новой сессии. Делается через `claude plugin`.")
            .font(.system(size: 11)).foregroundStyle(Palette.faint)
        ForEach(ext.plugins.filter { match($0.id) || $0.components.contains { match($0.name) } }, id: \.key) { p in pluginRow(p) }
    }

    private func pluginRow(_ p: PluginInfo) -> some View {
        let busy = ext.busy.contains(p.key)
        let counts = Dictionary(grouping: p.components, by: \.kind).mapValues(\.count)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Toggle("", isOn: Binding(get: { p.enabled }, set: { v in Task { await ext.setEnabled(p, v, projects: store.projects) } }))
                    .toggleStyle(.switch).labelsHidden().disabled(busy || p.scope == "synced")
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(p.name).font(.system(size: 14, weight: .semibold))
                        Text(p.version.count > 12 ? String(p.version.prefix(8)) : p.version).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.faint)
                        Chip(text: p.marketplace)
                        if p.scope != "user" { Chip(text: p.scope == "local" ? "папка \((p.projectPath ?? "").replacingOccurrences(of: Paths.home, with: "~"))" : p.scope, fg: Palette.waiting) }
                    }
                    HStack(spacing: 8) {
                        if let n = counts["skill"] { Text("скилов \(n)") }
                        if let n = counts["agent"] { Text("агентов \(n)") }
                        if let n = counts["command"] { Text("команд \(n)") }
                        if !p.hookEvents.isEmpty { Text("хуки: \(p.hookEvents.joined(separator: ", "))") }
                        if !p.mcp.isEmpty { Text("MCP: \(p.mcp.joined(separator: ", "))") }
                        if let t = ext.alwaysOn[p.id] { Text("~\(t) ток. в каждой сессии").foregroundStyle(t > 2000 ? Palette.waiting : Palette.muted) }
                    }.font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(1)
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(expanded.contains(p.key) ? "Свернуть" : "Состав") {
                    if expanded.contains(p.key) { expanded.remove(p.key) } else { expanded.insert(p.key) }
                }.disabled(p.components.isEmpty)
                Menu {
                    Button("Обновить плагин") { Task { await ext.run(p.key, ["plugin", "update", p.id], projects: store.projects) } }
                    Button("Открыть папку") { NSWorkspace.shared.open(URL(fileURLWithPath: p.installPath)) }
                    Divider()
                    Button("Удалить…", role: .destructive) { confirmRemove = p }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
            }
            if expanded.contains(p.key) {
                ForEach(p.components.filter { match($0.name, $0.description) }) { c in componentRow(c, showSource: false) }
                    .padding(.leading, 52)
            }
        }
        .padding(12).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0x262A30)))
        .opacity(p.enabled ? 1 : 0.6)
    }

    // MARK: Маркетплейсы и каталог

    @ViewBuilder private var marketsTab: some View {
        HStack {
            Text("Маркетплейсы").font(.system(size: 14, weight: .semibold))
            Spacer()
            Button("Обновить все") { Task { await ext.run("markets", ["plugin", "marketplace", "update"], projects: store.projects) } }
                .disabled(ext.busy.contains("markets"))
        }
        ForEach(ext.markets) { m in
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.name).font(.system(size: 13, weight: .semibold))
                    Text(m.source).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
                }
                Spacer()
                Text("\(m.available) плагинов").font(.system(size: 12)).foregroundStyle(Palette.muted)
                Text("\(ext.plugins.filter { $0.marketplace == m.name }.count) установлено").font(.system(size: 12)).foregroundStyle(Palette.muted)
                if let d = m.updatedAt { Text("обновлён \(Self.rel.localizedString(for: d, relativeTo: Date()))").font(.system(size: 11)).foregroundStyle(Palette.faint) }
                if ext.busy.contains("m-" + m.name) { ProgressView().controlSize(.small) }
                Button("Обновить") { Task { await ext.run("m-" + m.name, ["plugin", "marketplace", "update", m.name], projects: store.projects) } }
            }
            .padding(10).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
        }
        Text("Каталог — поиск по \(ext.available.count) доступным плагинам").font(.system(size: 14, weight: .semibold)).padding(.top, 12)
        if query.count < 2 {
            Text("Введи хотя бы 2 буквы в поиск справа сверху.").font(.system(size: 12)).foregroundStyle(Palette.faint)
        } else {
            let installed = Set(ext.plugins.map(\.id))
            ForEach(ext.available.filter { match($0.name, $0.description) }.sorted { $0.installs > $1.installs }.prefix(60)) { a in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(a.name).font(.system(size: 13, weight: .semibold))
                            Chip(text: a.marketplace)
                            if a.installs > 0 { Text("\(a.installs) установок").font(.system(size: 11)).foregroundStyle(Palette.faint) }
                        }
                        Text(a.description).font(.system(size: 12)).foregroundStyle(Palette.muted).lineLimit(2)
                    }
                    Spacer()
                    if installed.contains(a.id) {
                        Text("установлен").font(.system(size: 12)).foregroundStyle(Palette.done)
                    } else if ext.busy.contains("i-" + a.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Установить") { Task { await ext.run("i-" + a.id, ["plugin", "install", a.id], projects: store.projects) } }
                    }
                }
                .padding(10).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    // MARK: Скилы / агенты / команды

    @ViewBuilder private func componentsTab(_ kind: String) -> some View {
        let all = ext.allComponents.filter { $0.kind == kind }
        let sources: [String] = ["все"] + Self.sortedSources(all.map(\.source))
        let shown = Self.sortedComponents(all.filter { (source == "все" || $0.source == source) && match($0.name, $0.description) })
        HStack {
            Picker("Откуда", selection: $source) { ForEach(sources, id: \.self) { Text($0).tag($0) } }.frame(width: 320)
            Spacer()
            Text("\(all.count) всего · от выключенных плагинов не считаются").font(.system(size: 11)).foregroundStyle(Palette.faint)
        }
        ForEach(shown) { c in
            componentRow(c, showSource: true)
        }
    }

    private func componentRow(_ c: ExtComponent, showSource: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if c.kind == "agent" { Avatar(seed: "pult-" + c.name.replacingOccurrences(of: "harness-", with: ""), size: 24) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(c.kind == "command" ? "/" + c.name : c.name).font(.system(size: 13, weight: .medium))
                    if showSource { Chip(text: c.source) }
                }
                if !c.description.isEmpty {
                    Text(c.description).font(.system(size: 12)).foregroundStyle(Palette.muted).lineLimit(2)
                }
            }
            Spacer()
            Button("Открыть") { NSWorkspace.shared.open(URL(fileURLWithPath: c.path)) }.controlSize(.small)
            Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: c.path)]) } label: { Image(systemName: "folder") }
                .buttonStyle(.plain).foregroundStyle(Palette.muted)
        }
        .padding(8).background(Palette.panel.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: MCP

    @ViewBuilder private var mcpTab: some View {
        HStack {
            Text("Каждый stdio-сервер — отдельный процесс в каждой сессии агента. Лишнее лучше держать на уровне папки, а не «во всех папках».")
                .font(.system(size: 11)).foregroundStyle(Palette.faint)
            Spacer()
            if ext.checkingMcp { ProgressView().controlSize(.small) }
            Button("Проверить подключение") { Task { await ext.checkMcp() } }.disabled(ext.checkingMcp)
            Button("Открыть ~/.claude.json") { NSWorkspace.shared.open(URL(fileURLWithPath: Paths.home + "/.claude.json")) }
        }
        ForEach(Array(Dictionary(grouping: ext.mcp.filter { match($0.name, $0.scope, $0.target) }, by: \.scope).sorted { $0.key < $1.key }), id: \.key) { scope, list in
            SectionTitle(text: scope).padding(.top, 8)
            ForEach(list) { m in
                HStack(spacing: 10) {
                    Circle().fill(statusColor(m.status)).frame(width: 8, height: 8)
                    Text(m.name).font(.system(size: 13, weight: .medium)).frame(width: 180, alignment: .leading)
                    Text(m.target).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted).lineLimit(1)
                    Spacer()
                    if let s = m.status { Text(s).font(.system(size: 11)).foregroundStyle(statusColor(s)).lineLimit(1) }
                }
                .padding(8).background(Palette.panel.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func statusColor(_ s: String?) -> Color {
        guard let s else { return Palette.faint }
        if s.contains("✓") || s.localizedCaseInsensitiveContains("connected") && !s.localizedCaseInsensitiveContains("fail") { return Palette.done }
        if s.localizedCaseInsensitiveContains("auth") { return Palette.waiting }
        return Palette.danger
    }

    // MARK: Хуки

    @ViewBuilder private var hooksTab: some View {
        HStack {
            Text("Хуки запускаются на событиях каждой сессии Claude Code — и в агентах Пульта тоже. Шумный или упавший хук мешает агентам.")
                .font(.system(size: 11)).foregroundStyle(Palette.faint)
            Spacer()
            Button("Открыть settings.json") { NSWorkspace.shared.open(URL(fileURLWithPath: Paths.home + "/.claude/settings.json")) }
        }
        let list = ext.hooks.filter { match($0.event, $0.command, $0.source) }
        // одна и та же команда на многих событиях — одной строкой
        ForEach(Array(Dictionary(grouping: list, by: { $0.source + "\u{1}" + $0.command }).sorted { $0.key < $1.key }), id: \.key) { _, group in
            let h = group[0]
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Chip(text: h.source)
                    Text("\(group.count) событий").font(.system(size: 11)).foregroundStyle(Palette.faint)
                }
                Text(h.command.replacingOccurrences(of: Paths.home, with: "~")).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).lineLimit(2)
                Text(group.map { $0.matcher.isEmpty ? $0.event : "\($0.event) [\($0.matcher)]" }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(Palette.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

extension ExtensionsView {
    /// Источники компонентов: «мои» первыми, остальные по алфавиту.
    static func sortedSources(_ list: [String]) -> [String] {
        Array(Set(list)).sorted { (a: String, b: String) -> Bool in
            if a == "мои" { return true }
            if b == "мои" { return false }
            return a < b
        }
    }

    /// Компоненты: свои первыми, дальше по имени.
    static func sortedComponents(_ list: [ExtComponent]) -> [ExtComponent] {
        list.sorted { (x: ExtComponent, y: ExtComponent) -> Bool in
            let a = x.source == "мои" ? 0 : 1, b = y.source == "мои" ? 0 : 1
            return a != b ? a < b : x.name < y.name
        }
    }
}
