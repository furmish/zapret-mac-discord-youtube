import AppKit
import Foundation

struct Strategy {
    let id: String
    let name: String
}

struct GitHubRelease: Decodable {
    let tagName: String
    let assets: [GitHubReleaseAsset]
    // Drafts are only visible to authorised callers, but a pre-release can be
    // the newest entry returned by /releases. Do not offer either as an update.
    let prerelease: Bool?
    let draft: Bool?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
        case prerelease
        case draft
    }
}

struct GitHubReleaseAsset: Decodable {
    let name: String
    let downloadURL: URL
    // Optional so that one legacy asset without a digest does not make the
    // whole release list undecodable. A release is only offered when the asset
    // we need actually carries a digest; the privileged installer still
    // refuses to run without one.
    let digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case downloadURL = "browser_download_url"
        case digest
    }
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
    private let fileManager = FileManager.default
    private let menu = NSMenu()
    private var statusItem: NSStatusItem!
    private let networkStatusItem = NSMenuItem(title: "Состояние — проверка…", action: nil, keyEquivalent: "")
    private var statusConnection: NSXPCConnection?
    private var menuOpen = false
    private var appearanceObservation: NSKeyValueObservation?
    private var service = ServiceMenuState()
    private var operationConnection: NSXPCConnection?
    private var refreshingOnOpen = false
    private var nextStatusCheck = Date.distantPast
    private var startStopItem = NSMenuItem()
    private var testItem = NSMenuItem()
    private var monitorItem = NSMenuItem()
    private var markItem = NSMenuItem()
    private var voiceMarks = [String]()
    private var monitoringVoice = false
    private var cancellingMonitor = false
    private var versionItem = NSMenuItem()
    private var strategyItems: [NSMenuItem] = []
    private var strategyMenu: NSMenu?
    private var profileModeItems: [NSMenuItem] = []
    private var ipsetItems: [NSMenuItem] = []
    private var strategies: [Strategy] = []
    private var timer: Timer?
    private var updateTimer: Timer?
    private var busy: Bool { service.operation != nil || monitoringVoice || testing }
    private var quitItem = NSMenuItem()
    private var testing = false
    private var cancellingTest = false
    private var checkingForUpdate = false
    private var updating = false
    private var availableRelease: GitHubRelease?
    private let releaseAssetName = "ZapretMac-macOS-universal.zip"
    private let releaseURL = URL(string: "https://api.github.com/repos/furmish/zapret-mac-discord-youtube/releases")!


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
        refreshingOnOpen = service.permitsProbe && !busy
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

    private func refreshMenu() {
        guard statusItem != nil else { return }
        checkNetworkStatus()
        let editable = !busy && !updating && service.known && !refreshingOnOpen
        networkStatusItem.title = "Состояние — " + (refreshingOnOpen ? "проверка…" : service.description)
        statusItem.button?.toolTip = networkStatusItem.title
        updateStatusIcon()
        startStopItem.title = service.wantsStop || monitoringVoice ? "Остановить" : "Запустить"
        if !service.known && !service.wantsStop && !monitoringVoice {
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
            item.isEnabled = editable && !testing
        }
        let mode = readState(from: dataRoot.appendingPathComponent("ipset-mode"))
        let selectedIPSet = ["loaded", "any"].contains(mode) ? mode : "none"
        for item in ipsetItems {
            item.state = item.representedObject as? String == selectedIPSet ? .on : .off
            item.isEnabled = editable
        }
        startStopItem.isEnabled = !updating && service.canStop && !refreshingOnOpen &&
            (service.status != nil || service.wantsStop || monitoringVoice)
        quitItem.isEnabled = !updating && service.canStop
        if updating {
            versionItem.title = "Установка обновления…"
        } else if let release = availableRelease {
            versionItem.title = "Версия \(currentVersion) — обновить до \(displayVersion(release.tagName))"
        } else {
            versionItem.title = versionTitle
        }
        versionItem.isEnabled = availableRelease != nil && editable
        if testing {
            let progress = readState(from: dataRoot.appendingPathComponent("strategy-test-progress"))
            if cancellingTest {
                testItem.title = "Остановка теста…"
            } else {
                testItem.title = progress.isEmpty ? "Остановить тест" : "Остановить тест — \(progress)"
            }
        } else {
            testItem.title = "Тест стратегий"
        }
        testItem.isEnabled = testing ? !cancellingTest : editable && !service.waiting
        monitorItem.title = monitoringVoice
            ? (cancellingMonitor ? "Сохранение диагностики…" : "Остановить диагностику голоса")
            : "Диагностика голоса Discord…"
        monitorItem.isEnabled = monitoringVoice ? !cancellingMonitor : editable && !testing && !service.waiting
        markItem.isHidden = !monitoringVoice || cancellingMonitor
        markItem.title = "Отметить проблему со звуком" + (voiceMarks.isEmpty ? "" : " (\(voiceMarks.count))")

    }

    private func rebuildStrategyMenu() {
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
    private func applyStrategyRanking() {
        let url = dataRoot.appendingPathComponent("strategy-ranking.txt")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var ranked: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let id = line.split(separator: "\t", maxSplits: 1).first.map(String.init) ?? ""
            if !id.isEmpty, !ranked.contains(id) { ranked.append(id) }
        }
        if let defaults = try? loadStrategies() { strategies = defaults }
        let original = Dictionary(uniqueKeysWithValues: strategies.enumerated().map { ($0.element.id, $0.offset) })
        strategies.sort { lhs, rhs in
            let left = ranked.firstIndex(of: lhs.id)
            let right = ranked.firstIndex(of: rhs.id)
            if let left, let right { return left < right }
            if left != nil { return true }
            if right != nil { return false }
            return (original[lhs.id] ?? 0) < (original[rhs.id] ?? 0)
        }
        rebuildStrategyMenu()
        refreshMenu()
    }

    private func checkNetworkStatus() {
        guard service.permitsProbe, statusConnection == nil, Date() >= nextStatusCheck else { return }
        nextStatusCheck = Date(timeIntervalSinceNow: menuOpen ? 1 : 3)
        let connection = NSXPCConnection(machServiceName: ServiceControl.name, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: ZapretServiceControl.self)
        statusConnection = connection

        let finish: (NetworkStatus) -> Void = { [weak self, weak connection] result in
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                guard let self, let connection, self.statusConnection === connection else { return }
                self.statusConnection = nil
                connection.invalidate()
                self.refreshingOnOpen = false
                self.service.receive(result)
                self.nextStatusCheck = Date(timeIntervalSinceNow: self.menuOpen ? 0.8 : 3)
                self.refreshMenu()
            }
        }

        connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in finish(.unavailable) })
                as? ZapretServiceControl else {
            finish(.unavailable)
            return
        }
        proxy.networkStatus { finish(NetworkStatus(rawValue: $0) ?? .unknown) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 4) { finish(.unknown) }
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let icon = StatusIcon.image(for: service.icon, appearance: button.effectiveAppearance)
        if button.image !== icon { button.image = icon }
    }

    private func invalidateProbe() {
        let previous = statusConnection
        statusConnection = nil
        previous?.invalidate()
        refreshingOnOpen = false
        nextStatusCheck = .distantPast
    }

    private func readState(from url: URL) -> String {
        guard let value = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func writeState(_ value: String, to url: URL) throws {
        try (value + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    @objc private func toggleService() {
        guard !updating, service.canStop, !refreshingOnOpen else { return }
        if service.wantsStop || monitoringVoice {
            requestShutdown(.stop)
        } else if service.status == .stopped {
            runPrivileged(.start)
        } else {
            invalidateProbe()
            refreshMenu()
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
            let ipsetFile = dataRoot.appendingPathComponent("ipset-mode")
            if option[0] == "game-filter", option[1] != "disabled",
               readState(from: ipsetFile) == "none" {
                // Game Filter uses the active IPSet. Changing the global
                // setting also affects other profiles, so ask the user.
                let alert = NSAlert()
                alert.messageText = "Выберите IPSet для Game Filter"
                alert.informativeText = "При IPSet None Game Filter не обрабатывает трафик. Включение IPSet Loaded также изменит обработку трафика других профилей."
                alert.addButton(withTitle: "Включить Loaded")
                alert.addButton(withTitle: "Отмена")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                try writeState("loaded", to: ipsetFile)
            }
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
        if service.running {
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

    private func displayVersion(_ version: String) -> String {
        version.first == "v" || version.first == "V" ? String(version.dropFirst()) : version
    }

    // A tag may carry a suffix such as v2.0.1-beta while the bundle only ever
    // holds the numeric part, so compare against that.
    private func bundledVersion(_ releaseVersion: String) -> String {
        let shown = displayVersion(releaseVersion)
        return shown.split(separator: "-", maxSplits: 1).first.map(String.init) ?? shown
    }

    private func isNewer(_ candidate: String, than installed: String) -> Bool {
        bundledVersion(candidate).compare(displayVersion(installed),
            options: [.numeric, .caseInsensitive]) == .orderedDescending
    }

    private func checkForUpdate() {
        if checkingForUpdate || updating || busy || service.exiting { return }
        checkingForUpdate = true
        let url = URL(string: releaseURL.absoluteString + "?per_page=1")!
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("zapret-mac", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let self else { return }
            var release: GitHubRelease?
            var completed = false
            if let response = response as? HTTPURLResponse, response.statusCode == 200,
               let data, let decoded = try? JSONDecoder().decode([GitHubRelease].self, from: data),
               let latest = decoded.first {
                completed = true
                if latest.draft != true, latest.prerelease != true,
                   latest.assets.contains(where: { $0.name == self.releaseAssetName && $0.digest?.isEmpty == false }),
                   self.isNewer(latest.tagName, than: self.currentVersion) {
                    release = latest
                }
            }
            DispatchQueue.main.async {
                self.checkingForUpdate = false
                if completed { self.availableRelease = release }
                self.refreshMenu()
            }
        }.resume()
    }

    // Hands the release tag to the service and lets it do the downloading:
    // see update-app.sh for why the privileged side refuses to trust an
    // archive or a digest chosen by this process.
    @objc private func installUpdate() {
        guard !updating, !busy, !testing, let release = availableRelease else { return }
        updating = true
        refreshMenu()
        let wasRunning = service.running
        let connection = NSXPCConnection(machServiceName: ServiceControl.name, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: ZapretServiceControl.self)
        connection.resume()
        let failed: (String) -> Void = { [weak self] message in
            connection.invalidate()
            DispatchQueue.main.async {
                self?.updating = false
                self?.refreshMenu()
                self?.showError(message)
            }
        }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
            failed("Служба недоступна.\n" + error.localizedDescription)
        }) as? ZapretServiceControl else {
            failed("Служба недоступна.")
            return
        }
        proxy.installUpdate(tag: release.tagName,
                            appProcess: ProcessInfo.processInfo.processIdentifier,
                            wasRunning: wasRunning) { status, output in
            connection.invalidate()
            if status == 0 {
                // update-app.sh waits for this process to exit before it
                // replaces the bundle, then reopens the new copy.
                DispatchQueue.main.async { NSApp.terminate(nil) }
            } else {
                failed(output.isEmpty ? "Не удалось установить обновление." : output)
            }
        }
    }

    private func showPendingUpdateError() {
        let file = dataRoot.appendingPathComponent("update-error")
        guard let message = try? String(contentsOf: file, encoding: .utf8), !message.isEmpty else { return }
        try? fileManager.removeItem(at: file)
        showError(message)
    }

    @objc private func markVoiceIssue() {
        guard monitoringVoice && !cancellingMonitor else { return }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss.SSS"
        voiceMarks.append(clock.string(from: Date()))
        refreshMenu()
    }

    @objc private func monitorVoice() {
        let report = dataRoot.appendingPathComponent("voice-monitor.txt")
        let cancel = dataRoot.appendingPathComponent("voice-monitor-cancel")
        if monitoringVoice {
            do {
                try Data().write(to: cancel, options: .atomic)
                cancellingMonitor = true
                refreshMenu()
            } catch { showError(error.localizedDescription) }
            return
        }
        guard !busy && !testing && !updating else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Диагностика голоса Discord"
        alert.informativeText = "Во время звонка нажмите «Отметить проблему со звуком», когда пропадёт голос. В отчёте будет разбор трёх секунд до и после каждой метки.\n\nДо двух минут собираются адреса, порты, размеры, время, номера RTP-пакетов и состояние службы. Звук и содержимое пакетов не сохраняются. Остановить диагностику можно в меню."
        alert.addButton(withTitle: "Начать")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        try? fileManager.removeItem(at: report)
        try? fileManager.removeItem(at: cancel)
        voiceMarks.removeAll()
        monitoringVoice = true
        cancellingMonitor = false
        runPrivileged(.monitor) { [weak self] failure in
            guard let self else { return }
            self.monitoringVoice = failure == nil
            self.cancellingMonitor = failure == nil
            try? self.fileManager.removeItem(at: cancel)
            self.refreshMenu()
            guard failure == nil else { return }
            let marks = self.voiceMarks
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let raw = try String(contentsOf: report, encoding: .utf8)
                    let summary = VoiceReport.summary(raw, marks: marks)
                    let full = summary + "\nПОДРОБНОСТИ\n" + raw
                    try full.write(to: report, atomically: true, encoding: .utf8)
                    DispatchQueue.main.async { self.finishVoiceReport(report, error: nil) }
                } catch {
                    DispatchQueue.main.async { self.finishVoiceReport(report, error: error) }
                }
            }
        }
    }

    private func finishVoiceReport(_ report: URL, error: Error?) {
        monitoringVoice = false
        cancellingMonitor = false
        if let pending = service.pendingShutdown {
            _ = service.finish(success: true)
            runPrivileged(pending)
            return
        }
        refreshMenu()
        if let error { showError("Не удалось сохранить сводку. " + error.localizedDescription) }
        if fileManager.fileExists(atPath: report.path) { NSWorkspace.shared.open(report) }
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
        alert.informativeText = "Быстрый поиск начинает с прошлых лидеров и останавливается, когда все домены доступны по HTTPS и пройдена проверка голоса. Полный тест проверяет все стратегии и обновляет рейтинг. Во время проверки соединения могут прерываться."
        alert.addButton(withTitle: "Быстрый поиск")
        alert.addButton(withTitle: "Полный тест")
        alert.addButton(withTitle: "Отмена").keyEquivalent = "\u{1b}"
        let mode: ServiceOperation
        switch alert.runModal() {
        case .alertFirstButtonReturn: mode = .quickTest
        case .alertSecondButtonReturn: mode = .test
        default: return
        }
        try? fileManager.removeItem(at: report)
        try? fileManager.removeItem(at: cancel)
        testing = true
        cancellingTest = false
        runPrivileged(mode) { [weak self] failure in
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
            if mode == .test { self.applyStrategyRanking() }
            NSWorkspace.shared.open(report)
            self.showInformation(best)
        }
    }

    @objc private func quitApp() {
        requestShutdown(.quit)
    }

    private func requestShutdown(_ command: ServiceOperation) {
        guard !updating, service.canStop else { return }
        guard busy else {
            runPrivileged(command)
            return
        }
        // The helper serializes operations. Let the active command relinquish
        // the service before stopping it, without opening reports or alerts.
        service.enqueueShutdown(command)
        invalidateProbe()
        do {
            if testing {
                try writeState("stop", to: dataRoot.appendingPathComponent("strategy-test-cancel"))
                cancellingTest = true
            }
            if monitoringVoice && !cancellingMonitor {
                try writeState("stop", to: dataRoot.appendingPathComponent("voice-monitor-cancel"))
                cancellingMonitor = true
            }
        } catch {
            NSLog("Could not signal cancellation, waiting for operation to finish: %@", error.localizedDescription)
        }
        refreshMenu()
    }

    private func runPrivileged(_ operation: ServiceOperation, completion: ((String?) -> Void)? = nil) {
        guard service.operation == nil, !service.exiting else { return }
        invalidateProbe()
        service.begin(operation)
        refreshMenu()
        let connection = NSXPCConnection(machServiceName: ServiceControl.name, options: .privileged)
        operationConnection = connection
        connection.remoteObjectInterface = NSXPCInterface(with: ZapretServiceControl.self)
        let finish: (String?) -> Void = { [weak self, weak connection] failure in
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                guard let self, let connection, self.operationConnection === connection else { return }
                self.operationConnection = nil
                connection.invalidate()
                self.invalidateProbe()
                let next = self.service.finish(success: failure == nil)
                if self.service.exiting {
                    // A status probe here would immediately relaunch the helper.
                    self.timer?.invalidate()
                    self.updateTimer?.invalidate()
                    NSApp.terminate(nil)
                    return
                }
                if let next {
                    if self.testing {
                        self.testing = false
                        self.cancellingTest = false
                        try? self.fileManager.removeItem(at: self.dataRoot.appendingPathComponent("strategy-test-cancel"))
                    }
                    if self.monitoringVoice {
                        self.monitoringVoice = false
                        self.cancellingMonitor = false
                        try? self.fileManager.removeItem(at: self.dataRoot.appendingPathComponent("voice-monitor-cancel"))
                    }
                    self.runPrivileged(next)
                    return
                }
                self.refreshMenu()
                if let failure {
                    if operation == .stop || operation == .quit {
                        NSLog("ZapretMac shutdown failed: %@", failure)
                    } else {
                        self.showError(failure)
                    }
                }
                completion?(failure)
            }
        }
        connection.resume()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            finish("Служба недоступна. Проверьте, что ZapretMac установлен через пакет .pkg.\n" + error.localizedDescription)
        } as? ZapretServiceControl
        guard let proxy else { finish("Служба недоступна."); return }
        proxy.perform(operation.rawValue) { status, output in
            finish(status == 0 ? nil : (output.isEmpty ? "Операция завершилась с ошибкой." : output))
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
