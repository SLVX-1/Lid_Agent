import AppKit
import IOKit.ps

enum Agent: String {
    case main, chatgpt, gemini, generic
    var title: String {
        switch self { case .main: HostAgent.name; case .chatgpt: "ChatGPT"; case .gemini: "Gemini"; case .generic: "Agent" }
    }
    /// Accepts agent names, labels and command names.
    static func infer(_ s: String?) -> Agent {
        let s = (s ?? "").lowercased()
        if s.contains(HostAgent.id) { return .main }
        if s.contains("codex") || s.contains("chatgpt") || s.contains("openai") { return .chatgpt }
        if s.contains("gemini") || s == "google" { return .gemini }
        return .generic
    }
}

struct Session {
    var agent: Agent
    var pid: pid_t?
    var order: Int
    var started = Date()
    var expiry: CFRunLoopTimer?
}

final class AppController: NSObject, NSApplicationDelegate {
    enum Phase { case idle, active, grace, shuttingDown }
    enum Note: String { case needed = "Admin needed", cancelled = "Admin cancelled" }

    let events = Events()
    let power = PowerManager()
    let clamps = ClampTable()
    let ui = StatusUI()
    private(set) var config = Config.load()
    private(set) var sessions: [String: Session] = [:]
    private(set) var phase = Phase.idle
    private(set) var note: Note?
    private(set) var thermalOverride = false
    private var socket: ControlSocket!
    private var setup: SetupWindow?
    private var background: Bool
    private var opened: Bool          // the user opened the app and nothing has run since
    private var elevating = false
    private var dialog: pid_t = 0
    private var watched: Set<pid_t> = []
    private var clampsReleasedByUser = false
    private var order = 0
    private var graceOverride: Int?
    private var graceTimer, criticalTimer, cooldownTimer: CFRunLoopTimer?
    private var leftover: [PowerWrite] = []
    private var lastPower: (onAC: Bool, low: Bool)?

    init(background: Bool) {
        self.background = background
        opened = !background
        super.init()
        socket = ControlSocket { [unowned self] in handle($0) }
        events.onSignal = { [unowned self] in emergencyQuit() }
        ui.controller = self
    }

    /// Undoes a crashed run first: once the socket is open, a snapshot on disk may belong to a live session.
    func listen() -> Bool {
        leftover = PowerManager.restore()
        return socket.open()
    }

    // MARK: App lifecycle

    func applicationDidFinishLaunching(_: Notification) {
        #if TESTING
        if ProcessInfo.processInfo.environment["LIDAGENT_TEST_SLOWLAUNCH"] != nil { CFRunLoopRunInMode(.defaultMode, 1, false) }
        #endif
        if !leftover.isEmpty {
            note = .needed
            if !background && sessions.isEmpty { elevate(leftover, restoring: true) }
        }
        if let src = IOPSNotificationCreateRunLoopSource({ _ in MainActor.assumeIsolated { app.powerChanged() } }, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        }
        _ = ProcessInfo.processInfo.thermalState  // must be read once before its notification is delivered
        NotificationCenter.default.addObserver(self, selector: #selector(thermalNote), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(powerOff), name: NSWorkspace.willPowerOffNotification, object: nil)
        if !background && !SetupWindow.isComplete(config) { showSetup(); return }
        // A background launch that never receives its session must not linger.
        if background && sessions.isEmpty { enterGrace() } else { ui.refresh() }
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard phase != .shuttingDown, setup == nil else { return false }
        if !SetupWindow.isComplete(config) { showSetup() }
        if phase == .grace { cancelGrace(); standDown() }
        if phase == .idle { opened = true }
        if phase == .active { reconcile(interactive: true) }
        ui.refresh()
        return false
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        tearDown()
        _ = PowerManager.restore()
        return .terminateNow
    }

    @objc private func powerOff() { emergencyQuit() }

    func showSetup() {
        guard setup == nil else { return }
        setup = SetupWindow(events: events) { [unowned self] finished in
            setup = nil
            if finished { config = Config.load(); config.setupDone = true; config.save() }
            opened = sessions.isEmpty
            ui.refresh()
        }
    }

    // MARK: Requests from the CLI

    private func handle(_ m: Message) -> String? {
        guard phase != .shuttingDown else { return nil }  // the caller retries against a fresh instance
        let key = m["key"] as? String ?? ""
        switch m["cmd"] as? String {
        case "ping": return "ok"
        case "start":
            guard !key.isEmpty else { return "ignored" }
            return start(key, Agent(rawValue: m["agent"] as? String ?? "") ?? .generic, (m["pid"] as? Int).map(pid_t.init), m["grace"] as? Int)
        case "done":
            for k in sessions.keys where k == key || (m["all"] as? Bool == true && k.hasPrefix(key + ":")) { drop(k) }
            settle()
            return "ok"
        case "chime":
            if config.chime { ui.chime() }
            return "ok"
        case "status": return statusReport()
        case "setup": soon { self.showSetup() }; return "ok"
        case "restore":
            soon { self.shutDown(interactive: false) }
            return "ok"
        #if TESTING
        case "poke": powerChanged(); thermalChanged(); return "ok"
        case "toggle": soon { self.toggleEfficiency() }; return "ok"
        case "stop": soon { self.stopAndQuit() }; return "ok"
        case "ui": return ui.debug()
        case "shot": setup?.shot(); return "ok"
        case "menu": soon { self.ui.debugMenu(seconds: 1.2) }; return "ok"
        case "menu-long": soon { self.ui.debugMenu(seconds: 25) }; return "ok"
        case let c? where c.hasPrefix("ev:"): ui.debugEvent(String(c.dropFirst(3))); return "ok"
        case "energy": return energyLine() + " | " + statusLine()
        #endif
        default: return "unknown"
        }
    }

    private func start(_ key: String, _ agent: Agent, _ pid: pid_t?, _ grace: Int?) -> String {
        if let b = Battery.read(), b.atCutoff(config.cutoff) {
            if !opened && sessions.isEmpty { soon { self.shutDown(interactive: false) } }
            return "paused"
        }
        if sessions[key] != nil, sessions[key]!.pid != pid { drop(key) }
        if sessions[key] == nil {
            if let pid {
                guard watched.contains(pid) || events.onExit(pid, { [weak self] in self?.exited(pid) }) else { settle(); return "gone" }
                watched.insert(pid)
                clamps.retain(pid)
            }
            order += 1
            sessions[key] = Session(agent: agent, pid: pid, order: order)
        }
        if let t = sessions[key]!.expiry { CFRunLoopTimerInvalidate(t) }
        // Without a process to watch, a killed terminal would otherwise hold the Mac awake down to the cutoff.
        let minutes = config.maxMinutes > 0 ? config.maxMinutes : (pid == nil ? 180 : 0)
        sessions[key]!.expiry = minutes == 0 ? nil : after(Double(minutes) * 60, tolerance: 30) { [weak self] in
            self?.drop(key); self?.settle()
        }
        if let grace { graceOverride = grace }
        opened = false
        cancelGrace()
        let wasActive = phase == .active
        phase = .active
        ui.refresh()
        soon { if self.phase == .active { if !wasActive { self.thermalChanged() }; self.reconcile() } }  // after the hook has its reply
        return "ok"
    }

    private func exited(_ pid: pid_t) {
        watched.remove(pid)
        for (k, s) in sessions where s.pid == pid { drop(k) }
        settle()
    }

    private func drop(_ key: String) {
        guard let s = sessions.removeValue(forKey: key) else { return }
        if let t = s.expiry { CFRunLoopTimerInvalidate(t) }
        if let pid = s.pid { clamps.release(pid) }
    }

    private func settle() {
        guard phase == .active else { return }
        if sessions.isEmpty { enterGrace(); ui.exit(then: nil) } else { ui.refresh() }
    }

    // MARK: Guarding

    private func enterGrace() {
        phase = .grace
        graceTimer = after(Double(graceOverride ?? config.grace), tolerance: 1.5) { [weak self] in self?.shutDown(interactive: false) }
    }

    private func cancelGrace() {
        if let t = graceTimer { CFRunLoopTimerInvalidate(t); graceTimer = nil }
    }

    /// The user opened the app during the grace period: stop guarding but stay.
    private func standDown() {
        clamps.enabled = false
        power.releaseAssertion()
        if !PowerManager.restore().isEmpty { note = .needed }
        power.forget()
        phase = .idle
    }

    /// Brings pmset, the assertion and the clamps in line with the current state.
    func reconcile(interactive: Bool = false) {
        guard phase == .active || phase == .grace, !elevating else { return }
        power.holdAssertion()
        guard let b = Battery.read() else { updateClamps(onBattery: false); return }  // desktop: the assertion is enough
        if b.atCutoff(config.cutoff) { shutDown(interactive: false); return }
        lastPower = (b.onAC, false)
        power.begin(b)
        var want: [PowerWrite] = [(.disablesleep, 1)]
        if !b.onAC {
            let low = config.efficiency || thermalOverride
            want.append((power.modeKey, low ? 1 : 0))
            for k in [PowerKey.powernap, .proximitywake] { if let o = power.original(k) { want.append((k, low ? 0 : o)) } }
        }
        let refused = power.apply(want)
        note = refused.isEmpty ? nil : .needed
        if interactive && !refused.isEmpty { elevate(refused, restoring: false) }
        updateClamps(onBattery: !b.onAC)
        ui.refresh()
    }

    private func updateClamps(onBattery: Bool) {
        clamps.enabled = onBattery ? (config.efficiency || (thermalOverride && !clampsReleasedByUser)) : (config.efficiency && config.efficiencyOnAC)
    }

    private func elevate(_ writes: [PowerWrite], restoring: Bool, then: ((Bool) -> Void)? = nil) {
        elevating = true
        ui.closeMenu()
        if !restoring { power.willElevate(writes) }
        dialog = events.runAsync(backend.elevatedCommand(for: writes)) { [self] status, _ in
            elevating = false
            dialog = 0
            note = status == 0 ? nil : .cancelled
            if restoring { if status == 0 { unlink(Paths.snapshot) } } else { power.didElevate(writes, ok: status == 0) }
            ui.refresh()
            if let then { then(status == 0) } else if status == 0 { reconcile() }
        }
    }

    // MARK: Power source and heat

    func powerChanged() {
        guard phase == .active || phase == .grace, let b = Battery.read() else { return }
        let now = (onAC: b.onAC, low: b.atCutoff(config.cutoff))
        if let l = lastPower, l == now { return }
        let was = lastPower
        lastPower = now
        if let was, was.onAC != b.onAC { b.onAC ? power.invalidateBaseline() : power.resetBaseline(b) }
        reconcile()
    }

    @objc nonisolated private func thermalNote() {
        // Posted on a private queue; hop to the main run loop.
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { app.thermalChanged() } }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func thermalChanged() {
        guard phase == .active || phase == .grace else { return }
        let t = thermalState()
        if t == .critical {
            if criticalTimer == nil { criticalTimer = after(30, tolerance: 1) { [weak self] in self?.shutDown(interactive: false) } }
        } else if let c = criticalTimer { CFRunLoopTimerInvalidate(c); criticalTimer = nil }
        if t == .serious || t == .critical {
            if let c = cooldownTimer { CFRunLoopTimerInvalidate(c); cooldownTimer = nil }
            if !thermalOverride { thermalOverride = true; reconcile() }
        } else if thermalOverride && cooldownTimer == nil {
            cooldownTimer = after(60, tolerance: 2) { [weak self] in
                guard let self else { return }
                cooldownTimer = nil; thermalOverride = false; clampsReleasedByUser = false
                reconcile()
            }
        }
    }

    // MARK: Menu actions

    @objc func toggleEfficiency() {
        config.efficiency.toggle()
        config.save()
        clampsReleasedByUser = !config.efficiency
        ui.refresh()
        _ = after(0.3, tolerance: 0) { self.reconcile(interactive: true) }  // pmset blocks briefly; let the switch finish sliding
    }

    @objc func toggleChime() { config.chime.toggle(); config.save(); ui.refresh() }

    @objc func stopAndQuit() {
        guard phase != .shuttingDown else { return }
        soon { self.ui.exit { self.shutDown(interactive: true) } }
    }

    // MARK: Shutdown

    private func tearDown() {
        phase = .shuttingDown
        if dialog > 0 { kill(dialog, SIGKILL) }  // an answer after we quit must not change anything
        for t in [graceTimer, criticalTimer, cooldownTimer] { if let t { CFRunLoopTimerInvalidate(t) } }
        graceTimer = nil; criticalTimer = nil; cooldownTimer = nil
        socket.shut()  // first, so no new session can land on a dying instance
        for k in Array(sessions.keys) { drop(k) }
        clamps.enabled = false
        power.releaseAssertion()
    }

    private func shutDown(interactive: Bool) {
        guard phase != .shuttingDown else { return }
        tearDown()
        let failed = PowerManager.restore()
        if failed.isEmpty || !interactive { exit(0) }  // on failure the snapshot stays for the next launch or `restore`
        elevate(failed, restoring: true) { [self] ok in
            if ok { exit(0) }
            // Quitting now would leave sleep disabled with nothing on screen to say so.
            power.forget(); phase = .idle; opened = true
            _ = socket.open()
            ui.refresh()
        }
    }

    private func emergencyQuit() {
        if phase != .shuttingDown { tearDown() }
        _ = PowerManager.restore()
        exit(0)
    }

    // MARK: Text

    var newestAgent: Agent? { sessions.values.max { $0.order < $1.order }?.agent }

    func statusLine() -> String {
        if let note { return "Lid Agent · " + note.rawValue }
        if !sessions.isEmpty {
            var names: [String] = []
            for s in sessions.values.sorted(by: { $0.order < $1.order }) where !names.contains(s.agent.title) { names.append(s.agent.title) }
            return "Lid Agent · " + names.joined(separator: " & ") + " active" + (thermalOverride ? " · Thermal protection" : "")
        }
        if let b = Battery.read(), b.atCutoff(config.cutoff) { return "Lid Agent · Paused (battery ≤ \(config.cutoff)%)" }
        return "Lid Agent · Idle"
    }

    func energyLine() -> String {
        let heat = thermalName(thermalState())
        guard let b = Battery.read() else { return "AC Power · " + heat }
        let pct = b.percent.map { " \($0)%" } ?? ""
        if b.onAC { return (b.charging ? "Charging" + pct : "Plugged In") + " · " + heat }
        return ["Battery" + pct, power.energyText(b), heat].compactMap { $0 }.joined(separator: " · ")
    }

    private func statusReport() -> String {
        var out = ["state: \(phase)\(thermalOverride ? " (thermal protection)" : "")\(note.map { " (\($0.rawValue))" } ?? "")"]
        for (k, s) in sessions.sorted(by: { $0.value.order < $1.value.order }) {
            out.append("session: \(k)  agent=\(s.agent.title)  pid=\(s.pid.map(String.init) ?? "-")  \(Int(Date().timeIntervalSince(s.started) / 60))m")
        }
        for (p, n) in clamps.refs.sorted(by: { $0.key < $1.key }) { out.append("pid \(p): refcount=\(n) clamped=\(clamps.clamped.contains(p))") }
        out.append(energyLine())
        return out.joined(separator: "\n")
    }
}
