import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt

// MARK: - Reading hardware state

struct Battery {
    var onAC = true, charging = false, percent: Int?
    var mAh: Int?, mV: Int?, mA: Int?

    static func read() -> Battery? {
        #if TESTING
        if let kv = readKV(Paths.home + "/battery") {
            if kv["none"] != nil { return nil }
            return Battery(onAC: kv["ac"] == "1", charging: kv["ac"] == "1", percent: kv["pct"].flatMap(Int.init),
                           mAh: kv["mah"].flatMap(Int.init), mV: 12000, mA: -400)
        }
        #endif
        // The registry has the details but its layout changes between releases, so the public power source fills any gap.
        let d = registry(), source = powerSource()
        guard !d.isEmpty || source != nil else { return nil }
        // in BatteryData since macOS 27, top level before
        let nested = d["BatteryData"] as? [String: Any] ?? [:]
        func int(_ k: String) -> Int? { ((d[k] ?? nested[k]) as? NSNumber).map { Int(Int64(bitPattern: $0.uint64Value)) } }
        var b = Battery()
        b.onAC = (d["ExternalConnected"] as? Bool) ?? (source?[kIOPSPowerSourceStateKey] as? String != kIOPSBatteryPowerValue)
        b.charging = (d["IsCharging"] as? Bool) ?? (source?[kIOPSIsChargingKey] as? Bool) ?? false
        b.mAh = int("AppleRawCurrentCapacity") ?? int("CurrentCapacity").flatMap { (int("MaxCapacity") ?? 0) > 100 ? $0 : nil }
        b.mV = int("Voltage")
        b.mA = int("InstantAmperage").flatMap { $0 == 0 ? nil : $0 } ?? int("Amperage")
        if let now = source?[kIOPSCurrentCapacityKey] as? Int, let top = source?[kIOPSMaxCapacityKey] as? Int, top > 0 { b.percent = now * 100 / top }
        return b
    }

    private static func registry() -> [String: Any] {
        let service = IOServiceGetMatchingService(0, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return [:] }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return [:] }
        return props?.takeRetainedValue() as? [String: Any] ?? [:]
    }

    private static func powerSource() -> [String: Any]? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            return d
        }
        return nil
    }

    func atCutoff(_ cutoff: Int) -> Bool { !onAC && (percent ?? 100) <= cutoff }
}

func screenLocked() -> Bool {
    #if TESTING
    if let l = readKV(Paths.home + "/locked")?["locked"] { return l == "1" }
    #endif
    return (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
}

func thermalState() -> ProcessInfo.ThermalState {
    #if TESTING
    if let t = readKV(Paths.home + "/battery")?["thermal"].flatMap(Int.init) { return ProcessInfo.ThermalState(rawValue: t)! }
    #endif
    return ProcessInfo.processInfo.thermalState
}

func thermalName(_ t: ProcessInfo.ThermalState) -> String {
    switch t {
    case .nominal: "Cool"
    case .fair: "Warm"
    case .serious: "Hot"
    case .critical: "Critical"
    @unknown default: "Unknown"
    }
}

// Holds only what pmset listed, so a line it stops printing reads as unknown.
func readPmset() -> [PowerKey: Int]? {
    #if TESTING
    let tool = ProcessInfo.processInfo.environment["LIDAGENT_TEST_PMSET"]!
    #else
    let tool = "/usr/bin/pmset"
    #endif
    let live = run([tool, "-g"]), custom = run([tool, "-g", "custom"])
    guard live.status == 0 else { return nil }
    var out: [PowerKey: Int] = [:]
    func value(_ line: Substring, _ name: String) -> Int? {
        let f = line.split(whereSeparator: \.isWhitespace)
        return f.count >= 2 && f[0] == name ? Int(f[1]) : nil
    }
    for l in live.output.split(separator: "\n") { if let v = value(l, "SleepDisabled") { out[.disablesleep] = v } }
    var onBattery = false
    for l in custom.output.split(separator: "\n") {
        if l.hasSuffix("Power:") { onBattery = l.hasPrefix("Battery"); continue }
        guard onBattery else { continue }
        for k in PowerKey.allCases where k != .disablesleep { if let v = value(l, k.rawValue) { out[k] = v } }
    }
    if out[.powermode] != nil { out[.lowpowermode] = nil }  // same setting, but powermode also does High Power
    return out
}

// MARK: - Changing and restoring settings

final class PowerManager {
    private(set) var snapshot: Snapshot?
    private var current: [PowerKey: Int] = [:]
    private var awake: IOPMAssertionID = 0, unlocked: IOPMAssertionID = 0
    var modeKey: PowerKey { snapshot?.original[.powermode] != nil ? .powermode : .lowpowermode }

    func original(_ k: PowerKey) -> Int? { snapshot?.original[k] }

    func holdAssertions() {
        hold(kIOPMAssertPreventUserIdleSystemSleep, &awake)
        // a lit display never starts the screen saver or locks by itself; once the user locks it, let it go dark
        if screenLocked() { release(&unlocked) } else { hold(kIOPMAssertPreventUserIdleDisplaySleep, &unlocked) }
    }

    func releaseAssertions() { release(&awake); release(&unlocked) }

    private func hold(_ type: String, _ id: inout IOPMAssertionID) {
        guard id == 0 else { return }
        IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Lid Agent: AI agent working" as CFString, &id)
    }

    private func release(_ id: inout IOPMAssertionID) {
        if id != 0 { IOPMAssertionRelease(id); id = 0 }
    }

    func begin(_ b: Battery) {
        guard snapshot == nil, let listed = readPmset() else { return }
        let now = listed.merging([.disablesleep: 0]) { old, _ in old }  // not listed until it was first used
        current = now
        // left by a crash, so still the true originals
        snapshot = Snapshot.load() ?? Snapshot()
        snapshot!.original.merge(now) { old, _ in old }
        resetBaseline(b)
    }

    func resetBaseline(_ b: Battery) {
        snapshot?.wall = Date().timeIntervalSince1970
        snapshot?.mAh = b.mAh ?? 0
        snapshot?.mV = b.mV ?? 0
        snapshot?.baselineValid = !b.onAC && b.mAh != nil && b.mV != nil
    }

    func dropBaseline() { snapshot?.baselineValid = false }

    func apply(_ want: [PowerWrite]) -> [PowerWrite] {
        guard snapshot != nil else { return want }
        let todo = want.filter { current[$0.key] != nil && current[$0.key] != $0.value }
        guard !todo.isEmpty else { return [] }
        let before = snapshot!.modified
        snapshot!.modified.formUnion(todo.map(\.key))
        guard snapshot!.save() else { snapshot!.modified = before; return todo }  // nothing on disk, no change
        for (i, w) in todo.enumerated() {
            if backend.set(w.key, w.value) { current[w.key] = w.value; continue }
            let refused = Array(todo[i...])
            snapshot!.modified = before.union(todo[..<i].map(\.key))
            if snapshot!.modified.isEmpty { unlink(Paths.snapshot) } else { _ = snapshot!.save() }
            return refused
        }
        return []
    }

    // saved first so a crash can still undo it, and never changed without the originals on disk
    func willElevate(_ writes: [PowerWrite]) -> Bool {
        snapshot?.modified.formUnion(writes.map(\.key))
        return snapshot?.save() ?? false
    }

    func didElevate(_ writes: [PowerWrite], ok: Bool) {
        if ok { for w in writes { current[w.key] = w.value }; return }
        for w in writes where current[w.key] == snapshot?.original[w.key] { snapshot?.modified.remove(w.key) }
        if snapshot?.modified.isEmpty == true { unlink(Paths.snapshot) } else { _ = snapshot?.save() }
    }

    static func restore() -> [PowerWrite] {
        guard let s = Snapshot.load() else { return [] }
        let now = readPmset() ?? [:]  // unreadable: write them all back
        let failed = PowerKey.allCases.compactMap { k -> PowerWrite? in
            guard s.modified.contains(k), let o = s.original[k], now[k] != o else { return nil }
            return backend.set(k, o) ? nil : (k, o)
        }
        if failed.isEmpty { unlink(Paths.snapshot) }
        return failed
    }

    func forget() { snapshot = nil; current = [:] }

    func energyText(_ b: Battery) -> String? {
        if let s = snapshot, s.baselineValid, let mAh = b.mAh, let mV = b.mV {
            let used = s.mAh - mAh, secs = Date().timeIntervalSince1970 - s.wall
            if used > 0, secs >= 120 {
                let wh = Double(used) * Double(s.mV + mV) / 2 / 1e6
                let m = Int(secs / 60)
                return String(format: "%.1f W avg · %.1f Wh · ", wh / (secs / 3600), wh) + (m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m")
            }
        }
        guard let mA = b.mA, mA < 0, let mV = b.mV else { return nil }
        return String(format: "%.1f W", Double(-mA) * Double(mV) / 1e6)
    }
}

// MARK: - Efficiency clamp

// Children inherit this at fork but not a later reset, so walk the tree both ways.
func setClamp(_ pid: pid_t, _ on: Bool, depth: Int = 0) {
    guard pid > 1, pid != getpid(), depth < 12 else { return }
    _ = setpriority(PRIO_DARWIN_PROCESS, id_t(pid), on ? PRIO_DARWIN_BG : 0)  // gone or not ours
    var kids = [pid_t](repeating: 0, count: 512)
    let n = Int(proc_listchildpids(pid, &kids, Int32(kids.count * MemoryLayout<pid_t>.size)))
    for k in kids.prefix(max(0, min(n, kids.count))) { setClamp(k, on, depth: depth + 1) }
}

final class ClampTable {
    private(set) var refs: [pid_t: Int] = [:]
    private(set) var clamped: Set<pid_t> = []
    // on Intel it only starves the agent
    private static let hasEfficiencyCores: Bool = {
        var levels: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.nperflevels", &levels, &size, nil, 0) == 0 && levels > 1
    }()
    var enabled = false {
        didSet { if enabled != oldValue { refs.keys.forEach(update) } }
    }
    private func update(_ pid: pid_t) {
        let want = enabled && Self.hasEfficiencyCores && refs[pid] != nil
        guard want != clamped.contains(pid) else { return }
        setClamp(pid, want)
        if want { clamped.insert(pid) } else { clamped.remove(pid) }
    }
    func retain(_ pid: pid_t) { refs[pid, default: 0] += 1; update(pid) }
    func release(_ pid: pid_t) {
        guard let n = refs[pid] else { return }
        refs[pid] = n > 1 ? n - 1 : nil
        update(pid)
    }
}
