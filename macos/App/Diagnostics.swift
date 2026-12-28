import AppKit

extension AppDelegate {
    @objc func markVoiceIssue() {
        guard service.monitoringVoice && !service.cancellingMonitor else { return }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss.SSS"
        voiceMarks.append(clock.string(from: Date()))
        refreshMenu()
    }

    @objc func monitorVoice() {
        let report = dataRoot.appendingPathComponent("voice-monitor.txt")
        let cancel = dataRoot.appendingPathComponent("voice-monitor-cancel")
        if service.monitoringVoice {
            do {
                try Data().write(to: cancel, options: .atomic)
                service.cancellingMonitor = true
                refreshMenu()
            } catch { showError(error.localizedDescription) }
            return
        }
        guard !service.busy && !service.testing && !updating else { return }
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
        service.monitoringVoice = true
        service.cancellingMonitor = false
        runPrivileged(.monitor) { [weak self] failure in
            guard let self else { return }
            self.service.monitoringVoice = failure == nil
            self.service.cancellingMonitor = failure == nil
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
        service.monitoringVoice = false
        service.cancellingMonitor = false
        if let pending = service.pendingShutdown {
            _ = service.finish(success: true)
            runPrivileged(pending)
            return
        }
        refreshMenu()
        if let error { showError("Не удалось сохранить сводку. " + error.localizedDescription) }
        if fileManager.fileExists(atPath: report.path) { NSWorkspace.shared.open(report) }
    }

    @objc func testStrategies() {
        let report = dataRoot.appendingPathComponent("strategy-test.txt")
        let cancel = dataRoot.appendingPathComponent("strategy-test-cancel")
        if service.testing {
            do {
                try Data().write(to: cancel, options: .atomic)
                service.cancellingTest = true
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
        service.testing = true
        service.cancellingTest = false
        runPrivileged(mode) { [weak self] failure in
            guard let self else { return }
            let wasCancelled = self.service.cancellingTest
            self.service.testing = false
            self.service.cancellingTest = false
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
}
