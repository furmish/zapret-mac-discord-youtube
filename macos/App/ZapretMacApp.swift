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
        if arguments == ["--voice-headers"] {
            VoiceHeaders.filter()
            return
        }
        if arguments.first == "--voice-summary" {
            let raw = FileHandle.standardInput.readDataToEndOfFile()
            print(VoiceReport.summary(String(decoding: raw, as: UTF8.self), marks: Array(arguments.dropFirst())), terminator: "")
            return
        }
        if arguments.first == "--service-control" {
            // Never fall through to the menu-bar app when launchd runs us as
            // root with a malformed user id (for example an unsubstituted
            // INSTALL_UID placeholder).
            guard arguments.count == 2, let uid = uid_t(arguments.last ?? ""), uid != 0 else { exit(1) }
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
    let fileManager = FileManager.default
    private let menu = NSMenu()
    private var statusItem: NSStatusItem!
    private let networkStatusItem = NSMenuItem(title: "Состояние — проверка…", action: nil, keyEquivalent: "")
    var statusConnection: NSXPCConnection?
    var menuOpen = false
    private var appearanceObservation: NSKeyValueObservation?
    var service = ServiceMenuState()
    var operationConnection: NSXPCConnection?
    var refreshingOnOpen = false
    var nextStatusCheck = Date.distantPast
    private var startStopItem = NSMenuItem()
    private var testItem = NSMenuItem()
    private var monitorItem = NSMenuItem()
    private var markItem = NSMenuItem()
    var voiceMarks = [String]()
    private var versionItem = NSMenuItem()
    private var strategyItems: [NSMenuItem] = []
    private var strategyMenu: NSMenu?
    private var profileModeItems: [NSMenuItem] = []
    private var ipsetItems: [NSMenuItem] = []
    var strategies: [Strategy] = []
    var timer: Timer?
    var updateTimer: Timer?
    private var quitItem = NSMenuItem()
    var checkingForUpdate = false
    var updating = false
    var availableRelease: GitHubRelease?
    let releaseAssetName = "ZapretMac-macOS-universal.zip"
    let releaseURL = URL(string: "https://api.github.com/repos/furmish/zapret-mac-discord-youtube/releases")!


    var dataRoot: URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ZapretMac", isDirectory: true)
    }

    var payloadURL: URL {
        Bundle.main.resourceURL!.appendingPathComponent("Payload", isDirectory: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try initializeUserData()
            strategies = try loadStrategies()
        } catch {
            // showError() dispatches asynchronously; terminate() would exit
            // before the alert had a chance to appear.
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "ZapretMac"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        // Restore the order left by the last complete strategy test.
        applyStrategyRanking()
        buildMenu()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshAfterWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        configureLoginAgentIfNeeded()
        refreshMenu()
        showPendingUpdateError()
        scheduleRefresh()
        checkForUpdate()
        updateTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            self?.checkForUpdate()
        }
    }

    private func configureLoginAgentIfNeeded() {
        let defaults = UserDefaults.standard
        let key = "didConfigureLoginAgent"
        guard !defaults.bool(forKey: key) else { return }
        guard LoginAgent.hasInstalledApplication(fileManager: fileManager) else { return }

        do {
            try LoginAgent.install(in: fileManager.homeDirectoryForCurrentUser, fileManager: fileManager)
            // Respect a user's later decision to remove or disable the agent.
            defaults.set(true, forKey: key)
        } catch {
            NSLog("ZapretMac login agent installation failed: %@", error.localizedDescription)
        }
    }

    private func scheduleRefresh() {
        timer?.invalidate()
        let interval: TimeInterval = menuOpen ? 1 : 5
        let refreshTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.menuOpen { self.refreshMenu() }
            else { self.checkNetworkStatus() }
        }
        // Keep progress visible while AppKit is tracking a menu.
        RunLoop.main.add(refreshTimer, forMode: .default)
        RunLoop.main.add(refreshTimer, forMode: .eventTracking)
        timer = refreshTimer
    }

    @objc private func refreshAfterWake() {
        invalidateProbe()
        service.expire()
        refreshMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        invalidateProbe()
        refreshingOnOpen = service.permitsProbe && !service.busy
        scheduleRefresh()
        refreshMenu()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        scheduleRefresh()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMenu()
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // A menu bar can use a different appearance from the application.
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance, options: [.initial]) { [weak self] _, _ in
            self?.updateStatusIcon()
        }
        // AppKit would otherwise override our isEnabled flags during tracking.
        menu.autoenablesItems = false
        networkStatusItem.isEnabled = false
        statusItem.menu = menu
        menu.delegate = self

        startStopItem = NSMenuItem(title: "Запустить", action: #selector(toggleService), keyEquivalent: "")
        startStopItem.target = self
        menu.addItem(networkStatusItem)
        menu.addItem(startStopItem)

        let strategyRoot = NSMenuItem(title: "Выбор стратегии", action: nil, keyEquivalent: "")
        let strategyMenu = NSMenu()
        self.strategyMenu = strategyMenu
        rebuildStrategyMenu()
        strategyRoot.submenu = strategyMenu
        menu.addItem(strategyRoot)

        for (title, key, values) in [
            ("YouTube WS", "youtube-ws", ["ws-disorder", "ws-disorder2", "ws-fake", "disabled"]),
            ("Game Filter", "game-filter", ["disabled", "tcp", "udp", "all"]),
            ("Прямой голос Discord", "voice-direct", ["disabled", "enabled"])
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
        monitorItem = NSMenuItem(title: "Диагностика голоса Discord…", action: #selector(monitorVoice), keyEquivalent: "")
        monitorItem.target = self
        menu.addItem(monitorItem)
        markItem = NSMenuItem(title: "Отметить проблему со звуком", action: #selector(markVoiceIssue), keyEquivalent: "")
        markItem.target = self
        menu.addItem(markItem)
        let openLists = NSMenuItem(title: "Открыть списки", action: #selector(openLists), keyEquivalent: "")
        openLists.target = self
        menu.addItem(openLists)
        menu.addItem(.separator())
        versionItem = NSMenuItem(title: versionTitle, action: #selector(installUpdate), keyEquivalent: "")
        versionItem.target = self
        menu.addItem(versionItem)
        menu.addItem(.separator())
        quitItem = NSMenuItem(title: "Выход", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        for item in menu.items { item.submenu?.autoenablesItems = false }
    }

    func refreshMenu() {
        guard statusItem != nil else { return }
        checkNetworkStatus()
        let editable = !service.busy && !updating && service.known && !refreshingOnOpen
        networkStatusItem.title = "Состояние — " + (refreshingOnOpen ? "проверка…" : service.description)
        statusItem.button?.toolTip = networkStatusItem.title
        updateStatusIcon()
        startStopItem.title = service.wantsStop || service.monitoringVoice ? "Остановить" : "Запустить"
        if !service.known && !service.wantsStop && !service.monitoringVoice {
            startStopItem.title = service.status == nil ? "Проверка…" : "Проверить состояние"
        }
        if service.transition == .stop || service.transition == .quit {
            startStopItem.title = "Остановка…"
        }
        for item in menu.items where item.submenu != nil { item.isEnabled = editable }
        let saved = readState(from: dataRoot.appendingPathComponent("selected-strategy"))
        let selectedStrategy = strategies.contains { $0.id == saved } ? saved : "general-simple-fake"
        for item in strategyItems {
            item.state = item.representedObject as? String == selectedStrategy ? .on : .off
            item.isEnabled = editable
        }
        for item in profileModeItems {
            guard let option = item.representedObject as? [String] else { continue }
            let value = readState(from: dataRoot.appendingPathComponent(option[0]))
            let valid = profileModeItems.contains { other in
                guard let pair = other.representedObject as? [String] else { return false }
                return pair[0] == option[0] && pair[1] == value
            }
            item.state = (valid ? value : option[2]) == option[1] ? .on : .off
            item.isEnabled = editable && !service.testing
        }
        let mode = readState(from: dataRoot.appendingPathComponent("ipset-mode"))
        let selectedIPSet = ["loaded", "any"].contains(mode) ? mode : "none"
        for item in ipsetItems {
            item.state = item.representedObject as? String == selectedIPSet ? .on : .off
            item.isEnabled = editable
        }
        startStopItem.isEnabled = !updating && service.canStop && !refreshingOnOpen &&
            (service.status != nil || service.wantsStop || service.monitoringVoice)
        quitItem.isEnabled = !updating && service.canStop
        if updating {
            versionItem.title = "Установка обновления…"
        } else if let release = availableRelease {
            versionItem.title = "Версия \(currentVersion) — обновить до \(displayVersion(release.tagName))"
        } else {
            versionItem.title = versionTitle
        }
        versionItem.isEnabled = availableRelease != nil && editable
        if service.testing {
            let progress = readState(from: dataRoot.appendingPathComponent("strategy-test-progress"))
            if service.cancellingTest {
                testItem.title = "Остановка теста…"
            } else {
                testItem.title = progress.isEmpty ? "Остановить тест" : "Остановить тест — \(progress)"
            }
        } else {
            testItem.title = "Тест стратегий"
        }
        testItem.isEnabled = service.testing ? !service.cancellingTest : editable && !service.waiting
        monitorItem.title = service.monitoringVoice
            ? (service.cancellingMonitor ? "Сохранение диагностики…" : "Остановить диагностику голоса")
            : "Диагностика голоса Discord…"
        monitorItem.isEnabled = service.monitoringVoice ? !service.cancellingMonitor : editable && !service.testing && !service.waiting
        markItem.isHidden = !service.monitoringVoice || service.cancellingMonitor
        markItem.title = "Отметить проблему со звуком" + (voiceMarks.isEmpty ? "" : " (\(voiceMarks.count))")

    }

    func rebuildStrategyMenu() {
        guard let strategyMenu else { return }
        strategyMenu.removeAllItems()
        strategyItems.removeAll()
        for strategy in strategies {
            let item = NSMenuItem(title: strategy.name, action: #selector(selectStrategy(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = strategy.id
            strategyMenu.addItem(item)
            strategyItems.append(item)
        }
    }

    // The test writes strategy-ranking.txt next to its report (best first).
    // Reorder the strategy menu to match, so after a test the best strategy
    // is the first offered one; unranked strategies stay at the end.
    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let icon = StatusIcon.image(for: service.icon, appearance: button.effectiveAppearance)
        if button.image !== icon { button.image = icon }
    }

    @objc private func toggleService() {
        guard !updating, service.canStop, !refreshingOnOpen else { return }
        if service.wantsStop || service.monitoringVoice {
            requestShutdown(.stop)
        } else if service.status == .stopped {
            runPrivileged(.start)
        } else {
            invalidateProbe()
            refreshMenu()
        }
    }

    func showError(_ message: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "ZapretMac"
            alert.informativeText = message
            alert.runModal()
        }
    }

    func showInformation(_ message: String) {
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
