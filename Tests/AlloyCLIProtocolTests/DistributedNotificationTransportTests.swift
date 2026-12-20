import Foundation
import Testing
@testable import AlloyCLIProtocol

@Suite struct DistributedNotificationTransportTests {
    /// Real DistributedNotificationCenter loopback on a unique test-only name; bounded to 5 s.
    @Test @MainActor func postAndReceiveInProcess() async {
        let name = "test.alloy.cli.loopback.\(UUID().uuidString)"
        let transport = DistributedNotificationTransport(listening: [name])
        transport.post(name: name, payload: "hello")
        let got = await transport.wait(name: name, timeout: .seconds(5)) { $0 == "hello" }
        #expect(got == "hello")
    }
}
