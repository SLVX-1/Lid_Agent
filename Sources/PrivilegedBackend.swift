import Darwin
import Foundation

enum PowerKey: String, CaseIterable {
    case disablesleep, lowpowermode, powermode, powernap, proximitywake
    var isMode: Bool { self == .lowpowermode || self == .powermode }
}

// 2 is High Power, only ever written back
func pmsetCommand(_ key: PowerKey, _ value: Int) -> [String]? {
    guard value == 0 || value == 1 || (value == 2 && key.isMode) else { return nil }
    #if TESTING
    let tool = ProcessInfo.processInfo.environment["LIDAGENT_TEST_PMSET"]!
    #else
    let tool = "/usr/bin/pmset"
    #endif
    return [tool, key == .disablesleep ? "-a" : "-b", key.rawValue, String(value)]
}

typealias PowerWrite = (key: PowerKey, value: Int)

protocol PowerPrivilegeBackend {
    var name: String { get }
    var installed: Bool { get }
    func set(_ key: PowerKey, _ value: Int) -> Bool
    func elevatedCommand(for writes: [PowerWrite], renewing: Bool) -> [String]
    func installCommand() -> [String]?
    func uninstallCommand() -> [String]
}

struct SudoersBackend: PowerPrivilegeBackend {
    let name = "sudoers"
    var installed: Bool { access(Paths.sudoers, F_OK) == 0 }

    func set(_ key: PowerKey, _ value: Int) -> Bool {
        guard let cmd = pmsetCommand(key, value) else { return false }
        #if TESTING
        return run(cmd).status == 0
        #else
        return run(["/usr/bin/sudo", "-n"] + cmd).status == 0
        #endif
    }

    private func admin(_ script: String, _ prompt: String = "Lid Agent needs to change this Mac's sleep settings.") -> [String] {
        #if TESTING
        return ["/bin/sh", "-c", "export ADMIN=1; while [ -e \"$LIDAGENT_TEST_HOME/dialog\" ]; do sleep 0.05; done; " + script]
        #else
        // passed as arguments, never quoted into AppleScript
        ["/usr/bin/osascript", "-e", "on run argv", "-e",
         "do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges",
         "-e", "end run", script, prompt]
        #endif
    }

    func elevatedCommand(for writes: [PowerWrite], renewing: Bool) -> [String] {
        let change = writes.compactMap { pmsetCommand($0.key, $0.value)?.joined(separator: " ") }.joined(separator: " && ")
        guard renewing, let install = installScript() else { return admin(change) }
        // the settings count even if the rule cannot be written
        return admin("\(change) || exit 1\n(\n\(install)\n)\nexit 0",
                     "Lid Agent lost its permission to change sleep settings, probably in a macOS update. This allows it again.")
    }

    // every key, listed on this Mac or not: a macOS update can swap one for another
    static func rules(user: String) -> [String] {
        PowerKey.allCases.flatMap { k in
            (k == .powermode ? [0, 1, 2] : [0, 1]).compactMap { v in
                pmsetCommand(k, v).map { "\(user) ALL=(root) NOPASSWD: " + $0.joined(separator: " ") }
            }
        }
    }

    func installCommand() -> [String]? { installScript().map { admin($0) } }

    private func installScript() -> String? {
        guard let pw = getpwuid(getuid()) else { return nil }
        let user = String(cString: pw.pointee.pw_name)
        guard !user.isEmpty, user.utf8.allSatisfy({ isalnum(Int32($0)) != 0 && $0 < 128 || $0 == 46 || $0 == 95 || $0 == 45 }) else { return nil }
        let lines = Self.rules(user: user).map { "'\($0)'" }.joined(separator: " ")
        // sudo skips names with a dot, so this is inert until renamed
        return """
        /usr/bin/grep -Eq '^[#@]includedir[[:space:]]+/private/etc/sudoers\\.d' /private/etc/sudoers || exit 3
        umask 337
        t=$(/usr/bin/mktemp /private/etc/sudoers.d/.lidagent.XXXXXX) || exit 4
        /usr/bin/printf '%s\\n' \(lines) > "$t" && /usr/sbin/chown root:wheel "$t" && /bin/chmod 0440 "$t" \
        && /usr/sbin/visudo -c -f "$t" >/dev/null && /bin/mv -f "$t" \(Paths.sudoers) || { /bin/rm -f "$t"; exit 5; }
        """
    }

    func uninstallCommand() -> [String] { admin("/bin/rm -f \(Paths.sudoers)") }
}

// SMAppService would be nicer, but needs a signing certificate
let backend: any PowerPrivilegeBackend = SudoersBackend()
