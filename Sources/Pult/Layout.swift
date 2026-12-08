import SwiftUI
import AppKit

/// Раскладка окна, которой управляет сам человек: ширины панелей, скрытые панели, свёрнутые блоки — всё запоминается.
enum LayoutKeys {
    static let sidebarWidth = "pult.layout.sidebarWidth"
    static let sidebarHidden = "pult.layout.sidebarHidden"
    static let inspectorWidth = "pult.layout.inspectorWidth"
    static let inspectorHidden = "pult.layout.inspectorHidden"
    static let collapsedSections = "pult.layout.collapsedSections"
}

/// Граница панели, которую можно тянуть мышью. `grows` = +1, если ширина растёт при движении вправо (левая панель), −1 — для правой.
struct ResizeHandle: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    let grows: Double
    @State private var start: Double?
    @State private var hover = false

    var body: some View {
        Rectangle().fill(hover || start != nil ? Palette.running.opacity(0.6) : Palette.border)
            .frame(width: hover || start != nil ? 2 : 1)
            .frame(maxHeight: .infinity)
            .overlay(
                Color.clear.frame(width: 9).contentShape(Rectangle())
                    .onHover { inside in
                        hover = inside
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { v in
                            if start == nil { start = width }
                            width = min(max(start! + grows * Double(v.translation.width), range.lowerBound), range.upperBound)
                        }
                        .onEnded { _ in start = nil })
            )
            .zIndex(10)
    }
}

/// Кнопка скрыть/показать панель — одинаковая везде.
struct PanelToggle: View {
    let systemImage: String
    let help: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage).font(.system(size: 13)).frame(width: 26, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(Palette.muted).help(help)
    }
}

/// Блок правой панели, который сворачивается по клику на заголовок (состояние общее для всех задач).
struct CollapsibleSection<Content: View, Trailing: View>: View {
    let id: String
    let title: String
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content
    @AppStorage(LayoutKeys.collapsedSections) private var collapsedRaw = ""

    init(id: String, title: String, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }, @ViewBuilder content: @escaping () -> Content) {
        self.id = id; self.title = title; self.trailing = trailing; self.content = content
    }

    private var collapsed: Bool { collapsedRaw.split(separator: ",").contains { $0 == id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    var s = Set(collapsedRaw.split(separator: ",").map(String.init))
                    if collapsed { s.remove(id) } else { s.insert(id) }
                    withAnimation(.easeOut(duration: 0.15)) { collapsedRaw = s.sorted().joined(separator: ",") }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down").font(.system(size: 8, weight: .bold)).frame(width: 10)
                        SectionTitle(text: title)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(Palette.faint)
                Spacer()
                trailing()
            }
            if !collapsed { content() }
        }
    }
}

/// Меню «Вид»: те же переключатели с клавиатуры.
struct LayoutCommands: Commands {
    @AppStorage(LayoutKeys.sidebarHidden) private var sidebarHidden = false
    @AppStorage(LayoutKeys.inspectorHidden) private var inspectorHidden = false
    @AppStorage(LayoutKeys.sidebarWidth) private var sidebarWidth = 272.0
    @AppStorage(LayoutKeys.inspectorWidth) private var inspectorWidth = 360.0

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(sidebarHidden ? "Показать левую панель" : "Скрыть левую панель") { withAnimation { sidebarHidden.toggle() } }
                .keyboardShortcut("s", modifiers: [.control, .command])
            Button(inspectorHidden ? "Показать панель задачи" : "Скрыть панель задачи") { withAnimation { inspectorHidden.toggle() } }
                .keyboardShortcut("0", modifiers: [.option, .command])
            Button("Вернуть ширины панелей") { sidebarWidth = 272; inspectorWidth = 360 }
        }
    }
}
