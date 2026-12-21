import Foundation

enum LoginAgent {
    static let label = "io.github.furmish.zapretmac.login"
    // Label installed by builds that used the previous reverse-DNS prefix.
    static let legacyLabel = "io.github.flowseal.zapretmac.login"
    static let executablePath = "/Library/ZapretMac/ZapretMac.app/Contents/MacOS/ZapretMac"

    static func hasInstalledApplication(fileManager: FileManager) -> Bool {
        guard fileManager.isExecutableFile(atPath: executablePath),
              let attributes = try? fileManager.attributesOfItem(atPath: executablePath),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let owner = attributes[.ownerAccountID] as? NSNumber else { return false }
        return owner.uint32Value == 0
    }

    static func install(in home: URL, fileManager: FileManager) throws {
        let directory = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let plist = directory.appendingPathComponent(label + ".plist")
        // A stale LaunchAgent from the old identifier would otherwise start a
        // second copy of the app at login alongside this one.
        let legacy = directory.appendingPathComponent(legacyLabel + ".plist")
        if fileManager.fileExists(atPath: legacy.path) {
            try? fileManager.removeItem(at: legacy)
        }
        if fileManager.fileExists(atPath: plist.path) { return }

        let settings: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executablePath],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: plist, options: .withoutOverwriting)
    }
}
