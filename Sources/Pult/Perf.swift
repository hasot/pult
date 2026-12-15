import SwiftUI
import Foundation
import AppKit

/// Замер отклика: `Pult --perf-test` на копии данных (PULT_SUPPORT=копия, PULT_PERF_TASK=id).
/// Открывает задачу и изображает ответ агента: 30 кусков текста в секунду, раз в 2 с — вызов инструмента,
/// раз в 20 с — ответ закончен. Сторож из фонового потока каждые 10 мс проверяет, свободен ли главный поток,
/// и в конце (PULT_PERF_SECONDS, по умолчанию 40) печатает подвисания и процессорное время.
/// Фоновое (Linear, запросы из Slack, серверы, судья, автоназвания) в этом режиме не запускается — копия не трогает работу.
enum PerfHarness {
    static let on = CommandLine.arguments.contains("--perf-test")
    static let env = ProcessInfo.processInfo.environment
    static var openTask: Int? { on ? env["PULT_PERF_TASK"].flatMap(Int.init) : nil }
    /// PULT_PERF_STEALTH=1: окно почти прозрачное (alpha 0.01 — macOS его рисует, глазу не видно), не ловит мышь,
    /// не активируется и стоит на экране без курсора — замер не мешает тому, кто работает за Маком.
    static let stealth = on && env["PULT_PERF_STEALTH"] == "1"
    /// PULT_PERF_WIDTH=1200: ширина окна замера (по умолчанию 1440) — узкое окно, где шапка задачи не помещается.
    static let width = CGFloat(Double(env["PULT_PERF_WIDTH"] ?? "") ?? 1440)

    /// Экран, где человек не работает (без курсора); один экран — главный.
    @MainActor static var spareScreen: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { !NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
    }

    /// Каждое новое окно замера — на экран без курсора, до первого показа; в stealth ещё и прозрачным и сквозным.
    /// Видимое окно (замер колесом) тоже не лезет на экран, где работает человек, и фокус не забирает.
    @MainActor static func placeWindows() {
        var placed = Set<ObjectIdentifier>()
        NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main) { n in
            MainActor.assumeIsolated {
                guard let w = n.object as? NSWindow, !placed.contains(ObjectIdentifier(w)) else { return }
                placed.insert(ObjectIdentifier(w))
                if stealth {
                    w.alphaValue = 0.01
                    w.ignoresMouseEvents = true
                    w.hasShadow = false
                }
                if let s = spareScreen {
                    w.setFrame(NSRect(x: s.visibleFrame.minX + 40, y: s.visibleFrame.maxY - 900 - 40, width: width, height: 900), display: false)
                }
            }
        }
    }
    /// Сколько раз пересчитывались ключевые вью (только в замере) — видно, что именно перерисовывается.
    nonisolated(unsafe) static var renders: [String: Int] = [:]
    static func count(_ name: String) { if on { renders[name, default: 0] += 1 } }

    private static let words = "Проверил компонент и нашёл, где ломается гидрация: **PurchaseWidget** монтируется дважды, потому что `useMediaQuery` на сервере отдаёт false, а на клиенте true. Исправление — один экземпляр и CSS-брейкпоинты вместо условного рендера.\n\n- первый пункт списка с `кодом`\n- второй пункт, чуть длиннее, чтобы переносился на новую строку в ленте\n\n| файл | строк |\n|---|---:|\n| widget.tsx | 120 |\n| page.tsx | 48 |\n\n".split(separator: " ").map(String.init)

    @MainActor static func start(_ store: AppStore, open rootOpen: @escaping (Int) -> Void) {
        guard on, let id = openTask else { return }
        // PULT_PERF_BLOCK=5: главный поток занят 5 с — проверка ловушки зависаний (HangCatcher)
        if let b = Double(env["PULT_PERF_BLOCK"] ?? "") { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Thread.sleep(forTimeInterval: b) } }
        // PULT_PERF_CASE=1: заметка задачи пишется в фоне — проверяю, что case.md появился целиком и главный поток не ждал
        if env["PULT_PERF_CASE"] != nil {
            let url = Paths.taskDir(id).appendingPathComponent("case.md")
            try? FileManager.default.removeItem(at: url)
            let t0 = Date()
            CaseFile.write(store: store, taskId: id); CaseFile.write(store: store, taskId: id)   // вторая подряд — первая пропускается
            let mainMs = Date().timeIntervalSince(t0) * 1000
            AppStore.io.async { DispatchQueue.main.async {
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let events = store.feed(id).filter { $0.kind != .tool }.count
                print(String(format: "PERF case: на главном %.1f мс, файл %d знаков, шапка %@, событий в ленте %d, записей в файле %d", mainMs, text.count,
                             text.contains("# #\(id) ") ? "есть" : "НЕТ", events, text.components(separatedBy: "\n**").count - 1))
                fflush(stdout); exit(0)
            } }
            return
        }
        // PULT_PERF_BARE=1: экран задачи в отдельном окне AppKit со своим NSHostingView, без SwiftUI-каркаса (сайдбар, RootView) —
        // сколько стоит само открытие задачи, если окно собрать на AppKit (переход — замена rootView у хостинга)
        var bareWin: NSWindow?
        let open: (Int) -> Void = env["PULT_PERF_BARE"] != "1" ? rootOpen : { tid in
            guard tid >= 0 else { return }
            let v = AnyView(TaskDetailView(taskId: tid, start: store.startView(tid), close: {}).id(tid)
                .environment(store).environment(store.monitor).environment(store.services).environment(store.linear)
                .environment(store.requests).environment(store.ext).environment(store.signals).preferredColorScheme(.dark))
            if let hv = bareWin?.contentView as? NSHostingView<AnyView> { hv.rootView = v; return }
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: v)
            w.orderFrontRegardless()
            bareWin = w
        }
        if let b = ProcessTree.bsdInfo(getpid()) {
            let started = Double(b.pbi_start_tvsec) + Double(b.pbi_start_tvusec) / 1e6
            print(String(format: "PERF launch: %.0f мс от старта процесса до первого кадра", (Date().timeIntervalSince1970 - started) * 1000))
        }
        // сначала отдельно меряю открытие задачи (чтение ленты, первая раскладка), потом — стрим
        let w = Watchdog()
        // PULT_PERF_GO=файл: перед открытием печатаю «PERF ready» и жду этот файл — профайлер успевает подключиться к открытию
        @MainActor func whenGo(_ f: @escaping @MainActor () -> Void) {
            guard let go = env["PULT_PERF_GO"] else { return f() }
            print("PERF ready"); fflush(stdout)
            @MainActor func poll() {
                if FileManager.default.fileExists(atPath: go) { f() }
                else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { MainActor.assumeIsolated { poll() } } }
            }
            poll()
        }
        // PULT_PERF_PRE=173,-1: сначала открыть эти задачи (-1 — назад на главный экран) (по секунде на каждую) — замер перехода между задачами, а не первого открытия после запуска
        let pre = (env["PULT_PERF_PRE"] ?? "").split(separator: ",").compactMap { Int($0) }
        for (i, p) in pre.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + (Double(env["PULT_PERF_OPEN_AT"] ?? "") ?? 1) + Double(i)) { MainActor.assumeIsolated { open(p) } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (Double(env["PULT_PERF_OPEN_AT"] ?? "") ?? 1) + Double(pre.count)) { MainActor.assumeIsolated { whenGo {   // PULT_PERF_OPEN_AT=3 — после прогрева лент
            w.start()   // с момента открытия: подвисания запуска в замер открытия не попадают
            let t0 = Date()
            open(id)
            DispatchQueue.main.async {
                let first = Date().timeIntervalSince(t0)
                // лента могла дочитываться в фоне — жду её и кадр с ней
                var full = 0.0
                @MainActor func waitFeed() {
                    if store.peekFeedBox(id).loaded && renders["feedRow", default: 0] > 0 { DispatchQueue.main.async { full = Date().timeIntervalSince(t0) } }
                    else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.002) { MainActor.assumeIsolated { waitFeed() } } }
                }
                waitFeed()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    let r = w.stop(quiet: ProcessInfo.processInfo.environment["PULT_PERF_HITCHES"] == nil)
                    print(String(format: "PERF open: до первого кадра %.0f мс, до ленты %.0f мс, худшее подвисание %.0f мс, всего занят %.0f мс", first * 1000, full * 1000, r.max * 1000, r.total * 1000))
                    if env["PULT_PERF_INTERACT"] != nil { interact() }
                    if env["PULT_PERF_TYPE"] != nil { return typing() }
                    if env["PULT_PERF_SCROLL"] != nil { return scrolling(store, id) }
                    run(store, id)
                }
            }
        } } }
    }

    /// PULT_PERF_INTERACT=1: события прямо в окно (мышь не двигается) — клик попадает в текст ответа, протяжка выделяет,
    /// выделенное копируется (в отдельный буфер), колесо над текстом листает ленту.
    @MainActor private static func interact() {
        guard let w = NSApp.windows.first(where: { $0.isVisible }), let root = w.contentView else { return print("INTERACT нет окна") }
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        let texts = all(root).compactMap { $0 as? RichTextView }.filter { !$0.isHiddenOrHasHiddenAncestor && $0.visibleRect.height > 40 }
        guard let tv = texts.first(where: { ($0.textStorage?.length ?? 0) > 200 }) ?? texts.first else { return print("INTERACT нет RichTextView, всего \(texts.count)") }
        let scroll = all(root).compactMap { $0 as? NSScrollView }.filter { $0.documentView != nil && tv.isDescendant(of: $0) }.last
        func mouse(_ t: NSEvent.EventType, _ at: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(with: t, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        let vis = tv.visibleRect.intersection(tv.bounds)
        let a = tv.convert(NSPoint(x: vis.minX + 5, y: vis.midY), to: nil)
        let b = tv.convert(NSPoint(x: vis.maxX - 5, y: vis.midY + 30), to: nil)
        let hit = root.superview.flatMap { $0.hitTest($0.convert(a, from: nil)) }
        print("INTERACT hitTest над текстом → \(hit.map { String(describing: type(of: $0)) } ?? "nil")\(hit === tv ? " (он сам)" : "")")
        var chain: [String] = []; var v: NSView? = tv
        while let x = v { chain.append("\(type(of: x))\(x.isFlipped ? "ᶠ" : "")"); v = x.superview }
        print("INTERACT предки: " + chain.joined(separator: " < "))
        print("INTERACT tv в окне: \(tv.convert(tv.bounds, to: nil)), visible \(tv.visibleRect), a=\(a)")
        if let h = hit, let sv = h.superview { print("INTERACT попал в \(type(of: h)) frame \(sv.convert(h.frame, to: nil))") }
        // протяжка: событие нажатия — через окно, как от настоящей мыши; протяжку и отпускание NSTextView заберёт своим циклом
        if let d = mouse(.leftMouseDragged, b), let u = mouse(.leftMouseUp, b) { NSApp.postEvent(d, atStart: false); NSApp.postEvent(u, atStart: false) }
        if let down = mouse(.leftMouseDown, a) { tv.mouseDown(with: down) }   // окно замера не ключевое — первый клик через окно NSTextView не берёт
        print("INTERACT протяжка мышью: выделено \(tv.selectedRange().length) знаков из \(tv.textStorage?.length ?? 0)")
        // копирование — в отдельный буфер, не в общий
        let pb = NSPasteboard(name: NSPasteboard.Name("pult-perf-interact"))
        pb.clearContents()
        let copied = tv.writeSelection(to: pb, types: tv.writablePasteboardTypes)   // как ⌘C
        print("INTERACT копирование: \(copied ? "ок" : "нет"), \(pb.string(forType: .string)?.count ?? 0) знаков")
        pb.releaseGlobally()
        let y0 = scroll?.contentView.bounds.origin.y ?? -1
        let p = tv.convert(NSPoint(x: vis.midX, y: vis.midY), to: nil)
        if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 120, wheel2: 0, wheel3: 0) {
            cg.location = CGPoint(x: p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - p.y)   // событие без окна: координаты сразу в окне
            if let e = NSEvent(cgEvent: cg) { w.sendEvent(e) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            print("INTERACT колесо над текстом: прокрутка \(Int(y0)) → \(Int(scroll?.contentView.bounds.origin.y ?? -1))")
        }
    }

    /// PULT_PERF_TYPE=1: набор в поле ввода — 20 знаков в секунду 5 с: CPU, подвисания и что пересчитывается на каждое нажатие.
    @MainActor private static func typing() {
        guard let w = NSApp.windows.first(where: { $0.isVisible }), let root = w.contentView else { return print("TYPE нет окна") }
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        guard let tv = all(root).compactMap({ $0 as? NSTextView }).first(where: { $0.isEditable }) else { print("TYPE нет поля ввода"); exit(1) }
        let r0 = renders, cpu0 = cpuSeconds(), wd = Watchdog()
        wd.start()
        var n = 0
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
            MainActor.assumeIsolated {
                n += 1
                tv.insertText(n % 12 == 0 ? " " : "а", replacementRange: NSRange(location: NSNotFound, length: 0))
                guard n >= 100 else { return }
                timer.invalidate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    let r = wd.stop(quiet: true), cpu = cpuSeconds() - cpu0
                    let diff = renders.filter { $0.value != r0[$0.key, default: 0] }.map { "\($0.key)+\($0.value - r0[$0.key, default: 0])" }.sorted().joined(separator: " ")
                    print(String(format: "PERF type: 100 нажатий, cpu=%.2fs (%.1f мс на нажатие), подвисаний>50мс=%d, max=%.0fms; пересчитано: %@; в поле %d знаков",
                                 cpu, cpu * 10, r.over50, r.max * 1000, diff, tv.string.count))
                    fflush(stdout); exit(0)
                }
            }
        }
    }

    /// PULT_PERF_SCROLL=1: чтение назад — лента уезжает вверх на 60 pt каждые 16 мс, 3 с: подвисания, CPU, сколько строк собрано.
    /// Колесо в неключевом окне замера прокрутка не берёт, поэтому двигаю видимую область напрямую — ленте это то же самое.
    /// PULT_PERF_SCROLL=live: как читают, пока модель работает — от низа вверх колесом по 6 pt каждые 16 мс 5 с, а в задаче идёт ответ
    /// и вызовы инструментов; «утянуло вниз» — сколько раз лента сама уехала вниз против прокрутки. Колесо доходит только до
    /// видимого окна — без PULT_PERF_STEALTH.
    /// PULT_PERF_SCROLL=follow: то же, но ленту не трогаю — она должна сама ехать за ответом (худший и последний отрыв от низа).
    @MainActor private static func scrolling(_ store: AppStore, _ id: Int) {
        guard let w = NSApp.windows.first(where: { $0.isVisible }), let root = w.contentView else { return print("SCROLL нет окна") }
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        // лента — прокрутка, в которой ответы модели (RichTextView), а без них (PULT_SWIFTUI_TEXT) — с самым высоким документом
        let svs = all(root).compactMap { $0 as? NSScrollView }.filter { $0.documentView != nil }
        guard let sv = svs.first(where: { s in all(s).contains { $0 is RichTextView } }) ?? svs.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else { print("SCROLL нет ленты"); exit(1) }
        let follow = env["PULT_PERF_SCROLL"] == "follow", live = follow || env["PULT_PERF_SCROLL"] == "live"
        let step: CGFloat = follow ? 0 : live ? 6 : 60, ticks = live ? 300 : 190
        var worstGap: CGFloat = 0
        func gap() -> CGFloat { (sv.documentView?.frame.height ?? 0) - sv.contentView.bounds.maxY }
        let y0 = sv.contentView.bounds.origin.y, cpu0 = cpuSeconds(), wd = Watchdog(), r0 = renders
        wd.start()
        var n = 0, wi = 0, pulled = 0, pulledPt: CGFloat = 0
        var set = y0
        if live { store.setActivity(id, "Думает") }
        Timer.scheduledTimer(withTimeInterval: 0.016, repeats: true) { timer in
            MainActor.assumeIsolated {
                n += 1
                let cur = sv.contentView.bounds.origin.y
                if cur > set + 20 { pulled += 1; pulledPt += cur - set }
                if live {
                    var chunk = ""
                    for _ in 0..<2 { chunk += words[wi % words.count] + " "; wi += 1 }
                    store.stream(id, role: "chat", chunk)
                    if n % 15 == 0 { store.append(id, FeedEvent(kind: .tool, role: "chat", text: "Read src/components/File\(n).tsx")); store.setActivity(id, "Read File\(n).tsx") }
                    if n % 60 == 0 { store.breakStream(id) }
                }
                if follow { worstGap = max(worstGap, n > 30 ? gap() : 0); set = cur } else if live {
                    // как колесо: событие прямо в окно над лентой (у неключевого окна иначе не прокрутить) — SwiftUI видит,
                    // что листаю я (фаза прокрутки), а не лента сама сдвинулась
                    set = max(0, cur - step)
                    let p = sv.convert(NSPoint(x: sv.bounds.midX, y: sv.bounds.midY), to: nil)
                    if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(step), wheel2: 0, wheel3: 0) {
                        cg.location = CGPoint(x: p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - p.y)
                        // невидимое окно замера не ловит мышь — пропускаю только это событие, синхронно
                        if let e = NSEvent(cgEvent: cg), let win = sv.window { let ig = win.ignoresMouseEvents; win.ignoresMouseEvents = false; win.sendEvent(e); win.ignoresMouseEvents = ig }
                    }
                } else {
                    set = max(0, cur - step)
                    sv.contentView.scroll(to: NSPoint(x: sv.contentView.bounds.origin.x, y: set))
                    sv.reflectScrolledClipView(sv.contentView)
                }
                guard n >= ticks else { return }
                timer.invalidate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    let r = wd.stop(quiet: true), cpu = cpuSeconds() - cpu0
                    if follow { print(String(format: "PERF follow: до низа в конце %.0f pt, худший отрыв %.0f pt (после первой половины секунды)", gap(), worstGap)) }
                    print(String(format: "PERF scroll: прокручено %.0f pt из %.0f, cpu=%.2fs, подвисаний>50мс=%d >100мс=%d, max=%.0fms; строк собрано %d; утянуло вниз %d раз на %.0f pt; доводок вниз %d; листаю сам %d",
                                 y0 - sv.contentView.bounds.origin.y, step * CGFloat(ticks), cpu, r.over50, r.over100, r.max * 1000, renders["feedRow", default: 0] - r0["feedRow", default: 0], pulled, pulledPt, renders["drift", default: 0] - r0["drift", default: 0], renders["userScroll", default: 0] - r0["userScroll", default: 0]))
                    fflush(stdout); exit(0)
                }
            }
        }
    }

    @MainActor private static func run(_ store: AppStore, _ id: Int) {
        let seconds = Double(env["PULT_PERF_SECONDS"] ?? "") ?? 40
        // окно всегда видно и одного размера: перекрытое окно macOS не рисует, и замер вышел бы заниженным
        if let w = NSApp.windows.first(where: { $0.isVisible }) ?? NSApp.windows.first {
            w.level = .floating   // на экране без курсора (placeWindows) — поверх только там
            w.orderFrontRegardless()
        }
        let watchdog = Watchdog()
        watchdog.start()
        let cpu0 = cpuSeconds()
        var tick = 0, w = 0
        let toolEvery = Int(env["PULT_PERF_TOOLS"] ?? "").map { max(1, 30 / max($0, 1)) } ?? 0
        let other = store.tasks.first { $0.id != id }?.id
        store.setActivity(id, "Думает")
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { timer in
            MainActor.assumeIsolated {
                tick += 1
                var chunk = ""
                for _ in 0..<3 { chunk += words[w % words.count] + " "; w += 1 }
                store.stream(id, role: "chat", chunk)
                // PULT_PERF_TOOLS=8: столько вызовов инструментов в секунду — в открытой задаче и в соседней (так работает живой агент)
                if toolEvery > 0 && tick % toolEvery == 0 {
                    store.append(id, FeedEvent(kind: .tool, role: "chat", text: "Read src/components/File\(tick).tsx"))
                    store.setActivity(id, "Read File\(tick).tsx")
                    if let o = other { store.setActivity(o, "Grep useMediaQuery #\(tick)") }
                }
                if tick % 60 == 0 {
                    store.append(id, FeedEvent(kind: .tool, role: "chat", text: "$ rg -n useMediaQuery src/components #\(tick)"))
                    store.setActivity(id, "$ rg -n useMediaQuery #\(tick)")
                    store.breakStream(id)
                }
                if tick % 600 == 0 {
                    let text = store.perfStreamText(id)
                    store.perfEndStream(id)
                    store.append(id, FeedEvent(kind: .chat, role: "chat", engine: "claude", model: "", text: text))
                    store.setActivity(id, "Думает")
                }
                if let shot = env["PULT_PERF_SHOT"], tick == 30 * 12 || tick == 30 * 21 {   // снимок окна на 12-й и 21-й секунде
                    // своё окно как на экране (cacheDisplay не видит содержимое ScrollView)
                    if let w = NSApp.windows.first(where: { $0.isVisible }),
                       let img = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming, .bestResolution]) {
                        try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shot + "-\(tick / 30)s.png"))
                    }
                }
                if Double(tick) / 30 >= seconds {
                    timer.invalidate()
                    let cpu = cpuSeconds() - cpu0
                    let r = watchdog.stop()
                    print("PERF renders: " + renders.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") + " composerH=\(TaskDetailView.composerHeight) windowMin=\(NSApp.windows.first(where: { $0.isVisible }).map { "\(Int($0.contentMinSize.width))x\(Int($0.contentMinSize.height))" } ?? "-") feed=\(store.feed(id).count) streamActive=\(store.streamBox(AppStore.tkey(id, "")).active)")
                    print(String(format: "PERF cpu=%.2fs over %.0fs (%.0f%%) hitches>50ms=%d >100ms=%d >250ms=%d max=%.0fms total-lag=%.0fms",
                                 cpu, seconds, cpu / seconds * 100, r.over50, r.over100, r.over250, r.max * 1000, r.total * 1000))
                    fflush(stdout)
                    exit(0)
                }
            }
        }
    }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    /// Пингует главный поток и меряет, через сколько он ответил.
    final class Watchdog: @unchecked Sendable {
        private var running = true
        private let lock = NSLock()
        private var lags: [Double] = []
        private var at: [String] = []
        private let t0 = Date()
        func start() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ running }) {
                    let sent = Date()
                    let sem = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { sem.signal() }
                    sem.wait()
                    let lag = Date().timeIntervalSince(sent)
                    if lag > 0.05 { lock.withLock { lags.append(lag); at.append(String(format: "%.1fs:%.0fms", sent.timeIntervalSince(t0), lag * 1000)) } }
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
        }
        func stop(quiet: Bool = false) -> (over50: Int, over100: Int, over250: Int, max: Double, total: Double) {
            lock.withLock {
                running = false
                if !quiet { print("PERF hitches at: " + at.joined(separator: " ")) }
                return (lags.count, lags.filter { $0 > 0.1 }.count, lags.filter { $0 > 0.25 }.count, lags.max() ?? 0, lags.reduce(0, +))
            }
        }
    }
}
