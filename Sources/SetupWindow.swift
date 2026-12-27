import AppKit

final class SetupWindow: NSObject, NSWindowDelegate {
    private let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let text = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "", target: nil, action: nil)
    private let events: Events
    private var onClose: ((Bool) -> Void)?
    private var finished = false, busy = false

    #if TESTING
    static let inApplications = ProcessInfo.processInfo.environment["LIDAGENT_TEST_INSTALLED"] != nil
    func shot() {
        let v = window.contentView!, r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: r)
        try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: Paths.home + "/window.png"))
    }
    #else
    static var inApplications: Bool { Bundle.main.bundlePath == Paths.bundle }
    #endif
    static var needsPrivileges: Bool { Battery.read() != nil }
    static func isComplete(_ c: Config) -> Bool {
        inApplications && (c.setupDone || ((!needsPrivileges || backend.installed) && (!Hooks.hostInstalled || Hooks.installed)))
    }

    init(events: Events, onClose: @escaping (Bool) -> Void) {
        self.events = events
        self.onClose = onClose
        super.init()
        window.title = "Lid Agent"
        window.isReleasedWhenClosed = false
        window.delegate = self
        button.target = self
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"
        text.preferredMaxLayoutWidth = 340
        text.isSelectable = false
        let stack = NSStackView(views: [text, button])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            text.widthAnchor.constraint(equalToConstant: 340),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
        ])
        window.contentView = content
        if Self.inApplications {
            show("Lid Agent keeps your Mac awake while an AI agent is working, even with the lid closed, then puts your sleep settings back.\n\nSetup links the lidagent command, adds hooks to \(HostAgent.product), and asks once for an administrator password to allow a few exact pmset commands.",
                 "Set Up Lid Agent", #selector(setUp))
        } else {
            show("Drag Lid Agent into your Applications folder, then open it from there.\n\nNothing has been changed on this Mac.", "Quit", #selector(quit))
        }
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func show(_ s: String, _ title: String, _ action: Selector) {
        text.stringValue = s
        button.title = title
        button.action = action
        button.isEnabled = true
        window.setContentSize(window.contentView!.fittingSize)
    }

    @objc private func quit() { exit(0) }
    @objc private func close() { window.close() }

    @objc private func setUp() {
        guard !busy else { return }
        busy = true
        button.isEnabled = false
        var lines = [CommandLink.install()]
        if !Hooks.hostInstalled {
            lines.append("\(HostAgent.product) is not installed yet. Run “lidagent setup” after installing it.")
        } else {
            switch Hooks.update(Hooks.merged) {
            case .done: lines.append("\(HostAgent.product) hooks added. The previous settings.json was backed up.")
            case .unchanged: lines.append("\(HostAgent.product) hooks were already in place.")
            case .failed: lines.append("\(HostAgent.product) hooks were not added: settings.json could not be read or written.")
            }
        }
        guard Self.needsPrivileges else { lines.append("No administrator access is needed on this Mac."); return finish(lines) }
        guard let keys = readPowerSettings()?.keys, let cmd = backend.installCommand(keys: PowerKey.allCases.filter(keys.contains)) else {
            lines.append("Administrator access was not set up: this account or its power settings could not be read."); return finish(lines)
        }
        events.runAsync(cmd) { [self] status, out in
            if status == 0 { lines.append("Sleep control is ready.") }
            else if out.contains("-128") { lines.append("Administrator access skipped. Lid Agent can only stop idle sleep until you run setup again.") }
            else { lines.append("Administrator access failed. Lid Agent can only stop idle sleep until you run setup again.") }
            finish(lines)
        }
    }

    private func finish(_ lines: [String]) {
        busy = false
        finished = true
        show(lines.joined(separator: "\n\n"), "Done", #selector(close))
    }

    func windowShouldClose(_: NSWindow) -> Bool { !busy }

    func windowWillClose(_: Notification) {
        if !Self.inApplications { exit(0) }
        let done = onClose
        onClose = nil
        soon { done?(self.finished) }
    }
}
