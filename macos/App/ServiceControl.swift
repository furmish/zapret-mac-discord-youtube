import Foundation
import Security

@objc protocol ZapretServiceControl {
    func networkStatus(reply: @escaping (Int32) -> Void)
    func health(reply: @escaping (Bool) -> Void)
    func perform(_ operation: String, reply: @escaping (Int32, String) -> Void)
    func installUpdate(tag: String, appProcess: Int32, wasRunning: Bool,
                       reply: @escaping (Int32, String) -> Void)
}

enum NetworkStatus: Int32 {
    case stopped, incomplete, active, unknown, waiting, vpn, unavailable
}

enum ServiceOperation: String {
    case start, stop, restart, test, quickTest, monitor, quit

    var script: String {
        switch self {
        case .start: return "install.sh"
        case .stop, .quit: return "stop.sh"
        case .restart: return "restart.sh"
        case .test, .quickTest: return "test-strategies.sh"
        case .monitor: return "voice-monitor.sh"
        }
    }
}

final class ServiceControl: NSObject, NSXPCListenerDelegate {
    static let name = "io.github.furmish.zapretmac.control"
    private static let installedApp = "/Library/ZapretMac/ZapretMac.app"
    private static let installedPayload = installedApp + "/Contents/Resources/Payload"
    private static let operations = DispatchQueue(label: name)
    private let uid: uid_t
    private var exitOnDisconnect = false

    private init(uid: uid_t) { self.uid = uid }

    static func runDaemon(for uid: uid_t) {
        guard getuid() == 0, uid != 0, protectedPayload(installedPayload) else { exit(1) }
        let listener = NSXPCListener(machServiceName: name)
        let delegate = ServiceControl(uid: uid)
        listener.delegate = delegate
        listener.resume()
        withExtendedLifetime((listener, delegate)) { dispatchMain() }
    }

    static func checkInstalledService() {
        let connection = NSXPCConnection(machServiceName: name, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: ZapretServiceControl.self)
        connection.resume()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            FileHandle.standardError.write(Data(error.localizedDescription.utf8))
            exit(1)
        } as? ZapretServiceControl
        guard let proxy else { exit(1) }
        proxy.health { ready in exit(ready ? 0 : 1) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { exit(1) }
        withExtendedLifetime(connection) { dispatchMain() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == uid, uid == FileManager.default.attributesOfConsoleOwner,
              Self.clientMatchesInstalledApp(connection) else { return false }
        connection.exportedInterface = NSXPCInterface(with: ZapretServiceControl.self)
        let client = ServiceControl(uid: uid)
        connection.exportedObject = client
        connection.invalidationHandler = {
            Self.operations.async {
                if client.exitOnDisconnect { exit(0) }
            }
        }
        connection.resume()
        return true
    }

    // The UID check alone lets any process of the logged-in user drive the
    // privileged scripts. Require the peer to be the very binary launchd was
    // pointed at: a designated requirement would not work here because release
    // builds are ad-hoc signed with no Team ID, so compare code identities.
    private static func clientMatchesInstalledApp(_ connection: NSXPCConnection) -> Bool {
        let attributes = [kSecGuestAttributePid: NSNumber(value: connection.processIdentifier)]
        var peer: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &peer) == errSecSuccess,
              let peer,
              let expected = installedAppRequirement() else { return false }
        return SecCodeCheckValidity(peer, [], expected) == errSecSuccess
    }

    private static func installedAppRequirement() -> SecRequirement? {
        var installed: SecStaticCode?
        guard protectedPayload(installedApp),
              SecStaticCodeCreateWithPath(URL(fileURLWithPath: installedApp) as CFURL, [], &installed) == errSecSuccess,
              let installed,
              SecStaticCodeCheckValidity(installed, [], nil) == errSecSuccess else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(installed, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }
}

extension ServiceControl: ZapretServiceControl {
    func health(reply: @escaping (Bool) -> Void) {
        reply(uid == FileManager.default.attributesOfConsoleOwner)
    }

    func networkStatus(reply: @escaping (Int32) -> Void) {
        guard uid == FileManager.default.attributesOfConsoleOwner else {
            reply(NetworkStatus.unknown.rawValue)
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [Self.installedPayload + "/status.sh"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            switch process.terminationStatus {
            case 0: reply(NetworkStatus.active.rawValue)
            case 10: reply(NetworkStatus.stopped.rawValue)
            case 11: reply(NetworkStatus.incomplete.rawValue)
            case 12: reply(NetworkStatus.waiting.rawValue)
            case 13: reply(NetworkStatus.vpn.rawValue)
            default: reply(NetworkStatus.unknown.rawValue)
            }
        } catch { reply(NetworkStatus.unknown.rawValue) }
    }

    func perform(_ operation: String, reply: @escaping (Int32, String) -> Void) {
        guard let command = ServiceOperation(rawValue: operation) else {
            reply(1, "Неизвестная команда службы.")
            return
        }
        Self.operations.async {
            guard self.uid == FileManager.default.attributesOfConsoleOwner,
                  let account = getpwuid(self.uid), let home = account.pointee.pw_dir else {
                reply(1, "Активный пользователь изменился.")
                return
            }
            let dataRoot = String(cString: home) + "/Library/Application Support/ZapretMac"
            let payload = Self.installedPayload
            guard Self.protectedPayload(payload) else {
                reply(1, "Службе нужен защищённый каталог приложения, принадлежащий root.")
                return
            }
            // A package can replace the app while leaving the previous network
            // payload running. On restart, deploy the matching engine first.
            let runtime = "/Library/Application Support/ZapretMac"
            let needsDeployment = command == .restart &&
                (!FileManager.default.fileExists(atPath: runtime + "/status.sh") ||
                 !FileManager.default.fileExists(atPath: runtime + "/network.sh") ||
                 !FileManager.default.contentsEqual(atPath: payload + "/run.sh",
                                                    andPath: runtime + "/run.sh") ||
                 !FileManager.default.contentsEqual(atPath: payload + "/bin/network-watch",
                                                    andPath: runtime + "/bin/network-watch") ||
                 !FileManager.default.contentsEqual(atPath: payload + "/bin/utunws",
                                                    andPath: runtime + "/bin/utunws"))
            let script = needsDeployment ? ServiceOperation.start.script : command.script
            var arguments = [payload + "/" + script]
            let isTest = command == .test || command == .quickTest
            if command == .start || isTest || command == .monitor || needsDeployment { arguments += [payload, dataRoot] }
            if isTest { arguments += [String(self.uid), String(account.pointee.pw_gid), command == .quickTest ? "quick" : "full"] }
            if command == .monitor { arguments += [String(self.uid)] }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = arguments
            process.currentDirectoryURL = URL(fileURLWithPath: "/")
            process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            do {
                try process.run()
                let result = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if command == .quit && process.terminationStatus == 0 {
                    self.exitOnDisconnect = true
                }
                reply(process.terminationStatus, String(decoding: result, as: UTF8.self))
            } catch { reply(1, error.localizedDescription) }
        }
    }

    // Only the release tag crosses the boundary. The script downloads the
    // asset and checks the published digest itself, so a compromised client
    // cannot substitute its own archive.
    func installUpdate(tag: String, appProcess: Int32, wasRunning: Bool,
                       reply: @escaping (Int32, String) -> Void) {
        guard !tag.isEmpty, tag.count <= 64,
              tag.allSatisfy({ $0.isLetter || $0.isNumber || "._+-".contains($0) }) else {
            reply(1, "Недопустимое имя релиза.")
            return
        }
        Self.operations.async {
            guard self.uid == FileManager.default.attributesOfConsoleOwner,
                  let account = getpwuid(self.uid), let home = account.pointee.pw_dir else {
                reply(1, "Активный пользователь изменился.")
                return
            }
            let dataRoot = String(cString: home) + "/Library/Application Support/ZapretMac"
            let payload = Self.installedPayload
            guard Self.protectedPayload(payload) else {
                reply(1, "Службе нужен защищённый каталог приложения, принадлежащий root.")
                return
            }
            // Keep the app open while the service downloads and checks the archive.
            // A separate launchd job performs the swap after the client exits.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [payload + "/update-app.sh", tag,
                String(appProcess), wasRunning ? "1" : "0", dataRoot,
                String(self.uid), String(account.pointee.pw_gid)]
            process.currentDirectoryURL = URL(fileURLWithPath: "/")
            process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            do {
                try process.run()
                let result = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                reply(process.terminationStatus, String(decoding: result, as: UTF8.self))
            } catch { reply(1, error.localizedDescription) }
        }
    }

    static func protectedPayload(_ path: String) -> Bool {
        func protected(_ path: String) -> Bool {
            var info = stat()
            guard lstat(path, &info) == 0 else { return false }
            let type = info.st_mode & S_IFMT
            return info.st_uid == 0 && info.st_mode & 0o022 == 0 && (type == S_IFDIR || type == S_IFREG)
        }
        var parent = URL(fileURLWithPath: path)
        while parent.path != "/" {
            guard protected(parent.path) else { return false }
            parent.deleteLastPathComponent()
        }
        var failed = false
        guard let files = FileManager.default.enumerator(at: URL(fileURLWithPath: path),
                includingPropertiesForKeys: nil, errorHandler: { _, _ in failed = true; return false }) else { return false }
        for case let file as URL in files where !protected(file.path) { return false }
        return !failed
    }
}

private extension FileManager {
    var attributesOfConsoleOwner: uid_t? {
        (try? attributesOfItem(atPath: "/dev/console")[.ownerAccountID] as? NSNumber)?.uint32Value
    }
}

extension ServiceControl {
    static func makeConnection() -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: name, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: ZapretServiceControl.self)
        return connection
    }
}
