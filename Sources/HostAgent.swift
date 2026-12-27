/// The agent whose hooks start and stop Lid Agent. Its name is written once; paths, commands and text derive from it.
enum HostAgent {
    static let name = "Claude"
    static let id = name.lowercased()
    static let product = name + " Code"
    static let settingsDir = Paths.home + "/." + id
    static let desktopVersions = Paths.home + "/Library/Application Support/\(name)/\(id)-code"
    static let cliVersions = Paths.home + "/.local/share/\(id)/versions"
}
