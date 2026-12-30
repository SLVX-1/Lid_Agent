import AppKit
import IOKit.ps

enum Agent: String {
    case main, chatgpt, gemini, generic
    var title: String {
        switch self { case .main: HostAgent.name; case .chatgpt: "ChatGPT"; case .gemini: "Gemini"; case .generic: "Agent" }
    }
    static func infer(_ s: String?) -> Agent {
        let s = (s ?? "").lowercased()
        if s.contains(HostAgent.id) { return .main }
        if s.contains("codex") || s.contains("chatgpt") || s.contains("openai") { return .chatgpt }
        if s.contains("gemini") || s.contains("antigravity") || s == "agy" || s == "google" { return .gemini }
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
    private(set) var hot = false
    private var socket: ControlSocket!
    private var setup: SetupWindow?
    private let background, owner: Bool
    private var opened: Bool
    private var elevating = false
    private var dialog: pid_t = 0
    private var watched: Set<pid_t> = []
    private var userUnclamped = false
    private var order = 0
    private var customGrace: Int?
    private var graceTimer, criticalTimer, cooldownTimer: CFRunLoopTimer?
    private var leftover: [PowerWrite] = []
    private var lastChime: Date?
    private var lastPower: (onAC: Bool, low: Bool)?

    init(background: Bool, owner: Bool) {
        self.background = background
        self.owner = owner
        opened = !background
        super.init()
        socket = ControlSocket { [unowned self] in handle($0) }
        events.onSignal = { [unowned self] in emergencyQuit() }
        ui.controller = self
    }

    // Clean up after a crash before the socket opens. Later on the snapshot could belong to a live session.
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
        _ = ProcessInfo.processInfo.thermalState  // no notification until it has been read once
        NotificationCenter.default.addObserver(self, selector: #selector(thermalNote), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        for n in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(lockChanged), name: .init(n), object: nil, suspensionBehavior: .deliverImmediately)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(powerOff), name: NSWorkspace.willPowerOffNotification, object: nil)
        if !background && !SetupWindow.isDone(config) { showSetup(); return }
        _ = after(3, tolerance: 2) { self.syncHooks() }
        if background && sessions.isEmpty { enterGrace() } else { ui.refresh() }
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard phase != .shuttingDown, setup == nil else { return false }
        if !SetupWindow.isDone(config) { showSetup() }
        if phase == .grace { cancelGrace(); standDown() }
        if phase == .idle { opened = true }
        if phase == .active { reconcile(interactive: true) }
        ui.refresh()
        return false
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply { emergencyQuit() }

    @objc private func powerOff() { emergencyQuit() }

    func showSetup() {
        guard setup == nil else { return }
        setup = SetupWindow(events: events) { [unowned self] finished in
            setup = nil
            if finished { config.hosts.formUnion(Host.found.map(\.id)); config.setupDone = true; config.save() }
            opened = sessions.isEmpty
            ui.refresh()
        }
    }

    // Hooks someone deleted by hand are left alone.
    private func syncHooks() {
        guard phase != .shuttingDown, setup == nil, SetupWindow.inApplications else { return }
        for h in Host.found where h.hooked || !config.hosts.contains(h.id) {
            if h.add() != .failed && config.hosts.insert(h.id).inserted { config.save() }
        }
    }

    // MARK: Requests from the CLI

    private func handle(_ m: Message) -> String? {
        guard phase != .shuttingDown else { return nil }
        let key = m["key"] as? String ?? ""
        switch m["cmd"] as? String {
        case "ping": return "ok"
        case "start":
            guard !key.isEmpty else { return "ignored" }
            let pid = (m["pid"] as? Int).flatMap(pid_t.init(exactly:)).flatMap { $0 > 1 ? $0 : nil }
            return start(key, Agent(rawValue: m["agent"] as? String ?? "") ?? .generic, pid, m["grace"] as? Int)
        case "done":
            for k in sessions.keys where k == key || (m["all"] as? Bool == true && k.hasPrefix(key + ":")) { drop(k) }
            settle()
            return "ok"
        case "limit":
            if sessions[key] != nil { expire(key, minutes: m["minutes"] as? Int ?? 30) }
            return "ok"
        case "chime":
            guard config.chime else { return "ok" }
            lastChime = Date()
            ui.chime()
            return "ok"
        case "status": return statusReport()
        case "setup": soon { self.showSetup() }; return "ok"
        case "restore":
            soon { self.shutDown(interactive: false) }
            return "ok"
        #if TESTING
        case "poke": powerChanged(); thermalChanged(); return "ok"
        case "reopen": soon { _ = self.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false) }; return "ok"
        case "toggle": soon { self.toggleEfficiency() }; return "ok"
        case "stop": soon { self.stopAndQuit() }; return "ok"
        case "ui": return ui.debug()
        case "shot": setup?.shot(); ui.debugShot(); return "ok"
        case "move": soon { self.setup?.moveIn() }; return "ok"
        case "message": return setup?.message ?? "-"
        case "set-up": soon { self.setup?.setUp() }; return "ok"
        case "menu": soon { self.ui.debugMenu(seconds: 1.2) }; return "ok"
        case "menu-long": soon { self.ui.debugMenu(seconds: 25) }; return "ok"
        case let c? where c.hasPrefix("ev:"): ui.debugEvent(String(c.dropFirst(3))); return "ok"
        case "lock-changed": lockChanged(); return "ok"
        case "energy": return energyLine() + " | " + statusLine()
        #endif
        default: return "unknown"
        }
    }

    private func start(_ key: String, _ agent: Agent, _ pid: pid_t?, _ grace: Int?) -> String {
        if let b = Battery.read(), b.atCutoff(config.cutoff) {
            if !opened && sessions.isEmpty && setup == nil { soon { self.shutDown(interactive: false) } }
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
        // nothing to watch, so a killed terminal would hold the Mac awake for hours
        expire(key, minutes: config.maxMinutes > 0 ? config.maxMinutes : (pid == nil ? 180 : 0))
        if phase != .active { customGrace = nil }  // an earlier command asked for it, not this one
        if let grace { customGrace = max(0, grace) }
        opened = false
        cancelGrace()
        let wasActive = phase == .active
        phase = .active
        ui.refresh()
        soon { if self.phase == .active { if !wasActive { self.thermalChanged() }; self.reconcile() } }  // let the hook return first
        return "ok"
    }

    private func expire(_ key: String, minutes: Int) {
        if let t = sessions[key]?.expiry { CFRunLoopTimerInvalidate(t) }
        sessions[key]?.expiry = minutes <= 0 ? nil : after(Double(minutes) * 60, tolerance: 30) { [weak self] in
            self?.drop(key); self?.settle()
        }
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
        graceTimer = after(Double(customGrace ?? config.grace), tolerance: 1.5) { [weak self] in
            guard let self else { return }
            if setup == nil { return shutDown() }
            standDown(); opened = true  // never close the setup window under the user
        }
    }

    private func cancelGrace() {
        if let t = graceTimer { CFRunLoopTimerInvalidate(t); graceTimer = nil }
    }

    // approved now, it would turn sleep off for nobody
    private func closeDialog() {
        guard dialog > 0 else { return }
        kill(dialog, SIGKILL)
        usleep(300_000)  // approved a moment ago, its command outlives it; let that land before restoring
    }

    // the rule worked, then macOS was updated: ask once per update, unless setup was never given a password
    private var updated: Bool { !config.ruleBuild.isEmpty && config.ruleBuild != osBuild }

    private func markRule() {
        guard config.ruleBuild != osBuild else { return }
        config.ruleBuild = osBuild
        config.save()
    }

    // stay open, but stop guarding
    private func standDown() {
        closeDialog()
        clamps.enabled = false
        power.releaseAssertions()
        if !PowerManager.restore().isEmpty { note = .needed }
        power.forget()
        phase = .idle
    }

    func reconcile(interactive: Bool = false) {
        guard phase == .active || phase == .grace else { return }
        power.holdAssertions()
        guard let b = Battery.read() else { updateClamps(onBattery: false); return }  // desktops only need the assertion
        if b.atCutoff(config.cutoff) { shutDown(); return }
        guard !elevating else { return }
        lastPower = (b.onAC, false)
        power.begin(b)
        var want: [PowerWrite] = [(.disablesleep, 1)]
        if !b.onAC {
            let low = config.efficiency || hot
            want.append((power.modeKey, low ? 1 : 0))
            for k in [PowerKey.powernap, .proximitywake] { if let o = power.original(k) { want.append((k, low ? 0 : o)) } }
        }
        let refused = power.apply(want)
        note = refused.isEmpty ? nil : .needed
        if refused.isEmpty { if backend.installed { markRule() } } else if interactive || updated { elevate(refused, restoring: false) }
        updateClamps(onBattery: !b.onAC)
        ui.refresh()
    }

    private func updateClamps(onBattery: Bool) {
        clamps.enabled = onBattery ? (config.efficiency || (hot && !userUnclamped)) : (config.efficiency && config.efficiencyOnAC)
    }

    private func elevate(_ writes: [PowerWrite], restoring: Bool, then: ((Bool) -> Void)? = nil) {
        guard restoring || power.willElevate(writes) else { return }
        elevating = true
        ui.closeMenu()
        dialog = events.runAsync(backend.elevatedCommand(for: writes, renewing: updated || backend.installed)) { [self] status, _ in
            elevating = false
            dialog = 0
            if updated && (phase == .active || phase == .grace) { markRule() }  // answered, not closed by us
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
        if let was, was.onAC != b.onAC { b.onAC ? power.dropBaseline() : power.resetBaseline(b) }
        reconcile()
    }

    @objc private func lockChanged() {
        _ = after(1, tolerance: 0.5) { self.reconcile() }  // the session's own flag can trail the notification
    }

    @objc nonisolated private func thermalNote() {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { app.thermalChanged() } }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func thermalChanged() {
        guard phase == .active || phase == .grace else { return }
        let t = thermalState()
        if t == .critical {
            if criticalTimer == nil { criticalTimer = after(30, tolerance: 1) { [weak self] in self?.shutDown() } }
        } else if let c = criticalTimer { CFRunLoopTimerInvalidate(c); criticalTimer = nil }
        if t == .serious || t == .critical {
            if let c = cooldownTimer { CFRunLoopTimerInvalidate(c); cooldownTimer = nil }
            if !hot { hot = true; reconcile() }
        } else if hot && cooldownTimer == nil {
            cooldownTimer = after(60, tolerance: 2) { [weak self] in
                guard let self else { return }
                cooldownTimer = nil; hot = false; userUnclamped = false
                reconcile()
            }
        }
    }

    // MARK: Menu actions

    @objc func toggleEfficiency() {
        config.efficiency.toggle()
        config.save()
        userUnclamped = !config.efficiency
        ui.refresh()
        _ = after(0.3, tolerance: 0) { self.reconcile(interactive: true) }  // pmset blocks; let the switch finish sliding
    }

    @objc func toggleChime() { config.chime.toggle(); config.save(); ui.refresh() }

    @objc func stopAndQuit() {
        guard phase != .shuttingDown else { return }
        soon { self.ui.exit { self.shutDown() } }
    }

    // MARK: Shutdown

    private func tearDown() {
        phase = .shuttingDown
        closeDialog()
        for t in [graceTimer, criticalTimer, cooldownTimer] { if let t { CFRunLoopTimerInvalidate(t) } }
        graceTimer = nil; criticalTimer = nil; cooldownTimer = nil
        socket.shut()  // first, or a new session could land here
        for k in Array(sessions.keys) { drop(k) }
        clamps.enabled = false
        power.releaseAssertions()
    }

    private func shutDown(interactive: Bool = true) {
        guard phase != .shuttingDown else { return }
        tearDown()
        let failed = PowerManager.restore()
        if failed.isEmpty || !interactive { exit(0) }  // the snapshot stays for next time
        note = .needed
        ui.refresh()
        elevate(failed, restoring: true) { [self] ok in
            if ok { exit(0) }
            // quitting now would leave sleep off with nothing on screen to say so
            power.forget(); phase = .idle; opened = true
            _ = socket.open()
            ui.refresh()
        }
    }

    private func emergencyQuit() -> Never {
        if phase != .shuttingDown { tearDown() }
        if owner { _ = PowerManager.restore() }  // otherwise another copy is guarding
        exit(0)
    }

    // MARK: Text

    var latest: Agent? { sessions.values.max { $0.order < $1.order }?.agent }

    func statusLine() -> String {
        if let note { return "Lid Agent · " + note.rawValue }
        if !sessions.isEmpty {
            var names: [String] = []
            for s in sessions.values.sorted(by: { $0.order < $1.order }) where !names.contains(s.agent.title) { names.append(s.agent.title) }
            return "Lid Agent · " + names.joined(separator: " & ") + " active" + (hot ? " · Thermal protection" : "")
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
        var out = ["state: \(phase)\(hot ? " (thermal protection)" : "")\(note.map { " (\($0.rawValue))" } ?? "")"]
        for (k, s) in sessions.sorted(by: { $0.value.order < $1.value.order }) {
            out.append("session: \(k)  agent=\(s.agent.title)  pid=\(s.pid.map(String.init) ?? "-")  \(Int(Date().timeIntervalSince(s.started) / 60))m")
        }
        for (p, n) in clamps.refs.sorted(by: { $0.key < $1.key }) { out.append("pid \(p): refcount=\(n) clamped=\(clamps.clamped.contains(p))") }
        if let lastChime { out.append("last chime: \(Int(-lastChime.timeIntervalSinceNow))s ago") }
        out.append(energyLine())
        return out.joined(separator: "\n")
    }
}
