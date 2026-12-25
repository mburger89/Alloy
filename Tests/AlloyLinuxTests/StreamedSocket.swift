#if os(Linux)
import AlloyCore
import Foundation
@testable import AlloyRemote

/// A client socket with an `FDReader` stream on it, closed the way `FDReader` requires: the reader thread has ended before the
/// descriptor is closed. A thread still waiting for the mux to ask for more would otherwise read the descriptor number's next
/// owner (the next connection a test opens gets the same number) and take its handshake reply.
final class StreamedSocket: @unchecked Sendable {
    let fd: Int32
    let reader: FDReader
    private let ended = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var started = false

    init(fd: Int32) {
        self.fd = fd
        reader = FDReader(fd: fd)
    }

    /// The reader's stream (after `readLine` for the handshake).
    func stream() -> AsyncStream<Data> {
        lock.withLock { started = true }
        return reader.stream(onEnd: { [ended] in ended.signal() })
    }

    /// Stops the reader, wakes it if it is blocked in `read`, waits until it has left its loop, then closes the descriptor.
    func close() {
        reader.stop()
        shutdown(fd, LibC.shutRDWR)
        if lock.withLock({ started }) { ended.wait() }
        _ = Foundation.close(fd)
    }
}
#endif
