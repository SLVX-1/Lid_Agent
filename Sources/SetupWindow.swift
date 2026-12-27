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
    var message: String { text.stringValue + " [" + button.title + "]" }
    func shot() {
        let v = window.contentView!, r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: r)
        try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: Paths.home + "/window.png"))
    }
    #else
    static var inApplications: Bool { Bundle.main.bundlePath == Paths.bundle }
    #endif
    static var needsAdmin: Bool { Battery.read() != nil }
    static func isDone(_ c: Config) -> Bool {
        inApplications && (c.setupDone || ((!needsAdmin || backend.installed) && Host.found.allSatisfy(\.upToDate)))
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
            let agents = Host.found.map(\.name)
            show("Lid Agent keeps your Mac awake while an AI agent is working, even with the lid closed, then puts your sleep settings back.\n\n"
                 + "Setup links the lidagent command, adds hooks to " + (agents.isEmpty ? "your agents once you install one" : Self.list(agents))
                 + (Self.needsAdmin ? ", and asks once for an administrator password to allow a few exact pmset commands." : "."),
                 "Set Up Lid Agent", #selector(setUp))
        } else {
            show("Lid Agent works from your Applications folder. It can copy itself there and open the copy.\n\nNothing has been changed on this Mac.",
                 "Move to Applications", #selector(moveIn))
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

    private static func list(_ s: [String]) -> String {
        s.count < 3 ? s.joined(separator: " and ") : s.dropLast().joined(separator: ", ") + " and " + s.last!
    }

    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func close() { window.close() }

    @objc func moveIn() {
        let copy = Paths.bundle + ".new", old = Bundle(path: Paths.bundle)
        func failed(_ why: String) {
            _ = run(["/bin/rm", "-rf", copy])
            show(why + "\n\nDrag Lid Agent into your Applications folder in Finder instead, then open it from there.", "Quit", #selector(quit))
        }
        if access(Paths.bundle, F_OK) == 0, old?.bundleIdentifier != Bundle.main.bundleIdentifier { return failed("There is already something else called Lid Agent in Applications.") }
        // already approved by opening it, so skip the second Gatekeeper round
        _ = run(["/bin/rm", "-rf", copy])
        guard run(["/usr/bin/ditto", "--noqtn", Bundle.main.bundlePath, copy]).status == 0 else { return failed("Lid Agent could not be copied.") }
        guard renamex_np(copy, Paths.bundle, old == nil ? 0 : UInt32(RENAME_SWAP)) == 0 else { return failed("Lid Agent could not be moved into place.") }
        if old != nil { _ = run(["/bin/rm", "-rf", copy]) }
        // open would just bring this copy forward
        #if TESTING
        _ = spawn(["/bin/sh", "-c", "sleep 0.5; exec \"$0\" --setup", Paths.hookBinary], .detached)
        #else
        _ = spawn(["/bin/sh", "-c", "sleep 0.5; exec /usr/bin/open \"$0\"", Paths.bundle], .detached)
        #endif
        quit()
    }

    @objc func setUp() {
        guard !busy else { return }
        busy = true
        button.isEnabled = false
        var lines = [CommandLink.install()]
        let hosts = Host.found, broken = hosts.filter { $0.add() == .failed }, hooked = hosts.filter { h in !broken.contains { $0.id == h.id } }
        if hosts.isEmpty { lines.append("No agent found yet. Lid Agent adds its hooks by itself the next time it opens after you install one.") }
        if !hooked.isEmpty { lines.append("Works with " + Self.list(hooked.map(\.name)) + ".") }
        if hooked.contains(where: { $0.id == "codex" }) { lines.append("Codex asks before it runs new hooks: type /hooks in Codex, or open Settings > Hooks in the app, and trust Lid Agent.") }
        for h in broken { lines.append("\(h.name) was skipped: \((h.file as NSString).abbreviatingWithTildeInPath) is not plain JSON or cannot be written.") }
        guard Self.needsAdmin else { lines.append("No administrator access is needed on this Mac."); return finish(lines) }
        guard let keys = readPmset()?.keys, let cmd = backend.installCommand(keys: PowerKey.allCases.filter(keys.contains)) else {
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
        if !Self.inApplications { NSApp.terminate(nil) }
        let done = onClose
        onClose = nil
        soon { done?(self.finished) }
    }
}
