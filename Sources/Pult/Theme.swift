import SwiftUI
import AppKit

enum Palette {
    static let bg = Color(hex: 0x111214)
    static let side = Color(hex: 0x17181B)
    static let panel = Color(hex: 0x17191C)
    static let card = Color(hex: 0x1E2125)
    static let border = Color(hex: 0x2C3036)
    static let text = Color(hex: 0xE8E9EB)
    static let muted = Color(hex: 0x9BA1AA)
    static let faint = Color(hex: 0x7D838C)
    static let running = Color(hex: 0x6AA7FF)
    static let waiting = Color(hex: 0xF2A93B)
    static let done = Color(hex: 0x5CC68A)
    static let danger = Color(hex: 0xF06B6B)
    static let claude = Color(hex: 0xF0A27F)
    static let claudeBg = Color(hex: 0x3A2A22)
    static let codexBg = Color(hex: 0x2B3038)
    static let gemini = Color(hex: 0x8AB4F8)
    static let geminiBg = Color(hex: 0x1E2A3F)
    static let projects: [Color] = [Color(hex: 0x6AA7FF), Color(hex: 0xC58BF2), Color(hex: 0x5CC68A), Color(hex: 0xF0A27F), Color(hex: 0xF2D46B), Color(hex: 0x6BD6D6)]

    static func status(_ s: TaskStatus) -> Color {
        switch s {
        case .idle, .backlog: return faint
        case .queue: return muted
        case .running: return running
        case .waiting: return waiting
        case .done: return done
        case .stuck: return danger
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: 1)
    }
}

struct Chip: View {
    let text: String
    var fg: Color = Palette.muted
    var bg: Color = Color(hex: 0x2A2E34)
    var body: some View {
        Text(text).font(.system(size: 11, weight: .medium, design: .monospaced))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(fg).background(bg, in: RoundedRectangle(cornerRadius: 5))
    }
}

extension Engine {
    /// Цвет движка: значки, точки вкладок, узлы карты.
    var color: Color {
        switch self { case .claude: Palette.claude; case .codex: Color(hex: 0xD6DAE0); case .gemini: Palette.gemini }
    }
    var bg: Color {
        switch self { case .claude: Palette.claudeBg; case .codex: Palette.codexBg; case .gemini: Palette.geminiBg }
    }
}

struct EngineBadge: View {
    let engine: Engine
    let label: String
    var body: some View {
        Text(label.hasSuffix(" · ") ? label + (ModelCatalog.defaultName(engine) ?? "по умолчанию") : (label.isEmpty ? ModelCatalog.label(engine, "") : label)).font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .foregroundStyle(engine.color)
            .background(engine.bg, in: Capsule())
    }
}

struct SectionTitle: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.6).foregroundStyle(Palette.faint)
    }
}

/// Аватарки агентов: DiceBear bottts, генерятся по имени, кэшируются на диск.
@MainActor
@Observable
final class AvatarCache {
    static let shared = AvatarCache()
    private var images: [String: NSImage] = [:]
    @ObservationIgnored private var loading: Set<String> = []

    func image(for seed: String) -> NSImage? {
        if let i = images[seed] { return i }
        let file = Paths.avatars.appendingPathComponent("\(seed).png")
        if let i = NSImage(contentsOf: file) { images[seed] = i; return i }
        guard !loading.contains(seed) else { return nil }
        loading.insert(seed)
        let enc = seed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? seed
        guard let url = URL(string: "https://api.dicebear.com/9.x/bottts/png?seed=\(enc)&size=128") else { return nil }
        Task {
            if let (d, _) = try? await URLSession.shared.data(from: url), let img = NSImage(data: d) {
                try? d.write(to: file)
                self.images[seed] = img
            }
            self.loading.remove(seed)
        }
        return nil
    }
}

struct Avatar: View {
    let seed: String
    var size: CGFloat = 28
    var ring: Color? = nil
    private var cache: AvatarCache { .shared }
    var body: some View {
        ZStack {
            Circle().fill(Color(hex: 0x101113))
            if let img = cache.image(for: seed) {
                Image(nsImage: img).resizable().interpolation(.high).scaledToFit().padding(size * 0.06)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(ring ?? .clear, lineWidth: ring == nil ? 0 : 2).padding(-2))
    }
}

/// Выбор модели — список, который отдал сам движок (ModelCatalog), "" — его выбор по умолчанию.
struct ModelPicker: View {
    let engine: Engine
    @Binding var model: String
    @State private var tick = 0
    var body: some View {
        let _ = tick   // список моделей движка обновился — перерисовать подпись
        LazyPicker(label: ModelCatalog.label(engine, model), selection: $model) {
            let list = ModelCatalog.models(engine)
            return [(ModelCatalog.label(engine, ""), "")] + list.map { ($0.name, $0.value) }
                + (!model.isEmpty && !list.contains(where: { $0.value == model }) ? [(model, model)] : [])
        }
        .onReceive(NotificationCenter.default.publisher(for: .modelsChanged)) { _ in tick += 1 }
    }
}

/// Выпадающий выбор, меню которого собирается только по клику. Picker(.menu) на macOS сразу создаёт NSPopUpButton
/// со всем меню — в поле ввода задачи их два, и это была заметная часть времени открытия задачи.
struct LazyPicker<V: Hashable>: View {
    let label: String
    @Binding var selection: V
    let options: () -> [(String, V)]

    init(label: String, selection: Binding<V>, options: @escaping () -> [(String, V)]) {
        self.label = label; self._selection = selection; self.options = options
    }

    var body: some View {
        Button(action: popUp) {
            HStack(spacing: 5) {
                Text(label).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Palette.muted)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func popUp() {
        let menu = NSMenu()
        var current: NSMenuItem?
        for (title, value) in options() {
            let item = ActionMenuItem(title: title) { selection = value }
            if value == selection { item.state = .on; current = item }
            menu.addItem(item)
        }
        menu.popUp(positioning: current, at: NSEvent.mouseLocation, in: nil)
    }
}

/// Пункт меню для LazyMenu.
struct MenuAction {
    let title: String
    var destructive = false
    let action: () -> Void
}

/// Меню-кнопка, чьё NSMenu собирается по клику: Menu(.borderlessButton) сразу создаёт NSPopUpButton со всеми пунктами,
/// а в шапке задачи их два (выбор флоу по всем шаблонам и «…») — это время каждого открытия задачи.
struct LazyMenu<Label: View>: View {
    let items: () -> [MenuAction]
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: popUp) { label().contentShape(Rectangle()) }.buttonStyle(.plain)
    }

    private func popUp() {
        let menu = NSMenu()
        for x in items() {
            let item = ActionMenuItem(title: x.title, handler: x.action)
            if x.destructive { item.attributedTitle = NSAttributedString(string: x.title, attributes: [.foregroundColor: NSColor.systemRed]) }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

/// Пункт меню с замыканием вместо target/action.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}
