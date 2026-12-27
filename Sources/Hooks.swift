import Darwin
import Foundation

enum Hooks {
    static let file = HostAgent.settingsDir + "/settings.json"
    static let marker = "\"\(Paths.hookBinary)\""
    static var hostInstalled: Bool { access(HostAgent.settingsDir, F_OK) == 0 }

    /// Checks the oldest host version found, so an event name it does not know is never written.
    static func supportsInterrupt() -> Bool {
        let fm = FileManager.default
        let desktop = (try? fm.contentsOfDirectory(atPath: HostAgent.desktopVersions)) ?? []
        let cli = (try? fm.contentsOfDirectory(atPath: HostAgent.cliVersions)) ?? []
        func newest(_ v: [String]) -> String? {
            v.filter { $0.first?.isNumber == true }.max { $0.compare($1, options: .numeric) == .orderedAscending }
        }
        let found = [newest(desktop), newest(cli)].compactMap { $0 }
        return !found.isEmpty && found.allSatisfy { $0.compare("2.1.335", options: .numeric) != .orderedAscending }
    }

    static func wanted() -> [(event: String, matcher: String?, hook: [String: Any])] {
        func h(_ args: String, _ timeout: Int = 10) -> [String: Any] { ["type": "command", "command": marker + " " + args, "timeout": timeout] }
        var out: [(String, String?, [String: Any])] = [
            ("UserPromptSubmit", nil, h("start --from-hook UserPromptSubmit --agent \(HostAgent.id) --auto-pid")),
            ("SubagentStart", nil, h("start --from-hook SubagentStart --agent \(HostAgent.id) --auto-pid")),
        ]
        for e in ["Stop", "StopFailure", "SubagentStop", "SessionEnd"] + (supportsInterrupt() ? ["Interrupt"] : []) {
            out.append((e, nil, h("done --from-hook \(e)", e == "SessionEnd" ? 5 : 10)))
        }
        out.append(("Notification", "permission_prompt", h("chime --from-hook").merging(["async": true]) { a, _ in a }))
        return out
    }

    private static func load() -> [String: Any]? {
        guard let d = FileManager.default.contents(atPath: file) else { return access(file, F_OK) == 0 ? nil : [:] }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    /// Removes our entries, and only containers that became empty because of it.
    static func stripped(_ root: [String: Any]) -> [String: Any] {
        var root = root
        guard var hooks = root["hooks"] as? [String: Any] else { return root }
        for (event, v) in hooks {
            guard let groups = v as? [[String: Any]] else { continue }
            var touched = false
            let kept = groups.compactMap { g -> [String: Any]? in
                guard let list = g["hooks"] as? [[String: Any]] else { return g }
                let rest = list.filter { !(($0["command"] as? String)?.hasPrefix(marker) ?? false) }
                if rest.count == list.count { return g }
                touched = true
                if rest.isEmpty { return nil }
                var g = g; g["hooks"] = rest
                return g
            }
            if touched { hooks[event] = kept.isEmpty ? nil : kept }
        }
        root["hooks"] = hooks.isEmpty ? nil : hooks
        return root
    }

    static func merged(_ root: [String: Any]) -> [String: Any]? {
        var root = stripped(root)
        guard root["hooks"] == nil || root["hooks"] is [String: Any] else { return nil }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for w in wanted() {
            guard hooks[w.event] == nil || hooks[w.event] is [Any] else { return nil }
            var group: [String: Any] = ["hooks": [w.hook]]
            group["matcher"] = w.matcher
            hooks[w.event] = (hooks[w.event] as? [Any] ?? []) + [group]
        }
        root["hooks"] = hooks
        return root
    }

    static func encode(_ root: [String: Any]) -> Data? {
        (try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])).map { $0 + Data("\n".utf8) }
    }

    static var installed: Bool {
        guard let r = load(), let m = merged(r) else { return false }
        return NSDictionary(dictionary: r).isEqual(to: m)
    }

    enum Outcome { case done, unchanged, failed }

    static func update(_ transform: ([String: Any]) -> [String: Any]?) -> Outcome {
        guard let old = load(), let new = transform(old), let data = encode(new) else { return .failed }
        if NSDictionary(dictionary: old).isEqual(to: new) { return .unchanged }
        // Follow a symlinked settings file instead of replacing the link.
        let real = realpath(file, nil).map { p in defer { free(p) }; return String(cString: p) } ?? file
        if let before = FileManager.default.contents(atPath: real) {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
            guard atomicWrite(HostAgent.settingsDir + "/settings.json.lidagent.\(f.string(from: Date())).bak", before) else { return .failed }
        }
        var st = stat()
        let existed = stat(real, &st) == 0
        guard atomicWrite(real, data) else { return .failed }
        if existed { chmod(real, st.st_mode & 0o777) }
        return .done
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
