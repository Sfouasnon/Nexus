import Foundation

/// Thin-slice DeviceDriver for one ATEM's auxes, wrapping the tab's existing NexusBridge
/// (its session 0 controller). Sends `setAuxOutput` and reads the aux source back from the
/// switcher's published state. Multiview windows aren't driven in this slice.
///
/// Model aux numbers are 1-based; the controller's aux index is 0-based. Source IDs pass
/// through unchanged: a physical input's SDK ID is its input number (verify on hardware),
/// internal sources use the IDs in equipment.yaml.
final class ATEMAuxDriver: PrecheckingDeviceDriver {
    let deviceID: String
    let bridge: NexusBridge

    init(deviceID: String, bridge: NexusBridge) {
        self.deviceID = deviceID
        self.bridge = bridge
    }

    var isOnline: Bool { bridge.isOnline(0) }

    func refusal(for command: DeviceCommand) -> String? {
        guard case let .atemAux(_, aux, _) = command else {
            return "\(deviceID): only aux routing is supported in this build"
        }
        let count = bridge.auxCount(0)
        // setAuxOutput silently ignores an out-of-range index (HANDOVER §4), so refuse first.
        if aux < 1 || aux > count { return "\(deviceID) reports \(count) auxes; Aux \(aux) doesn't exist" }
        return nil
    }

    func send(_ command: DeviceCommand) {
        guard case let .atemAux(_, aux, sourceID) = command, aux >= 1 else { return }
        bridge.setAux(UInt(aux - 1), source: sourceID, session: 0)
    }

    func readback(_ command: DeviceCommand) -> Bool? {
        guard case let .atemAux(_, aux, sourceID) = command, aux >= 1 else { return nil }
        let current = bridge.auxSource(UInt(aux - 1), session: 0)
        return current < 0 ? nil : current == sourceID
    }
}
