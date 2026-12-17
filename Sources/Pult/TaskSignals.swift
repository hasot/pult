import Foundation
import SwiftUI

/// PR ветки задачи: создан ли, открыт/черновик/смёржен/закрыт, проверки CI, ревью. Хранится в задаче.
struct PRInfo: Codable, Hashable {
    var number: Int
    var state: String            // OPEN | MERGED | CLOSED
    var isDraft: Bool
    var url: String
    var title: String
    var review: String           // APPROVED | CHANGES_REQUESTED | REVIEW_REQUIRED | ""
    var checksPass: Int
    var checksFail: Int
    var checksPending: Int
    var failedChecks: [String]
    /// Ветка PR на GitHub — по ней проверяем, что PR действительно из ветки задачи.
    var head: String? = nil
    /// Когда смёржен (из gh) — для ретро: PR засчитывается в период мёржа, а не в каждый, где была активность.
    var mergedAt: Date? = nil

    /// owner/repo из ссылки на PR.
    var repo: String {
        let c = url.split(separator: "/")
        return c.count >= 4 ? c[2] + "/" + c[3] : ""
    }
    /// «#677» или «monolith#677», если PR не в репозитории проекта.
    func label(projectRepo: String?) -> String {
        let name = repo.split(separator: "/").last.map(String.init) ?? ""
        return (projectRepo == nil || name.isEmpty || name == projectRepo ? "" : name) + "#" + String(number)
    }

    var stateTitle: String {
        switch state {
        case "MERGED": return "смёржен"
        case "CLOSED": return "закрыт"
        default: return isDraft ? "черновик" : "открыт"
        }
    }
    var color: Color {
        switch state {
        case "MERGED": return Color(hex: 0xA371F7)
        case "CLOSED": return Palette.danger
        default: return isDraft ? Palette.muted : Palette.done
        }
    }
    var checksTitle: String? {
        let total = checksPass + checksFail + checksPending
        guard total > 0 else { return nil }
        if checksFail > 0 { return "CI: упало \(checksFail)" }
        if checksPending > 0 { return "CI: идёт \(checksPending) из \(total)" }
        return "CI: ✓ \(checksPass)"
    }
    var checksColor: Color { checksFail > 0 ? Palette.danger : (checksPending > 0 ? Palette.waiting : Palette.done) }
    /// «открыт · апрув · CI упал» — коротко для сайдбара и карточек.
    var shortStatus: String {
        guard state == "OPEN" else { return stateTitle }
        return ([stateTitle, reviewTitle] + [checksFail > 0 ? "CI упал" : nil]).compactMap { $0 }.joined(separator: " · ")
    }
    var reviewTitle: String? {
        switch review {
        case "APPROVED": return "апрув"
        case "CHANGES_REQUESTED": return "просят правки"
        case "REVIEW_REQUIRED": return "ждёт ревью"
        default: return nil
        }
    }
}

/// Поднятый сервер задачи: процесс, запущенный из её worktree, слушает порт.
struct DevServer: Equatable, Identifiable {
    var id: Int { port }
    let port: Int
    let pid: Int32
    let command: String
    var url: String { "http://localhost:\(port)" }
}

@MainActor
@Observable
final class TaskSignals {
    var servers: [Int: [DevServer]] = [:]
    var checkingPR: Set<Int> = []
    var prCheckedAt: [Int: Date] = [:]
    /// Стенд задачи: последняя ссылка со stage/preview в адресе из ленты задачи, и отвечает ли он (HTTP-код).
    var stands: [Int: Stand] = [:]
    struct Stand: Equatable { let url: String; var code: Int?; var checked: Date? }
    @ObservationIgnored weak var store: AppStore?
    @ObservationIgnored private var serverTimer: Timer?
    @ObservationIgnored private var prTimer: Timer?
    @ObservationIgnored private var prRunning = false

    func start(_ store: AppStore) {
        self.store = store
        serverTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in await self?.scanServers() } }
        prTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in Task { @MainActor in await self?.refreshPRs(); await self?.checkStands() } }
        Task { await scanServers(); await refreshPRs(); await checkStands() }
    }

    // MARK: серверы — lsof: кто слушает TCP, и у кого из них рабочая папка внутри worktree задачи

    @ObservationIgnored private var lastReap = Date.distantPast

    /// Простой и лимит: гасим общий сервер задачи, если по ней давно никто не работает, и лишние сверх лимита.
    private func reapServers() {
        guard let store, Date().timeIntervalSince(lastReap) > 60 else { return }
        lastReap = Date()
        let policy = ServerPolicy.load()
        var running = store.tasks.compactMap { t in ServerPolicy.managed(t.id).map { _ in t } }
        func used(_ t: TaskItem) -> Date {
            max(ServerPolicy.lastUsed(t.id) ?? .distantPast, store.lastActivity(t.id)?.ts ?? .distantPast)
        }
        if policy.idleMinutes > 0 {
            for t in running where store.agents(for: t.id).isEmpty && Date().timeIntervalSince(used(t)) > Double(policy.idleMinutes * 60) {
                ServerPolicy.stop(t.id)
                store.append(t.id, FeedEvent(kind: .system, text: "Сервер задачи остановлен: простой больше \(policy.idleMinutes) мин"))
                running.removeAll { $0.id == t.id }
            }
        }
        // лимит уменьшили в настройках — гасим давно не нужные (не трогая те, где сейчас работают агенты)
        for t in running.sorted(by: { used($0) < used($1) }) where running.count > max(1, policy.max) && store.agents(for: t.id).isEmpty {
            ServerPolicy.stop(t.id)
            store.append(t.id, FeedEvent(kind: .system, text: "Сервер задачи остановлен: держим не больше \(policy.max) одновременно"))
            running.removeAll { $0.id == t.id }
        }
    }

    func scanServers() async {
        guard let store else { return }
        reapServers()
        let trees = store.tasks.filter { !$0.worktree.isEmpty && $0.worktree != store.project($0.projectId)?.path }.map { ($0.id, $0.worktree) }
        guard !trees.isEmpty else { if !servers.isEmpty { servers = [:] }; return }
        let found = await Blocking.run { () -> [Int: [DevServer]] in
            let l = shell(["lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"]).out
            var ports: [Int32: (String, Set<Int>)] = [:]
            var pid: Int32 = 0
            for line in l.split(separator: "\n") {
                guard let f = line.first else { continue }
                let v = String(line.dropFirst())
                switch f {
                case "p": pid = Int32(v) ?? 0; ports[pid] = ports[pid] ?? ("", [])
                case "c": ports[pid]?.0 = v
                case "n": if let p = v.split(separator: ":").last.flatMap({ Int($0) }) { ports[pid]?.1.insert(p) }
                default: break
                }
            }
            // порты самих агентов (agy acp держит служебные порты, адаптеры ACP) — не dev-серверы
            let table = TaskSignals.processTable()
            ports = ports.filter { pid, _ in !(table[pid].map { TaskSignals.isAgentProcess($0.cmd) } ?? false) }
            guard !ports.isEmpty else { return [:] }
            let cwdOut = shell(["lsof", "-a", "-d", "cwd", "-p", ports.keys.map(String.init).joined(separator: ","), "-Fpn"]).out
            var out: [Int: [DevServer]] = [:]
            pid = 0
            for line in cwdOut.split(separator: "\n") {
                if line.hasPrefix("p") { pid = Int32(line.dropFirst()) ?? 0 }
                else if line.hasPrefix("n"), let (cmd, ps) = ports[pid] {
                    let cwd = String(line.dropFirst())
                    for (id, tree) in trees where cwd == tree || cwd.hasPrefix(tree + "/") {
                        out[id, default: []] += ps.map { DevServer(port: $0, pid: pid, command: cmd) }
                    }
                }
            }
            return out.mapValues { $0.sorted { $0.port < $1.port } }
        }
        if found != servers {
            // переходы — в ленту задачи (кроме первого прохода после запуска Пульта)
            if scannedOnce {
                for (id, list) in found {
                    let before = Set((servers[id] ?? []).map(\.port))
                    for s in list where !before.contains(s.port) {
                        store.append(id, FeedEvent(kind: .system, text: "Локальный сервер поднят на :" + String(s.port) + " (\(s.command))"))
                    }
                }
                for (id, list) in servers {
                    let now = Set((found[id] ?? []).map(\.port))
                    for s in list where !now.contains(s.port) {
                        store.append(id, FeedEvent(kind: .system, text: "Локальный сервер остановлен (:" + String(s.port) + ")"))
                    }
                }
            }
            servers = found
        }
        scannedOnce = true
    }
    @ObservationIgnored private var scannedOnce = false

    /// Последний запуск локального сервера в задаче — по ленте: события Пульта, команды модели (`$ pnpm dev …`), её слова «сервер поднят на :4236».
    struct Launch { let port: Int?; let at: Date; let how: String }
    // регулярки компилирую один раз, а не на каждый вызов из body
    private static let devCmd = try! NSRegularExpression(pattern: #"\b(next dev|next start|vite|webpack serve|storybook dev|(pnpm|npm|yarn|bun)( --filter[= ]\S+| -F \S+| -C \S+)*( run)? (dev|start|serve|preview)\b|turbo( run)? dev)"#, options: .caseInsensitive)
    private static let portRe = try! NSRegularExpression(pattern: #"(?:PORT=|--port[= ]|-p )(\d{2,5})"#)
    private static let saidRe = try! NSRegularExpression(pattern: #"(?i)(dev-?сервер|сервер|server)[^\n]{0,50}?(?:localhost)?:(\d{4,5})"#)
    private static let colonPort = try! NSRegularExpression(pattern: #":(\d+)"#)
    private static let launchMemo = KeyedMemo<Int, Launch?>()

    /// То же с памятью по задаче: панель PR и сервера зовёт это на каждую перерисовку, а лента бывает в тысячи событий.
    static func lastLaunch(taskId: Int, _ feed: [FeedEvent], taskPort: Int) -> Launch? {
        launchMemo.get(taskId, stamp: "\(feed.count)|\(feed.last?.id.uuidString ?? "")") { lastLaunch(feed, taskPort: taskPort) }
    }

    static func lastLaunch(_ feed: [FeedEvent], taskPort: Int) -> Launch? {
        let devCmd = Self.devCmd, portRe = Self.portRe, saidRe = Self.saidRe
        func first(_ re: NSRegularExpression, _ t: String, _ g: Int) -> String? {
            let ns = t as NSString
            guard let m = re.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)), m.range(at: g).location != NSNotFound else { return nil }
            return ns.substring(with: m.range(at: g))
        }
        for e in feed.reversed() {
            switch e.kind {
            case .system where e.text.hasPrefix("Локальный сервер поднят на :"):
                return Launch(port: first(colonPort, e.text, 1).flatMap { Int($0) }, at: e.ts, how: "видел Пульт")
            case .tool where e.text.hasPrefix("$ "):
                let ns = e.text as NSString
                if devCmd.firstMatch(in: e.text, range: NSRange(location: 0, length: ns.length)) != nil {
                    return Launch(port: first(portRe, e.text, 1).flatMap { Int($0) } ?? taskPort, at: e.ts, how: String(e.text.dropFirst(2).prefix(80)))
                }
            case .chat, .agent:
                if let p = first(saidRe, e.text, 2).flatMap({ Int($0) }) { return Launch(port: p, at: e.ts, how: "по словам модели") }
            default: break
            }
        }
        return nil
    }

    func stopServer(_ s: DevServer) {
        // сервер из pult-server — гасим всю его группу процессов, иначе turbo/next переживут
        if let store, let id = servers.first(where: { $0.value.contains(s) })?.key, let m = ServerPolicy.managed(id),
           getpgid(s.pid) == m.pgid {
            ServerPolicy.stop(id)
            store.append(id, FeedEvent(kind: .system, text: "Сервер задачи остановлен вручную"))
        } else {
            // сервер, поднятый агентом руками: гашу всё дерево — pnpm/turbo/next и их детей, вплоть до shell команды агента
            // (сам агент, его адаптер и Пульт не трогаю), иначе родитель переживёт и порт снова займут
            let table = Self.processTable()
            if let me = table[s.pid], Self.isAgentProcess(me.cmd) { return }   // это сам агент, а не сервер — не гашу
            var top = s.pid
            while let p = table[top]?.ppid, p > 1, p != getpid(), let cmd = table[p]?.cmd, !Self.isAgentProcess(cmd) { top = p }
            var tree = [top], i = 0
            while i < tree.count { tree += table.filter { $0.value.ppid == tree[i] }.map(\.key); i += 1 }
            for p in tree { kill(p, SIGTERM) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { for p in tree where kill(p, 0) == 0 { kill(p, SIGKILL) } }
            if let store, let id = servers.first(where: { $0.value.contains(s) })?.key {
                store.append(id, FeedEvent(kind: .system, text: "Сервер :\(s.port) остановлен вручную — погашено процессов: \(tree.count)"))
            }
        }
        Task { try? await Task.sleep(nanoseconds: 3_500_000_000); await scanServers() }
    }

    /// pid → (родитель, командная строка) по всем процессам.
    nonisolated static func processTable() -> [Int32: (ppid: Int32, cmd: String)] {
        let out = shell(["ps", "-axo", "pid=,ppid=,command="]).out
        var t: [Int32: (ppid: Int32, cmd: String)] = [:]
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else { continue }
            t[pid] = (ppid, String(parts[2]))
        }
        return t
    }

    /// Процессы, выше которых по дереву не поднимаюсь: агенты, их ACP-адаптеры, Пульт, терминалы и интерактивные shell.
    nonisolated static func isAgentProcess(_ cmd: String) -> Bool {
        let name = (String(cmd.split(separator: " ").first ?? "") as NSString).lastPathComponent
        if ["claude", "codex", "agy", "Pult", "launchd", "tmux", "login", "ghostty", "Ghostty", "sshd"].contains(name) { return true }
        if cmd.contains("claude-agent-acp") || cmd.contains("codex-acp") || cmd.contains(" acp") { return true }
        if ["zsh", "-zsh", "bash", "-bash", "fish", "sh"].contains(name) && !cmd.contains(" -c ") { return true }
        return false
    }

    // MARK: стенд — ссылка из ленты (stage/preview в адресе), проверяем, отвечает ли

    nonisolated(unsafe) private static let standRe = try! NSRegularExpression(pattern: #"https?://[A-Za-z0-9.-]*(stage|preview|staging)[A-Za-z0-9.-]*(:\d+)?(/[^\s)\]>"'`]*)?"#, options: .caseInsensitive)
    nonisolated static func standURL(in feed: [FeedEvent]) -> String? {
        let re = standRe
        for e in feed.reversed() where e.kind == .chat || e.kind == .agent || e.kind == .system {
            let ns = e.text as NSString
            if let m = re.matches(in: e.text, range: NSRange(location: 0, length: ns.length)).last {
                return ns.substring(with: m.range).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
            }
        }
        return nil
    }

    func checkStands(only id: Int? = nil) async {
        guard let store else { return }
        let dayAgo = Date().addingTimeInterval(-3 * 86400)
        let list = store.tasks.filter { t in !t.isExternal && (id == nil ? (t.status != .done || t.updatedAt > dayAgo) : t.id == id) && t.pr?.state != "MERGED" }
        // ленты — в фоне, и поиск ссылок по ним (тысячи событий) — тоже в фоне, а не на главном потоке раз в минуту
        await store.preloadFeeds(list.map(\.id))
        let feeds = list.map { ($0.id, store.feed($0.id)) }
        let urls = await Blocking.run { Dictionary(uniqueKeysWithValues: feeds.map { ($0.0, TaskSignals.standURL(in: $0.1)) }) }
        for t in list {
            guard let url = urls[t.id] ?? nil, let u = URL(string: url) else { continue }
            var req = URLRequest(url: u)
            req.timeoutInterval = 10
            let code = (try? await URLSession.shared.data(for: req)).flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
            let new = Stand(url: url, code: code, checked: Date())
            let old = stands[t.id]
            if old?.url != url || old?.code != code { stands[t.id] = new }   // то же самое — значки всех задач не перерисовываю
            if let c = code, c < 400, old?.url == url, (old?.code ?? 500) >= 400 {
                store.append(t.id, FeedEvent(kind: .system, text: "Стенд поднялся: \(url)"))
                store.notify(t, "Стенд поднялся: \(url)")
            }
        }
    }

    // MARK: PR — `gh pr view <ветка>` в папке задачи

    func refreshPRs(only id: Int? = nil) async {
        guard let store, !prRunning || id != nil else { return }
        if id == nil { prRunning = true }
        defer { if id == nil { prRunning = false } }
        let weekAgo = Date().addingTimeInterval(-7 * 86400)
        func finished(_ t: TaskItem) -> Bool {
            !t.allPRs.isEmpty && t.allPRs.allSatisfy { $0.state == "MERGED" || $0.state == "CLOSED" }
        }
        let list = store.tasks.filter { t in
            // PR без head — найден старой версией и не проверен на ветку: перепроверяем, даже если он уже смёржен
            !t.branch.isEmpty && (id == nil ? ((t.status != .done || t.updatedAt > weekAgo) && !finished(t)) || (t.pr != nil && t.pr?.head == nil) : t.id == id)
        }
        for t in list {
            let cwd = FileManager.default.fileExists(atPath: t.worktree) ? t.worktree : (store.project(t.projectId)?.path ?? "")
            guard !cwd.isEmpty else { continue }
            checkingPR.insert(t.id)
            let branch = t.branch, known = t.pr
            let wt = t.worktree
            let res = await Blocking.run { () -> (pr: PRInfo?, wrong: Bool) in
                // агент мог переключить worktree на свою ветку (`git checkout -b feature/…`) — смотрим и её
                let current = FileManager.default.fileExists(atPath: wt)
                    ? shell(["git", "branch", "--show-current"], cwd: wt).out.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                var seen = Set<String>()
                let branches = [current, branch].filter { !$0.isEmpty && seen.insert($0).inserted }
                // нашёлся другой PR, чем был, — прежний был привязан ошибочно (не из ветки задачи)
                for b in branches { if let pr = Self.findPR(branch: b, cwd: cwd) { return (pr, known != nil && known!.url != pr.url && FileManager.default.fileExists(atPath: wt)) } }
                // ничего не нашли: известный PR оставляем, только если GitHub подтверждает, что он из ветки задачи
                // worktree удалено — текущей ветки не узнать, проверить нечем: известный PR не трогаем
                guard let known, FileManager.default.fileExists(atPath: wt) else { return (nil, false) }
                guard let fresh = Self.fetchPR(ref: String(known.number), cwd: cwd) else { return (nil, false) }   // сеть/gh — не трогаем
                let heads = Set(branches + branches.map { Self.upstream($0, cwd: cwd) })
                return heads.contains(fresh.head ?? "") ? (fresh, false) : (nil, true)
            }
            if res.wrong { store.dropPR(t.id) }
            if let pr = res.pr { store.setPR(t.id, pr) }
            await refreshMorePRs(t.id, cwd: cwd)
            checkingPR.remove(t.id)
            prCheckedAt[t.id] = Date()
        }
        await refreshReviewPRs(only: id)
    }

    /// PR, которые меня тегнули отревьюить: `gh pr view N -R owner/repo`. Смёржен или закрыт — больше не спрашиваем.
    func refreshReviewPRs(only id: Int? = nil) async {
        guard let store else { return }
        let list = store.tasks.filter { t in
            guard let r = t.request, r.kind == "review-pr", r.pr != nil, r.prUrl != nil else { return false }
            return id == nil ? !["MERGED", "CLOSED"].contains(t.reviewPR?.state ?? "") : t.id == id
        }
        for t in list {
            guard let r = t.request, let n = r.pr, let url = r.prUrl else { continue }
            let c = url.split(separator: "/")
            guard c.count >= 4 else { continue }
            let repo = String(c[2]) + "/" + String(c[3])
            let pr = await Blocking.run { Self.fetchPR(ref: n, cwd: Paths.home, repo: repo) }
            if let pr { store.setReviewPR(t.id, pr) }
        }
    }

    nonisolated(unsafe) static let prLinkRe = try! NSRegularExpression(pattern: #"https://github\.com/[\w.-]+/[\w.-]+/pull/\d+"#)

    /// Ссылки на PR в чате задачи, которые не проверены и оказались чужими или старыми, — второй раз не спрашиваем.
    @ObservationIgnored private var notOurs: Set<String> = []
    @ObservationIgnored private var myLogin: String?

    /// Остальные PR задачи: ссылки github.com/…/pull/N из ответов агентов. Свои — если автор я и PR создан после задачи.
    func refreshMorePRs(_ id: Int, cwd: String) async {
        guard let store, let t = store.task(id) else { return }
        let main = t.pr?.url
        let known = Set((t.morePRs ?? []).map(\.url))
        await store.preloadFeeds([id])
        let feed = store.feed(id), skip = notOurs
        // ссылки на PR по всей ленте — в фоне
        let urls = await Blocking.run { () -> [String] in
            var urls: [String] = [], seen = Set<String>()
            let re = TaskSignals.prLinkRe
            for e in feed where e.kind != .human && e.text.contains("github.com/") {
                let ns = e.text as NSString
                for m in re.matches(in: e.text, range: NSRange(location: 0, length: ns.length)) {
                    let u = ns.substring(with: m.range)
                    if u != main && !skip.contains(u) && seen.insert(u).inserted { urls.append(u) }
                }
            }
            return urls
        }
        let fresh = urls.filter { !known.contains($0) }
        let open = (t.morePRs ?? []).filter { $0.state == "OPEN" && $0.url != main }.map(\.url)
        guard !fresh.isEmpty || !open.isEmpty else {
            if let more = t.morePRs, more.contains(where: { $0.url == main }) { store.setMorePRs(id, more.filter { $0.url != main }) }
            return
        }
        let since = t.createdAt.addingTimeInterval(-3600)
        let login = myLogin
        let res = await Blocking.run { () -> (login: String?, prs: [PRInfo], rejected: [String]) in
            let me = login ?? shell(["gh", "api", "user", "--jq", ".login"], cwd: cwd).out.trimmingCharacters(in: .whitespacesAndNewlines)
            var prs: [PRInfo] = [], rejected: [String] = []
            for u in fresh {
                let r = shell(["gh", "pr", "view", u, "--json", "author,createdAt"], cwd: cwd)
                guard r.code == 0, let d = r.out.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                let author = (j["author"] as? [String: Any])?["login"] as? String ?? ""
                let created = (j["createdAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? .distantPast
                if author == me && created >= since, let pr = Self.fetchPR(ref: u, cwd: cwd) { prs.append(pr) } else { rejected.append(u) }
            }
            for u in open { if let pr = Self.fetchPR(ref: u, cwd: cwd) { prs.append(pr) } }
            return (me.isEmpty ? nil : me, prs, rejected)
        }
        myLogin = res.login
        notOurs.formUnion(res.rejected)
        guard let cur = store.task(id) else { return }
        var list = (cur.morePRs ?? []).filter { $0.url != cur.pr?.url }
        for pr in res.prs where pr.url != cur.pr?.url {
            if let i = list.firstIndex(where: { $0.url == pr.url }) { list[i] = pr } else { list.append(pr) }
        }
        store.setMorePRs(id, list)
    }

    /// Ветка на GitHub, куда пушит локальная (`git push -u origin HEAD:feature/…`), — или пусто.
    nonisolated static func upstream(_ branch: String, cwd: String) -> String {
        shell(["git", "config", "--get", "branch.\(branch).merge"], cwd: cwd).out
            .trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "refs/heads/", with: "")
    }

    /// PR ветки: по имени на GitHub (upstream), по локальному имени, а если запушили без upstream —
    /// PR, у которого последний коммит ровно последний коммит ветки (иначе ветка от свежего main цепляла слитый PR из main).
    nonisolated static func findPR(branch: String, cwd: String) -> PRInfo? {
        let merge = upstream(branch, cwd: cwd)
        for ref in [merge, branch] where !ref.isEmpty {
            if let pr = fetchPR(ref: ref, cwd: cwd), pr.head == ref { return pr }
        }
        let own = Int(shell(["git", "rev-list", "--count", "origin/main..\(branch)"], cwd: cwd).out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard own > 0 else { return nil }
        let sha = shell(["git", "rev-parse", branch], cwd: cwd).out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sha.count == 40 else { return nil }
        let r = shell(["gh", "pr", "list", "--state", "all", "--search", sha, "--json", "number,headRefOid", "--limit", "5"], cwd: cwd)
        guard r.code == 0, let d = r.out.data(using: .utf8), let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]],
              let n = arr.first(where: { ($0["headRefOid"] as? String) == sha })?["number"] as? Int else { return nil }
        return fetchPR(ref: String(n), cwd: cwd)
    }

    nonisolated static func fetchPR(ref: String, cwd: String, repo: String? = nil) -> PRInfo? {
        let r = shell(["gh", "pr", "view", ref] + (repo.map { ["-R", $0] } ?? [])
                      + ["--json", "number,state,isDraft,url,title,reviewDecision,statusCheckRollup,headRefName,mergedAt"], cwd: cwd)
        guard r.code == 0, let d = r.out.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let n = j["number"] as? Int else { return nil }
        var pass = 0, fail = 0, pending = 0
        var failed: [String] = []
        for c in j["statusCheckRollup"] as? [[String: Any]] ?? [] {
            let name = (c["name"] as? String) ?? (c["context"] as? String) ?? "?"
            let status = (c["status"] as? String) ?? ""
            let concl = ((c["conclusion"] as? String) ?? (c["state"] as? String) ?? "").uppercased()
            if status != "" && status != "COMPLETED" || concl == "PENDING" || concl == "EXPECTED" { pending += 1 }
            else if ["SUCCESS", "NEUTRAL", "SKIPPED"].contains(concl) { pass += 1 }
            else { fail += 1; failed.append(name) }
        }
        return PRInfo(number: n, state: j["state"] as? String ?? "OPEN", isDraft: j["isDraft"] as? Bool ?? false,
                      url: j["url"] as? String ?? "", title: j["title"] as? String ?? "",
                      review: j["reviewDecision"] as? String ?? "", checksPass: pass, checksFail: fail, checksPending: pending, failedChecks: failed,
                      head: j["headRefName"] as? String,
                      mergedAt: (j["mergedAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) })
    }
}

/// Значки шапки задачи — своей строкой под ней, с переносом: все ссылки видны целиком, и шапка не шире окна
/// (с `.fixedSize()` в одной строке у #291 с четырьмя PR окно уезжало за края). Нет значков — строки нет.
struct TaskBadgesBar: View {
    @Environment(TaskSignals.self) var signals
    @Environment(AppStore.self) var store
    let task: TaskItem
    var bottom: CGFloat = 0

    var body: some View {
        if has { TaskBadges(task: task, wrap: true).padding(.bottom, bottom) }
    }

    private var has: Bool {
        task.reviewPR != nil || !task.allPRs.isEmpty || signals.stands[task.id] != nil || !(signals.servers[task.id] ?? []).isEmpty
            || store.feedIfLoaded(task.id).flatMap { TaskSignals.lastLaunch(taskId: task.id, $0, taskPort: AppStore.port(for: task.id)) } != nil
    }
}

/// Значки задачи: PR и сервер — в шапке задачи, в сайдбаре и на карточках.
struct TaskBadges: View {
    @Environment(TaskSignals.self) var signals
    @Environment(AppStore.self) var store
    let task: TaskItem
    var compact = false
    var wrap = false

    var body: some View {
        let row = wrap ? AnyLayout(FlowLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
        row {
            if let pr = task.reviewPR {   // чужой PR, который меня тегнули отревьюить
                if compact {
                    Image(systemName: "eye").font(.system(size: 9, weight: .semibold)).foregroundStyle(pr.color)
                        .help("PR #\(pr.number) на ревью · \(pr.shortStatus)\(pr.checksTitle.map { " · " + $0 } ?? "")")
                } else {
                    Button { if let u = URL(string: pr.url) { NSWorkspace.shared.open(u) } } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "eye").font(.system(size: 10, weight: .semibold))
                            Text("ревью #\(pr.number) " + pr.stateTitle)
                            if let c = pr.checksTitle, pr.state == "OPEN" { Text("· " + c).foregroundStyle(pr.checksColor) }
                            if let r = pr.reviewTitle, pr.state == "OPEN" { Text("· " + r).foregroundStyle(pr.review == "CHANGES_REQUESTED" ? Palette.waiting : Palette.muted) }
                        }
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(pr.color)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(pr.color.opacity(0.12), in: Capsule())
                    }.buttonStyle(.plain).help("Открыть PR на GitHub: \(pr.title)")
                }
            }
            ForEach(task.allPRs, id: \.url) { pr in
                let label = pr.label(projectRepo: store.project(task.projectId).map { ($0.path as NSString).lastPathComponent })
                if compact {
                    Image(systemName: pr.state == "MERGED" ? "arrow.triangle.merge" : "arrow.triangle.pull")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(pr.checksFail > 0 && pr.state == "OPEN" ? Palette.danger : pr.color)
                        .help("PR " + label + " · \(pr.stateTitle)\(pr.checksTitle.map { " · " + $0 } ?? "")")
                } else {
                    Button { if let u = URL(string: pr.url) { NSWorkspace.shared.open(u) } } label: {
                        HStack(spacing: 5) {
                            Image(systemName: pr.state == "MERGED" ? "arrow.triangle.merge" : "arrow.triangle.pull").font(.system(size: 10, weight: .semibold))
                            Text(label + " " + pr.stateTitle)
                            if let c = pr.checksTitle, pr.state == "OPEN" { Text("· " + c).foregroundStyle(pr.checksColor) }
                            if let r = pr.reviewTitle, pr.state == "OPEN" { Text("· " + r).foregroundStyle(pr.review == "CHANGES_REQUESTED" ? Palette.waiting : Palette.muted) }
                        }
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(pr.color)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(pr.color.opacity(0.12), in: Capsule())
                    }.buttonStyle(.plain).help("Открыть PR на GitHub: \(pr.title)")
                }
            }
            if let st = signals.stands[task.id] {
                let up = (st.code ?? 500) < 400
                if compact {
                    Image(systemName: "cloud").font(.system(size: 9, weight: .semibold)).foregroundStyle(up ? Palette.done : Palette.faint)
                        .help("Стенд \(up ? "отвечает" : "не отвечает"): \(st.url)")
                } else {
                    Button { if let u = URL(string: st.url) { NSWorkspace.shared.open(u) } } label: {
                        HStack(spacing: 5) {
                            Circle().fill(up ? Palette.done : Palette.faint).frame(width: 6, height: 6)
                            Text(up ? "стенд" : "стенд не отвечает")
                        }
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(up ? Palette.done : Palette.muted)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background((up ? Palette.done : Palette.faint).opacity(0.12), in: Capsule())
                    }.buttonStyle(.plain).help(st.url + (st.code.map { " · HTTP \($0)" } ?? " · нет ответа"))
                }
            }
            if (signals.servers[task.id] ?? []).isEmpty, !compact,
               let feed = store.feedIfLoaded(task.id),   // шапка рисуется и до того, как лента дочитана, — диск в body не трогаю
               let l = TaskSignals.lastLaunch(taskId: task.id, feed, taskPort: AppStore.port(for: task.id)) {
                HStack(spacing: 5) {
                    Circle().stroke(Palette.faint).frame(width: 6, height: 6)
                    Text("сервер" + (l.port.map { " :" + String($0) } ?? "") + " остановлен")
                }
                .font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.muted)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Palette.faint.opacity(0.12), in: Capsule())
                .help("Запускался \(l.at.formatted(date: .omitted, time: .shortened)) · \(l.how)")
            }
            if let s = signals.servers[task.id], !s.isEmpty {
                if compact {
                    Image(systemName: "globe").font(.system(size: 9, weight: .semibold)).foregroundStyle(Palette.done)
                        .help("Сервер поднят: " + s.map { ":\($0.port)" }.joined(separator: ", "))
                } else {
                    ForEach(s) { srv in
                        Button { if let u = URL(string: srv.url) { NSWorkspace.shared.open(u) } } label: {
                            HStack(spacing: 5) {
                                Circle().fill(Palette.done).frame(width: 6, height: 6)
                                Text("сервер :" + String(srv.port))
                            }
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.done)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Palette.done.opacity(0.12), in: Capsule())
                        }.buttonStyle(.plain).help("\(srv.command) · открыть \(srv.url) · правый клик — остановить")
                        .contextMenu {
                            Button("Открыть в браузере") { if let u = URL(string: srv.url) { NSWorkspace.shared.open(u) } }
                            Button("Скопировать адрес") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(srv.url, forType: .string) }
                            Divider()
                            Button("Остановить сервер полностью", role: .destructive) { signals.stopServer(srv) }
                        }
                    }
                }
            }
        }
    }
}

/// Блок правой панели: PR (статус, проверки, ревью) и серверы задачи.
struct TaskPRServerPanel: View {
    @Environment(AppStore.self) var store
    @Environment(TaskSignals.self) var signals
    let task: TaskItem
    var onThread: (String) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !task.allPRs.isEmpty {
                ForEach(task.allPRs, id: \.url) { pr in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Image(systemName: pr.state == "MERGED" ? "arrow.triangle.merge" : "arrow.triangle.pull").foregroundStyle(pr.color)
                        Text("PR " + pr.label(projectRepo: store.project(task.projectId).map { ($0.path as NSString).lastPathComponent }))
                            .font(.system(size: 12, weight: .semibold))
                        Chip(text: pr.stateTitle, fg: pr.color)
                        Spacer()
                        Button("Открыть") { if let u = URL(string: pr.url) { NSWorkspace.shared.open(u) } }.controlSize(.small)
                    }
                    Text(pr.title).font(.system(size: 12)).foregroundStyle(Palette.muted).lineLimit(2)
                    if let c = pr.checksTitle { Text(c).font(.system(size: 11, weight: .medium)).foregroundStyle(pr.checksColor) }
                    if !pr.failedChecks.isEmpty {
                        Text(pr.failedChecks.prefix(6).joined(separator: ", ")).font(.system(size: 11)).foregroundStyle(Palette.danger).lineLimit(3)
                    }
                    if let r = pr.reviewTitle { Text("Ревью: \(r)").font(.system(size: 11)).foregroundStyle(pr.review == "CHANGES_REQUESTED" ? Palette.waiting : Palette.muted) }
                }
                }
            } else {
                Text(task.branch.isEmpty ? "Ветки нет — PR не будет" : "PR по ветке пока нет").font(.system(size: 12)).foregroundStyle(Palette.muted)
            }
            if !task.branch.isEmpty { ReviewButton(task: task, onThread: onThread) }
            HStack(spacing: 6) {
                if signals.checkingPR.contains(task.id) {
                    ProgressView().controlSize(.mini)
                    Text("обновляю с GitHub…").font(.system(size: 11)).foregroundStyle(Palette.faint)
                } else {
                    Button { Task { await signals.refreshPRs(only: task.id) } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).foregroundStyle(Palette.muted).disabled(task.branch.isEmpty)
                        .help("Обновить статус PR с GitHub сейчас (сам обновляется раз в минуту)")
                    TimelineView(.periodic(from: .now, by: 10)) { ctx in
                        Text(signals.prCheckedAt[task.id].map { "обновлено " + ActivityRow.elapsed(ctx.date.timeIntervalSince($0)) + " назад · сам раз в минуту" } ?? "статус с GitHub обновляется раз в минуту")
                            .font(.system(size: 11)).foregroundStyle(Palette.faint)
                    }
                }
                Spacer()
            }
            Divider().overlay(Palette.border)
            if let st = signals.stands[task.id] {
                let up = (st.code ?? 500) < 400
                HStack(spacing: 6) {
                    Circle().fill(up ? Palette.done : Palette.faint).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(up ? "Стенд отвечает" : "Стенд пока не отвечает").font(.system(size: 12, weight: .semibold))
                        Text(st.url + (st.code.map { " · HTTP \($0)" } ?? " · нет ответа")).font(.system(size: 11)).foregroundStyle(Palette.faint).lineLimit(1)
                    }
                    Spacer()
                    Button("Открыть") { if let u = URL(string: st.url) { NSWorkspace.shared.open(u) } }.controlSize(.small)
                    Button { Task { await signals.checkStands(only: task.id) } } label: { Image(systemName: "arrow.clockwise") }.controlSize(.small).help("Проверить ещё раз")
                }
            }
            let servers = signals.servers[task.id] ?? []
            if servers.isEmpty {
                if let feed = store.feedIfLoaded(task.id), let l = TaskSignals.lastLaunch(taskId: task.id, feed, taskPort: AppStore.port(for: task.id)) {
                    HStack(alignment: .top, spacing: 6) {
                        Circle().stroke(Palette.faint).frame(width: 7, height: 7).padding(.top, 4)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Локальный сервер запускался" + (l.port.map { " на :" + String($0) } ?? "") + ", сейчас не работает")
                                .font(.system(size: 12, weight: .semibold))
                            Text("\(l.at.formatted(date: .abbreviated, time: .shortened)) · \(l.how)").font(.system(size: 11)).foregroundStyle(Palette.faint).lineLimit(2)
                        }
                    }
                } else {
                    Text("Локальный сервер не запускался · порт задачи " + String(AppStore.port(for: task.id)) + " (PORT у агентов)")
                        .font(.system(size: 12)).foregroundStyle(Palette.muted)
                }
            }
            ForEach(servers) { s in
                HStack(spacing: 6) {
                    Circle().fill(Palette.done).frame(width: 7, height: 7)
                    Text("Работает на :" + String(s.port)).font(.system(size: 12, weight: .semibold))
                    Text(s.command).font(.system(size: 11)).foregroundStyle(Palette.faint).lineLimit(1)
                    Spacer()
                    Button("Открыть") { if let u = URL(string: s.url) { NSWorkspace.shared.open(u) } }.controlSize(.small)
                    Button("Стоп") { signals.stopServer(s) }.controlSize(.small)
                }
            }
        }
    }
}
