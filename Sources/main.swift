import AppKit
import Darwin

let usage = """
lidagent run [--agent NAME] [--label NAME] [--grace SECS] -- <command...>
lidagent start [--from-hook EVENT] [--agent NAME] [--label NAME] [--id ID] [--pid PID] [--auto-pid]
lidagent done  [--from-hook EVENT] [--label NAME] [--id ID] [--pid PID]
lidagent chime | setup | status | restore | uninstall
"""

// MARK: - Options and hook input

struct Options {
    var agent, label, id, event: String?
    var pid: pid_t?
    var grace: Int?
    var autoPid = false, fromHook = false
    var command: [String] = []

    init?(_ args: ArraySlice<String>) {
        var it = args.makeIterator()
        while let a = it.next() {
            switch a {
            case "--agent": agent = it.next()
            case "--label": label = it.next()
            case "--id": id = it.next()
            case "--pid": pid = it.next().flatMap(pid_t.init)
            case "--grace": grace = it.next().flatMap(Int.init).map { min(max($0, 0), 3600) }
            case "--auto-pid": autoPid = true
            case "--from-hook": fromHook = true; event = it.next()
            case "--": command = Array(it); return
            default: return nil
            }
        }
    }
}

struct HookInput {
    var session, agent: String?
    var needsPermission = false
    var tasks: [[String: Any]]?
    var idle: Bool?
    var wantsReply = false  // Antigravity expects JSON back

    static func read() -> HookInput {
        var p = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
        guard isatty(0) == 0, poll(&p, 1, 1000) > 0,
              let j = try? JSONSerialization.jsonObject(with: readAll(0, limit: 64 << 20)) as? [String: Any] else { return HookInput() }
        func s(_ k: String) -> String? { (j[k] as? String).flatMap { $0.isEmpty || $0.utf8.count > 200 ? nil : $0 } }
        var h = HookInput(session: s("session_id"), agent: s("agent_id"), tasks: j["background_tasks"] as? [[String: Any]])
        // questions and plans arrive as permission requests too, and dontAsk refuses without asking
        h.needsPermission = s("notification_type") == "ToolPermission" || s("hook_event_name") == "PermissionRequest"
            && !["AskUserQuestion", "ExitPlanMode"].contains(s("tool_name")) && s("permission_mode") != "dontAsk"
        if let conversation = s("conversationId") {
            h.session = s("rootConversationId") ?? conversation
            h.agent = h.session == conversation ? nil : conversation
            h.idle = j["fullyIdle"] as? Bool
            h.wantsReply = true
        }
        return h
    }
}

func findAgent() -> pid_t? {
    var pid = getppid()
    for _ in 0..<8 where pid > 1 {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, 4096) > 0 else { return nil }
        let parts = String(cString: buf).lowercased().split(separator: "/").map(String.init), base = parts.last ?? ""
        if ["sh", "bash", "zsh", "dash", "fish", "env"].contains(base) {
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return nil }
            pid = pid_t(info.pbi_ppid)
            continue
        }
        let names = [HostAgent.id, "codex", "chatgpt", "openai", "gemini", "antigravity", "agy", "language_server"]
        let versioned = parts.count > 2 && parts[parts.count - 2] == "versions" && names.contains(parts[parts.count - 3])
        return versioned || ["node", "bun", "deno"].contains(base) || names.contains { base.hasPrefix($0) } ? pid : nil
    }
    return nil
}

// MARK: - Commands

func launchApp() { _ = spawn([Paths.executable, "--background"], .detached) }

func register(_ m: Message) {
    for _ in 0..<3 {
        if request(m) != nil { return }
        guard let l = lock(Paths.appLock, wait: 3) else { continue }  // let a dying one finish restoring
        close(l)
        launchApp()
        for _ in 0..<60 {
            usleep(50_000)
            if request(["cmd": "ping"], timeout: 0.5) != nil { break }
        }
    }
}

func start(_ o: Options) {
    let hook = o.fromHook ? HookInput.read() : HookInput()
    defer { if hook.wantsReply { print("{}") } }
    let pid = o.pid ?? (o.autoPid ? findAgent() : nil)
    guard let key = keyFor(o, hook, pid) else { return }
    var m: Message = ["cmd": "start", "key": key, "agent": Agent.infer(o.agent ?? o.label).rawValue]
    if let pid, pid > 1 { m["pid"] = Int(pid) }
    let l = lock(Paths.lifecycleLock, wait: 1.9)
    register(m)
    if let l { close(l) }
}

func keyFor(_ o: Options, _ h: HookInput, _ pid: pid_t?) -> String? {
    if let s = h.session { return "s:" + s + (h.agent.map { ":" + $0 } ?? "") }
    if let i = o.id { return "id:" + i }
    if o.fromHook { return nil }  // its end would arrive under another key
    if let pid { return "pid:\(pid)" }
    return o.label.map { "label:" + $0 }
}

func done(_ o: Options) {
    var hook = o.fromHook ? HookInput.read() : HookInput()
    defer { if hook.wantsReply { print("{}") } }
    var all = o.event == "SessionEnd" || o.event == "Interrupt"
    if all { hook.agent = nil }
    if o.event == "Stop", hook.agent == nil, let tasks = hook.tasks {
        // background agents wake it again, so this is only a pause
        if tasks.contains(where: { $0["agent_type"] != nil }) { return }
        all = true  // also clears subagents that never reported back
    }
    guard let key = keyFor(o, hook, o.pid) else { return }
    let l = lock(Paths.lifecycleLock, wait: 1.9)
    defer { if let l { close(l) } }
    if hook.idle == false {
        // something still runs and will wake the agent, unless it is a dev server
        _ = request(["cmd": "limit", "key": key, "minutes": 30])
    } else if request(["cmd": "done", "key": key, "all": all || (hook.idle == true && hook.agent == nil)]) == nil, access(Paths.snapshot, F_OK) == 0,
              let free = lock(Paths.appLock, wait: 0) {
        _ = PowerManager.restore()  // the app died while guarding
        if let pid = o.pid ?? findAgent() { setClamp(pid, false) }
        close(free)
    }
}

nonisolated(unsafe) var child: pid_t = 0

func runCommand(_ o: Options) -> Int32 {
    guard !o.command.isEmpty else { print(usage); return 64 }
    let p = spawn(o.command, .inherit)
    guard p.pid > 0 else {
        fputs("lidagent: \(o.command[0]): \(String(cString: strerror(p.error)))\n", stderr)
        return p.error == ENOENT ? 127 : 126
    }
    child = p.pid
    // Ctrl-C at a terminal already reaches the child
    for s in [SIGTERM, SIGHUP, SIGUSR1, SIGUSR2] { signal(s) { kill(child, $0) } }
    for s in [SIGINT, SIGQUIT] { signal(s) { if isatty(0) == 0 { kill(child, $0) } } }
    let name = (o.command[0] as NSString).lastPathComponent
    let key = "run:\(getpid())"
    var m: Message = ["cmd": "start", "key": key, "agent": Agent.infer(o.agent ?? o.label ?? name).rawValue, "pid": Int(p.pid)]
    m["grace"] = o.grace
    let l = lock(Paths.lifecycleLock, wait: 1.9)
    register(m)
    if let l { close(l) }
    let status = reap(p.pid)
    _ = request(["cmd": "done", "key": key])
    return status
}

func printStatus() {
    let c = Config.load()
    print(request(["cmd": "status"]) ?? "state: not running")
    print("backend: \(backend.name) (\(backend.installed ? "installed" : "not installed"))")
    print("efficiency_mode=\(c.efficiency ? "on" : "off") permission_chime=\(c.chime ? "on" : "off") grace=\(c.grace)s cutoff=\(c.cutoff)% efficiency_on_ac=\(c.efficiencyOnAC ? "on" : "off")")
    let p = readPmset() ?? [:]
    print("SleepDisabled=\(p[.disablesleep] ?? 0)  battery settings: " + PowerKey.allCases.filter { $0 != .disablesleep }.compactMap { k in p[k].map { "\(k.rawValue)=\($0)" } }.joined(separator: " "))
    if access(Paths.snapshot, F_OK) == 0 { print("snapshot: present") }
    guard let b = Battery.read() else { return print("power: AC (no battery), \(thermalName(thermalState()))") }
    print("power: \(b.onAC ? "AC" : "battery") \(b.percent.map { "\($0)%" } ?? "?") \(b.mAh.map { "\($0) mAh" } ?? "") \(b.mV.map { "\($0) mV" } ?? "") \(b.mA.map { "\($0) mA" } ?? ""), \(thermalName(thermalState()))")
}

func restore() -> Bool {
    if request(["cmd": "restore"]) != nil { usleep(50_000) }
    guard let l = lock(Paths.appLock, wait: 5) else { print("Lid Agent is still running and did not stop."); return false }
    defer { close(l) }
    var failed = PowerManager.restore()
    if !failed.isEmpty, run(backend.elevatedCommand(for: failed, renewing: false)).status == 0 { unlink(Paths.snapshot); failed = [] }
    guard failed.isEmpty else {
        print("Could not restore: " + failed.map { "\($0.key.rawValue)=\($0.value)" }.joined(separator: " ") + ". Administrator access is needed; run lidagent restore again.")
        return false
    }
    print("Power settings restored.")
    return true
}

func uninstall() -> Int32 {
    guard restore() else { return 1 }
    if backend.installed, run(backend.uninstallCommand()).status != 0 { print("Kept \(Paths.sudoers): administrator access was declined."); return 1 }
    for h in Host.all where h.remove() == .failed { print("Could not edit \(h.file). Remove the Lid Agent hooks there by hand.") }
    CommandLink.remove()
    #if !TESTING
    CFPreferencesSetMultiple(nil, CFPreferencesCopyKeyList("local.lidagent.app" as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost),
                             "local.lidagent.app" as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    #endif
    try? FileManager.default.removeItem(atPath: Paths.dir)
    print("Lid Agent is uninstalled. Last step: move \"\(Paths.bundle)\" to the Trash.")
    return 0
}

// MARK: - Entry

nonisolated(unsafe) var app: AppController!

func runApp(background: Bool) -> Never {
    let owner = lock(Paths.appLock, wait: background ? 1 : 0) != nil
    // run from the disk image while the installed one works: only offer to install
    guard owner || (!background && !SetupWindow.inApplications) else { exit(0) }
    chdir("/")
    app = AppController(background: background, owner: owner)
    guard !owner || app.listen() else { exit(1) }
    let ns = NSApplication.shared
    ns.setActivationPolicy(.accessory)
    ns.delegate = app
    ns.run()
    exit(0)
}

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "--background": runApp(background: true)
case "start": if let o = Options(args[2...]) { start(o) }
case "done": if let o = Options(args[2...]) { done(o) }
case "chime":
    if !args.contains("--from-hook") || HookInput.read().needsPermission { _ = request(["cmd": "chime"]) }
case "run":
    guard let o = Options(args[2...]) else { print(usage); exit(64) }
    exit(runCommand(o))
case "status": printStatus()
case "restore": exit(restore() ? 0 : 1)
case "uninstall": exit(uninstall())
case "setup":
    if request(["cmd": "setup"]) == nil { _ = spawn([Paths.executable, "--setup"], .detached) }
case "--setup":
    var c = Config.load()
    if c.setupDone { c.setupDone = false; c.save() }
    runApp(background: false)
case "help", "--help", "-h": print(usage)
case "" where isatty(0) != 0: print(usage)
default:
    if args.count > 1 && !args[1].hasPrefix("-") { print(usage); exit(64) }
    runApp(background: false)
}
