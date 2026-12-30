import Darwin
import Foundation

enum Paths {
    #if TESTING
    static let home = ProcessInfo.processInfo.environment["LIDAGENT_TEST_HOME"]!
    static let appDirs = [home + "/Applications"]
    static let toolDirs = [userBin]
    static let dir = home + "/s"
    static let userBin = home + "/bin"
    static let sudoers = home + "/sudoers"
    static let binDirs = [userBin]
    #else
    static let sudoers = "/private/etc/sudoers.d/lidagent"
    static let home = NSHomeDirectory()
    static let dir = home + "/Library/Application Support/LidAgent"
    static let userBin = home + "/.local/bin"
    static let binDirs = ["/usr/local/bin", userBin]
    static let appDirs = ["/Applications", home + "/Applications"]
    static let toolDirs = binDirs + ["/opt/homebrew/bin"]
    #endif
    static let bundle = appDirs[0] + "/Lid Agent.app"
    static let hookBinary = bundle + "/Contents/MacOS/lidagent"
    static let config = dir + "/config.kv"
    static let snapshot = dir + "/snapshot.kv"
    static let socket: String = {
        let path = dir + "/ctl.sock"
        guard path.utf8.count > 103 else { return path }  // sun_path is no longer than that
        var tmp = [CChar](repeating: 0, count: 1024)
        confstr(_CS_DARWIN_USER_TEMP_DIR, &tmp, tmp.count)
        return String(cString: tmp) + "lidagent.sock"
    }()
    static let appLock = dir + "/app.lock"
    static let lifecycleLock = dir + "/lifecycle.lock"

    static func prepare() { mkdir(dir, 0o700); chmod(dir, 0o700) }

    static let executable: String = {
        var size: UInt32 = 4096
        var raw = [CChar](repeating: 0, count: 4096)
        _NSGetExecutablePath(&raw, &size)
        guard let real = realpath(raw, nil) else { return hookBinary }
        defer { free(real) }
        return String(cString: real)
    }()
}

func atomicWrite(_ path: String, _ data: Data, mode: mode_t = 0o600) -> Bool {
    let tmp = path + ".tmp.\(getpid())"
    unlink(tmp)
    let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return false }
    let written = data.withUnsafeBytes { buf -> Bool in
        var off = 0
        while off < buf.count {
            let n = write(fd, buf.baseAddress! + off, buf.count - off)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            off += n
        }
        return true
    }
    let synced = written && fchmod(fd, mode) == 0 && fsync(fd) == 0
    close(fd)
    if synced && rename(tmp, path) == 0 { return true }
    unlink(tmp)
    return false
}

func readKV(_ path: String) -> [String: String]? {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    var kv: [String: String] = [:]
    for line in text.split(separator: "\n") {
        let p = line.split(separator: "=", maxSplits: 1)
        if p.count == 2 { kv[String(p[0])] = String(p[1]) }
    }
    return kv
}

func writeKV(_ path: String, _ kv: [String: String]) -> Bool {
    Paths.prepare()
    return atomicWrite(path, Data(kv.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)\n" }.joined().utf8))
}

// changes with every macOS update
let osBuild: String = {
    #if TESTING
    if let b = readKV(Paths.home + "/os")?["build"] { return b }
    #endif
    var buf = [CChar](repeating: 0, count: 64), size = 64
    return sysctlbyname("kern.osversion", &buf, &size, nil, 0) == 0 ? String(cString: buf) : ""
}()

struct Config {
    var efficiency = true, chime = true, efficiencyOnAC = false, setupDone = false
    var grace = 30, cutoff = 20, maxMinutes = 0
    var hosts: Set<String> = []  // already offered hooks
    var ruleBuild = ""  // macOS build the sudoers rule last worked on

    static func load() -> Config {
        let kv = readKV(Paths.config) ?? [:]
        var c = Config()
        func int(_ k: String, _ range: ClosedRange<Int>, _ d: Int) -> Int {
            guard let v = kv[k].flatMap(Int.init), range.contains(v) else { return d }
            return v
        }
        c.efficiency = int("efficiency_mode", 0...1, 1) == 1
        c.chime = int("permission_chime", 0...1, 1) == 1
        c.efficiencyOnAC = int("efficiency_on_ac", 0...1, 0) == 1
        c.setupDone = int("setup_done", 0...1, 0) == 1
        c.grace = int("grace_seconds", 0...3600, 30)
        c.cutoff = int("low_battery_cutoff", 5...95, 20)
        c.maxMinutes = int("max_session_minutes", 0...10080, 0)
        c.ruleBuild = kv["rule_build"] ?? ""
        c.hosts = Set((kv["hosts"] ?? "").split(separator: ",").map(String.init))
        return c
    }

    func save() {
        _ = writeKV(Paths.config, [
            "efficiency_mode": efficiency ? "1" : "0", "permission_chime": chime ? "1" : "0",
            "efficiency_on_ac": efficiencyOnAC ? "1" : "0", "setup_done": setupDone ? "1" : "0",
            "grace_seconds": "\(grace)", "low_battery_cutoff": "\(cutoff)", "max_session_minutes": "\(maxMinutes)",
            "rule_build": ruleBuild, "hosts": hosts.sorted().joined(separator: ","),
        ])
    }
}

struct Snapshot {
    var original: [PowerKey: Int] = [:]
    var modified: Set<PowerKey> = []
    var mAh = 0, mV = 0, baselineValid = false
    var wall = Date().timeIntervalSince1970

    static func load() -> Snapshot? {
        guard let kv = readKV(Paths.snapshot) else { return nil }
        var s = Snapshot()
        for k in PowerKey.allCases {
            if let v = kv[k.rawValue].flatMap(Int.init), (0...2).contains(v) { s.original[k] = v }
            if kv["modified_" + k.rawValue] == "1" { s.modified.insert(k) }
        }
        return s
    }

    func save() -> Bool {
        var kv = ["energy_baseline_valid": baselineValid ? "1" : "0", "start_mah": "\(mAh)", "start_mv": "\(mV)", "start_wall": "\(Int(wall))"]
        for (k, v) in original { kv[k.rawValue] = "\(v)"; kv["modified_" + k.rawValue] = modified.contains(k) ? "1" : "0" }
        return writeKV(Paths.snapshot, kv)
    }
}

// common modes, so it also fires while a menu is open
func after(_ seconds: Double, tolerance: Double, _ body: @escaping () -> Void) -> CFRunLoopTimer {
    #if TESTING
    let scale = ProcessInfo.processInfo.environment["LIDAGENT_TEST_TIMESCALE"].flatMap(Double.init) ?? 1
    #else
    let scale = 1.0
    #endif
    let t = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + seconds * scale, 0, 0, 0) { _ in
        MainActor.assumeIsolated { body() }
    }!
    CFRunLoopTimerSetTolerance(t, tolerance * scale)
    CFRunLoopAddTimer(CFRunLoopGetMain(), t, .commonModes)
    return t
}

func soon(_ body: @escaping () -> Void) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { body() } }
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

// MARK: - Subprocesses

private func withCStrings<R>(_ s: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> R) -> R {
    let c = s.map { strdup($0) }
    defer { c.forEach { free($0) } }
    return body(c + [nil])
}

enum SpawnMode { case detached, capture, inherit }

func spawn(_ argv: [String], _ mode: SpawnMode) -> (pid: pid_t, output: Int32, error: Int32) {
    var attr: posix_spawnattr_t?
    var fa: posix_spawn_file_actions_t?
    posix_spawnattr_init(&attr); posix_spawn_file_actions_init(&fa)
    defer { posix_spawnattr_destroy(&attr); posix_spawn_file_actions_destroy(&fa) }
    var all = sigset_t()
    sigfillset(&all)
    posix_spawnattr_setsigdefault(&attr, &all)
    var flags = POSIX_SPAWN_SETSIGDEF
    var pipeFD: [Int32] = [-1, -1]
    if mode != .inherit {
        flags |= POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        if mode == .capture {
            pipe(&pipeFD)
            posix_spawn_file_actions_adddup2(&fa, pipeFD[1], 1)
            posix_spawn_file_actions_adddup2(&fa, pipeFD[1], 2)
        } else {
            flags |= POSIX_SPAWN_SETSID
            posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
        }
    }
    posix_spawnattr_setflags(&attr, Int16(flags))
    var pid: pid_t = 0
    let rc = withCStrings(argv) { c in
        mode == .inherit ? posix_spawnp(&pid, argv[0], &fa, &attr, c, environ) : posix_spawn(&pid, argv[0], &fa, &attr, c, environ)
    }
    if pipeFD[1] >= 0 { close(pipeFD[1]) }
    if rc != 0, pipeFD[0] >= 0 { close(pipeFD[0]); pipeFD[0] = -1 }
    return (rc == 0 ? pid : -1, pipeFD[0], rc)
}

func readAll(_ fd: Int32, limit: Int = 1 << 20, until complete: (Data) -> Bool = { _ in false }) -> Data {
    var out = Data(), buf = [UInt8](repeating: 0, count: 8192)
    while out.count < limit {
        let n = read(fd, &buf, buf.count)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { break }
        out.append(contentsOf: buf[0..<n])
        if complete(out) { break }
    }
    return out
}

func reap(_ pid: pid_t) -> Int32 {
    var s: Int32 = 0
    while waitpid(pid, &s, 0) < 0 { if errno != EINTR { return 127 } }
    return s & 0x7f == 0 ? (s >> 8) & 0xff : 128 + (s & 0x7f)
}

func run(_ argv: [String]) -> (status: Int32, output: String) {
    let p = spawn(argv, .capture)
    guard p.pid > 0 else { return (127, "") }
    let d = readAll(p.output)
    close(p.output)
    return (reap(p.pid), String(decoding: d, as: UTF8.self))
}
