// Keep the button, status text and icon on the same service snapshot.
// A loaded job can be stopped even when it is waiting for a usable route.
struct ServiceMenuState {
    private(set) var status: NetworkStatus?
    private(set) var operation: ServiceOperation?
    private(set) var pendingShutdown: ServiceOperation?
    private(set) var shutdownFailed = false
    private(set) var exiting = false

    var monitoringVoice = false
    var cancellingMonitor = false
    var testing = false
    var cancellingTest = false
    var busy: Bool { operation != nil || monitoringVoice || testing }
    var transition: ServiceOperation? {
        if let pendingShutdown { return pendingShutdown }
        switch operation {
        case .test, .quickTest, .monitor: return nil
        default: return operation
        }
    }

    var permitsProbe: Bool { transition == nil && !exiting }
    var running: Bool {
        switch status {
        case .active, .waiting, .vpn, .incomplete: return true
        default: return false
        }
    }
    var waiting: Bool { status == .waiting || status == .vpn }
    var known: Bool { status != nil && status != .unknown && status != .unavailable }
    var wantsStop: Bool { running || shutdownFailed || operation != nil }
    var canStop: Bool {
        !exiting && pendingShutdown == nil && operation != .stop && operation != .quit
    }
    var icon: NetworkStatus? { permitsProbe ? status : nil }

    var description: String {
        switch transition {
        case .start: return "запуск…"
        case .restart: return "перезапуск…"
        case .stop: return "остановка…"
        case .quit: return "завершение работы…"
        default: break
        }
        let text: String
        switch status {
        case .active: text = "перехват активен"
        case .stopped: text = "движок остановлен"
        case .incomplete: text = "перехват не готов"
        case .waiting: text = "ожидание сети"
        case .vpn: text = "пауза, активен VPN или занят туннель"
        case .unknown: text = "проверка не удалась"
        case .unavailable: text = "служба управления недоступна"
        case nil: text = "проверка…"
        }
        return shutdownFailed ? "остановка не подтверждена · " + text : text
    }

    mutating func expire() { status = nil }

    mutating func receive(_ value: NetworkStatus) {
        if permitsProbe { status = value }
    }

    mutating func begin(_ command: ServiceOperation) {
        operation = command
        shutdownFailed = false
        if !permitsProbe { status = nil }
    }

    mutating func enqueueShutdown(_ command: ServiceOperation) {
        pendingShutdown = command
        status = nil
    }

    mutating func finish(success: Bool) -> ServiceOperation? {
        let next = pendingShutdown
        let finished = operation
        operation = nil
        pendingShutdown = nil
        shutdownFailed = !success && (finished == .stop || finished == .quit)
        exiting = success && finished == .quit
        // stop.sh returns success only after verifying teardown.
        status = success && finished == .stop ? .stopped : nil
        return next
    }
}
