import Foundation

@main
struct MenuStateTests {
    static func main() {
        var menu = ServiceMenuState()
        precondition(!menu.known && !menu.running)
        for state in [NetworkStatus.stopped, .incomplete, .active, .vpn, .waiting, .unknown, .unavailable] {
            menu.receive(state)
            precondition(menu.wantsStop == [.incomplete, .active, .vpn, .waiting].contains(state))
            precondition(menu.waiting == [.vpn, .waiting].contains(state))
            precondition(menu.known == ![.unknown, .unavailable].contains(state))
            precondition((menu.icon == .active) == (state == .active))
        }
        menu.receive(.active)
        menu.expire()
        precondition(menu.icon == nil && !menu.known)
        for op in [ServiceOperation.start, .restart, .stop, .quit] {
            menu.receive(.active)
            menu.begin(op)
            precondition(!menu.permitsProbe && menu.icon == nil)
            menu.receive(.active)
            precondition(menu.status == nil)
            precondition(menu.finish(success: false) == nil)
            precondition(!menu.exiting && menu.permitsProbe)
            precondition(menu.shutdownFailed == (op == .stop || op == .quit))
        }
        for previous in [ServiceOperation.start, .restart, .test, .quickTest, .monitor] {
            for next in [ServiceOperation.stop, .quit] {
                for success in [true, false] {
                    var state = ServiceMenuState()
                    state.begin(previous)
                    precondition(state.canStop && state.wantsStop)
                    state.enqueueShutdown(next)
                    precondition(!state.canStop && !state.permitsProbe)
                    state.receive(.active)
                    precondition(state.icon == nil && state.transition == next)
                    precondition(state.finish(success: success) == next)
                    state.begin(next)
                    precondition(!state.canStop && state.pendingShutdown == nil)
                    precondition(state.finish(success: true) == nil)
                    if next == .quit {
                        state.receive(.active)
                        precondition(state.exiting && !state.permitsProbe && state.icon == nil)
                    } else {
                        precondition(!state.exiting && !state.running && state.status == .stopped)
                        precondition(state.permitsProbe && !state.wantsStop && state.canStop)
                    }
                }
            }
        }
        print("Menu: status, suspend, late replies, shutdown during operations and silent failures OK.")
    }
}
