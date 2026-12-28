import Darwin
import Foundation

struct Hook {
    let event, command: String
    var matcher: String?
    var timeout = 10
    var background = false
}

struct Host {
    enum Outcome { case done, unchanged, failed }

    let id, name, file: String
    let traces: [String]
    let hooks: [Hook]
    var milliseconds = false
    var named = false  // one block under our own key

    var installed: Bool { traces.contains { access($0, F_OK) == 0 } }
    static var found: [Host] { all.filter(\.installed) }

    // MARK: Known hosts

    static let all = [main, codex, gemini, antigravity]

    private static func start(_ event: String, _ id: String) -> Hook { Hook(event: event, command: "start --from-hook \(event) --agent \(id) --auto-pid") }
    private static func done(_ event: String, timeout: Int = 10) -> Hook { Hook(event: event, command: "done --from-hook \(event)", timeout: timeout) }
    private static func apps(_ names: String...) -> [String] { names.flatMap { n in Paths.appDirs.map { "\($0)/\(n).app" } } }
    private static func tool(_ name: String) -> [String] { Paths.toolDirs.map { $0 + "/" + name } }

    private static let main = Host(
        id: HostAgent.id, name: HostAgent.product, file: HostAgent.settingsDir + "/settings.json", traces: [HostAgent.settingsDir],
        hooks: ["UserPromptSubmit", "SubagentStart"].map { start($0, HostAgent.id) }
            + ["Stop", "StopFailure", "SubagentStop"].map { done($0) } + [done("SessionEnd", timeout: 5)]
            + (HostAgent.knowsInterrupt ? [done("Interrupt")] : [])
            // the notification comes six seconds late, and never if the user was quicker
            + [Hook(event: "PermissionRequest", command: "chime --from-hook", background: true),
               Hook(event: "PreToolUse", command: "chime --from-hook", matcher: "AskUserQuestion|ExitPlanMode", background: true),
               Hook(event: "Notification", command: "chime --from-hook", matcher: HookInput.reminders.joined(separator: "|"), background: true)])

    // The ChatGPT app reads this file too. New hooks wait there until the user trusts them.
    private static let codex: Host = {
        var dir = Paths.home + "/.codex"
        #if !TESTING
        if let d = ProcessInfo.processInfo.environment["CODEX_HOME"], d.hasPrefix("/") { dir = d }
        #endif
        return Host(
            id: "codex", name: "ChatGPT / Codex", file: dir + "/hooks.json", traces: [dir] + apps("ChatGPT", "Codex") + tool("codex"),
            hooks: ["UserPromptSubmit", "SubagentStart"].map { start($0, "codex") }
                + ["Stop", "SubagentStop"].map { done($0) } + ["SessionEnd", "Interrupt"].map { done($0, timeout: 3) }
                + [Hook(event: "PermissionRequest", command: "chime --from-hook")])
    }()

    private static let gemini = Host(
        id: "gemini", name: "Gemini CLI", file: Paths.home + "/.gemini/settings.json",
        traces: [Paths.home + "/.gemini/settings.json"] + tool("gemini"),
        hooks: [start("BeforeAgent", "gemini"), done("AfterAgent"), done("SessionEnd", timeout: 5),
                Hook(event: "Notification", command: "chime --from-hook", matcher: "ToolPermission")],
        milliseconds: true)

    private static let antigravity = Host(
        id: "antigravity", name: "Gemini / Antigravity", file: Paths.home + "/.gemini/config/hooks.json",
        traces: ["config", "antigravity", "antigravity-cli", "antigravity-ide"].map { Paths.home + "/.gemini/" + $0 }
            + apps("Gemini", "Antigravity", "Antigravity IDE") + tool("agy"),
        hooks: [start("PreInvocation", "antigravity"), done("Stop")], named: true)

    // MARK: Editing the settings file

    private static let key = "lid-agent"

    private func entry(_ h: Hook) -> [String: Any] {
        // stay quiet if the app went to the Trash without an uninstall
        var e: [String: Any] = ["type": "command", "command": "test ! -x \"\(Paths.hookBinary)\" || \"\(Paths.hookBinary)\" \(h.command)",
                                "timeout": milliseconds ? h.timeout * 1000 : h.timeout]
        if h.background { e["async"] = true }
        return e
    }

    private static func isOurs(_ hook: [String: Any]) -> Bool {
        guard let c = hook["command"] as? String else { return false }
        return c.contains("/Lid Agent.app/Contents/MacOS/lidagent\"") && c.contains(" --from-hook")
    }

    private func load() -> [String: Any]? {
        guard let d = FileManager.default.contents(atPath: file) else { return access(file, F_OK) == 0 ? nil : [:] }
        if d.allSatisfy({ isspace(Int32($0)) != 0 }) { return [:] }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    func stripped(_ root: [String: Any]) -> [String: Any] {
        var root = root
        if named { root[Self.key] = nil; return root }
        guard var events = root["hooks"] as? [String: Any] else { return root }
        for (event, value) in events {
            guard let groups = value as? [[String: Any]] else { continue }
            let kept = groups.compactMap { group -> [String: Any]? in
                guard let list = group["hooks"] as? [[String: Any]] else { return group }
                let rest = list.filter { !Self.isOurs($0) }
                if rest.count == list.count { return group }
                return rest.isEmpty ? nil : group.merging(["hooks": rest]) { $1 }
            }
            if kept.isEmpty && !groups.isEmpty { events[event] = nil } else { events[event] = kept }
        }
        root["hooks"] = events.isEmpty ? nil : events
        return root
    }

    func merged(_ root: [String: Any]) -> [String: Any]? {
        if named {
            var ours: [String: Any] = [:]
            for h in hooks { ours[h.event] = [entry(h)] }
            ours["enabled"] = (root[Self.key] as? [String: Any])?["enabled"]
            return root.merging([Self.key: ours]) { $1 }
        }
        var root = stripped(root)
        guard root["hooks"] == nil || root["hooks"] is [String: Any] else { return nil }
        var events = root["hooks"] as? [String: Any] ?? [:]
        for h in hooks {
            guard events[h.event] == nil || events[h.event] is [Any] else { return nil }
            var group: [String: Any] = ["hooks": [entry(h)]]
            group["matcher"] = h.matcher
            events[h.event] = (events[h.event] as? [Any] ?? []) + [group]
        }
        root["hooks"] = events
        return root
    }

    private static func same(_ a: [String: Any], _ b: [String: Any]) -> Bool { NSDictionary(dictionary: a).isEqual(to: b) }

    var hooked: Bool { load().map { !Self.same($0, stripped($0)) } ?? false }
    var upToDate: Bool {
        guard let now = load(), let want = merged(now) else { return false }
        return Self.same(now, want)
    }

    func add() -> Outcome { rewrite(merged) }
    func remove() -> Outcome { access(file, F_OK) == 0 ? rewrite(stripped) : .unchanged }

    private func rewrite(_ change: ([String: Any]) -> [String: Any]?) -> Outcome {
        guard let old = load(), let new = change(old),
              let json = try? JSONSerialization.data(withJSONObject: new, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return .failed }
        if Self.same(old, new) { return .unchanged }
        let fm = FileManager.default, dir = (file as NSString).deletingLastPathComponent
        // dotfile setups symlink this, so write through the link
        let target = realpath(file, nil).map { p in defer { free(p) }; return String(cString: p) } ?? file
        if new.isEmpty && target == file {  // only ours was in it
            unlink(file); rmdir(dir)
            return .done
        }
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let before = fm.contents(atPath: target), !old.isEmpty {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
            guard atomicWrite("\(file).lidagent.\(f.string(from: Date())).bak", before) else { return .failed }
        }
        var st = stat()
        let mode = stat(target, &st) == 0 ? st.st_mode & 0o777 : 0o600
        return atomicWrite(target, json + Data("\n".utf8), mode: mode) ? .done : .failed
    }
}

enum CommandLink {
    static func isOurs(_ path: String) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path))?.hasSuffix("/Lid Agent.app/Contents/MacOS/lidagent") ?? false
    }
    private static func occupied(_ path: String) -> Bool { var s = stat(); return lstat(path, &s) == 0 && !isOurs(path) }

    static func install() -> String {
        for dir in Paths.binDirs {
            if dir == Paths.userBin { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            let path = dir + "/lidagent"
            if occupied(path) { return "Command line tool skipped: \(path) belongs to something else" }
            guard access(dir, W_OK) == 0 else { continue }
            unlink(path)
            if symlink(Paths.hookBinary, path) == 0 { return "Command line tool: \(path)" }
        }
        return "Command line tool could not be linked"
    }

    static func remove() { for d in Paths.binDirs where isOurs(d + "/lidagent") { unlink(d + "/lidagent") } }
}
