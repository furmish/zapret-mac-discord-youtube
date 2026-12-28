import AppKit

extension AppDelegate {
    func checkNetworkStatus() {
        guard service.permitsProbe, statusConnection == nil, Date() >= nextStatusCheck else { return }
        nextStatusCheck = Date(timeIntervalSinceNow: menuOpen ? 1 : 3)
        let connection = ServiceControl.makeConnection()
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

    func invalidateProbe() {
        let previous = statusConnection
        statusConnection = nil
        previous?.invalidate()
        refreshingOnOpen = false
        nextStatusCheck = .distantPast
    }

    @objc func quitApp() {
        requestShutdown(.quit)
    }

    func requestShutdown(_ command: ServiceOperation) {
        guard !updating, service.canStop else { return }
        guard service.busy else {
            runPrivileged(command)
            return
        }
        // The helper serializes operations. Let the active command relinquish
        // the service before stopping it, without opening reports or alerts.
        service.enqueueShutdown(command)
        invalidateProbe()
        do {
            if service.testing {
                try writeState("stop", to: dataRoot.appendingPathComponent("strategy-test-cancel"))
                service.cancellingTest = true
            }
            if service.monitoringVoice && !service.cancellingMonitor {
                try writeState("stop", to: dataRoot.appendingPathComponent("voice-monitor-cancel"))
                service.cancellingMonitor = true
            }
        } catch {
            NSLog("Could not signal cancellation, waiting for operation to finish: %@", error.localizedDescription)
        }
        refreshMenu()
    }

    func runPrivileged(_ operation: ServiceOperation, completion: ((String?) -> Void)? = nil) {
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
                    if self.service.testing {
                        self.service.testing = false
                        self.service.cancellingTest = false
                        try? self.fileManager.removeItem(at: self.dataRoot.appendingPathComponent("strategy-test-cancel"))
                    }
                    if self.service.monitoringVoice {
                        self.service.monitoringVoice = false
                        self.service.cancellingMonitor = false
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
}
