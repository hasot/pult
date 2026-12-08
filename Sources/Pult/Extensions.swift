import Foundation

// MARK: - Всё, что подключено к агентам: плагины, маркетплейсы, скилы, агенты, команды, MCP, хуки (Claude Code + Codex)

struct ExtComponent: Identifiable, Hashable {
    var id: String { path + "#" + name }
    let kind: String          // skill | agent | command
    let name: String
    let description: String
    let path: String
    let source: String        // «мои», id плагина, «проект X», «Codex»
}

struct PluginInfo: Identifiable, Hashable {
    let id: String            // name@marketplace
    let version: String
    let scope: String         // user | local | project | synced
    let enabled: Bool
    let installPath: String
    let lastUpdated: String
    let projectPath: String?
    let mcp: [String]
    var components: [ExtComponent] = []
    var hookEvents: [String] = []
    var name: String { String(id.split(separator: "@").first ?? "") }
    var marketplace: String { id.split(separator: "@").dropFirst().joined(separator: "@") }
    var key: String { id + "|" + scope + "|" + (projectPath ?? "") }
}

struct MarketInfo: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let source: String
    let location: String
    var available = 0
    var updatedAt: Date?
}

struct AvailablePlugin: Identifiable, Hashable {
    let id: String
    let name: String
    let description: String
    let marketplace: String
    let installs: Int
}

struct McpServerInfo: Identifiable, Hashable {
    var id: String { scope + "/" + name }
    let name: String
    let scope: String         // мой (все папки) | папка … | проект … | плагин … | Codex
    let target: String        // команда или URL, без секретов
    var status: String? = nil
}

struct HookInfo: Identifiable, Hashable {
    var id: String { source + event + matcher + command }
    let event: String
    let matcher: String
    let command: String
    let source: String        // «мои настройки» или плагин
}

@MainActor
final class ExtensionsModel: ObservableObject {
    @Published var plugins: [PluginInfo] = []
    @Published var markets: [MarketInfo] = []
    @Published var available: [AvailablePlugin] = []
    @Published var userComponents: [ExtComponent] = []    // мои + проекты + Codex
    @Published var mcp: [McpServerInfo] = []
    @Published var hooks: [HookInfo] = []
    @Published var alwaysOn: [String: Int] = [:]          // id плагина → токенов в каждой сессии
    @Published var busy: Set<String> = []
    @Published var log: String?
    @Published var loading = false
    @Published var checkingMcp = false

    nonisolated private static let home = Paths.home

    var allComponents: [ExtComponent] { userComponents + plugins.filter(\.enabled).flatMap(\.components) }
    /// Сколько токенов включённые плагины добавляют в каждую сессию (локальные по папкам не считаем).
    var totalAlwaysOn: Int { Set(plugins.filter { $0.enabled && $0.scope != "local" }.map(\.id)).compactMap { alwaysOn[$0] }.reduce(0, +) }

    func load(projects: [Project]) async {
        loading = true
        defer { loading = false }
        let paths = projects.map(\.path)
        let r = await Task.detached { Self.scan(projectPaths: paths) }.value
        plugins = r.plugins; markets = r.markets; available = r.available
        userComponents = r.components; mcp = r.mcp; hooks = r.hooks
        Task { await loadCosts() }
    }

    /// «Всегда в контексте» по каждому включённому плагину — из `claude plugin details`.
    private func loadCosts() async {
        for p in plugins where p.enabled && alwaysOn[p.id] == nil {
            let id = p.id
            let out = await Task.detached { shell(["claude", "plugin", "details", id]).out }.value
            if let r = out.range(of: #"Always-on:\s+~?[\d,.]+k?"#, options: .regularExpression) {
                let m = String(out[r]).replacingOccurrences(of: ",", with: "")
                let num = Double(m.replacingOccurrences(of: #"[^\d.]"#, with: "", options: .regularExpression)) ?? 0
                alwaysOn[id] = Int(m.hasSuffix("k") ? num * 1000 : num)
            }
        }
    }

    // MARK: Действия — через CLI Claude Code, как руками в терминале

    func run(_ key: String, _ args: [String], projects: [Project]) async {
        busy.insert(key)
        let r = await Task.detached { shell(["claude"] + args, cwd: Paths.home) }.value
        busy.remove(key)
        let tail = r.out.split(separator: "\n").suffix(3).joined(separator: "\n")
        log = (r.code == 0 ? "✓ " : "⚠︎ ") + "claude " + args.joined(separator: " ") + (tail.isEmpty ? "" : "\n" + tail)
        alwaysOn = [:]
        await load(projects: projects)
    }

    func setEnabled(_ p: PluginInfo, _ on: Bool, projects: [Project]) async {
        var args = ["plugin", on ? "enable" : "disable", p.id]
        if p.scope == "local" || p.scope == "project" { args += ["--scope", p.scope] }
        await run(p.key, args, projects: projects)
    }

    /// Проверка MCP: `claude mcp list` поднимает каждый сервер и говорит, подключился ли.
    func checkMcp() async {
        checkingMcp = true
        let out = await Task.detached { shell(["claude", "mcp", "list"], cwd: Paths.home).out }.value
        checkingMcp = false
        var st: [String: String] = [:]
        for line in out.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":"), let dash = line.range(of: " - ", options: .backwards) else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            st[name] = String(line[dash.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        for i in mcp.indices where !mcp[i].scope.hasPrefix("Codex") {
            let n = mcp[i].name
            mcp[i].status = st[n] ?? st.first { $0.key.hasSuffix(":" + n) || $0.key.hasSuffix(n) }?.value
        }
    }

    // MARK: Сканирование (вне главного потока)

    private struct ScanResult {
        var plugins: [PluginInfo] = []
        var markets: [MarketInfo] = []
        var available: [AvailablePlugin] = []
        var components: [ExtComponent] = []
        var mcp: [McpServerInfo] = []
        var hooks: [HookInfo] = []
    }

    nonisolated private static func scan(projectPaths: [String]) -> ScanResult {
        var r = ScanResult()
        let fm = FileManager.default

        // плагины + каталог маркетплейсов
        if let d = shell(["claude", "plugin", "list", "--json", "--available"], cwd: home).out.data(using: .utf8),
           let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
            for p in o["installed"] as? [[String: Any]] ?? [] {
                let path = p["installPath"] as? String ?? ""
                var info = PluginInfo(id: p["id"] as? String ?? "?", version: p["version"] as? String ?? "",
                                      scope: p["scope"] as? String ?? "", enabled: p["enabled"] as? Bool ?? false,
                                      installPath: path, lastUpdated: p["lastUpdated"] as? String ?? "",
                                      projectPath: p["projectPath"] as? String,
                                      mcp: ((p["mcpServers"] as? [String: Any]) ?? [:]).keys.sorted())
                info.components = components(in: path, source: info.id)
                let hj = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path + "/hooks/hooks.json")))) as? [String: Any]
                let hk = (hj?["hooks"] as? [String: Any]) ?? [:]
                info.hookEvents = hk.keys.sorted()
                r.hooks += hookList(hk, source: info.name)
                for (name, v) in (p["mcpServers"] as? [String: Any]) ?? [:] {
                    r.mcp.append(McpServerInfo(name: name, scope: "плагин \(info.name)", target: target(v as? [String: Any] ?? [:])))
                }
                r.plugins.append(info)
            }
            var counts: [String: Int] = [:]
            for a in o["available"] as? [[String: Any]] ?? [] {
                let m = a["marketplaceName"] as? String ?? ""
                counts[m, default: 0] += 1
                r.available.append(AvailablePlugin(id: a["pluginId"] as? String ?? "", name: a["name"] as? String ?? "",
                                                   description: a["description"] as? String ?? "", marketplace: m,
                                                   installs: (a["installCount"] as? NSNumber)?.intValue ?? 0))
            }
            if let md = shell(["claude", "plugin", "marketplace", "list", "--json"], cwd: home).out.data(using: .utf8),
               let arr = (try? JSONSerialization.jsonObject(with: md)) as? [[String: Any]] {
                for m in arr {
                    let loc = m["installLocation"] as? String ?? ""
                    let name = m["name"] as? String ?? ""
                    let upd = (try? fm.attributesOfItem(atPath: loc + "/.git/FETCH_HEAD")[.modificationDate] as? Date)
                        ?? (try? fm.attributesOfItem(atPath: loc)[.modificationDate] as? Date)
                    r.markets.append(MarketInfo(name: name, source: (m["repo"] as? String) ?? (m["url"] as? String) ?? (m["path"] as? String) ?? (m["source"] as? String ?? ""),
                                                location: loc, available: counts[name] ?? 0, updatedAt: upd))
                }
            }
        }
        r.plugins.sort { ($0.enabled ? 0 : 1, $0.id) < ($1.enabled ? 0 : 1, $1.id) }

        // мои скилы / агенты / команды, проектные, Codex
        r.components += components(in: home + "/.claude", source: "мои")
        for p in projectPaths {
            r.components += components(in: p + "/.claude", source: "проект " + (p as NSString).lastPathComponent)
        }
        r.components += components(in: home + "/.codex", source: "Codex")

        // MCP: мои (все папки), по папкам, проектные .mcp.json, Codex
        if let cj = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: home + "/.claude.json")))) as? [String: Any] {
            for (n, v) in (cj["mcpServers"] as? [String: Any]) ?? [:] {
                r.mcp.append(McpServerInfo(name: n, scope: "мой — во всех папках", target: target(v as? [String: Any] ?? [:])))
            }
            for (path, pv) in (cj["projects"] as? [String: Any]) ?? [:] {
                for (n, v) in ((pv as? [String: Any])?["mcpServers"] as? [String: Any]) ?? [:] {
                    r.mcp.append(McpServerInfo(name: n, scope: "папка " + path.replacingOccurrences(of: home, with: "~"), target: target(v as? [String: Any] ?? [:])))
                }
            }
        }
        for p in projectPaths {
            if let pj = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: p + "/.mcp.json")))) as? [String: Any] {
                for (n, v) in (pj["mcpServers"] as? [String: Any]) ?? [:] {
                    r.mcp.append(McpServerInfo(name: n, scope: "проект " + (p as NSString).lastPathComponent, target: target(v as? [String: Any] ?? [:])))
                }
            }
        }
        r.mcp += codexMcp()
        r.mcp.sort { ($0.scope, $0.name) < ($1.scope, $1.name) }

        // мои хуки
        if let s = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: home + "/.claude/settings.json")))) as? [String: Any] {
            r.hooks = hookList((s["hooks"] as? [String: Any]) ?? [:], source: "мои настройки") + r.hooks
        }
        return r
    }

    nonisolated private static func components(in root: String, source: String) -> [ExtComponent] {
        let fm = FileManager.default
        var out: [ExtComponent] = []
        for dir in (try? fm.contentsOfDirectory(atPath: root + "/skills")) ?? [] where !dir.hasPrefix(".") {
            let f = root + "/skills/" + dir + "/SKILL.md"
            guard fm.fileExists(atPath: f) else { continue }
            let fmv = frontmatter(f)
            out.append(ExtComponent(kind: "skill", name: fmv["name"] ?? dir, description: fmv["description"] ?? "", path: f, source: source))
        }
        for (kind, sub) in [("agent", "agents"), ("command", "commands")] {
            for f in (try? fm.contentsOfDirectory(atPath: root + "/" + sub)) ?? [] where f.hasSuffix(".md") {
                let p = root + "/" + sub + "/" + f
                let fmv = frontmatter(p)
                out.append(ExtComponent(kind: kind, name: fmv["name"] ?? String(f.dropLast(3)), description: fmv["description"] ?? "", path: p, source: source))
            }
        }
        return out
    }

    nonisolated private static func frontmatter(_ path: String) -> [String: String] {
        guard let h = FileHandle(forReadingAtPath: path) else { return [:] }
        let d = h.readData(ofLength: 4096); try? h.close()
        guard let t = String(data: d, encoding: .utf8), t.hasPrefix("---") else { return [:] }
        var out: [String: String] = [:]
        for line in t.split(separator: "\n").dropFirst() {
            if line.hasPrefix("---") { break }
            guard let c = line.firstIndex(of: ":"), !line.hasPrefix(" ") else { continue }
            let k = String(line[..<c]).trimmingCharacters(in: .whitespaces)
            var v = String(line[line.index(after: c)...]).trimmingCharacters(in: .whitespaces)
            if v.hasPrefix("\"") && v.hasSuffix("\"") && v.count > 1 { v = String(v.dropFirst().dropLast()) }
            if v == ">" || v == "|" || v == ">-" { v = "" }
            out[k] = v
        }
        return out
    }

    nonisolated private static func hookList(_ h: [String: Any], source: String) -> [HookInfo] {
        var out: [HookInfo] = []
        for (event, v) in h {
            for g in v as? [[String: Any]] ?? [] {
                let matcher = g["matcher"] as? String ?? ""
                for x in g["hooks"] as? [[String: Any]] ?? [] {
                    out.append(HookInfo(event: event, matcher: matcher, command: x["command"] as? String ?? (x["type"] as? String ?? ""), source: source))
                }
            }
        }
        return out.sorted { ($0.event, $0.command) < ($1.event, $1.command) }
    }

    /// Команда или URL сервера — без env/заголовков (там бывают ключи).
    nonisolated private static func target(_ v: [String: Any]) -> String {
        if let u = v["url"] as? String { return "\(v["type"] as? String ?? "http") · \(u)" }
        let cmd = ([v["command"] as? String ?? ""] + (v["args"] as? [String] ?? [])).joined(separator: " ")
        return cmd.replacingOccurrences(of: home, with: "~")
    }

    nonisolated private static func codexMcp() -> [McpServerInfo] {
        guard let t = try? String(contentsOfFile: home + "/.codex/config.toml", encoding: .utf8) else { return [] }
        var out: [McpServerInfo] = []
        var cur: String?
        var cmd = ""
        func flush() { if let c = cur { out.append(McpServerInfo(name: c, scope: "Codex", target: cmd)) } }
        for line in t.split(separator: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("[mcp_servers.") {
                let name = String(l.dropFirst("[mcp_servers.".count).dropLast())
                if name.contains(".") { continue }   // [mcp_servers.x.env]
                flush(); cur = name; cmd = ""
            } else if l.hasPrefix("[") {
                flush(); cur = nil
            } else if cur != nil, l.hasPrefix("command") || l.hasPrefix("url") {
                cmd = l.split(separator: "=", maxSplits: 1).last.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) } ?? ""
            }
        }
        flush()
        return out
    }
}
