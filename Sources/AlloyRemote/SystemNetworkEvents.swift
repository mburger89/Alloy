import AlloyCore
import Foundation
#if canImport(IOKit)
import IOKit
import IOKit.pwr_mgt
#endif
#if canImport(Network)
import Network
#endif

/// Wake from sleep plus network path changes, as one stream. A path update that repeats the previous one (same interfaces, both
/// satisfied) is dropped, and so is the monitor's first report (it only says where we are now).
///
/// Every `events()` shares one process-wide source (one `NWPathMonitor`, one IOKit power registration): it starts with the first
/// subscriber and is torn down, on its own queue, when the last one leaves.
///
/// Wake comes from IOKit's system power notification (`kIOMessageSystemHasPoweredOn`), which is what
/// `NSWorkspace.didWakeNotification` is built on. It is used here so the library that `alloy-host` links stays free of AppKit.
public struct SystemNetworkEvents: NetworkEvents {
    public init() {}
    public func events() -> AsyncStream<Void> { NetworkBroadcaster.shared.subscribe() }
}

final class NetworkBroadcaster: @unchecked Sendable {
    static let shared = NetworkBroadcaster()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "alloy.remote.network-events")
    private var subscribers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var source: Source?

    func subscribe() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        lock.withLock {
            subscribers[id] = continuation
            if source == nil { source = Source(queue: queue) { [weak self] in self?.fire() } }
        }
        continuation.onTermination = { [weak self] _ in self?.unsubscribe(id) }
        return stream
    }

    var subscriberCount: Int { lock.withLock { subscribers.count } }

    private func unsubscribe(_ id: UUID) {
        let dying = lock.withLock { () -> Source? in
            subscribers[id] = nil
            guard subscribers.isEmpty else { return nil }
            defer { source = nil }
            return source
        }
        // Tear down on the queue the callbacks run on; the closure keeps the source alive until it has.
        if let dying { queue.async { dying.stop() } }
    }

    private func fire() {
        let all = lock.withLock { Array(subscribers.values) }
        for continuation in all { continuation.yield() }
    }

    /// The monitor and the power registration.
    private final class Source: @unchecked Sendable {
        #if canImport(Network)
        private let monitor = NWPathMonitor()
        #endif
        #if canImport(IOKit)
        private var wake: WakeWatcher?
        #endif

        init(queue: DispatchQueue, fire: @escaping @Sendable () -> Void) {
            #if canImport(Network)
            let filter = PathFilter()
            monitor.pathUpdateHandler = { path in
                if filter.shouldFire(satisfied: path.status == .satisfied, interfaces: path.availableInterfaces.map(\.name)) {
                    AlloyLog.logger(.remote).notice("network path changed")
                    fire()
                }
            }
            monitor.start(queue: queue)
            #endif
            #if canImport(IOKit)
            wake = WakeWatcher(queue: queue, onWake: {
                AlloyLog.logger(.remote).notice("system woke from sleep")
                fire()
            })
            #endif
        }

        /// Runs on the source's queue.
        func stop() {
            #if canImport(Network)
            monitor.cancel()
            #endif
            #if canImport(IOKit)
            wake?.stop()
            wake = nil
            #endif
        }
    }
}

/// Decides which path updates are news. Updates arrive on one queue, but the lock keeps it honest.
final class PathFilter: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (satisfied: Bool, interfaces: Set<String>)?

    func shouldFire(satisfied: Bool, interfaces: [String]) -> Bool {
        lock.withLock {
            let now = (satisfied, Set(interfaces))
            defer { last = now }
            guard let last else { return false }
            return satisfied && (last.satisfied != now.0 || last.interfaces != now.1)
        }
    }
}

#if canImport(IOKit)
/// Calls `onWake` when the system has powered on after sleep.
private final class WakeWatcher: @unchecked Sendable {
    private let onWake: @Sendable () -> Void
    private var port: IONotificationPortRef?
    private var notifier: io_object_t = 0
    fileprivate var root: io_connect_t = 0

    // The IOKit message numbers (iokit_common_msg macros, which Swift does not import).
    private static let canSystemSleep: UInt32 = 0xE000_0270
    private static let systemWillSleep: UInt32 = 0xE000_0280
    private static let systemHasPoweredOn: UInt32 = 0xE000_0300

    init?(queue: DispatchQueue, onWake: @escaping @Sendable () -> Void) {
        self.onWake = onWake
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceInterestCallback = { refcon, _, messageType, argument in
            guard let refcon else { return }
            let watcher = Unmanaged<WakeWatcher>.fromOpaque(refcon).takeUnretainedValue()
            switch messageType {
            case WakeWatcher.canSystemSleep, WakeWatcher.systemWillSleep:
                IOAllowPowerChange(watcher.root, Int(bitPattern: argument))
            case WakeWatcher.systemHasPoweredOn:
                watcher.onWake()
            default: break
            }
        }
        root = IORegisterForSystemPower(refcon, &port, callback, &notifier)
        guard root != 0, let port else { return nil }
        IONotificationPortSetDispatchQueue(port, queue)
    }

    /// Call on the queue the callbacks run on.
    func stop() {
        if notifier != 0 { IODeregisterForSystemPower(&notifier); notifier = 0 }
        if root != 0 { IOServiceClose(root); root = 0 }
        if let port { IONotificationPortDestroy(port); self.port = nil }
    }
}
#endif
