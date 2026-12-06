import AppKit
import Foundation

struct Strategy {
    let id: String
    let name: String
}

@main
struct ZapretMacMain {
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.first == "--service-control", arguments.count == 2,
           let uid = uid_t(arguments.last ?? "") {
            ServiceControl.runDaemon(for: uid)
            return
        }
        if arguments == ["--check-service"] {
            ServiceControl.checkInstalledService()
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let fileManager = FileManager.default
    private let menu = NSMenu()
    private var statusItem: NSStatusItem!
    private var startStopItem = NSMenuItem()
    private var testItem = NSMenuItem()
    private var versionItem = NSMenuItem()
    private var strategyItems: [NSMenuItem] = []
    private var profileModeItems: [NSMenuItem] = []
    private var ipsetItems: [NSMenuItem] = []
    private var strategies: [Strategy] = []
    private var timer: Timer?
    private var busy = false
    private var testing = false
    private var cancellingTest = false


    private var dataRoot: URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ZapretMac", isDirectory: true)
    }

    private var payloadURL: URL {
        Bundle.main.resourceURL!.appendingPathComponent("Payload", isDirectory: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try initializeUserData()
            strategies = try loadStrategies()
        } catch {
            showError(error.localizedDescription)
            NSApp.terminate(nil)
            return
        }
        buildMenu()
        refreshMenu()
        showPendingUpdateError()
        let refreshTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshMenu()
        }
        // AppKit tracks an open status menu in a separate run loop mode.
        RunLoop.main.add(refreshTimer, forMode: .default)
        RunLoop.main.add(refreshTimer, forMode: .eventTracking)
        timer = refreshTimer
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMenu()
    }

    private func initializeUserData() throws {
        let lists = dataRoot.appendingPathComponent("lists", isDirectory: true)
        try fileManager.createDirectory(at: lists, withIntermediateDirectories: true)
        let defaults = payloadURL.appendingPathComponent("default-lists", isDirectory: true)
        for name in try fileManager.contentsOfDirectory(atPath: defaults.path) {
            let target = lists.appendingPathComponent(name)
            let previous = payloadURL.appendingPathComponent("previous-lists").appendingPathComponent(name)
            if let stock = try? Data(contentsOf: previous), (try? Data(contentsOf: target)) == stock {
                try Data(contentsOf: defaults.appendingPathComponent(name)).write(to: target, options: .atomic)
            } else if !fileManager.fileExists(atPath: target.path) {
                try fileManager.copyItem(at: defaults.appendingPathComponent(name), to: target)
            }
        }
        let strategyFile = dataRoot.appendingPathComponent("selected-strategy")
        if !fileManager.fileExists(atPath: strategyFile.path) {
            try writeState("general-simple-fake", to: strategyFile)
        }
        let ipsetFile = dataRoot.appendingPathComponent("ipset-mode")
        if !fileManager.fileExists(atPath: ipsetFile.path) {
            try writeState("none", to: ipsetFile)
        }
    }

    private func loadStrategies() throws -> [Strategy] {
        let text = try String(contentsOf: payloadURL.appendingPathComponent("strategies.tsv"), encoding: .utf8)
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 1).map(String.init)
            return fields.count == 2 ? Strategy(id: fields[0], name: fields[1]) : nil
        }
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.menu = menu
        menu.delegate = self

        startStopItem = NSMenuItem(title: "Запустить", action: #selector(toggleService), keyEquivalent: "")
        startStopItem.target = self
        menu.addItem(startStopItem)

        let strategyRoot = NSMenuItem(title: "Выбор стратегии", action: nil, keyEquivalent: "")
        let strategyMenu = NSMenu()
        for strategy in strategies {
            let item = NSMenuItem(title: strategy.name, action: #selector(selectStrategy(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = strategy.id
            strategyMenu.addItem(item)
            strategyItems.append(item)
        }
        strategyRoot.submenu = strategyMenu
        menu.addItem(strategyRoot)

        for (title, key, values) in [
            ("YouTube WS", "youtube-ws", ["ws-disorder", "ws-disorder2", "ws-fake", "disabled"]),
            ("Game Filter", "game-filter", ["disabled", "tcp", "udp", "all"])
        ] {
            let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let choices = NSMenu()
            for value in values {
                let item = NSMenuItem(title: value, action: #selector(selectProfileMode(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = [key, value, values[0]]
                profileModeItems.append(item)
                choices.addItem(item)
            }
            if key == "game-filter" {
                choices.addItem(.separator())
                for proto in ["tcp", "udp"] {
                    let item = NSMenuItem(title: "Порты " + proto.uppercased() + "…", action: #selector(editGamePorts(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = proto
                    choices.addItem(item)
                }
            }
            root.submenu = choices
            menu.addItem(root)
        }

        let ipsetRoot = NSMenuItem(title: "Переключить IPSet", action: nil, keyEquivalent: "")
        let ipsetMenu = NSMenu()
        for mode in ["none", "loaded", "any"] {
            let item = NSMenuItem(title: mode, action: #selector(selectIPSet(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode
            ipsetMenu.addItem(item)
            ipsetItems.append(item)
        }
        ipsetRoot.submenu = ipsetMenu
        menu.addItem(ipsetRoot)

        menu.addItem(.separator())
        testItem = NSMenuItem(title: "Тест стратегий", action: #selector(testStrategies), keyEquivalent: "")
        testItem.target = self
        menu.addItem(testItem)
        let openLists = NSMenuItem(title: "Открыть списки", action: #selector(openLists), keyEquivalent: "")
        openLists.target = self
        menu.addItem(openLists)
        menu.addItem(.separator())
        versionItem = NSMenuItem(title: versionTitle, action: nil, keyEquivalent: "")
        versionItem.target = self
        menu.addItem(versionItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Выход", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func refreshMenu() {
        guard statusItem != nil else { return }
        let running = isRunning()
        startStopItem.title = running ? "Остановить" : "Запустить"
        statusItem.button?.image = statusIcon(running: running)
        statusItem.button?.toolTip = running ? "ZapretMac запущен" : "ZapretMac остановлен"
        let selectedStrategy = readState(from: dataRoot.appendingPathComponent("selected-strategy"))
        for item in strategyItems {
            item.state = item.representedObject as? String == selectedStrategy ? .on : .off
            item.isEnabled = !busy
        }
        for item in profileModeItems {
            guard let option = item.representedObject as? [String] else { continue }
            let value = readState(from: dataRoot.appendingPathComponent(option[0]))
            item.state = (value.isEmpty ? option[2] : value) == option[1] ? .on : .off
            item.isEnabled = !busy && !testing
        }
        let selectedIPSet = readState(from: dataRoot.appendingPathComponent("ipset-mode"))
        for item in ipsetItems {
            item.state = item.representedObject as? String == selectedIPSet ? .on : .off
            item.isEnabled = !busy
        }
        startStopItem.isEnabled = !busy
        if testing {
            let progress = readState(from: dataRoot.appendingPathComponent("strategy-test-progress"))
            if cancellingTest {
                testItem.title = "Остановка теста…"
            } else {
                testItem.title = progress.isEmpty ? "Остановить" : "Остановить — \(progress)"
            }
        } else {
            testItem.title = "Тест стратегий"
        }
        testItem.isEnabled = testing ? !cancellingTest : !busy

    }

    private func statusIcon(running: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18))
        image.lockFocus()
        NSColor.black.setStroke()
        let z = NSBezierPath()
        z.lineWidth = 2
        z.lineCapStyle = .round
        z.lineJoinStyle = .round
        z.move(to: NSPoint(x: 4, y: 14))
        z.line(to: NSPoint(x: 14, y: 14))
        z.line(to: NSPoint(x: 4, y: 4))
        z.line(to: NSPoint(x: 14, y: 4))
        z.stroke()
        if !running {
            let slash = NSBezierPath()
            slash.lineWidth = 2.4
            slash.lineCapStyle = .round
            slash.move(to: NSPoint(x: 3, y: 15))
            slash.line(to: NSPoint(x: 15, y: 3))
            slash.stroke()
        }
        image.unlockFocus()
        image.isTemplate = true
        return image
    }

    private func isRunning() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "utunws"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func readState(from url: URL) -> String {
        guard let value = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func writeState(_ value: String, to url: URL) throws {
        try (value + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    @objc private func toggleService() {
        if isRunning() {
            runPrivileged(.stop)
        } else {
            runPrivileged(.start)
        }
    }

    @objc private func selectStrategy(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        do {
            try writeState(id, to: dataRoot.appendingPathComponent("selected-strategy"))
            refreshMenu()
            applyIfRunning()
        } catch {
            showError(error.localizedDescription)
        }
    }

    @objc private func editGamePorts(_ sender: NSMenuItem) {
        guard !busy && !testing, let proto = sender.representedObject as? String else { return }
        let url = dataRoot.appendingPathComponent("game-ports-" + proto)
        let saved = readState(from: url)
        let alert = NSAlert()
        alert.messageText = "Порты " + proto.uppercased()
        alert.informativeText = "Введите порты или диапазоны через запятую, например 3000,5000-5100."
        let field = NSTextField(string: saved.isEmpty ? "1024-65535" : saved)
        field.frame.size = NSSize(width: 320, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Сохранить")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = field.stringValue.replacingOccurrences(of: " ", with: "")
        let ranges = value.components(separatedBy: ",")
        guard value.utf8.count <= 1024, ranges.allSatisfy({ item in
            let parts = item.components(separatedBy: "-")
            guard parts.count <= 2, parts.allSatisfy({ part in
                part.range(of: #"^[1-9][0-9]{0,4}$"#, options: .regularExpression) != nil
            }), let lo = Int(parts[0]), let hi = Int(parts.last ?? "") else { return false }
            return lo <= hi && hi <= 65535
        }) else { showError("Допустимы порты от 1 до 65535 и возрастающие диапазоны."); return }
        do {
            try writeState(value, to: url)
            applyIfRunning()
        } catch { showError(error.localizedDescription) }
    }

    @objc private func selectProfileMode(_ sender: NSMenuItem) {
        guard let option = sender.representedObject as? [String] else { return }
        do {
            try writeState(option[1], to: dataRoot.appendingPathComponent(option[0]))
            refreshMenu()
            applyIfRunning()
        } catch { showError(error.localizedDescription) }
    }

    @objc private func selectIPSet(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        do {
            try writeState(mode, to: dataRoot.appendingPathComponent("ipset-mode"))
            refreshMenu()
            applyIfRunning()
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func applyIfRunning() {
        if isRunning() {
            runPrivileged(.restart)
        }
    }

    @objc private func openLists() {
        NSWorkspace.shared.open(dataRoot.appendingPathComponent("lists", isDirectory: true))
    }

    private var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    private var versionTitle: String {
        "Версия \(currentVersion)"
    }

    private func showPendingUpdateError() {
        let file = dataRoot.appendingPathComponent("update-error")
        guard let message = try? String(contentsOf: file, encoding: .utf8), !message.isEmpty else { return }
        try? fileManager.removeItem(at: file)
        showError(message)
    }

    @objc private func testStrategies() {
        let report = dataRoot.appendingPathComponent("strategy-test.txt")
        let cancel = dataRoot.appendingPathComponent("strategy-test-cancel")
        if testing {
            do {
                try Data().write(to: cancel, options: .atomic)
                cancellingTest = true
                refreshMenu()
            } catch {
                showError(error.localizedDescription)
            }
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Тест стратегий"
        alert.informativeText = "Проверка будет выполняться в фоне, повторное нажатие остановит тест."
        alert.addButton(withTitle: "Запустить")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        try? fileManager.removeItem(at: report)
        try? fileManager.removeItem(at: cancel)
        testing = true
        cancellingTest = false
        runPrivileged(.test) { [weak self] failure in
            guard let self else { return }
            let wasCancelled = self.cancellingTest
            self.testing = false
            self.cancellingTest = false
            try? self.fileManager.removeItem(at: cancel)
            self.refreshMenu()
            guard failure == nil else { return }
            if wasCancelled {
                if FileManager.default.fileExists(atPath: report.path) {
                    NSWorkspace.shared.open(report)
                }
                self.showInformation("Тест остановлен. Частичные результаты сохранены.")
                return
            }
            guard let text = try? String(contentsOf: report, encoding: .utf8) else {
                self.showError("Отчёт тестирования не найден")
                return
            }
            let best = text.split(whereSeparator: \.isNewline)
                .first { $0.hasPrefix("Лучшая:") }
                .map(String.init) ?? "Тест завершён"
            NSWorkspace.shared.open(report)
            self.showInformation(best)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func runPrivileged(_ operation: ServiceOperation, completion: ((String?) -> Void)? = nil) {
        if busy { return }
        busy = true
        refreshMenu()
        let finish: (String?) -> Void = { [weak self] failure in
            guard let self, self.busy else { return }
            self.busy = false
            self.refreshMenu()
            if let failure { self.showError(failure) }
            completion?(failure)
        }
        let connection = NSXPCConnection(machServiceName: ServiceControl.name, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: ZapretServiceControl.self)
        connection.resume()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            connection.invalidate()
            DispatchQueue.main.async { finish("Служба недоступна. Проверьте установку через Install ZapretMac.command.\n" + error.localizedDescription) }
        } as? ZapretServiceControl
        guard let proxy else { connection.invalidate(); finish("Служба недоступна."); return }
        proxy.perform(operation.rawValue) { status, output in
            connection.invalidate()
            DispatchQueue.main.async { finish(status == 0 ? nil : (output.isEmpty ? "Операция завершилась с ошибкой." : output)) }
        }
    }

    private func showError(_ message: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "ZapretMac"
            alert.informativeText = message
            alert.runModal()
        }
    }

    private func showInformation(_ message: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "ZapretMac"
            alert.informativeText = message
            alert.runModal()
        }
    }
}
