import Foundation

// Phase 3 executor, thin slice. Runs a RoutePlan's commands in order (upstream first, the
// destination last) over DeviceDrivers, and confirms each hop from device readback, never
// from an ACK (HANDOVER §3.9). One plan runs at a time; later plans queue behind it.
//
// Not in this slice: compensation. When a hop fails, the executor stops there and reports
// which hops were confirmed. Because the destination hop is last, a failure upstream never
// changes the destination's picture; it can leave an upstream aux or output changed, which
// the resolver had already reserved for this route.
//
// Pure Swift: time comes from an ExecutorScheduler so tests can run on a fake clock.

protocol ExecutorScheduler: AnyObject {
    /// Seconds, monotonic.
    var now: TimeInterval { get }
    func after(_ delay: TimeInterval, _ work: @escaping () -> Void)
}

/// The real scheduler: the main queue and the system uptime clock.
final class MainQueueScheduler: ExecutorScheduler {
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    func after(_ delay: TimeInterval, _ work: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

/// A driver that can say, before anything is sent, why it won't take a command
/// (aux out of range, router output locked, a route already pending on the router).
protocol PrecheckingDeviceDriver: DeviceDriver {
    func refusal(for command: DeviceCommand) -> String?
}

struct HopResult: Equatable {
    var command: DeviceCommand
    var confirmed: Bool
    /// Time from send to confirmed readback (or to giving up), in milliseconds.
    var ms: Int
}

struct ExecutionResult: Equatable {
    var ok: Bool
    var hops: [HopResult] = []
    /// Operator-facing text when `ok` is false.
    var failure: String? = nil
    var failedCommand: DeviceCommand? = nil
}

final class RouteExecutor {
    /// How long a hop may take from send to matching readback (HANDOVER §7 Phase 3).
    var hopTimeout: TimeInterval
    var pollInterval: TimeInterval = 0.01
    var drivers: [String: DeviceDriver]

    private let scheduler: ExecutorScheduler
    private var queue: [(commands: [DeviceCommand], done: (ExecutionResult) -> Void)] = []
    private(set) var isBusy = false

    init(drivers: [String: DeviceDriver] = [:], scheduler: ExecutorScheduler, hopTimeout: TimeInterval = 0.5) {
        self.drivers = drivers
        self.scheduler = scheduler
        self.hopTimeout = hopTimeout
    }

    var queuedCount: Int { queue.count }

    /// Why these commands can't run right now, naming the device, or nil if they can.
    /// Checked before a plan is accepted, so an offline device refuses instead of timing out.
    func blocker(for commands: [DeviceCommand]) -> (device: String, reason: String)? {
        for cmd in commands {
            let id = cmd.deviceID
            guard let d = drivers[id] else { return (id, "no Nexus connection is mapped to \(id)") }
            guard d.isOnline else { return (id, "\(id) is offline") }
        }
        return nil
    }

    /// Queues `commands`; `completion` runs once, on the scheduler's thread, when the last hop
    /// is confirmed or the first one fails.
    func run(_ commands: [DeviceCommand], completion: @escaping (ExecutionResult) -> Void) {
        queue.append((commands, completion))
        pump()
    }

    private func pump() {
        guard !isBusy, !queue.isEmpty else { return }
        isBusy = true
        let job = queue.removeFirst()
        step(job.commands, 0, []) { [weak self] result in
            self?.isBusy = false
            job.done(result)
            self?.pump()
        }
    }

    private func step(_ cmds: [DeviceCommand], _ index: Int, _ hops: [HopResult],
                      _ finish: @escaping (ExecutionResult) -> Void) {
        guard index < cmds.count else {
            finish(ExecutionResult(ok: true, hops: hops))
            return
        }
        let cmd = cmds[index]
        func fail(_ why: String, _ hop: HopResult? = nil) {
            finish(ExecutionResult(ok: false, hops: hops + (hop.map { [$0] } ?? []), failure: why, failedCommand: cmd))
        }
        guard let d = drivers[cmd.deviceID] else { return fail("no Nexus connection is mapped to \(cmd.deviceID)") }
        guard d.isOnline else { return fail("\(cmd.deviceID) went offline") }
        if let p = d as? PrecheckingDeviceDriver, let why = p.refusal(for: cmd) { return fail(why) }

        let start = scheduler.now
        d.send(cmd)
        func poll() {
            let elapsed = scheduler.now - start
            let ms = Int((elapsed * 1000).rounded())
            switch d.readback(cmd) {
            case true?:
                step(cmds, index + 1, hops + [HopResult(command: cmd, confirmed: true, ms: ms)], finish)
                return
            case let rb where elapsed >= hopTimeout:
                let limit = Int((hopTimeout * 1000).rounded())
                let why = rb == false
                    ? "\(cmd.deviceID) still reports something else \(limit) ms after the command"
                    : "no readback from \(cmd.deviceID) within \(limit) ms"
                fail(why, HopResult(command: cmd, confirmed: false, ms: ms))
                return
            default:
                scheduler.after(pollInterval, poll)
            }
        }
        poll()
    }
}
