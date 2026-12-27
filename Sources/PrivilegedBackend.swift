import Darwin
import Foundation

enum PowerKey: String, CaseIterable {
    case disablesleep, lowpowermode, powermode, powernap, proximitywake
    var isMode: Bool { self == .lowpowermode || self == .powermode }
}

/// The only pmset commands that exist in this app. 2 (High Power) is only ever used to put a snapshotted 2 back.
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
    /// Never prompts.
    func set(_ key: PowerKey, _ value: Int) -> Bool
    /// Commands that show the macOS administrator dialog. Only for explicit user actions.
    func elevatedCommand(for writes: [PowerWrite]) -> [String]
    func installCommand(keys: [PowerKey]) -> [String]?
    func uninstallCommand() -> [String]
}

/// NOPASSWD rules for exact single-key commands in /etc/sudoers.d/lidagent.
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

    private func admin(_ script: String) -> [String] {
        #if TESTING
        return ["/bin/sh", "-c", "export ADMIN=1; " + script]  // no dialog, no root: only the stand-in pmset reacts
        #else
        // The script travels as an argument, so nothing is ever quoted into AppleScript source.
        ["/usr/bin/osascript", "-e", "on run argv", "-e",
         "do shell script (item 1 of argv) with prompt \"Lid Agent needs to change this Mac's sleep settings.\" with administrator privileges",
         "-e", "end run", script]
        #endif
    }

    func elevatedCommand(for writes: [PowerWrite]) -> [String] {
        admin(writes.compactMap { pmsetCommand($0.key, $0.value)?.joined(separator: " ") }.joined(separator: " && "))
    }

    static func rules(user: String, keys: [PowerKey]) -> [String] {
        keys.flatMap { k in
            (k == .powermode ? [0, 1, 2] : [0, 1]).compactMap { v in
                pmsetCommand(k, v).map { "\(user) ALL=(root) NOPASSWD: " + $0.joined(separator: " ") }
            }
        }
    }

    func installCommand(keys: [PowerKey]) -> [String]? {
        guard let pw = getpwuid(getuid()) else { return nil }
        let user = String(cString: pw.pointee.pw_name)
        guard !user.isEmpty, user.utf8.allSatisfy({ isalnum(Int32($0)) != 0 && $0 < 128 || $0 == 46 || $0 == 95 || $0 == 45 }) else { return nil }
        let lines = Self.rules(user: user, keys: keys).map { "'\($0)'" }.joined(separator: " ")
        // sudo ignores file names containing a dot, so the temp file is inert until the rename.
        return admin("""
        /usr/bin/grep -Eq '^[#@]includedir[[:space:]]+/private/etc/sudoers\\.d' /private/etc/sudoers || exit 3
        umask 337
        t=$(/usr/bin/mktemp /private/etc/sudoers.d/.lidagent.XXXXXX) || exit 4
        /usr/bin/printf '%s\\n' \(lines) > "$t" && /usr/sbin/chown root:wheel "$t" && /bin/chmod 0440 "$t" \
        && /usr/sbin/visudo -c -f "$t" >/dev/null && /bin/mv -f "$t" \(Paths.sudoers) || { /bin/rm -f "$t"; exit 5; }
        """)
    }

    func uninstallCommand() -> [String] { admin("/bin/rm -f \(Paths.sudoers)") }
}

// shortcut: only the sudoers backend exists; add an SMAppService one here once a signing certificate is available to test it.
let backend: any PowerPrivilegeBackend = SudoersBackend()
