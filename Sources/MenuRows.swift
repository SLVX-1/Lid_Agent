import AppKit

/// Shared by the menu's view rows. Nothing here draws a background, so the menu's own Liquid Glass shows through.
private let inset: CGFloat = 16, iconColumn: CGFloat = 14, gap: CGFloat = 5

private func pin(_ stack: NSStackView, in view: NSView, height: CGFloat) {
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    view.setFrameSize(NSSize(width: 270, height: height))
    view.autoresizingMask = [.width]
    NSLayoutConstraint.activate([
        stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
        stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
        stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
    ])
}

final class HeaderRow: NSView {
    let status = NSTextField(labelWithString: ""), energy = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        let size = NSFont.menuFont(ofSize: 0).pointSize
        status.font = .systemFont(ofSize: size, weight: .semibold)
        energy.font = .monospacedDigitSystemFont(ofSize: size - 2, weight: .regular)
        energy.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [status, energy])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        pin(stack, in: self, height: 44)
    }
    required init?(coder: NSCoder) { nil }

    func set(_ s: String, _ e: String) {
        status.stringValue = s
        energy.stringValue = e
        setFrameSize(NSSize(width: max(270, frame.width, max(status.fittingSize.width, energy.fittingSize.width) + 2 * inset), height: frame.height))
    }
}

/// Icon, title and a real switch. A click anywhere on the row, Space or Return flips it, and the menu stays open.
final class SwitchRow: NSView {
    let toggle = NSSwitch()
    private let icon = NSImageView()
    /// macOS draws a switch grey when its window is not key, and menu windows never are. The accent colour sits behind
    /// the switch's translucent track, so "on" still looks on.
    private let tint = NSBox()
    private weak var target: AnyObject?
    private let action: Selector

    init(_ title: String, symbol: String, target: AnyObject?, action: Selector) {
        self.target = target
        self.action = action
        super.init(frame: .zero)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.setAccessibilityElement(false)
        icon.contentTintColor = .labelColor
        icon.widthAnchor.constraint(equalToConstant: iconColumn).isActive = true
        let label = NSTextField(labelWithString: title)
        label.font = .menuFont(ofSize: 0)
        label.setAccessibilityElement(false)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        toggle.controlSize = .small
        toggle.target = self
        toggle.action = #selector(flipped)
        toggle.setAccessibilityLabel(title)
        let stack = NSStackView(views: [icon, label, toggle])
        stack.spacing = gap
        stack.distribution = .fill
        tint.boxType = .custom
        tint.borderWidth = 0
        tint.fillColor = .controlAccentColor
        tint.alphaValue = 0
        tint.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tint)
        pin(stack, in: self, height: 30)
        NSLayoutConstraint.activate([
            tint.leadingAnchor.constraint(equalTo: toggle.leadingAnchor), tint.trailingAnchor.constraint(equalTo: toggle.trailingAnchor),
            tint.topAnchor.constraint(equalTo: toggle.topAnchor), tint.bottomAnchor.constraint(equalTo: toggle.bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { nil }

    var isOn: Bool {
        get { toggle.state == .on }
        set {
            if isOn != newValue { toggle.state = newValue ? .on : .off }
            tint.alphaValue = newValue ? 1 : 0
        }
    }

    @objc private func flipped() {
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; tint.animator().alphaValue = isOn ? 1 : 0 }
        NSApp.sendAction(action, to: target, from: self)
    }

    /// Marks the row for keyboard users without painting over the glass.
    var highlighted = false {
        didSet {
            icon.contentTintColor = highlighted ? .controlAccentColor : .labelColor
            if highlighted { window?.makeFirstResponder(self) }
        }
    }

    override func layout() { super.layout(); tint.cornerRadius = tint.frame.height / 2 }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    override func mouseUp(with e: NSEvent) { if bounds.contains(convert(e.locationInWindow, from: nil)) { toggle.performClick(nil) } }
    override func keyDown(with e: NSEvent) {
        if [" ", "\r", "\u{3}"].contains(e.charactersIgnoringModifiers) { if !e.isARepeat { toggle.performClick(nil) } } else { super.keyDown(with: e) }
    }
}
