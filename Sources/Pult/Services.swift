import Foundation
import SwiftUI

/// Фоновые службы: launchd-агенты из ~/Library/LaunchAgents (мои скрипты — первыми).
struct ServiceInfo: Identifiable, Hashable {
    var id: String { label }
    let label: String
    let title: String
    let folder: String
    let plist: String
    let schedule: String
    var mine: Bool = true
    var command: String = ""
    var loaded: Bool = false
    var running: Bool = false
    var lastExit: String = ""
    var lastActivity: Date?
    var recentLog: [String] = []
}

@MainActor
@Observable
final class ServicesModel {
    var items: [ServiceInfo] = []

    /// Все мои launchd-агенты из ~/Library/LaunchAgents: что запускают, по какому расписанию, работают ли.
    /// `launchctl print` на каждый агент — десятки мс каждый, поэтому в фоне.
    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            items = await Blocking.run { ServicesModel.scan() }
            refreshing = false
        }
    }
    @ObservationIgnored private var refreshing = false

    nonisolated static func scan() -> [ServiceInfo] {
        let uid = getuid()
        let dir = Paths.home + "/Library/LaunchAgents"
        var out: [ServiceInfo] = []
        for f in ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted() where f.hasSuffix(".plist") {
            let path = dir + "/" + f
            guard let d = FileManager.default.contents(atPath: path),
                  let pl = (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any],
                  let label = pl["Label"] as? String else { continue }
            let args = (pl["ProgramArguments"] as? [String]) ?? [pl["Program"] as? String].compactMap { $0 }
            // папка скрипта: первый аргумент внутри домашней папки
            let script = args.first { $0.hasPrefix(Paths.home) && !$0.hasPrefix(Paths.home + "/Library") }
            let folder = script.map { p -> String in
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: p, isDirectory: &isDir)
                return isDir.boolValue ? p : (p as NSString).deletingLastPathComponent
            }
            let mine = script != nil
            let title = folder.map { ($0 as NSString).lastPathComponent } ?? label
            var s = ServiceInfo(label: label, title: title, folder: (folder ?? "").replacingOccurrences(of: Paths.home, with: "~"),
                                plist: path, schedule: Self.schedule(pl), mine: mine,
                                command: args.joined(separator: " ").replacingOccurrences(of: Paths.home, with: "~"))
            let r = shell(["launchctl", "print", "gui/\(uid)/\(label)"])
            s.loaded = r.code == 0
            if s.loaded {
                s.running = r.out.contains("state = running")
                if let line = r.out.split(separator: "\n").first(where: { $0.contains("last exit code") }) {
                    s.lastExit = line.components(separatedBy: "=").last?.trimmingCharacters(in: .whitespaces) ?? ""
                }
            }
            if let fol = folder {
                var latest: Date?
                for c in [fol + "/state.json", fol + "/logs", (pl["StandardOutPath"] as? String) ?? "", (pl["StandardErrorPath"] as? String) ?? ""] where !c.isEmpty {
                    if let a = try? FileManager.default.attributesOfItem(atPath: c), let d = a[.modificationDate] as? Date { latest = max(latest ?? d, d) }
                }
                s.lastActivity = latest
                s.recentLog = tailLog(fol + "/logs")
                if s.recentLog.isEmpty, let o = pl["StandardErrorPath"] as? String ?? pl["StandardOutPath"] as? String,
                   let t = try? String(contentsOfFile: o, encoding: .utf8) {
                    s.recentLog = Array(t.split(separator: "\n").suffix(12).map(String.init).reversed())
                }
            }
            out.append(s)
        }
        return out.sorted { ($0.mine ? 0 : 1, $0.title) < ($1.mine ? 0 : 1, $1.title) }
    }

    nonisolated private static func schedule(_ pl: [String: Any]) -> String {
        var parts: [String] = []
        if let i = (pl["StartInterval"] as? NSNumber)?.intValue {
            parts.append(i % 3600 == 0 ? "раз в \(i / 3600) ч" : (i % 60 == 0 ? "раз в \(i / 60) мин" : "раз в \(i) с"))
        }
        let cal = pl["StartCalendarInterval"]
        for c in (cal as? [[String: Any]]) ?? (cal as? [String: Any]).map { [$0] } ?? [] {
            let h = (c["Hour"] as? NSNumber)?.intValue, m = (c["Minute"] as? NSNumber)?.intValue ?? 0
            let wd = (c["Weekday"] as? NSNumber)?.intValue
            let days = ["вс", "пн", "вт", "ср", "чт", "пт", "сб", "вс"]
            parts.append((wd.map { days[$0 % 8] + " " } ?? "") + (h.map { String(format: "%02d:%02d", $0, m) } ?? "каждый час в :\(m)"))
        }
        if pl["KeepAlive"] as? Bool == true || pl["KeepAlive"] is [String: Any] { parts.append("всегда (KeepAlive)") }
        if pl["RunAtLoad"] as? Bool == true && parts.isEmpty { parts.append("при входе") }
        return parts.isEmpty ? "по запросу" : parts.joined(separator: ", ")
    }

    nonisolated private static func tailLog(_ dir: String) -> [String] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        let sorted = files.filter { !$0.hasPrefix(".") }.sorted { a, b in
            let da = (try? fm.attributesOfItem(atPath: dir + "/" + a)[.modificationDate] as? Date) ?? .distantPast
            let db = (try? fm.attributesOfItem(atPath: dir + "/" + b)[.modificationDate] as? Date) ?? .distantPast
            return da > db
        }
        guard let f = sorted.first, let text = try? String(contentsOfFile: dir + "/" + f, encoding: .utf8) else { return [] }
        return Array(text.split(separator: "\n").suffix(12).map(String.init).reversed())
    }

    /// Включить/выключить: launchctl bootstrap / bootout.
    func toggle(_ s: ServiceInfo) {
        let uid = getuid()
        if s.loaded {
            shell(["launchctl", "bootout", "gui/\(uid)/\(s.label)"])
        } else {
            shell(["launchctl", "bootstrap", "gui/\(uid)", s.plist])
        }
        refresh()
    }
}
