import Foundation

/// Запросы ко мне от внешнего слушателя (например, бота, который ловит упоминания в Slack): ревью PR, ревью анализа, вопросы.
/// Папка слушателя — `requestsDir` в настройках; протокол: `jobs/*.json`, `state.json` (вердикты), по желанию `ANALYZE_PROMPT.md` и `review.py`.
/// Только чтение его jobs/state/logs + состояние PR через `gh`. Сам слушатель Пульт не трогает.
@MainActor
@Observable
final class RequestsSync {
    var lastSync: Date?
    var error: String?
    var count = 0
    @ObservationIgnored var onChanged: (([RequestRef]) -> Void)?

    nonisolated static var dir: String { Settings.current.requestsDir?.expandingTilde ?? "" }
    nonisolated static var enabled: Bool { !dir.isEmpty }

    /// Промпт анализа — тот же, что у слушателя (ANALYZE_PROMPT.md), с тредом и полями из jobs/<key>.json.
    nonisolated static func analysisPrompt(key: String) -> String? {
        guard let d = FileManager.default.contents(atPath: dir + "/jobs/\(key).json"),
              let job = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let tpl = try? String(contentsOfFile: dir + "/ANALYZE_PROMPT.md", encoding: .utf8) else { return nil }
        func f(_ k: String) -> String { (job[k] as? String) ?? "" }
        let issue = f("issue") == "None" ? "" : f("issue")
        return tpl
            .replacingOccurrences(of: "{{CONTEXT}}", with: f("context"))
            .replacingOccurrences(of: "{{WHERE}}", with: f("where"))
            .replacingOccurrences(of: "{{ISSUE}}", with: issue.isEmpty ? "не указана, ищи в треде" : issue)
            .replacingOccurrences(of: "{{AUTHOR}}", with: f("author").isEmpty ? "?" : f("author"))
            .replacingOccurrences(of: "{{ASK}}", with: f("summary").isEmpty ? "см. последнее сообщение треда" : f("summary"))
            + "\n\nТред в Slack: \(f("permalink"))"
    }
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var prStates: [String: String] = [:]
    @ObservationIgnored private var prSyncedAt: Date?
    @ObservationIgnored private var repo: String?

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.sync() }
        }
        Task { await sync() }
    }

    func sync() async {
        guard Self.enabled else { error = nil; return }
        guard FileManager.default.fileExists(atPath: Self.dir + "/jobs") else { error = "нет \(Self.dir)/jobs"; return }
        if prSyncedAt.map({ Date().timeIntervalSince($0) > 300 }) ?? true {
            await refreshPRs()
        }
        let states = prStates
        let repo = self.repo
        let jobs = await Blocking.run { Self.readJobs(prStates: states, repo: repo) }
        count = jobs.count
        lastSync = Date()
        onChanged?(jobs)
    }

    /// Состояние PR одной командой `gh` (последние 300 PR репозитория).
    private func refreshPRs() async {
        if repo == nil { repo = Self.watcherConfig().ghRepo }
        guard let repo else { return }
        let r = await Blocking.run {
            shell(["gh", "pr", "list", "-R", repo, "--state", "all", "--limit", "300", "--json", "number,state"])
        }
        guard r.code == 0, let arr = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [[String: Any]] else {
            error = "gh: \(r.out.prefix(160))"
            return
        }
        var m: [String: String] = [:]
        for o in arr { if let n = o["number"] as? Int, let s = o["state"] as? String { m["\(n)"] = s } }
        prStates = m
        prSyncedAt = Date()
        error = nil
    }

    /// Настройки самого слушателя (review.py): какой репозиторий он ревьюит и где лежит его чекаут.
    nonisolated static func watcherConfig() -> (ghRepo: String?, repoPath: String?) {
        guard let t = try? String(contentsOfFile: dir + "/review.py", encoding: .utf8) else { return (nil, nil) }
        var gh: String?, path: String?
        if let r = t.range(of: #"GH_REPO\s*=\s*"([^"]+)""#, options: .regularExpression) {
            gh = String(t[r]).components(separatedBy: "\"").dropFirst().first
        }
        if let r = t.range(of: #"\nREPO\s*=\s*Path\.home\(\)[^\n]*"#, options: .regularExpression) {
            let parts = String(t[r]).components(separatedBy: "\"").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
            path = ([Paths.home] + parts).joined(separator: "/")
        }
        return (gh, path)
    }

    nonisolated private static func readJobs(prStates: [String: String], repo: String?) -> [RequestRef] {
        let fm = FileManager.default
        let jobsDir = dir + "/jobs"
        let state = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dir + "/state.json")))) as? [String: Any] ?? [:]
        let verdicts = state["verdicts"] as? [String: Any] ?? [:]
        var out: [RequestRef] = []
        for f in (try? fm.contentsOfDirectory(atPath: jobsDir)) ?? [] where f.hasSuffix(".json") {
            let path = jobsDir + "/" + f
            guard let d = fm.contents(atPath: path), let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
            let name = String(f.dropLast(5))
            let mtime = (try? fm.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? Date()
            if let pr = j["pr"] as? String ?? (j["pr"] as? Int).map({ "\($0)" }) {
                let title = (j["title"] as? String ?? "PR #\(pr)")
                let v = verdicts[pr] as? [String: Any]
                let summary = title.replacingOccurrences(of: #"^PR от станции по задаче\s*"#, with: "", options: .regularExpression)
                out.append(RequestRef(
                    kind: "review-pr", key: "pr-\(pr)", slackUrl: j["permalink"] as? String ?? "",
                    where_: j["where"] as? String ?? "Slack", author: j["author"] as? String ?? "?",
                    summary: String(summary.prefix(140)), issue: issueKey(title), pr: pr,
                    prUrl: repo.map { "https://github.com/\($0)/pull/\(pr)" }, prState: prStates[pr],
                    verdict: v.map { ($0["approved"] as? Bool == true) ? "approved" : "not-approved" },
                    createdAt: ts(j["thread_ts"]) ?? mtime))
            } else {
                let kind = (j["kind"] as? String) == "question" ? "question" : "analysis"
                let tsPart = name.split(separator: "-").last.map(String.init)
                out.append(RequestRef(
                    kind: kind, key: name, slackUrl: j["permalink"] as? String ?? "",
                    where_: j["where"] as? String ?? "Slack", author: j["author"] as? String ?? "?",
                    summary: j["summary"] as? String ?? "", issue: (j["issue"] as? String).flatMap { $0 == "None" || $0.isEmpty ? nil : $0 },
                    pr: nil, prUrl: nil, prState: nil, verdict: nil,
                    createdAt: ts(tsPart) ?? mtime))
            }
        }
        return out.sorted { $0.createdAt < $1.createdAt }
    }

    nonisolated private static func ts(_ v: Any?) -> Date? {
        guard let s = v as? String, let d = Double(s) else { return nil }
        return Date(timeIntervalSince1970: d)
    }

    nonisolated private static func issueKey(_ s: String) -> String? {
        s.range(of: #"\b[A-Z]{2,6}-\d+\b"#, options: .regularExpression).map { String(s[$0]) }
    }

}
