import AppKit
import QuartzCore

final class StatusUI: NSObject, NSMenuDelegate, NSSoundDelegate {
    weak var controller: AppController!
    private var item: NSStatusItem?
    private var generation: UInt64 = 0
    private var hidden = false, menuOpen = false
    private var pendingExit: (() -> Void)?
    private var exitPending = false
    private var sound: NSSound?
    private lazy var header = HeaderRow()
    private lazy var efficiency = SwitchRow("Efficiency Mode", symbol: "leaf", target: controller, action: #selector(AppController.toggleEfficiency))
    private lazy var chimeRow = SwitchRow("Permission Chime", symbol: "bell", target: controller, action: #selector(AppController.toggleChime))
    private lazy var light = Light()
    private static let animationKey = "lidagent.popFade"

    private func makeItem() -> NSStatusItem {
        let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        i.isVisible = true  // AppKit remembers hidden items
        if let b = i.button {
            b.wantsLayer = true
            b.addSubview(light)
            // the free corner above the badge
            NSLayoutConstraint.activate([light.centerXAnchor.constraint(equalTo: b.centerXAnchor, constant: 15), light.centerYAnchor.constraint(equalTo: b.centerYAnchor, constant: -4.5),
                                         light.widthAnchor.constraint(equalToConstant: 6), light.heightAnchor.constraint(equalToConstant: 6)])
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        let quit = NSMenuItem(title: "Stop & Quit", action: #selector(AppController.stopAndQuit), keyEquivalent: "")
        quit.target = controller
        quit.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        #if compiler(>=6.4)  // unknown to older SDKs
        if #available(macOS 27, *) { quit.preferredImageVisibility = .visible }  // hidden by default since 27
        #endif
        func row(_ title: String, _ view: NSView) -> NSMenuItem {
            let m = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            m.view = view
            m.isEnabled = view is SwitchRow
            return m
        }
        menu.items = [row("Lid Agent", header), .separator(), row("Efficiency Mode", efficiency), row("Permission Chime", chimeRow), .separator(), quit]
        i.menu = menu
        return i
    }

    private func image(_ agent: Agent) -> NSImage? {
        let i = NSImage(named: "menu-" + agent.rawValue) ?? NSImage(systemSymbolName: "bolt.shield", accessibilityDescription: nil)
        i?.isTemplate = true
        return i
    }

    private var reduceMotion: Bool {
        #if TESTING
        if ProcessInfo.processInfo.environment["LIDAGENT_TEST_REDUCE"] != nil { return true }
        #endif
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var targetAlpha: CGFloat { controller.config.efficiency ? 1 : 0.6 }

    func refresh() {
        guard controller != nil else { return }
        let returning = controller.phase == .active || controller.phase == .idle
        guard returning else { return }
        exitPending = false
        pendingExit = nil
        let wasHidden = hidden
        if item == nil { item = makeItem() }
        guard let button = item?.button else { return }
        generation &+= 1
        button.layer?.removeAnimation(forKey: Self.animationKey)
        button.layer?.transform = CATransform3DIdentity
        button.alphaValue = targetAlpha
        hidden = false
        item?.isVisible = true
        let agent = controller.latest
        light.color = controller.note != nil ? .systemOrange : agent != nil ? .systemGreen : nil
        let label = "Lid Agent — \(controller.note?.rawValue ?? agent.map { $0.title + " active" } ?? "idle"), Efficiency Mode \(controller.config.efficiency ? "on" : "off")"
        let icon = image(agent ?? .generic)
        if button.image !== icon { button.image = icon }
        button.setAccessibilityLabel(label)
        if wasHidden && !reduceMotion {
            let pop = CABasicAnimation(keyPath: "transform")
            pop.fromValue = scaled(0.85, button)
            pop.duration = 0.16
            pop.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            button.layer?.add(pop, forKey: "lidagent.popIn")
        }
        if menuOpen { updateMenu() }
    }

    private func scaled(_ s: CGFloat, _ v: NSView) -> CATransform3D {
        // scale around the visual centre
        let a = v.layer?.anchorPoint ?? .zero, dx = v.bounds.width * (0.5 - a.x), dy = v.bounds.height * (0.5 - a.y)
        return CATransform3DTranslate(CATransform3DScale(CATransform3DMakeTranslation(dx, dy, 0), s, s, 1), -dx, -dy, 0)
    }

    func exit(then done: (() -> Void)?) {
        if done == nil && controller.note != nil { refresh(); return }
        if menuOpen { exitPending = true; pendingExit = done; updateMenu(); return }
        guard let button = item?.button, let layer = button.layer, !hidden else { done?(); return }
        exitPending = false
        generation &+= 1
        let token = generation, alpha = button.alphaValue
        let reduce = reduceMotion
        let ease = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = reduce ? [alpha, 0] : [alpha, alpha, 0]
        fade.keyTimes = reduce ? [0, 1] : [0, 0.3, 1]
        let group = CAAnimationGroup()
        group.animations = [fade]
        if !reduce {
            let pop = CAKeyframeAnimation(keyPath: "transform")
            pop.values = [scaled(1, button), scaled(1.12, button), scaled(0.72, button)].map { NSValue(caTransform3D: $0) }
            pop.keyTimes = [0, 0.3, 1]
            pop.timingFunctions = [ease, ease]
            fade.timingFunctions = [ease, ease]
            group.animations = [pop, fade]
        }
        group.duration = reduce ? 0.15 : (done == nil ? 0.32 : 0.28)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, token == self.generation else { return }
                self.hidden = true
                self.item?.isVisible = false
                layer.removeAnimation(forKey: Self.animationKey)
                layer.transform = CATransform3DIdentity
                button.alphaValue = self.targetAlpha
                done?()
            }
        }
        layer.add(group, forKey: Self.animationKey)
        CATransaction.commit()
    }

    // MARK: Menu

    private func updateMenu() {
        header.set(controller.statusLine(), controller.energyLine())
        efficiency.isOn = controller.config.efficiency
        chimeRow.isOn = controller.config.chime
    }

    func menu(_: NSMenu, willHighlight item: NSMenuItem?) {
        for r in [efficiency, chimeRow] { let on = item?.view === r; if r.highlighted != on { r.highlighted = on } }
    }

    // an open menu swallows clicks meant for the dialog
    func closeMenu() { if menuOpen { item?.menu?.cancelTracking() } }

    func menuWillOpen(_: NSMenu) { menuOpen = true; updateMenu() }

    func menuDidClose(_: NSMenu) {
        menuOpen = false
        efficiency.highlighted = false; chimeRow.highlighted = false
        guard exitPending else { return }
        let done = pendingExit
        soon { if self.exitPending { self.pendingExit = nil; self.exit(then: done) } }
    }

    // MARK: Chime

    func chime() {
        sound = NSSound(named: "Glass")
        sound?.delegate = self
        sound?.play()
    }

    nonisolated func sound(_: NSSound, didFinishPlaying _: Bool) { MainActor.assumeIsolated { sound = nil } }

    #if TESTING
    func debug() -> String {
        let b = item?.button
        return "hidden=\(hidden) visible=\(item?.isVisible ?? false) image=\(b?.image?.name() ?? b?.image?.accessibilityDescription ?? "-") template=\(b?.image?.isTemplate ?? false) size=\(b?.image?.size ?? .zero) alpha=\(b?.alphaValue ?? -1) animating=\(b?.layer?.animation(forKey: Self.animationKey) != nil) opacity=\(b?.layer?.presentation()?.opacity ?? -1) scale=\(b?.layer?.presentation()?.transform.m11 ?? -1) frame=\(b?.layer?.presentation()?.frame ?? .zero) menuOpen=\(menuOpen) selected=\(item?.menu?.highlightedItem?.title.first.map(String.init) ?? "-") effSwitch=\(efficiency.isOn) chimeSwitch=\(chimeRow.isOn) light=\(light.color == .systemGreen ? "green" : light.color == .systemOrange ? "orange" : "off") sound=\(sound != nil) ax=\(b?.accessibilityLabel() ?? "-")"
    }
    func debugEvent(_ what: String) {
        guard let w = efficiency.window else { return }
        let t = ProcessInfo.processInfo.systemUptime
        if let row = ["click-eff": efficiency, "click-chime": chimeRow][what] {
            let p = row.convert(NSPoint(x: 60, y: row.bounds.midY), to: nil)
            for k in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(NSEvent.mouseEvent(with: k, location: p, modifierFlags: [], timestamp: t, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!, atStart: false)
            }
            return
        }
        let (c, code): (String, UInt16) = what == "down" ? ("\u{F701}", 125) : what == "return" ? ("\r", 36) : (" ", 49)
        NSApp.postEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: what == "down" ? [.function, .numericPad] : [], timestamp: t, windowNumber: w.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)!, atStart: false)
    }
    func debugShot() {
        guard let v = item?.button, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: r)
        try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: Paths.home + "/bar.png"))
    }
    func debugMenu(seconds: Double) {
        _ = after(seconds, tolerance: 0) { [weak self] in self?.item?.menu?.cancelTracking() }
        item?.button?.performClick(nil)
    }
    #endif
}

/// Green while the Mac is kept awake, orange when Lid Agent needs the user.
private final class Light: NSView {
    var color: NSColor? { didSet { isHidden = color == nil; layer?.backgroundColor = color?.cgColor } }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 3
        isHidden = true
    }
    required init?(coder _: NSCoder) { nil }

    override func hitTest(_: NSPoint) -> NSView? { nil }  // clicks belong to the button
}
