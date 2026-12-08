import Foundation
import Darwin

struct ProcInfo: Identifiable, Hashable {
    var id: Int32 { pid }
    let pid: Int32
    let ppid: Int32
    let name: String
    let path: String
    let cwd: String
    let rss: UInt64          // байты
    var cpu: Double = 0      // %
    var started: Date? = nil
    /// Запущен из терминала (есть управляющий tty) — такие массово не гашу: это может быть твоя сессия.
    var tty: Bool = false
}

/// Корни процессов задачи для монитора: агенты и серверы задачи плюс её worktree (всё, что работает внутри папки).
struct TaskRoots {
    let taskId: Int
    let roots: [Int32]
    let worktree: String
}

/// Точка истории нагрузки (раз в 3 с, храню 30 минут).
struct LoadSample: Identifiable {
    var id: Date { at }
    let at: Date
    let pultRSS: UInt64
    let pultCPU: Double
    let pultProcs: Int
    let userProcs: Int
    let sysUsed: UInt64
    let swap: UInt64
    let byTask: [Int: UInt64]
}

/// Память Мака: всего, занято (как «Использовано памяти» в Мониторе системы), своп.
enum SystemMemory {
    static var total: UInt64 = {
        var v: UInt64 = 0; var n = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &v, &n, nil, 0); return v
    }()
    static func used() -> UInt64 {
        var st = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &st) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) } }
        guard r == KERN_SUCCESS else { return 0 }
        let page = UInt64(vm_kernel_page_size)
        let app = UInt64(st.internal_page_count) - min(UInt64(st.internal_page_count), UInt64(st.purgeable_count))
        return (app + UInt64(st.wire_count) + UInt64(st.compressor_page_count)) * page
    }
    static func swap() -> UInt64 {
        var x = xsw_usage(); var n = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &x, &n, nil, 0); return x.xsu_used
    }
}

/// Снимок процессов через libproc — без внешних команд.
enum ProcessTree {
    static func allPids() -> [Int32] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(n) + 64)
        let got = pids.withUnsafeMutableBufferPointer { buf in
            proc_listallpids(buf.baseAddress, Int32(buf.count * MemoryLayout<Int32>.size))
        }
        return Array(pids.prefix(Int(max(got, 0)))).filter { $0 > 0 }
    }

    static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let r = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return r == size ? info : nil
    }

    static func taskInfo(_ pid: Int32) -> proc_taskinfo? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let r = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        return r == size ? info : nil
    }

    static func cwd(_ pid: Int32) -> String {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let r = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size)
        guard r == size else { return "" }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            let p = raw.bindMemory(to: CChar.self)
            return String(cString: p.baseAddress!)
        }
    }

    static func path(_ pid: Int32) -> String {
        var buf = [CChar](repeating: 0, count: 4096)
        let r = proc_pidpath(pid, &buf, UInt32(buf.count))
        return r > 0 ? String(cString: buf) : ""
    }

    static func name(_ pid: Int32) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        let r = proc_name(pid, &buf, UInt32(buf.count))
        return r > 0 ? String(cString: buf) : ""
    }

    /// ppid-карта всех процессов
    static func parentMap() -> [Int32: Int32] {
        var m: [Int32: Int32] = [:]
        for pid in allPids() {
            if let b = bsdInfo(pid) { m[pid] = Int32(b.pbi_ppid) }
        }
        return m
    }

    static func descendants(of root: Int32, parents: [Int32: Int32]) -> [Int32] {
        var children: [Int32: [Int32]] = [:]
        for (p, pp) in parents { children[pp, default: []].append(p) }
        var out: [Int32] = []
        var stack = [root]
        while let x = stack.popLast() {
            for c in children[x] ?? [] { out.append(c); stack.append(c) }
        }
        return out
    }

    /// Гасим всё дерево: сначала детей, потом корень.
    static func killTree(root: Int32) {
        let all = descendants(of: root, parents: parentMap())
        for p in all.reversed() { kill(p, SIGTERM) }
        kill(root, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            for p in all + [root] where kill(p, 0) == 0 { kill(p, SIGKILL) }
        }
    }
}

/// Периодически снимает CPU/RAM. Пульт — родитель агентов, поэтому дерево каждого агента известно.
@MainActor
final class ProcessMonitor: ObservableObject {
    @Published private(set) var snapshot: [Int32: ProcInfo] = [:]
    @Published private(set) var parents: [Int32: Int32] = [:]
    @Published private(set) var history: [LoadSample] = []
    /// Какие процессы чьи: задача → pid'ы (агенты с детьми, серверы, всё с cwd внутри worktree).
    @Published private(set) var taskProcs: [Int: [Int32]] = [:]
    /// Store сообщает корни и worktree задач.
    var attribution: (() -> [TaskRoots])?
    private var cwdCache: [Int32: String] = [:]
    private var lastCPU: [Int32: (UInt64, Date)] = [:]
    private var timer: Timer?
    private let timebase: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom)
    }()

    func start(interval: TimeInterval = 3) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
        sample()
    }

    func sample() {
        let now = Date()
        var snap: [Int32: ProcInfo] = [:]
        var par: [Int32: Int32] = [:]
        var cpuNow: [Int32: (UInt64, Date)] = [:]
        for pid in ProcessTree.allPids() {
            guard let b = ProcessTree.bsdInfo(pid) else { continue }
            par[pid] = Int32(b.pbi_ppid)
            // подробности снимаем только у пользовательских процессов, чтобы не жечь CPU
            guard b.pbi_uid == getuid() else { continue }
            let t = ProcessTree.taskInfo(pid)
            let total = (t?.pti_total_user ?? 0) + (t?.pti_total_system ?? 0)
            var cpu = 0.0
            if let (prev, at) = lastCPU[pid] {
                let dt = now.timeIntervalSince(at)
                if dt > 0, total >= prev {
                    cpu = Double(total - prev) * timebase / 1e9 / dt * 100
                }
            }
            cpuNow[pid] = (total, now)
            snap[pid] = ProcInfo(pid: pid, ppid: Int32(b.pbi_ppid), name: ProcessTree.name(pid),
                                 path: "", cwd: "", rss: t?.pti_resident_size ?? 0, cpu: cpu,
                                 started: Date(timeIntervalSince1970: TimeInterval(b.pbi_start_tvsec)),
                                 tty: b.e_tdev != UInt32.max && b.e_tdev != 0)
        }
        lastCPU = cpuNow
        snapshot = snap
        parents = par
        attribute(now: now)
    }

    /// Раскладываю процессы по задачам и пишу точку истории.
    private func attribute(now: Date) {
        let me = getpid()
        cwdCache = cwdCache.filter { snapshot[$0.key] != nil }
        var children: [Int32: [Int32]] = [:]
        for (p, pp) in parents { children[pp, default: []].append(p) }
        func subtree(_ r: Int32) -> [Int32] {
            var out = [r], i = 0
            while i < out.count { out += children[out[i]] ?? []; i += 1 }
            return out
        }
        var owner: [Int32: Int] = [:]
        let roots = attribution?() ?? []
        for tr in roots { for r in tr.roots where snapshot[r] != nil { for p in subtree(r) where owner[p] == nil { owner[p] = tr.taskId } } }
        // всё, что работает внутри worktree задачи (dev-серверы, сироты), — тоже её; cwd читаю один раз на процесс
        let trees = roots.filter { !$0.worktree.isEmpty }
        if !trees.isEmpty {
            for pid in snapshot.keys where owner[pid] == nil && pid != me {
                let cwd = cwdCache[pid] ?? { let c = ProcessTree.cwd(pid); cwdCache[pid] = c; return c }()
                guard !cwd.isEmpty, let tr = trees.first(where: { cwd == $0.worktree || cwd.hasPrefix($0.worktree + "/") }) else { continue }
                for p in subtree(pid) where owner[p] == nil { owner[p] = tr.taskId }
            }
        }
        var byTask: [Int: [Int32]] = [:]
        for (p, id) in owner { byTask[id, default: []].append(p) }
        taskProcs = byTask
        let pult = Set(owner.keys)
        let mem = byTask.mapValues { $0.reduce(UInt64(0)) { $0 + (snapshot[$1]?.rss ?? 0) } }
        history.append(LoadSample(at: now,
                                  pultRSS: pult.reduce(0) { $0 + (snapshot[$1]?.rss ?? 0) } + (snapshot[me]?.rss ?? 0),
                                  pultCPU: pult.reduce(0) { $0 + (snapshot[$1]?.cpu ?? 0) } + (snapshot[me]?.cpu ?? 0),
                                  pultProcs: pult.count + 1, userProcs: snapshot.count,
                                  sysUsed: SystemMemory.used(), swap: SystemMemory.swap(), byTask: mem))
        if history.count > 600 { history.removeFirst(history.count - 600) }
    }

    func subtree(_ root: Int32) -> [Int32] { [root] + ProcessTree.descendants(of: root, parents: parents) }

    func tree(root: Int32) -> [ProcInfo] {
        let ids = [root] + ProcessTree.descendants(of: root, parents: parents)
        return ids.compactMap { snapshot[$0] }
    }

    func totals(roots: [Int32]) -> (cpu: Double, rss: UInt64, count: Int) {
        var cpu = 0.0, rss: UInt64 = 0, n = 0
        for r in roots { for p in tree(root: r) { cpu += p.cpu; rss += p.rss; n += 1 } }
        return (cpu, rss, n)
    }

    /// Процессы с cwd внутри папки проекта, которые не принадлежат Пульту.
    func foreign(in paths: [String], owned: Set<Int32>) -> [ProcInfo] {
        guard !paths.isEmpty else { return [] }
        var out: [ProcInfo] = []
        let me = getpid()
        for (pid, p) in snapshot where !owned.contains(pid) && pid != me {
            let cwd = ProcessTree.cwd(pid)
            guard !cwd.isEmpty, paths.contains(where: { cwd.hasPrefix($0) }) else { continue }
            out.append(ProcInfo(pid: pid, ppid: p.ppid, name: p.name, path: ProcessTree.path(pid),
                                cwd: cwd, rss: p.rss, cpu: p.cpu))
        }
        return out.sorted { $0.cpu > $1.cpu }
    }

    var pultSelf: (cpu: Double, rss: UInt64) {
        let p = snapshot[getpid()]
        return (p?.cpu ?? 0, p?.rss ?? 0)
    }
}

func formatBytes(_ b: UInt64) -> String {
    let mb = Double(b) / 1_048_576
    return mb >= 1024 ? String(format: "%.1f GB", mb / 1024) : String(format: "%.0f MB", mb)
}
