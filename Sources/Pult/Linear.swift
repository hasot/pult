import Foundation
import SwiftUI

// MARK: - Модель зеркала Linear (только чтение: в Linear Пульт ничего не пишет)

struct LinearState: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var type: String        // triage | backlog | unstarted | started | completed | canceled
    var color: String
    var position: Double

    /// Порядок колонок как в Linear: сначала по типу, потом по позиции.
    var rank: Int {
        ["triage": 0, "backlog": 1, "unstarted": 2, "started": 3, "completed": 4, "canceled": 5][type] ?? 9
    }
}

struct LinearTeam: Codable, Hashable, Identifiable {
    var id: String
    var key: String
    var name: String
    var states: [LinearState]
}

struct LinearLabel: Codable, Hashable {
    var name: String
    var color: String
}

struct LinearIssue: Codable, Hashable, Identifiable {
    var id: String
    var identifier: String          // AGE-123
    var title: String
    var description: String
    var url: String
    var priority: Int               // 0 нет, 1 срочно, 2 высокий, 3 средний, 4 низкий
    var priorityLabel: String
    var estimate: Double?
    var updatedAt: String
    var state: LinearState
    var teamKey: String
    var labels: [LinearLabel]
    var projectName: String
    var cycle: String
}

extension LinearIssue {
    var ref: LinearRef {
        LinearRef(id: id, identifier: identifier, url: url, stateName: state.name, stateType: state.type,
                  stateColor: state.color, priority: priority, priorityLabel: priorityLabel, estimate: estimate,
                  labels: labels, teamKey: teamKey, projectName: projectName, cycle: cycle, description: description)
    }
    var isClosed: Bool { state.type == "completed" || state.type == "canceled" }
}

private struct LinearCache: Codable {
    var viewer: String = ""
    var teams: [LinearTeam] = []
    var issues: [LinearIssue] = []
    var lastSync: Date?
    var notes: [String: String] = [:]
    var linked: [LinearIssue]? = nil
}

/// Синхронизация Linear → Пульт: GraphQL API, личный ключ в Связке ключей, опрос раз в 3 минуты.
@MainActor
@Observable
final class LinearSync {
    var viewer = ""
    var teams: [LinearTeam] = []
    var issues: [LinearIssue] = []
    var notes: [String: String] = [:]
    var lastSync: Date?
    var error: String?
    var syncing = false
    var hasKey = false
    /// Откуда взят ключ: своя запись Пульта в Связке ключей или LINEAR_API_KEY из шелла (как у linear-cli).
    var keySource = ""

    @ObservationIgnored var onSynced: (() -> Void)?
    static let interval: TimeInterval = 180
    private static let keychainService = "pult-linear-api-key"
    @ObservationIgnored private var timer: Timer?
    private var cacheFile: URL { Paths.support.appendingPathComponent("linear.json") }

    init() {
        loadCache()
        refreshKeySource()
    }

    private func refreshKeySource() {
        let k = Self.readKey()
        hasKey = k != nil
        keySource = k?.source ?? ""
    }

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.sync() }
        }
        if !issues.isEmpty { onSynced?() }   // из кэша — сразу, без сети
        Task { await sync() }
    }

    // MARK: Ключ — в Связке ключей через `security` (без системных запросов после каждой пересборки)

    /// Свой ключ в Связке ключей главнее; иначе — тот же LINEAR_API_KEY, что у linear-cli и агентов.
    private static func readKey() -> (key: String, source: String)? {
        let r = shell(["security", "find-generic-password", "-s", keychainService, "-a", NSUserName(), "-w"])
        let k = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.code == 0 && !k.isEmpty { return (k, "Связка ключей") }
        if let e = UserEnv.merged["LINEAR_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty {
            return (e, "LINEAR_API_KEY из шелла")
        }
        return nil
    }

    func setKey(_ key: String) async {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        let r = shell(["security", "add-generic-password", "-U", "-s", Self.keychainService, "-a", NSUserName(),
                       "-l", "Пульт: Linear API key", "-w", k])
        if r.code != 0 { error = "Не удалось сохранить ключ в Связку ключей: \(r.out)"; return }
        refreshKeySource()
        await sync()
    }

    func clearKey() {
        shell(["security", "delete-generic-password", "-s", Self.keychainService, "-a", NSUserName()])
        refreshKeySource()
    }

    func setNote(_ issueId: String, _ text: String) {
        notes[issueId] = text.isEmpty ? nil : text
        saveCache()
    }

    // MARK: Опрос

    func sync() async {
        guard !syncing else { return }
        refreshKeySource()
        guard let key = Self.readKey()?.key else { return }
        syncing = true
        defer { syncing = false }
        do {
            let (who, teams) = try await fetchTeams(key)
            var all: [LinearIssue] = []
            var cursor: String? = nil
            for _ in 0..<5 {   // до 500 задач
                let (page, next) = try await fetchIssues(key, after: cursor)
                all += page
                guard let n = next else { break }
                cursor = n
            }
            let mine = Set(all.map(\.id))
            let extra = try await fetchByIds(key, (linkedIds?() ?? []).filter { !mine.contains($0) })
            // раз в 3 минуты; без изменений — не трогаю, иначе перерисовываются доска и все карточки с Linear
            if viewer != who { viewer = who }
            if self.teams != teams { self.teams = teams }
            if issues != all { issues = all }
            if linked != extra { linked = extra }
            lastSync = Date()
            error = nil
            saveCache()
            onSynced?()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func fetchTeams(_ key: String) async throws -> (String, [LinearTeam]) {
        let q = """
        query { viewer { name displayName teams(first: 50) { nodes { id key name states(first: 50) { nodes { id name type color position } } } } } }
        """
        let d = try await gql(key, q, [:])
        let v = d["viewer"] as? [String: Any] ?? [:]
        let nodes = (v["teams"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        let teams = nodes.map { t in
            LinearTeam(id: t["id"] as? String ?? "", key: t["key"] as? String ?? "", name: t["name"] as? String ?? "",
                       states: ((t["states"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).map(Self.state))
        }
        return ((v["displayName"] as? String) ?? (v["name"] as? String) ?? "", teams)
    }

    static let issueFields = """
    id identifier title description url priority priorityLabel estimate updatedAt
    state { id name type color position } team { key }
    labels { nodes { name color } } project { name } cycle { number name }
    """

    /// Задачи, к которым привязаны задачи Пульта, но не назначенные на меня (вставлены ссылкой) — тоже повторяем.
    var linked: [LinearIssue] = []
    @ObservationIgnored var linkedIds: (() -> [String])?

    private func fetchByIds(_ key: String, _ ids: [String]) async throws -> [LinearIssue] {
        guard !ids.isEmpty else { return [] }
        let q = "query($ids: [ID!]) { issues(first: 100, filter: { id: { in: $ids } }) { nodes { \(Self.issueFields) } } }"
        let d = try await gql(key, q, ["ids": ids])
        return ((d["issues"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).map(Self.issue)
    }

    /// Поиск для «Нового чата»: ссылка или ключ (PRO-892), просто номер (892 — во всех командах проекта) или слова из названия.
    func search(_ text: String, teamKeys: [String]) async throws -> [LinearIssue] {
        guard let key = Self.readKey()?.key else { throw LinearError("Нет ключа Linear") }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return [] }
        let teamFilter: Any = teamKeys.isEmpty ? NSNull() : ["team": ["key": ["in": teamKeys]]]
        if let r = t.range(of: #"[A-Za-z]{2,10}-\d+"#, options: .regularExpression) {
            let ident = t[r].uppercased()
            if let i = (issues + linked).first(where: { $0.identifier == ident }) { return [i] }
            let d = try await gql(key, "query($id: String!) { issue(id: $id) { \(Self.issueFields) } }", ["id": ident])
            guard let n = d["issue"] as? [String: Any] else { throw LinearError("Linear не нашёл \(ident)") }
            return [Self.issue(n)]
        }
        if let num = Int(t.trimmingCharacters(in: CharacterSet(charactersIn: "#"))) {
            var f: [String: Any] = ["number": ["eq": num]]
            if !teamKeys.isEmpty { f["team"] = ["key": ["in": teamKeys]] }
            let d = try await gql(key, "query($f: IssueFilter) { issues(first: 20, filter: $f) { nodes { \(Self.issueFields) } } }", ["f": f])
            return ((d["issues"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).map(Self.issue)
        }
        guard t.count >= 2 else { return [] }
        let d = try await gql(key, "query($t: String!, $f: IssueFilter) { searchIssues(term: $t, first: 20, filter: $f) { nodes { \(Self.issueFields) } } }",
                              ["t": t, "f": teamFilter])
        return ((d["searchIssues"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).map(Self.issue)
    }

    /// Быстрый поиск по уже загруженным задачам — пока идёт запрос в Linear.
    func localMatches(_ text: String, teamKeys: [String]) -> [LinearIssue] {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard !t.isEmpty else { return [] }
        let words = t.split(separator: " ").map(String.init)
        return (issues + linked).filter { i in
            guard teamKeys.isEmpty || teamKeys.contains(i.teamKey) else { return false }
            if Int(t) != nil { return i.identifier.hasSuffix("-" + t) }
            let hay = (i.identifier + " " + i.title).lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }

    /// Назначенные на меня: все незакрытые + закрытые за последние 2 недели.
    private func fetchIssues(_ key: String, after: String?) async throws -> ([LinearIssue], String?) {
        let q = """
        query($after: String) { viewer { assignedIssues(first: 100, after: $after, orderBy: updatedAt,
          filter: { or: [ { state: { type: { nin: ["completed", "canceled"] } } }, { updatedAt: { gt: "-P14D" } } ] }) {
            nodes { \(Self.issueFields) }
            pageInfo { hasNextPage endCursor } } } }
        """
        let d = try await gql(key, q, ["after": after ?? NSNull()])
        let conn = (d["viewer"] as? [String: Any])?["assignedIssues"] as? [String: Any] ?? [:]
        let nodes = conn["nodes"] as? [[String: Any]] ?? []
        let issues = nodes.map(Self.issue)
        let info = conn["pageInfo"] as? [String: Any] ?? [:]
        let next = (info["hasNextPage"] as? Bool == true) ? info["endCursor"] as? String : nil
        return (issues, next)
    }

    private static func issue(_ n: [String: Any]) -> LinearIssue {
            let cyc = n["cycle"] as? [String: Any]
            let cycle = cyc.map { ($0["name"] as? String) ?? "Цикл \($0["number"] as? Int ?? 0)" } ?? ""
            return LinearIssue(
                id: n["id"] as? String ?? "", identifier: n["identifier"] as? String ?? "",
                title: n["title"] as? String ?? "", description: n["description"] as? String ?? "",
                url: n["url"] as? String ?? "", priority: (n["priority"] as? NSNumber)?.intValue ?? 0,
                priorityLabel: n["priorityLabel"] as? String ?? "", estimate: (n["estimate"] as? NSNumber)?.doubleValue,
                updatedAt: n["updatedAt"] as? String ?? "",
                state: Self.state(n["state"] as? [String: Any] ?? [:]),
                teamKey: (n["team"] as? [String: Any])?["key"] as? String ?? "",
                labels: ((n["labels"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? [])
                    .map { LinearLabel(name: $0["name"] as? String ?? "", color: $0["color"] as? String ?? "#888888") },
                projectName: (n["project"] as? [String: Any])?["name"] as? String ?? "",
                cycle: cycle)
    }

    private static func state(_ s: [String: Any]) -> LinearState {
        LinearState(id: s["id"] as? String ?? "", name: s["name"] as? String ?? "?", type: s["type"] as? String ?? "",
                    color: s["color"] as? String ?? "#888888", position: (s["position"] as? NSNumber)?.doubleValue ?? 0)
    }

    private func gql(_ key: String, _ query: String, _ vars: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://api.linear.app/graphql")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "Authorization")   // личный ключ — без Bearer
        req.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": vars])
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let errs = obj["errors"] as? [[String: Any]], let first = errs.first {
            let msg = first["message"] as? String ?? "ошибка"
            throw LinearError(code == 401 || msg.lowercased().contains("authentication") ? "Linear не принял ключ: \(msg)" : "Linear: \(msg)")
        }
        guard code == 200, let d = obj["data"] as? [String: Any] else {
            throw LinearError("Linear ответил \(code): \(String(data: data, encoding: .utf8)?.prefix(200) ?? "")")
        }
        return d
    }

    // MARK: Кэш — доска видна и без сети

    private func loadCache() {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let d = try? Data(contentsOf: cacheFile), let c = try? dec.decode(LinearCache.self, from: d) else { return }
        viewer = c.viewer; teams = c.teams; issues = c.issues; lastSync = c.lastSync; notes = c.notes; linked = c.linked ?? []
    }

    private func saveCache() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let c = LinearCache(viewer: viewer, teams: teams, issues: issues, lastSync: lastSync, notes: notes, linked: linked)
        if let d = try? enc.encode(c) { try? d.write(to: cacheFile, options: .atomic) }
    }

    // MARK: Доска

    /// Колонки = статусы Linear выбранных команд (одноимённые статусы разных команд сливаются).
    /// nil — все мои задачи: колонки только тех команд, где они есть.
    func columns(teamKeys: [String]?) -> [LinearState] {
        let mine = Set(issues.map(\.teamKey))
        let src = teams.filter { teamKeys?.contains($0.key) ?? mine.contains($0.key) }
        var seen: [String: LinearState] = [:]
        for s in src.flatMap(\.states) where seen[s.name] == nil { seen[s.name] = s }
        let used = Set(issues(teamKeys: teamKeys).map(\.state.name))
        for i in issues(teamKeys: teamKeys) where seen[i.state.name] == nil { seen[i.state.name] = i.state }
        return seen.values
            .filter { $0.type != "canceled" || used.contains($0.name) }      // пустые «Отменено/Дубль» не показываем
            .filter { $0.type != "triage" || used.contains($0.name) }
            .sorted { ($0.rank, $0.position) < ($1.rank, $1.position) }
    }

    func issues(teamKeys: [String]?) -> [LinearIssue] {
        (issues + linked).filter { teamKeys?.contains($0.teamKey) ?? true }
    }

    /// Активные (не закрытые) задачи — счётчик в сайдбаре.
    var activeCount: Int { issues.filter { $0.state.type != "completed" && $0.state.type != "canceled" }.count }

    func issue(identifier: String) -> LinearIssue? { (issues + linked).first { $0.identifier == identifier } }
}

extension Color {
    init(linearHex s: String) {
        let h = UInt32(s.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x888888
        self.init(hex: h)
    }
}

struct LinearError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
