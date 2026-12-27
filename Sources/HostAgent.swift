import Foundation

enum HostAgent {
    static let name = "Claude"
    static let id = name.lowercased()
    static let product = name + " Code"
    static let settingsDir = Paths.home + "/." + id

    // older versions warn about events they don't know
    static var knowsInterrupt: Bool {
        let copies = ["/Library/Application Support/\(name)/\(id)-code", "/.local/share/\(id)/versions"].compactMap { dir in
            (try? FileManager.default.contentsOfDirectory(atPath: Paths.home + dir))?.filter { $0.first?.isNumber == true }
                .max { $0.compare($1, options: .numeric) == .orderedAscending }
        }
        return !copies.isEmpty && copies.allSatisfy { $0.compare("2.1.335", options: .numeric) != .orderedAscending }
    }
}
