import Foundation

/// Ловушка зависаний: фоновый поток раз в полсекунды проверяет, отвечает ли главный. Не отвечает 3 с — один раз на зависание
/// снимаю стек всего процесса системным `sample` в <данные Пульта>/hangs/hang-<время>.txt: по нему видно, где стоит главный поток.
/// Падения и зависания без этого не разобрать — macOS пишет только «slow hid response (19 s)» без стека.
enum HangCatcher {
    static var dir: URL { Paths.support.appendingPathComponent("hangs", isDirectory: true) }

    static func start() {
        let pid = ProcessInfo.processInfo.processIdentifier
        Thread.detachNewThread {
            Thread.current.name = "pult.hang-catcher"
            let lock = NSLock()
            var answered = Date()
            var sampled = false
            while true {
                DispatchQueue.main.async { lock.withLock { answered = Date() } }
                Thread.sleep(forTimeInterval: 0.5)
                let stuck = Date().timeIntervalSince(lock.withLock { answered })
                if stuck < 1 { sampled = false; continue }
                guard stuck >= 3, !sampled else { continue }
                sampled = true
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let df = DateFormatter()
                df.dateFormat = "yyyy-MM-dd-HHmmss"
                let file = dir.appendingPathComponent("hang-\(df.string(from: Date())).txt").path
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                p.arguments = ["\(pid)", "5", "-mayDie", "-file", file]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run()
                p.waitUntilExit()
                // старые снимки не копятся: оставляю 20 последних
                let fm = FileManager.default
                let all = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("hang-") }.sorted()
                for f in all.dropLast(20) { try? fm.removeItem(atPath: dir.path + "/" + f) }
            }
        }
    }
}
