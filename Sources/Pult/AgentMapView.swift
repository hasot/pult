import SwiftUI

/// «Карта агентов»: как устроена система — задачи сейчас → флоу → роли-агенты (движок · модель) → движки и что к ним подключено.
/// Всё из реальных файлов: флоу из templates/*.json, роли из ~/.claude/agents/harness-*.md, подключения — из Claude Code и Codex.
struct AgentMapView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var ext: ExtensionsModel
    @Binding var openTask: Int?
    @State private var selected: String?     // id флоу или роли

    private let w: CGFloat = 230, h: CGFloat = 62, gapX: CGFloat = 110, gapY: CGFloat = 14, pad: CGFloat = 30

    private struct Node: Identifiable {
        let id: String
        let col: Int
        let title: String
        let sub: String
        let seed: String?
        let color: Color
        var live = false
        var taskId: Int? = nil
    }

    var body: some View {
        let flows = store.templates.filter { !$0.stages.isEmpty }
        let roles = Catalog.roles(projectPath: nil)
        let roleOrder = flows.flatMap { $0.stages.map(\.role) }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            + roles.keys.sorted().filter { k in !flows.contains { $0.stages.contains { $0.role == k } } }
        let active = store.tasks.filter { !$0.isExternal && [.running, .waiting, .queue].contains($0.status) && !(store.template($0.templateId)?.stages.isEmpty ?? true) }
        let liveRoles = Set(store.liveAgents.map(\.roleId))

        var nodes: [Node] = []
        for t in active {
            let st = store.template(t.templateId).flatMap { t.currentStage < $0.stages.count ? $0.stages[t.currentStage].name : nil } ?? ""
            nodes.append(Node(id: "t\(t.id)", col: 0, title: t.title, sub: "\(t.status == .waiting ? "ждёт тебя" : "работает") · \(st)",
                              seed: nil, color: Palette.status(t.status), live: t.status == .running, taskId: t.id))
        }
        for f in flows {
            nodes.append(Node(id: "f" + f.id, col: 1, title: f.name, sub: "\(f.stages.count) этапов · \(store.tasks.filter { $0.templateId == f.id && !$0.isExternal }.count) задач", seed: nil, color: Palette.running))
        }
        for k in roleOrder {
            guard let r = roles[k] else { continue }
            nodes.append(Node(id: "r" + k, col: 2, title: r.name, sub: "\(r.engine.title) · \(ModelCatalog.label(r.engine, r.model))",
                              seed: "pult-\(k)", color: r.engine.color, live: liveRoles.contains(k)))
        }
        let claudeComps = ext.allComponents.filter { $0.source != "Codex" }
        nodes.append(Node(id: "eclaude", col: 3, title: "Claude Code",
                          sub: ext.plugins.isEmpty ? "загружаю…" : "\(ext.plugins.filter(\.enabled).count) плагинов · \(claudeComps.filter { $0.kind == "skill" }.count) скилов · \(ext.mcp.filter { !$0.scope.hasPrefix("Codex") }.count) MCP · \(ext.hooks.count) хуков",
                          seed: nil, color: Palette.claude))
        nodes.append(Node(id: "ecodex", col: 3, title: "Codex",
                          sub: "\(ext.allComponents.filter { $0.source == "Codex" && $0.kind == "skill" }.count) скилов · \(ext.mcp.filter { $0.scope.hasPrefix("Codex") }.count) MCP",
                          seed: nil, color: Color(hex: 0xD6DAE0)))
        nodes.append(Node(id: "egemini", col: 3, title: "Gemini",
                          sub: "Gemini CLI · ~/.gemini", seed: nil, color: Palette.gemini))

        // рёбра
        var edges: [(String, String, String, Bool)] = []   // from, to, подпись, живое
        for t in active { edges.append(("t\(t.id)", "f" + t.templateId, "", t.status == .running)) }
        for f in flows {
            for k in f.stages.map(\.role).reduce(into: [String](), { if !$0.contains($1) { $0.append($1) } }) {
                let names = f.stages.filter { $0.role == k }.map(\.name).joined(separator: ", ")
                let live = active.contains { t in t.templateId == f.id && t.status == .running &&
                    (store.template(t.templateId).map { t.currentStage < $0.stages.count && $0.stages[t.currentStage].role == k } ?? false) }
                edges.append(("f" + f.id, "r" + k, names, live))
            }
        }
        for k in roleOrder { if let r = roles[k] { edges.append(("r" + k, "e" + r.engine.rawValue, "", liveRoles.contains(k))) } }

        let pos = layout(nodes)
        let width = pad * 2 + 4 * w + 3 * gapX
        let height = (pos.values.map(\.y).max() ?? 0) + h + pad

        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Карта агентов").font(.system(size: 17, weight: .semibold))
                Text("задачи → флоу → агенты → движки · клик по флоу или агенту — подсветка связей").font(.system(size: 12)).foregroundStyle(Palette.muted)
                Spacer()
                if selected != nil { Button("Снять выделение") { selected = nil } }
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    ForEach(Array(["Сейчас в работе", "Флоу", "Агенты (роли)", "Движки и подключения"].enumerated()), id: \.offset) { i, c in
                        Text(c.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(Palette.faint)
                            .offset(x: pad + CGFloat(i) * (w + gapX), y: 10)
                    }
                    Canvas { ctx, _ in
                        for e in edges {
                            guard let a = pos[e.0], let b = pos[e.1] else { continue }
                            let hl = selected == nil || e.0 == selected || e.1 == selected
                            var p = Path()
                            let s = CGPoint(x: a.x + w, y: a.y + h / 2), t = CGPoint(x: b.x, y: b.y + h / 2)
                            p.move(to: s)
                            p.addCurve(to: t, control1: CGPoint(x: s.x + gapX / 2, y: s.y), control2: CGPoint(x: t.x - gapX / 2, y: t.y))
                            let color: Color = e.3 ? Palette.running : Color(hex: 0x4A5059)
                            ctx.stroke(p, with: .color(color.opacity(hl ? 1 : 0.15)), style: StrokeStyle(lineWidth: e.3 ? 2.5 : 1.2, dash: e.3 ? [] : [4, 3]))
                        }
                    }
                    .frame(width: width, height: height)
                    ForEach(nodes) { n in
                        if let p = pos[n.id] {
                            nodeView(n, dim: !isLit(n.id, edges))
                                .frame(width: w, height: h)
                                .offset(x: p.x, y: p.y)
                                .onTapGesture {
                                    if let tid = n.taskId { openTask = tid } else { selected = selected == n.id ? nil : n.id }
                                }
                        }
                    }
                }
                .frame(width: width, height: height, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let sel = selected, sel.hasPrefix("f"), let f = store.template(String(sel.dropFirst())) { flowStrip(f, roles) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { if ext.plugins.isEmpty { await ext.load(projects: store.projects) } }
    }

    private func isLit(_ id: String, _ edges: [(String, String, String, Bool)]) -> Bool {
        guard let s = selected else { return true }
        return id == s || edges.contains { ($0.0 == s && $0.1 == id) || ($0.1 == s && $0.0 == id) }
    }

    /// Колонки слева направо, внутри колонки — сверху вниз, колонки центрируются по самой высокой.
    private func layout(_ nodes: [Node]) -> [String: CGPoint] {
        var out: [String: CGPoint] = [:]
        let counts = (0..<4).map { c in nodes.filter { $0.col == c }.count }
        let maxCount = counts.max() ?? 1
        for c in 0..<4 {
            let list = nodes.filter { $0.col == c }
            let colH = CGFloat(list.count) * (h + gapY)
            let top = pad + 24 + (CGFloat(maxCount) * (h + gapY) - colH) / 2
            for (i, n) in list.enumerated() {
                out[n.id] = CGPoint(x: pad + CGFloat(c) * (w + gapX), y: top + CGFloat(i) * (h + gapY))
            }
        }
        return out
    }

    private func nodeView(_ n: Node, dim: Bool) -> some View {
        HStack(spacing: 10) {
            if let seed = n.seed { Avatar(seed: seed, size: 36, ring: n.live ? Palette.running : nil) }
            else { RoundedRectangle(cornerRadius: 3).fill(n.color).frame(width: 6, height: 34) }
            VStack(alignment: .leading, spacing: 2) {
                Text(n.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(n.sub).font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(2)
            }
            Spacer(minLength: 0)
            if n.live { Circle().fill(Palette.running).frame(width: 7, height: 7) }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(selected == n.id ? Color(hex: 0x24304A) : Palette.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(n.live ? Palette.running : (selected == n.id ? Color(hex: 0x3A4A66) : Palette.border)))
        .opacity(dim ? 0.3 : 1)
        .contentShape(Rectangle())
    }

    /// Этапы выбранного флоу по порядку: кто делает, кто проверяет, сколько раундов спора.
    private func flowStrip(_ f: FlowTemplate, _ roles: [String: AgentRole]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(Palette.border)
            Text("«\(f.name)» — \(f.summary)").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 24)
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(Array(f.stages.enumerated()), id: \.offset) { i, st in
                        let r = roles[st.role]
                        HStack(spacing: 8) {
                            Avatar(seed: "pult-\(st.role)", size: 28)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(i + 1). \(st.name)").font(.system(size: 12, weight: .semibold))
                                Text("\(r?.name ?? st.role) · \(r.map { "\($0.engine.title) \($0.model)" } ?? "нет роли")").font(.system(size: 10)).foregroundStyle(Palette.muted)
                                if st.kind == "review" {
                                    Text("проверяет «\(f.stages.first { $0.id == st.reviews }?.name ?? "")», до \(st.maxRounds) раундов").font(.system(size: 10)).foregroundStyle(Palette.waiting)
                                }
                            }
                        }
                        .padding(8).background(Palette.card, in: RoundedRectangle(cornerRadius: 8))
                        if i < f.stages.count - 1 { Image(systemName: "arrow.right").foregroundStyle(Palette.faint) }
                    }
                }.padding(.horizontal, 24).padding(.bottom, 14)
            }
        }
    }
}
