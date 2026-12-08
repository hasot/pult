import SwiftUI

// MARK: - Процессы и подключения

// MARK: - Агенты

struct AgentsView: View {
    @EnvironmentObject var store: AppStore
    @State private var projectId: UUID?
    @State private var selected: AgentRole?

    var body: some View {
        let project = projectId.flatMap { store.project($0) }
        let harness = Catalog.roles(projectPath: project?.path).values.sorted { order($0.id) < order($1.id) }
        let global = Catalog.agents(in: Paths.globalAgents, scope: "главный").filter { !$0.id.hasPrefix("harness-") }
        let local = project.map { Catalog.agents(in: $0.path + "/.claude/agents", scope: "проект") } ?? []
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Агенты").font(.system(size: 17, weight: .semibold))
                Picker("Проект", selection: $projectId) {
                    Text("без проекта").tag(UUID?.none)
                    ForEach(store.projects) { Text($0.name).tag(Optional($0.id)) }
                }.frame(width: 260)
                Spacer()
                Button("Открыть ~/.claude/agents") { NSWorkspace.shared.open(URL(fileURLWithPath: Paths.globalAgents)) }
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            HStack(spacing: 0) {
                List(selection: Binding(get: { selected?.id }, set: { id in selected = (harness + global + local).first { $0.id == id } })) {
                    Section("Роли харнеса") { ForEach(harness) { row($0).tag($0.id) } }
                    Section("Главный список · ~/.claude/agents") { ForEach(global) { row($0).tag($0.id) } }
                    if project != nil { Section("Проект · .claude/agents") { ForEach(local) { row($0).tag($0.id) } } }
                }
                .frame(width: 340)
                .scrollContentBackground(.hidden).background(Palette.side)
                Divider().overlay(Palette.border)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    private func order(_ id: String) -> Int { ["analyst", "planner", "critic", "executor", "reviewer", "verifier", "researcher", "scribe"].firstIndex(of: id) ?? 99 }

    private func row(_ a: AgentRole) -> some View {
        HStack(spacing: 10) {
            Avatar(seed: a.avatarSeed.replacingOccurrences(of: "pult-harness-", with: "pult-"), size: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(a.name).font(.system(size: 13, weight: .medium))
                    if a.scope == "проект" { Chip(text: "проект", fg: Palette.waiting) }
                }
                Text(a.description).font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(1)
            }
            Spacer()
            EngineBadge(engine: a.engine, label: a.model)
        }.padding(.vertical, 3)
    }

    @ViewBuilder private var detail: some View {
        if let a = selected {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 14) {
                        Avatar(seed: a.avatarSeed.replacingOccurrences(of: "pult-harness-", with: "pult-"), size: 72, ring: Palette.running)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(a.name).font(.system(size: 20, weight: .semibold))
                            HStack { Chip(text: a.scope); EngineBadge(engine: a.engine, label: "\(a.engine.title) · \(a.model)") }
                        }
                        Spacer()
                        if let f = a.file { Button("Открыть файл") { NSWorkspace.shared.open(URL(fileURLWithPath: f)) } }
                    }
                    Text(a.description).foregroundStyle(Palette.muted)
                    SectionTitle(text: "Промпт роли")
                    Text(a.prompt).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(hex: 0x15171A), in: RoundedRectangle(cornerRadius: 10))
                    SectionTitle(text: "Используется во флоу")
                    let used = store.templates.flatMap { t in t.stages.filter { "harness-\($0.role)" == a.id || $0.role == a.id }.map { "\(t.name) · \($0.name)" } }
                    Text(used.isEmpty ? "—" : used.joined(separator: "\n")).font(.system(size: 12)).foregroundStyle(Palette.muted)
                    if let f = a.file { Text(f).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.faint) }
                }.padding(24)
            }
        } else {
            Text("Выбери агента слева").foregroundStyle(Palette.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Флоу-шаблоны

struct TemplatesView: View {
    @EnvironmentObject var store: AppStore
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Флоу-шаблоны").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("Перечитать") { store.templates = Catalog.loadTemplates() }
                Button("Открыть папку") { NSWorkspace.shared.open(Paths.templates) }
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(store.templates) { t in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(t.name).font(.system(size: 15, weight: .semibold))
                                Chip(text: t.id)
                                if !t.writesCode { Chip(text: "без кода") }
                                Spacer()
                            }
                            Text(t.summary).font(.system(size: 12)).foregroundStyle(Palette.muted)
                            HStack(spacing: 6) {
                                ForEach(Array(t.stages.enumerated()), id: \.offset) { i, s in
                                    HStack(spacing: 6) {
                                        Avatar(seed: "pult-\(s.role)", size: 22)
                                        VStack(alignment: .leading, spacing: 0) {
                                            Text(s.name).font(.system(size: 12, weight: .medium))
                                            Text(s.kind == "review" ? "проверка · до \(s.maxRounds) р." : (s.kind == "summary" ? "итог" : "работа"))
                                                .font(.system(size: 10)).foregroundStyle(Palette.faint)
                                        }
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 5).background(Palette.card, in: RoundedRectangle(cornerRadius: 8))
                                    if i < t.stages.count - 1 { Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(Palette.faint) }
                                }
                            }
                        }
                        .padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x262A30)))
                    }
                    Text("Шаблоны — JSON-файлы в \(Paths.templates.path). Правь или добавляй свои, потом «Перечитать». Шаблон по умолчанию у проекта — в настройках проекта.")
                        .font(.system(size: 11)).foregroundStyle(Palette.faint)
                }.padding(24)
            }
        }
    }
}

// MARK: - Память и настройки

struct MemoryView: View {
    @EnvironmentObject var store: AppStore
    @State private var projectId: UUID?
    @State private var shown: String?

    var body: some View {
        let p = projectId.flatMap { store.project($0) }
        let layers: [(String, String, String)] = [
            ("Общая память", Paths.globalClaudeMd, "только чтение"),
            ("Индекс памяти", Paths.globalMemory, "только чтение"),
            ("Память проекта", (p?.path ?? "—") + "/CLAUDE.md", "только чтение"),
            ("Настройки проекта", (p?.path ?? "—") + "/.claude/settings.json", "только чтение"),
            ("MCP проекта", (p?.path ?? "—") + "/.mcp.json", "только чтение"),
            ("Агенты проекта", (p?.path ?? "—") + "/.claude/agents", "Пульт"),
        ]
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Память и настройки").font(.system(size: 17, weight: .semibold))
                Picker("Проект", selection: $projectId) {
                    Text("—").tag(UUID?.none)
                    ForEach(store.projects) { Text($0.name).tag(Optional($0.id)) }
                }.frame(width: 260)
                Spacer()
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            HStack(alignment: .top, spacing: 20) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Что агент знает при старте — слои по порядку. Серые — твои файлы, Пульт их не меняет; сверху Пульт добавляет роль и дело задачи.")
                            .font(.system(size: 12)).foregroundStyle(Palette.muted)
                        ForEach(Array(layers.enumerated()), id: \.offset) { i, l in
                            let exists = FileManager.default.fileExists(atPath: l.1)
                            Button { shown = exists ? l.1 : nil } label: {
                                HStack(alignment: .top, spacing: 14) {
                                    Text("\(i + 1)").font(.system(size: 12, weight: .bold)).frame(width: 28, height: 28).background(Color(hex: 0x262A30), in: RoundedRectangle(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack { Text(l.0).font(.system(size: 14, weight: .semibold)); Chip(text: l.2.uppercased()) }
                                        Text(l.1).font(.system(size: 11, design: .monospaced)).foregroundStyle(exists ? Palette.muted : Palette.faint)
                                    }
                                    Spacer()
                                    Text(exists ? sizeOf(l.1) : "нет файла").font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
                                }
                                .padding(14).background(shown == l.1 ? Color(hex: 0x1C2840) : Palette.panel, in: RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x262A30)))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        HStack(alignment: .top, spacing: 14) {
                            Text("+").font(.system(size: 12, weight: .bold)).frame(width: 28, height: 28).background(Color(hex: 0x1C2840), in: RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Роль + дело задачи").font(.system(size: 14, weight: .semibold))
                                Text("Пульт собирает сам под роль: ревьюер не видит рассуждений исполнителя, чат видит всё").font(.system(size: 12)).foregroundStyle(Palette.muted)
                            }
                        }.padding(14).background(Palette.panel, in: RoundedRectangle(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x2A3550)))
                    }.padding(24)
                }.frame(maxWidth: 620)
                VStack(alignment: .leading, spacing: 8) {
                    if let f = shown {
                        HStack { Text((f as NSString).lastPathComponent).font(.system(size: 13, weight: .semibold)); Spacer(); Button("Открыть файл") { NSWorkspace.shared.open(URL(fileURLWithPath: f)) } }
                        ScrollView { Text(contents(f)).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    } else {
                        Text("Нажми на слой, чтобы посмотреть содержимое").foregroundStyle(Palette.muted)
                    }
                }.padding(24)
            }
        }
        .onAppear { projectId = projectId ?? store.projects.first?.id }
    }

    private func sizeOf(_ f: String) -> String {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: f, isDirectory: &isDir)
        if isDir.boolValue { return "\((try? FileManager.default.contentsOfDirectory(atPath: f).count) ?? 0) файлов" }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: f)[.size] as? Int) ?? 0
        return "≈\(bytes / 4) ток."
    }

    private func contents(_ f: String) -> String {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: f, isDirectory: &isDir)
        if isDir.boolValue { return ((try? FileManager.default.contentsOfDirectory(atPath: f)) ?? []).joined(separator: "\n") }
        return (try? String(contentsOfFile: f, encoding: .utf8)).map { String($0.prefix(20000)) } ?? ""
    }
}

// MARK: - Фоновые службы

struct ServicesView: View {
    @EnvironmentObject var services: ServicesModel
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var linear: LinearSync
    @EnvironmentObject var requests: RequestsSync
    @State private var showLinks = false
    @State private var showKey = false
    private static let rel: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.locale = Locale(identifier: "ru"); return f }()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Фоновые службы").font(.system(size: 17, weight: .semibold))
                Text("то, что работает без тебя").font(.system(size: 12)).foregroundStyle(Palette.muted)
                Spacer()
                Button("Обновить") { services.refresh() }
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    linearBox
                    if store.settings.requestsDir != nil { requestsBox }
                    SectionTitle(text: "Мои скрипты (launchd)")
                    ForEach(services.items.filter(\.mine)) { s in box(s) }
                    SectionTitle(text: "Сторонние фоновые агенты").padding(.top, 8)
                    ForEach(services.items.filter { !$0.mine }) { s in box(s) }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Вход для скриптов").font(.system(size: 14, weight: .semibold))
                        Text("Скрипты могут ставить задачи в Пульт: проекты — \(store.projects.map(\.name).joined(separator: ", ")); флоу — \(store.templates.map(\.id).joined(separator: ", ")).").font(.system(size: 12)).foregroundStyle(Palette.muted)
                        Text("\((Paths.pultBin as NSString).abbreviatingWithTildeInPath)/pult task create --project <проект> --template <флоу> --title \"…\" --body \"…\"")
                            .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                            .padding(10).background(Color(hex: 0x15171A), in: RoundedRectangle(cornerRadius: 8))
                        EmptyView()
                    }.padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x262A30)))
                }.padding(24)
            }
        }
        .onAppear { services.refresh() }
        .sheet(isPresented: $showLinks) { LinearLinksSheet() }
        .sheet(isPresented: $showKey) { LinearKeySheet() }
    }

    private func panel<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8, content: c)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x262A30)))
    }

    private var linearBox: some View {
        panel {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Linear → Пульт").font(.system(size: 15, weight: .semibold))
                    Text("только чтение · раз в 3 мин · ключ: \(linear.keySource.isEmpty ? "нет" : linear.keySource)")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
                }
                HStack(spacing: 6) {
                    Circle().fill(linear.error != nil ? Palette.danger : (linear.hasKey ? Palette.done : Palette.faint)).frame(width: 8, height: 8)
                    Text(linear.error ?? (linear.hasKey ? "работает" : "нет ключа")).font(.system(size: 12))
                        .foregroundStyle(linear.error != nil ? Palette.danger : (linear.hasKey ? Palette.done : Palette.muted)).lineLimit(1)
                }.padding(.leading, 12)
                Spacer()
                if linear.syncing { ProgressView().controlSize(.small) }
                Button("Обновить") { Task { await linear.sync() } }.disabled(linear.syncing || !linear.hasKey)
                Button("Связи с проектами") { showLinks = true }.disabled(linear.teams.isEmpty)
                Button("Ключ…") { showKey = true }
            }
            Text(linearStats).font(.system(size: 12)).foregroundStyle(Palette.muted)
        }
    }

    private var linearStats: String {
        var parts = ["\(linear.issues.count) задач назначено на \(linear.viewer.isEmpty ? "меня" : linear.viewer)",
                     "\(linear.activeCount) открытых"]
        if let d = linear.lastSync { parts.append("синхронизировано \(Self.rel.localizedString(for: d, relativeTo: Date()))") }
        if store.unmappedLinear > 0 { parts.append("⚠︎ \(store.unmappedLinear) из команд без проекта — свяжи в «Связи с проектами»") }
        return parts.joined(separator: " · ")
    }

    private var requestsBox: some View {
        let mine = store.tasks.filter { $0.request != nil }
        let waiting = mine.filter { $0.status == .waiting }.count
        let running = mine.filter { $0.status == .running }.count
        return panel {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Запросы ко мне (ревью и анализы)").font(.system(size: 15, weight: .semibold))
                    Text("из \(RequestsSync.dir.replacingOccurrences(of: Paths.home, with: "~")): jobs + state.json + gh · раз в минуту · только чтение")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
                }
                Spacer()
                Button("Обновить") { Task { await requests.sync() } }
            }
            Text("\(mine.count) запросов · идут \(running) · ждут тебя \(waiting)\(requests.lastSync.map { " · обновлено " + Self.rel.localizedString(for: $0, relativeTo: Date()) } ?? "")\(requests.error.map { " · ⚠︎ \($0)" } ?? "")")
                .font(.system(size: 12)).foregroundStyle(requests.error == nil ? Palette.muted : Palette.danger)
            Text("Слушатель только ловит запросы; ревью PR, анализы и вопросы разбирают агенты Пульта.")
                .font(.system(size: 11)).foregroundStyle(Palette.faint)
        }
    }

    private func box(_ s: ServiceInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(s.title).font(.system(size: 15, weight: .semibold))
                    Text("\(s.label) · \(s.folder)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
                }
                HStack(spacing: 6) {
                    Circle().fill(s.loaded ? Palette.done : Palette.faint).frame(width: 8, height: 8)
                    Text(s.loaded ? (s.running ? "работает сейчас" : "включён") : "выключен").font(.system(size: 12)).foregroundStyle(s.loaded ? Palette.done : Palette.muted)
                }.padding(.leading, 12)
                Spacer()
                Button("Открыть папку") { NSWorkspace.shared.open(URL(fileURLWithPath: s.folder.expandingTilde)) }
                Toggle("", isOn: Binding(get: { s.loaded }, set: { _ in services.toggle(s) })).toggleStyle(.switch).labelsHidden()
            }.padding(16)
            HStack(spacing: 1) {
                stat("Последняя активность", s.lastActivity.map { Self.rel.localizedString(for: $0, relativeTo: Date()) } ?? "—")
                stat("Расписание", s.schedule)
                stat("Последний код выхода", s.lastExit.isEmpty ? "—" : s.lastExit)
            }.background(Color(hex: 0x22252A))
            if !s.recentLog.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    SectionTitle(text: "Последние строки лога")
                    ForEach(Array(s.recentLog.enumerated()), id: \.offset) { _, l in
                        Text(l).font(.system(size: 11, design: .monospaced)).foregroundStyle(l.contains("⚠") || l.lowercased().contains("error") ? Palette.danger : Color(hex: 0xB4B9C0)).lineLimit(1)
                    }
                }.padding(16)
            }
        }
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x262A30)))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func stat(_ a: String, _ b: String) -> some View {
        VStack(alignment: .leading, spacing: 4) { SectionTitle(text: a); Text(b).font(.system(size: 14)) }
            .padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading).background(Palette.panel)
    }
}
