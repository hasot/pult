import SwiftUI
import AppKit

/// Готовый текст ответа через AppKit (NSTextView, TextKit 1): SwiftUI Text раскладывает через NSStringDrawing —
/// в ~8 раз дороже, а при открытии задачи ленивая лента меряет десятки тысяч знаков вне экрана.
/// Выделение, копирование, ссылки — от NSTextView.
struct RichText: NSViewRepresentable {
    /// Картинки без окна (--render-*) рисует ImageRenderer — он не умеет NSView, там текст остаётся SwiftUI.
    /// PULT_SWIFTUI_TEXT=1 — прежний текст SwiftUI (сравнить или обойти, если с AppKit что-то не так).
    nonisolated static let on: Bool = {
        let args = CommandLine.arguments
        if args.contains(where: { $0.hasPrefix("--render-") }) && !args.contains("--render-bench") { return false }
        return ProcessInfo.processInfo.environment["PULT_SWIFTUI_TEXT"] != "1"
    }()
    let text: NSAttributedString
    /// Ширина по содержимому (таблица): не тянется по ширине ленты и не переносится уже́.
    var fixedWidth: CGFloat? = nil

    func makeNSView(context: Context) -> RichTextView { RichTextView() }

    func updateNSView(_ v: RichTextView, context: Context) { v.set(text) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView v: RichTextView, context: Context) -> CGSize? {
        v.set(text)
        if let fixedWidth { return CGSize(width: fixedWidth, height: v.height(for: fixedWidth)) }
        guard let w = proposal.width, w.isFinite else { return v.size(for: 100_000) }
        return CGSize(width: w, height: v.height(for: w))
    }

    /// Строчная разметка Markdown (жирный, курсив, `код`, ссылки) → атрибуты AppKit. Перенос строки внутри абзаца — U+2028,
    /// чтобы TextKit не считал его новым абзацем с отступом.
    nonisolated static func inline(_ s: String, font: NSFont, color: NSColor) -> NSMutableAttributedString {
        let src = s.replacingOccurrences(of: "\n", with: "\u{2028}")
        let a = (try? AttributedString(markdown: src, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(src)
        let out = NSMutableAttributedString()
        for run in a.runs {
            var f = font
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: color]
            if let i = run.inlinePresentationIntent {
                if i.contains(.code) { f = .monospacedSystemFont(ofSize: font.pointSize, weight: .regular) }
                var traits = f.fontDescriptor.symbolicTraits
                if i.contains(.stronglyEmphasized) { traits.insert(.bold) }
                if i.contains(.emphasized) { traits.insert(.italic) }
                if traits != f.fontDescriptor.symbolicTraits { f = NSFont(descriptor: f.fontDescriptor.withSymbolicTraits(traits), size: f.pointSize) ?? f }
                if i.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            if let link = run.link { attrs[.link] = link }
            attrs[.font] = f
            out.append(NSAttributedString(string: String(a.characters[run.range]), attributes: attrs))
        }
        return out
    }
}

final class RichTextView: NSTextView {
    private var current: NSAttributedString?
    /// Замеры по ширине: SwiftUI спрашивает размер при разных ширинах (и без ширины — «идеальный»), текст при этом не меняется.
    private var measured: [CGFloat: CGSize] = [:]

    /// TextKit 1: на тех же ответах в ~4 раза быстрее TextKit 2, высота точная сразу (у TextKit 2 после ensureLayout
    /// usageBounds бывает оценкой — текст налезал на следующий блок), и умеет NSTextTable для таблиц.
    convenience init() {
        self.init(usingTextLayoutManager: false)
        isEditable = false
        isSelectable = true
        drawsBackground = false
        isRichText = true
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
    }

    func set(_ s: NSAttributedString) {
        guard s !== current else { return }
        current = s
        textStorage?.setAttributedString(s)
        measured = [:]
    }

    /// Размер текста при ширине w; контейнер после замера возвращается к ширине самой вью — иначе текст рисуется по ширине замера.
    func size(for w: CGFloat) -> CGSize {
        if let s = measured[w] { return s }
        guard let tc = textContainer else { return .zero }
        layout(width: w)
        let r = layoutManager?.usedRect(for: tc) ?? .zero
        let s = CGSize(width: ceil(r.width), height: ceil(r.height))
        if measured.count > 8 { measured = [:] }
        measured[w] = s
        if bounds.width > 0 && bounds.width != w { tc.size = NSSize(width: bounds.width, height: CGFloat.greatestFiniteMagnitude) }   // разложится при отрисовке
        return s
    }

    private var measuring = false

    private func layout(width w: CGFloat) {
        guard let tc = textContainer else { return }
        measuring = true
        defer { measuring = false }
        tc.size = NSSize(width: w, height: CGFloat.greatestFiniteMagnitude)
        layoutManager?.ensureLayout(for: tc)
    }

    func height(for w: CGFloat) -> CGFloat { size(for: w).height }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // NSTextView сам дёргает setFrameSize посреди раскладки (с нулевой шириной, пока SwiftUI не поставил рамку) — тогда не трогаю
        if !measuring, newSize.width > 0, let tc = textContainer, tc.size.width != newSize.width { tc.size = NSSize(width: newSize.width, height: CGFloat.greatestFiniteMagnitude) }
    }
}
