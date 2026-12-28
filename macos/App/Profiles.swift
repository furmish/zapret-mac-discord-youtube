import AppKit

extension AppDelegate {
    func initializeUserData() throws {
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

    func loadStrategies() throws -> [Strategy] {
        let text = try String(contentsOf: payloadURL.appendingPathComponent("strategies.tsv"), encoding: .utf8)
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 1).map(String.init)
            return fields.count == 2 ? Strategy(id: fields[0], name: fields[1]) : nil
        }
    }

    func applyStrategyRanking() {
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

    func readState(from url: URL) -> String {
        guard let value = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func writeState(_ value: String, to url: URL) throws {
        try (value + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    @objc func selectStrategy(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        do {
            try writeState(id, to: dataRoot.appendingPathComponent("selected-strategy"))
            refreshMenu()
            applyIfRunning()
        } catch {
            showError(error.localizedDescription)
        }
    }

    @objc func editGamePorts(_ sender: NSMenuItem) {
        guard !service.busy && !service.testing, let proto = sender.representedObject as? String else { return }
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

    @objc func selectProfileMode(_ sender: NSMenuItem) {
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

    @objc func selectIPSet(_ sender: NSMenuItem) {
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

    @objc func openLists() {
        NSWorkspace.shared.open(dataRoot.appendingPathComponent("lists", isDirectory: true))
    }
}
