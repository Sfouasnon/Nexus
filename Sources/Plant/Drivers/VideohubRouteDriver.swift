import Foundation

/// Thin-slice DeviceDriver for one Videohub, wrapping the tab's existing RouterStore.
/// It creates no session of its own: it routes through `applyRemoteRoute`, which keeps the
/// store's lock checks and pending-route tracking, and reads back from `store.routes`,
/// which only changes when the router itself reports a route.
///
/// Model numbers are 1-based; the store's protocol indices are 0-based. Only here converts.
final class VideohubRouteDriver: PrecheckingDeviceDriver {
    let deviceID: String
    let store: RouterStore

    init(deviceID: String, store: RouterStore) {
        self.deviceID = deviceID
        self.store = store
    }

    // RouterStore is main-actor isolated; DeviceDriver calls always come from the main thread.
    var isOnline: Bool { MainActor.assumeIsolated { store.connectionState == .connected } }

    func refusal(for command: DeviceCommand) -> String? {
        MainActor.assumeIsolated { precheck(command) }
    }

    @MainActor private func precheck(_ command: DeviceCommand) -> String? {
        guard case let .videohubRoute(_, output, input) = command else { return "not a Videohub command" }
        guard let o = PortNumber(uiNumber: output), let i = PortNumber(uiNumber: input) else { return "bad port number" }
        let n = store.device
        if n.videoOutputCount > 0 && (output > n.videoOutputCount || input > n.videoInputCount) {
            return "\(deviceID) is \(n.videoInputCount)x\(n.videoOutputCount); out \(output) <- in \(input) doesn't exist"
        }
        var salvo = Salvo(name: "Nexus")
        salvo.setCrosspoint(output: o, input: i)
        return store.fireDisabledReason(for: salvo)
    }

    func send(_ command: DeviceCommand) {
        guard case let .videohubRoute(_, output, input) = command else { return }
        MainActor.assumeIsolated {
            _ = store.applyRemoteRoute([ControlCrosspoint(output: output - 1, input: input - 1)])
        }
    }

    func readback(_ command: DeviceCommand) -> Bool? {
        guard case let .videohubRoute(_, output, input) = command,
              let o = PortNumber(uiNumber: output) else { return nil }
        return MainActor.assumeIsolated {
            // While the store still waits for the router to report this output, the route isn't
            // confirmed, even if the old value already matches (a key pressed twice).
            if store.pendingRoute?.route.output == o { return nil }
            guard let current = store.routes[o] else { return nil }
            return current.uiNumber == input
        }
    }
}
