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
final class AvatarCache: ObservableObject {
    static let shared = AvatarCache()
    @Published private var images: [String: NSImage] = [:]
    private var loading: Set<String> = []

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
    @ObservedObject private var cache = AvatarCache.shared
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
        let list = ModelCatalog.models(engine)
        Picker("", selection: $model) {
            Text(ModelCatalog.label(engine, "")).tag("")
            ForEach(list, id: \.value) { m in Text(m.name).tag(m.value) }
            if !model.isEmpty && !list.contains(where: { $0.value == model }) { Text(model).tag(model) }
        }
        .labelsHidden()
        .id(tick)
        .onReceive(NotificationCenter.default.publisher(for: .modelsChanged)) { _ in tick += 1 }
    }
}
