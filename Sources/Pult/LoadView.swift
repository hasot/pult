import SwiftUI
import Charts

/// Экран «Нагрузка»: графики за 30 минут, процессы каждой задачи и всё тяжёлое вне задач — с кнопками «убить».
struct LoadView: View {
    @Environment(AppStore.self) var store
    @Environment(ProcessMonitor.self) var monitor
    @Binding var openTask: Int?
    @State private var expanded: Set<Int> = []
    @State private var expandedOther: Set<Int32> = []
    @State private var note: String?

    /// Процессы разработки и агентов — их показываю вне задач с кнопкой «убить».
    static let devNames: Set<String> = ["claude", "codex", "agy", "node", "bun", "deno", "python3", "Python", "python", "pnpm", "npm", "npx",
                                        "next-server", "turbo", "esbuild", "vite", "ruby", "java", "gh", "peekaboo", "chrome-headless-shell",
                                        "Google Chrome for Testing", "playwright", "uv", "uvx", "tsx", "jest", "vitest", "watchman"]

    var body: some View {
        let last = monitor.history.last
        VStack(spacing: 0) {
            header(last)
            Divider().overlay(Palette.border)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    charts
                    tasksBox
                    otherBox
                    appsBox
                    limitsBox
                }.padding(24)
            }
        }
        .alert(note ?? "", isPresented: Binding(get: { note != nil }, set: { if !$0 { note = nil } })) { Button("OK") { note = nil } }
    }

    // MARK: шапка

    private func header(_ s: LoadSample?) -> some View {
        let total = SystemMemory.total
        let used = s?.sysUsed ?? 0
        let ratio = total > 0 ? Double(used) / Double(total) : 0
        return HStack(spacing: 18) {
            Text("Нагрузка").font(.system(size: 17, weight: .semibold))
            Spacer()
            stat("память Мака", "\(formatBytes(used)) из \(formatBytes(total))", ratio > 0.85 ? Palette.danger : ratio > 0.7 ? Palette.waiting : Palette.text)
            stat("своп", formatBytes(s?.swap ?? 0), (s?.swap ?? 0) > 2 << 30 ? Palette.waiting : Palette.text)
            stat("Пульт и агенты", String(format: "%@ · CPU %.0f%%", formatBytes(s?.pultRSS ?? 0), s?.pultCPU ?? 0), Palette.text)
            stat("процессов", "\(s?.pultProcs ?? 0) из \(s?.userProcs ?? 0)", Palette.text)
        }.padding(.horizontal, 24).frame(height: 60)
    }

    private func stat(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(title).font(.system(size: 10)).foregroundStyle(Palette.faint)
            Text(value).font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundStyle(color)
        }
    }

    // MARK: графики

    private struct Point: Identifiable {
        let at: Date
        let series: String
        let value: Double
        /// Постоянный id: с UUID() каждая точка графика была новой при каждом обновлении монитора (раз в 3 с).
        var id: String { "\(series)@\(at.timeIntervalSinceReferenceDate)" }
    }

    private var charts: some View {
        let h = monitor.history
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                chartCard("Память Пульта по задачам, GB", taskMemoryChart(h))
                chartCard("Память Мака, GB", macMemoryChart(h))
            }
            HStack(spacing: 12) {
                chartCard("Процессов у Пульта и агентов", countChart(h))
                chartCard("CPU Пульта и агентов, %", cpuChart(h))
            }
            if h.count < 3 { Text("История копится с запуска Пульта — точка раз в 3 секунды, хранится 30 минут").font(.system(size: 11)).foregroundStyle(Palette.faint) }
        }
    }

    private func chartCard<C: View>(_ title: String, _ chart: C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.muted)
            chart.frame(height: 150)
        }
        .padding(12).frame(maxWidth: .infinity)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x262A30)))
    }

    private func taskName(_ id: Int) -> String {
        guard let t = store.task(id) else { return "#\(id)" }
        let title = t.title.count > 22 ? String(t.title.prefix(22)) + "…" : t.title
        guard let l = t.linear else { return "#\(id) \(title)" }
        let bare = t.title.hasPrefix(l.identifier + " ") ? String(t.title.dropFirst(l.identifier.count + 1)) : t.title
        return l.identifier + " " + (bare.count > 22 ? String(bare.prefix(22)) + "…" : bare)
    }

    private func taskMemoryChart(_ h: [LoadSample]) -> some View {
        let latest = h.last?.byTask ?? [:]
        let top = latest.sorted { $0.value > $1.value }.prefix(5).map(\.key)
        let names = Dictionary(uniqueKeysWithValues: top.map { ($0, taskName($0)) })
        var pts: [Point] = []
        for s in h {
            var rest = Double(s.pultRSS)
            for id in top {
                let v = Double(s.byTask[id] ?? 0)
                rest -= v
                pts.append(Point(at: s.at, series: names[id] ?? "#\(id)", value: v / 1_073_741_824))
            }
            pts.append(Point(at: s.at, series: "Пульт и прочее", value: max(rest, 0) / 1_073_741_824))
        }
        return Chart(pts) { p in
            AreaMark(x: .value("время", p.at), y: .value("GB", p.value), stacking: .standard)
                .foregroundStyle(by: .value("задача", p.series))
        }
        .chartLegend(position: .bottom, alignment: .leading)
    }

    private func macMemoryChart(_ h: [LoadSample]) -> some View {
        let gb = 1_073_741_824.0
        let pts = h.flatMap { s in [Point(at: s.at, series: "занято", value: Double(s.sysUsed) / gb),
                                    Point(at: s.at, series: "своп", value: Double(s.swap) / gb),
                                    Point(at: s.at, series: "Пульт и агенты", value: Double(s.pultRSS) / gb)] }
        return Chart {
            ForEach(pts) { p in
                LineMark(x: .value("время", p.at), y: .value("GB", p.value)).foregroundStyle(by: .value("ряд", p.series))
            }
            RuleMark(y: .value("всего", Double(SystemMemory.total) / gb))
                .foregroundStyle(Palette.faint).lineStyle(StrokeStyle(lineWidth: 1, dash: [4]))
                .annotation(position: .top, alignment: .leading) { Text("всего \(formatBytes(SystemMemory.total))").font(.system(size: 9)).foregroundStyle(Palette.faint) }
        }
        .chartLegend(position: .bottom, alignment: .leading)
    }

    private func countChart(_ h: [LoadSample]) -> some View {
        Chart(h) { s in
            LineMark(x: .value("время", s.at), y: .value("процессов", s.pultProcs)).foregroundStyle(Palette.running)
        }
    }

    private func cpuChart(_ h: [LoadSample]) -> some View {
        Chart(h) { s in
            AreaMark(x: .value("время", s.at), y: .value("CPU", s.pultCPU)).foregroundStyle(Palette.waiting.opacity(0.35))
            LineMark(x: .value("время", s.at), y: .value("CPU", s.pultCPU)).foregroundStyle(Palette.waiting)
        }
    }

    // MARK: задачи

    private struct TaskLoad: Identifiable {
        let id: Int
        let pids: [Int32]
        let rss: UInt64
        let cpu: Double
    }

    private var taskLoads: [TaskLoad] {
        monitor.taskProcs.map { id, pids in
            TaskLoad(id: id, pids: pids,
                     rss: pids.reduce(0) { $0 + (monitor.snapshot[$1]?.rss ?? 0) },
                     cpu: pids.reduce(0) { $0 + (monitor.snapshot[$1]?.cpu ?? 0) })
        }.sorted { $0.rss > $1.rss }
    }

    private var tasksBox: some View {
        let loads = taskLoads
        return box(title: "Задачи", subtitle: "агенты, их дети, серверы и всё, что работает в папке задачи", accent: Palette.border) {
            if loads.isEmpty { Text("у задач сейчас ничего не запущено").font(.system(size: 12)).foregroundStyle(Palette.faint).padding(14) }
            ForEach(loads) { l in taskRow(l) }
        } trailing: {
            if !loads.isEmpty {
                Button("Закрыть чаты во всех задачах") {
                    var n = 0, busy = 0
                    store.monitor.sample()   // один обход процессов на все задачи, а не на каждую
                    for l in loads { if store.chatBusy(l.id) { busy += 1 } else if store.closeAllChats(l.id, sampled: true) { n += 1 } }
                    note = "Закрыл чаты в \(n) задачах — отчёты пишутся в сами задачи." + (busy > 0 ? " Не тронул \(busy) — там агент сейчас работает." : "")
                }.controlSize(.small)
            }
        }
    }

    private func taskRow(_ l: TaskLoad) -> some View {
        let open = expanded.contains(l.id)
        let agents = store.liveAgents.filter { $0.taskId == l.id }
        let servers = store.signals.servers[l.id] ?? []
        let spark = monitor.history.suffix(120).map { (at: $0.at, gb: Double($0.byTask[l.id] ?? 0) / 1_073_741_824) }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button { if open { expanded.remove(l.id) } else { expanded.insert(l.id) } } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold)).frame(width: 14)
                }.buttonStyle(.plain).foregroundStyle(Palette.muted)
                Button { openTask = l.id } label: {
                    Text(taskName(l.id)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                }.buttonStyle(.plain).help("Открыть задачу")
                Text("\(l.pids.count) проц. · агентов \(agents.count)\(servers.isEmpty ? "" : " · серверов \(servers.count)")")
                    .font(.system(size: 11)).foregroundStyle(Palette.muted)
                Spacer()
                Chart(spark, id: \.at) { p in LineMark(x: .value("t", p.at), y: .value("GB", p.gb)).foregroundStyle(Palette.running) }
                    .chartXAxis(.hidden).chartYAxis(.hidden).frame(width: 90, height: 22)
                Text(String(format: "%.0f%%", l.cpu)).frame(width: 46, alignment: .trailing)
                Text(formatBytes(l.rss)).frame(width: 70, alignment: .trailing)
                Button("Закрыть чаты") {
                    if !store.closeAllChats(l.id) { note = store.chatBusy(l.id) ? "Агент сейчас работает — дождись или погаси всё" : "Открытых чатов нет" }
                }.controlSize(.small).help("Погасить агентов чатов, отчёты — в задачу. Задача остаётся")
                Button("Погасить всё") { killTask(l) }.controlSize(.small).tint(Palette.danger)
                    .help("Остановить агентов и серверы задачи и убить все её процессы (кроме окон терминала)")
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(.horizontal, 14).padding(.vertical, 8)
            if open { processTree(Set(l.pids), agents: agents, servers: servers).padding(.leading, 24) }
            Divider().overlay(Palette.border)
        }
    }

    /// Процессы списком-деревом: корни (чей родитель не в наборе) и их дети с отступом.
    private func processTree(_ set: Set<Int32>, agents: [LiveAgent], servers: [DevServer]) -> some View {
        let snap = monitor.snapshot
        var children: [Int32: [Int32]] = [:]
        for p in set { if let pp = snap[p]?.ppid, set.contains(pp) { children[pp, default: []].append(p) } }
        let roots = set.filter { p in !(snap[p].map { set.contains($0.ppid) } ?? false) }.sorted { (snap[$0]?.rss ?? 0) > (snap[$1]?.rss ?? 0) }
        var rows: [(Int32, Int)] = []
        func walk(_ p: Int32, _ d: Int) { rows.append((p, d)); for c in (children[p] ?? []).sorted(by: { (snap[$0]?.rss ?? 0) > (snap[$1]?.rss ?? 0) }) { walk(c, d + 1) } }
        roots.forEach { walk($0, 0) }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows, id: \.0) { pid, depth in
                if let p = snap[pid] {
                    procRow(p, depth: depth, label: label(pid, agents: agents, servers: servers))
                }
            }
        }
    }

    private func label(_ pid: Int32, agents: [LiveAgent], servers: [DevServer]) -> String? {
        if let a = agents.first(where: { $0.pid == pid }) { return "агент · \(a.roleName.lowercased()) · \(a.engine.title)" }
        if let s = servers.first(where: { $0.pid == pid }) { return "сервер :\(s.port)" }
        return nil
    }

    private func procRow(_ p: ProcInfo, depth: Int, label: String?) -> some View {
        HStack(spacing: 8) {
            Text(String(repeating: "  ", count: depth) + (depth > 0 ? "└ " : "") + p.name).foregroundStyle(Color(hex: 0xB4B9C0)).lineLimit(1)
            if let label { Chip(text: label, fg: Palette.running) }
            if p.tty { Chip(text: "терминал", fg: Palette.muted) }
            Text("pid \(p.pid)").foregroundStyle(Palette.faint)
            if let s = p.started { Text(Self.age(s)).foregroundStyle(Date().timeIntervalSince(s) > 86400 ? Palette.waiting : Palette.faint) }
            Spacer()
            Text(String(format: "%.1f%%", p.cpu)).frame(width: 52, alignment: .trailing)
            Text(formatBytes(p.rss)).frame(width: 70, alignment: .trailing)
            Button("Убить") { ProcessTree.killTree(root: p.pid) }.controlSize(.mini)
                .help("Убить процесс вместе с его детьми (SIGTERM, через 3 с — SIGKILL)")
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 14).padding(.vertical, 3)
    }

    private func killTask(_ l: TaskLoad) {
        store.stop(l.id)
        store.sweepTaskProcesses(l.id)
    }

    static func age(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 3600 { return "\(max(s / 60, 0)) мин" }
        if s < 86400 { return "\(s / 3600) ч" }
        return "\(s / 86400) дн \((s % 86400) / 3600) ч"
    }

    // MARK: вне задач

    private struct ProcGroup: Identifiable {
        var id: Int32 { root }
        let root: Int32
        let pids: [Int32]
        let rss: UInt64
        let cpu: Double
    }

    /// Агенты и dev-процессы, которые не относятся ни к одной задаче: деревья от верхнего такого процесса.
    private var otherGroups: [ProcGroup] {
        let snap = monitor.snapshot, me = getpid()
        let owned = Set(monitor.taskProcs.values.flatMap { $0 })
        let dev = Set(snap.values.filter { !owned.contains($0.pid) && $0.pid != me && Self.devNames.contains($0.name) }.map(\.pid))
        let roots = dev.filter { p in !(snap[p].map { dev.contains($0.ppid) } ?? false) }
        return roots.map { r in
            let pids = monitor.subtree(r).filter { snap[$0] != nil && !owned.contains($0) }
            return ProcGroup(root: r, pids: pids, rss: pids.reduce(0) { $0 + (snap[$1]?.rss ?? 0) }, cpu: pids.reduce(0) { $0 + (snap[$1]?.cpu ?? 0) })
        }.sorted { $0.rss > $1.rss }
    }

    private var otherBox: some View {
        let groups = otherGroups
        let stale = groups.filter { g in (monitor.snapshot[g.root]?.started).map { Date().timeIntervalSince($0) > 86400 } == true && monitor.snapshot[g.root]?.tty == false }
        return box(title: "Агенты и dev-процессы вне задач", subtitle: "claude, codex, node, python… не от Пульта: слушатели, скрипты, забытые серверы, твои сессии в терминале", accent: Color(hex: 0x5A4520)) {
            if groups.isEmpty { Text("нет").font(.system(size: 12)).foregroundStyle(Palette.faint).padding(14) }
            ForEach(groups) { g in otherRow(g) }
        } trailing: {
            if !stale.isEmpty {
                Button("Убить висящие дольше суток · \(stale.count)") {
                    stale.forEach { ProcessTree.killTree(root: $0.root) }
                    note = "Убил \(stale.count) деревьев процессов старше суток. Запущенные из терминала не трогал."
                }.controlSize(.small).tint(Palette.danger)
                .help("Кроме запущенных в терминале — там может быть твоя сессия")
            }
        }
    }

    private func otherRow(_ g: ProcGroup) -> some View {
        let p = monitor.snapshot[g.root]
        let open = expandedOther.contains(g.root)
        let cwd = ProcessTree.cwd(g.root).replacingOccurrences(of: Paths.home, with: "~")
        let parent = p.flatMap { monitor.snapshot[$0.ppid]?.name } ?? (p?.ppid == 1 ? "сирота" : "")
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button { if open { expandedOther.remove(g.root) } else { expandedOther.insert(g.root) } } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold)).frame(width: 14)
                }.buttonStyle(.plain).foregroundStyle(Palette.muted)
                Text(p?.name ?? "?").font(.system(size: 12, weight: .semibold, design: .monospaced))
                if p?.tty == true { Chip(text: "терминал", fg: Palette.muted) }
                if let s = p?.started { Text(Self.age(s)).foregroundStyle(Date().timeIntervalSince(s) > 86400 ? Palette.waiting : Palette.faint) }
                Text("\(g.pids.count) проц. · \(cwd.isEmpty ? "" : cwd)\(parent.isEmpty ? "" : " · от \(parent)")").foregroundStyle(Palette.faint).lineLimit(1)
                Spacer()
                Text(String(format: "%.0f%%", g.cpu)).frame(width: 46, alignment: .trailing)
                Text(formatBytes(g.rss)).frame(width: 70, alignment: .trailing)
                Button("Убить") { ProcessTree.killTree(root: g.root) }.controlSize(.small).tint(Palette.danger)
            }
            .font(.system(size: 11, design: .monospaced))
            .padding(.horizontal, 14).padding(.vertical, 6)
            if open { processTree(Set(g.pids), agents: [], servers: []).padding(.leading, 24) }
        }
    }

    // MARK: приложения

    private var appsBox: some View {
        let snap = monitor.snapshot
        let owned = Set(monitor.taskProcs.values.flatMap { $0 })
        var byApp: [String: (UInt64, Double, Int)] = [:]
        for p in snap.values where !owned.contains(p.pid) && !Self.devNames.contains(p.name) {
            let app = p.name.components(separatedBy: " Helper").first ?? p.name
            let cur = byApp[app] ?? (0, 0, 0)
            byApp[app] = (cur.0 + p.rss, cur.1 + p.cpu, cur.2 + 1)
        }
        let top = byApp.sorted { $0.value.0 > $1.value.0 }.prefix(10)
        return box(title: "Самое тяжёлое на Маке", subtitle: "остальные приложения — для понимания, куда ушла память; закрывай их сам", accent: Palette.border) {
            ForEach(Array(top), id: \.key) { name, v in
                HStack {
                    Text(name).lineLimit(1)
                    Text("\(v.2) проц.").foregroundStyle(Palette.faint)
                    Spacer()
                    Text(String(format: "%.0f%%", v.1)).frame(width: 46, alignment: .trailing)
                    Text(formatBytes(v.0)).frame(width: 70, alignment: .trailing)
                }
                .font(.system(size: 11, design: .monospaced))
                .padding(.horizontal, 14).padding(.vertical, 4)
            }
        } trailing: { EmptyView() }
    }

    // MARK: лимиты

    private var limitsBox: some View {
        box(title: "Лимиты", subtitle: "сколько задач проекта Пульт гоняет одновременно (остальные ждут в очереди)", accent: Palette.border) {
            ForEach(store.projects) { p in
                HStack {
                    RoundedRectangle(cornerRadius: 3).fill(Palette.projects[p.colorIndex % Palette.projects.count]).frame(width: 10, height: 10)
                    Text(p.name).font(.system(size: 12))
                    Spacer()
                    Stepper("параллельно задач: \(p.maxAgents)", value: Binding(
                        get: { p.maxAgents },
                        set: { v in if let i = store.projects.firstIndex(where: { $0.id == p.id }) { store.projects[i].maxAgents = max(1, v); store.save(); store.schedule() } }
                    ), in: 1...8).font(.system(size: 12)).fixedSize()
                }.padding(.horizontal, 14).padding(.vertical, 4)
            }
            // движки, упёршиеся в лимит: этапы флоу до сброса идут на другом движке
            ForEach(Engine.allCases.filter { store.limitedUntil($0) != nil }) { e in
                HStack {
                    Image(systemName: "gauge.with.dots.needle.100percent").foregroundStyle(Palette.waiting).frame(width: 10)
                    Text("\(e.title): кончился лимит — до \(store.limitedUntil(e)!.formatted(date: .abbreviated, time: .shortened)) этапы флоу идут на другой модели")
                        .font(.system(size: 12))
                    Spacer()
                    Button("Лимит есть") { store.clearLimit(e) }.font(.system(size: 12))
                        .help("Снять отметку: \(e.title) снова будет брать свои этапы")
                }.padding(.horizontal, 14).padding(.vertical, 4)
            }
        } trailing: { EmptyView() }
    }

    private func box<C: View, T: View>(title: String, subtitle: String, accent: Color,
                                       @ViewBuilder content: () -> C, @ViewBuilder trailing: () -> T) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(subtitle).font(.system(size: 11)).foregroundStyle(Palette.faint).lineLimit(1)
                Spacer()
                trailing()
            }.padding(14).background(Color(hex: 0x1A1C20))
            content()
        }
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(accent))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
