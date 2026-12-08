import SwiftUI

/// «Карта» плагинов и навыков: откуда что пришло и что получают движки — столбиками, как карта агентов.
/// маркетплейсы → плагины и свои источники → что они дают (скилы, агенты, команды, MCP, хуки) → Claude Code / Codex.
/// Толщина связи — сколько штук; клик по узлу — подсветка связей и состав внизу.
struct ExtensionsMapView: View {
    @EnvironmentObject var ext: ExtensionsModel
    @State private var selected: String?

    private let h: CGFloat = 50, gapX: CGFloat = 64, gapY: CGFloat = 8, pad: CGFloat = 24

    private struct Node: Identifiable {
        let id: String
        let col: Int
        let title: String
        let sub: String
        let color: Color
        var dim = false
        var tokens = 0
        var icon: String? = nil
    }
    private struct Edge { let from: String; let to: String; let count: Int; let on: Bool }

    private static let kinds: [(String, String, String)] = [
        ("skill", "Скилы", "sparkles"), ("agent", "Агенты", "person.2"), ("command", "Команды", "slash.circle"),
        ("mcp", "MCP-серверы", "server.rack"), ("hook", "Хуки", "bolt.horizontal"),
    ]

    /// Плагин может стоять в нескольких scope — на карте один узел, включён, если включён хоть где-то.
    private var plugins: [PluginInfo] {
        var seen: [String: PluginInfo] = [:]
        for p in ext.plugins where seen[p.id] == nil || (p.enabled && !(seen[p.id]!.enabled)) { seen[p.id] = p }
        return seen.values.sorted { a, b in
            a.enabled != b.enabled ? a.enabled : (ext.alwaysOn[a.id] ?? 0, a.id) > (ext.alwaysOn[b.id] ?? 0, b.id)
        }
    }

    /// Свои источники (не плагины): мои ~/.claude, проекты, Codex.
    private func sourceKey(_ s: String) -> String { s.hasPrefix("проект") ? "проекты" : s }

    private func pluginCounts(_ p: PluginInfo) -> [String: Int] {
        var c = Dictionary(grouping: p.components, by: \.kind).mapValues(\.count)
        c["mcp"] = p.mcp.count
        c["hook"] = ext.hooks.filter { $0.source == p.name }.count
        return c.filter { $0.value > 0 }
    }

    private var sourceCounts: [String: [String: Int]] {
        var out: [String: [String: Int]] = [:]
        for c in ext.userComponents { out[sourceKey(c.source), default: [:]][c.kind, default: 0] += 1 }
        for m in ext.mcp where !m.scope.hasPrefix("плагин") {
            let k = m.scope.hasPrefix("Codex") ? "Codex" : (m.scope.hasPrefix("проект") ? "проекты" : "мои")
            out[k, default: [:]]["mcp", default: 0] += 1
        }
        let pluginNames = Set(ext.plugins.map(\.name))
        for hk in ext.hooks where !pluginNames.contains(hk.source) { out["мои", default: [:]]["hook", default: 0] += 1 }
        return out
    }

    var body: some View {
        GeometryReader { geo in
            content(max(190, (geo.size.width - pad * 2 - gapX * 3) / 4))
        }
    }

    private static let forms: [String: [String]] = [   // 1 скил · 2 скила · 5 скилов
        "skill": ["скил", "скила", "скилов"], "agent": ["агент", "агента", "агентов"], "command": ["команда", "команды", "команд"],
        "mcp": ["MCP", "MCP", "MCP"], "hook": ["хук", "хука", "хуков"],
    ]
    private static func plural(_ n: Int, _ f: [String]) -> String {
        let a = n % 100, b = n % 10
        return "\(n) " + (a >= 11 && a <= 14 ? f[2] : (b == 1 ? f[0] : (b >= 2 && b <= 4 ? f[1] : f[2])))
    }
    private func countText(_ c: [String: Int]) -> String {
        Self.kinds.compactMap { k in c[k.0].map { Self.plural($0, Self.forms[k.0]!) } }.joined(separator: " · ")
    }

    private func content(_ w: CGFloat) -> some View {
        let ps = plugins
        let srcs = sourceCounts
        var nodes: [Node] = []
        var edges: [Edge] = []

        // 0 — маркетплейсы
        for m in ext.markets {
            let installed = ps.filter { $0.marketplace == m.name }
            nodes.append(Node(id: "m" + m.name, col: 0, title: m.name,
                              sub: "установлено \(installed.count)" + (m.available > 0 ? " из \(m.available)" : ""),
                              color: Color(hex: 0x8A7CF0), icon: "shippingbox"))
            for p in installed { edges.append(Edge(from: "m" + m.name, to: "p" + p.id, count: 1, on: p.enabled)) }
        }
        // 1 — плагины и свои источники
        for p in ps {
            let c = pluginCounts(p)
            let parts = countText(c)
            nodes.append(Node(id: "p" + p.id, col: 1, title: p.name,
                              sub: (p.enabled ? "" : "выключен · ") + (parts.isEmpty ? "пусто" : parts),
                              color: p.enabled ? Palette.claude : Palette.faint, dim: !p.enabled, tokens: ext.alwaysOn[p.id] ?? 0, icon: "puzzlepiece.extension"))
            for (k, n) in c { edges.append(Edge(from: "p" + p.id, to: "k" + k, count: n, on: p.enabled)) }
        }
        for s in ["мои", "проекты", "Codex"] {
            guard let c = srcs[s], !c.isEmpty else { continue }
            let title = s == "мои" ? "Мои (~/.claude)" : (s == "проекты" ? "Проекты (.claude в репо)" : "Codex (~/.codex)")
            nodes.append(Node(id: "s" + s, col: 1, title: title, sub: countText(c), color: Palette.done, icon: "folder"))
            for (k, n) in c { edges.append(Edge(from: "s" + s, to: (s == "Codex" ? "x" : "k") + k, count: n, on: true)) }
        }
        // 2 — что дают (у Codex свои узлы, чтобы было видно, что куда)
        let claudeTotals = Dictionary(grouping: edges.filter { $0.to.hasPrefix("k") && $0.on }, by: \.to).mapValues { $0.reduce(0) { $0 + $1.count } }
        for k in Self.kinds {
            let n = claudeTotals["k" + k.0] ?? 0
            nodes.append(Node(id: "k" + k.0, col: 2, title: k.1, sub: "\(n) в каждой сессии Claude Code", color: Palette.claude, icon: k.2))
            edges.append(Edge(from: "k" + k.0, to: "eclaude", count: n, on: n > 0))
        }
        let codexTotals = srcs["Codex"] ?? [:]
        for k in Self.kinds where (codexTotals[k.0] ?? 0) > 0 {
            nodes.append(Node(id: "x" + k.0, col: 2, title: k.1 + " · Codex", sub: "\(codexTotals[k.0]!) у Codex", color: Color(hex: 0xD6DAE0), icon: k.2))
            edges.append(Edge(from: "x" + k.0, to: "ecodex", count: codexTotals[k.0]!, on: true))
        }
        // 3 — движки
        nodes.append(Node(id: "eclaude", col: 3, title: "Claude Code",
                          sub: "\(ps.filter(\.enabled).count) плагинов · ~\(ext.totalAlwaysOn / 1000)k ток. в каждой сессии", color: Palette.claude, icon: "terminal"))
        nodes.append(Node(id: "ecodex", col: 3, title: "Codex", sub: "\(codexTotals.values.reduce(0, +)) подключено", color: Color(hex: 0xD6DAE0), icon: "terminal"))

        let pos = layout(nodes, w)
        let width = pad * 2 + 4 * w + 3 * gapX
        let height = (pos.values.map(\.y).max() ?? 0) + h + pad
        let maxTokens = max(1, nodes.map(\.tokens).max() ?? 1)

        return VStack(spacing: 0) {
            ScrollView(.vertical) {
                ZStack(alignment: .topLeading) {
                    ForEach(Array(["Маркетплейсы", "Плагины и свои источники", "Что дают", "Кто получает"].enumerated()), id: \.offset) { i, c in
                        Text(c.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(Palette.faint)
                            .offset(x: pad + CGFloat(i) * (w + gapX), y: 10)
                    }
                    Canvas { ctx, _ in
                        for e in edges {
                            guard let a = pos[e.from], let b = pos[e.to] else { continue }
                            let lit = selected == nil || e.from == selected || e.to == selected
                            var p = Path()
                            let s = CGPoint(x: a.x + w, y: a.y + h / 2), t = CGPoint(x: b.x, y: b.y + h / 2)
                            p.move(to: s)
                            p.addCurve(to: t, control1: CGPoint(x: s.x + gapX / 2, y: s.y), control2: CGPoint(x: t.x - gapX / 2, y: t.y))
                            let width = e.on ? min(9, 1 + log2(Double(e.count) + 1) * 1.1) : 1
                            let color = e.on ? (selected != nil && lit ? Palette.running : Color(hex: 0x56606C)) : Color(hex: 0x3A3F47)
                            ctx.stroke(p, with: .color(color.opacity(lit ? 0.9 : 0.12)),
                                       style: StrokeStyle(lineWidth: width, lineCap: .round, dash: e.on ? [] : [4, 3]))
                        }
                    }
                    .frame(width: width, height: height)
                    ForEach(nodes) { n in
                        if let p = pos[n.id] {
                            nodeView(n, maxTokens: maxTokens, lit: isLit(n.id, edges))
                                .frame(width: w, height: h)
                                .offset(x: p.x, y: p.y)
                                .onTapGesture { selected = selected == n.id ? nil : n.id }
                        }
                    }
                }
                .frame(width: width, height: height, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, 4)
            if let sel = selected { detail(sel).transition(.move(edge: .bottom)) }
        }
    }

    private func isLit(_ id: String, _ edges: [Edge]) -> Bool {
        guard let s = selected else { return true }
        return id == s || edges.contains { ($0.from == s && $0.to == id) || ($0.to == s && $0.from == id) }
    }

    private func layout(_ nodes: [Node], _ w: CGFloat) -> [String: CGPoint] {
        var out: [String: CGPoint] = [:]
        let maxCount = (0..<4).map { c in nodes.filter { $0.col == c }.count }.max() ?? 1
        for c in 0..<4 {
            let list = nodes.filter { $0.col == c }
            let top = pad + 24 + (CGFloat(maxCount - list.count) * (h + gapY)) / 2
            for (i, n) in list.enumerated() { out[n.id] = CGPoint(x: pad + CGFloat(c) * (w + gapX), y: top + CGFloat(i) * (h + gapY)) }
        }
        return out
    }

    private func nodeView(_ n: Node, maxTokens: Int, lit: Bool) -> some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 3).fill(n.color).frame(width: 4, height: 30)
            if let i = n.icon { Image(systemName: i).font(.system(size: 12)).foregroundStyle(Palette.muted).frame(width: 16) }
            VStack(alignment: .leading, spacing: 2) {
                Text(n.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(n.sub).font(.system(size: 10)).foregroundStyle(Palette.muted).lineLimit(1)
                if n.tokens > 0 {
                    // сколько плагин съедает контекста в каждой сессии
                    GeometryReader { g in
                        Capsule().fill(Palette.waiting.opacity(n.dim ? 0.3 : 0.8))
                            .frame(width: max(3, g.size.width * CGFloat(n.tokens) / CGFloat(maxTokens)), height: 3)
                    }.frame(height: 3)
                }
            }
            Spacer(minLength: 0)
            if n.tokens > 0 { Text("\(fmt(n.tokens)) ток.").font(.system(size: 10, design: .monospaced)).foregroundStyle(Palette.waiting.opacity(n.dim ? 0.5 : 1)) }
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(selected == n.id ? Color(hex: 0x24304A) : Palette.card, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(selected == n.id ? Color(hex: 0x3A4A66) : Palette.border))
        .opacity(!lit ? 0.25 : (n.dim ? 0.55 : 1))
        .contentShape(Rectangle())
        .help(n.tokens > 0 ? "~\(n.tokens) токенов в каждой сессии" : n.sub)
    }

    // MARK: состав выбранного узла

    private func detail(_ sel: String) -> some View {
        let (title, groups): (String, [(String, [String])]) = {
            let key = String(sel.dropFirst())
            switch sel.first {
            case "p":
                guard let p = plugins.first(where: { $0.id == key }) else { return ("", []) }
                var g = Self.kinds.prefix(3).map { k in (k.1, p.components.filter { $0.kind == k.0 }.map(\.name)) }
                g.append(("MCP", p.mcp))
                g.append(("Хуки", Array(Set(ext.hooks.filter { $0.source == p.name }.map(\.event))).sorted()))
                return ("\(p.name) · \(p.marketplace) · v\(p.version) · \(p.enabled ? "включён" : "выключен")" + ((ext.alwaysOn[p.id] ?? 0) > 0 ? " · ~\(fmt(ext.alwaysOn[p.id]!)) ток. в каждой сессии" : ""), g)
            case "s":
                let comps = ext.userComponents.filter { sourceKey($0.source) == key }
                var g = Self.kinds.prefix(3).map { k in (k.1, comps.filter { $0.kind == k.0 }.map(\.name)) }
                g.append(("MCP", ext.mcp.filter { m in
                    key == "Codex" ? m.scope.hasPrefix("Codex") : (key == "проекты" ? m.scope.hasPrefix("проект") : !m.scope.hasPrefix("плагин") && !m.scope.hasPrefix("Codex") && !m.scope.hasPrefix("проект"))
                }.map(\.name)))
                return (key == "мои" ? "Мои ~/.claude" : key, g)
            case "k", "x":
                let codex = sel.first == "x"
                let kindTitle = Self.kinds.first { $0.0 == key }?.1 ?? key
                var by: [(String, [String])] = []
                if !codex {
                    for p in plugins where p.enabled {
                        let n = pluginCounts(p)[key] ?? 0
                        if n > 0 { by.append((p.name, ["\(n)"])) }
                    }
                }
                for (s, c) in sourceCounts where (s == "Codex") == codex { if let n = c[key] { by.append((s, ["\(n)"])) } }
                return ("\(kindTitle)\(codex ? " · Codex" : "") — откуда", by.sorted { Int($0.1[0]) ?? 0 > Int($1.1[0]) ?? 0 })
            case "m":
                return ("Маркетплейс \(key)", [("Установлено", plugins.filter { $0.marketplace == key }.map { $0.name + ($0.enabled ? "" : " (выкл.)") })])
            default:
                return ("", [])
            }
        }()
        return VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(Palette.border)
            HStack {
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("Закрыть") { selected = nil }.buttonStyle(.plain).foregroundStyle(Palette.muted).font(.system(size: 12))
            }.padding(.horizontal, 24)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(groups.filter { !$0.1.isEmpty }, id: \.0) { g in
                        HStack(alignment: .top, spacing: 10) {
                            Text(g.0).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.muted).frame(width: 150, alignment: .leading)
                            FlowRow(spacing: 4) {
                                ForEach(Array(g.1.prefix(80).enumerated()), id: \.offset) { _, x in
                                    Text(x).font(.system(size: 11)).padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(Palette.card, in: Capsule()).overlay(Capsule().stroke(Palette.border))
                                }
                                if g.1.count > 80 { Text("+\(g.1.count - 80)").font(.system(size: 11)).foregroundStyle(Palette.faint) }
                            }
                        }
                    }
                }.padding(.horizontal, 24).padding(.bottom, 14)
            }.frame(maxHeight: 220)
        }
    }
}
