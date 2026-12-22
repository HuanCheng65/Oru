import AppKit

/// The workspace's title in its toolbar: the name, "— 已编辑" or the
/// archive it is in after it, and a chevron. A click opens `menu` under it,
/// as a document's title opens its menu (prototype LayoutEdited.dc.html).
/// The window's own title stays set, hidden, for the Window menu and
/// Mission Control.
@MainActor
final class TitleControl: NSView {
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private let stack: NSStackView
    private var pressed = false { didSet { needsDisplay = true } }
    /// Built when clicked: it reflects the session at that moment.
    var makeMenu: (() -> NSMenu)?

    override init(frame: NSRect) {
        stack = NSStackView(views: [name, detail, chevron])
        super.init(frame: frame)
        name.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        name.lineBreakMode = .byTruncatingMiddle
        detail.font = .systemFont(ofSize: NSFont.systemFontSize)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle
        let config = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(config)
        chevron.contentTintColor = .secondaryLabelColor
        stack.spacing = 5
        stack.setCustomSpacing(6, after: detail)
        stack.translatesAutoresizingMaskIntoConstraints = false
        // The name gives way first, so "— 已编辑" stays, but never all of it.
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow + 1, for: .horizontal)
        let someName = name.widthAnchor.constraint(greaterThanOrEqualToConstant: 60)
        someName.priority = .defaultLow + 2
        // The labels give way within the width stated below.
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 26),
            someName,
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func set(name: String, detail: String) {
        self.name.stringValue = name
        self.detail.stringValue = detail
        self.detail.isHidden = detail.isEmpty
        setAccessibilityLabel(detail.isEmpty ? name : "\(name) \(detail)")
        invalidateIntrinsicContentSize()
    }

    /// The most it may take: the toolbar shortens nothing by itself, and
    /// moves this and the items after it into its overflow menu instead.
    var maxWidth: CGFloat = .infinity { didSet { invalidateIntrinsicContentSize() } }

    /// Stated, for the toolbar to measure again: it can miss a change that
    /// comes only from the labels, and then keeps the title cut short.
    override var intrinsicContentSize: NSSize {
        NSSize(width: min(stack.fittingSize.width + 16, maxWidth), height: NSView.noIntrinsicMetric)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard pressed else { return }
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    override func mouseDown(with event: NSEvent) {
        guard let menu = makeMenu?() else { return }
        pressed = true
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
        pressed = false
    }

    override func accessibilityPerformPress() -> Bool {
        guard let menu = makeMenu?() else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
        return true
    }

    override var isFlipped: Bool { true }
}
