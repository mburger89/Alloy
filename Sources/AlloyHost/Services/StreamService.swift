import AlloyCore
import AlloyRemote
import Foundation

/// `stream.attach`, `stream.ack` and `stream.close` on the daemon's router, over a `StreamRegistry`.
///
/// Ordering: the reply to `stream.attach` is queued before the first item of the channel it names (the registry holds the
/// replay and live items back until `RequestContext.afterReply`). An attach to a stream under a root another client owns is
/// refused as `takenOver`, like a process started there.
struct StreamService: HostService {
    let registry: StreamRegistry
    let projects: Projects

    func register(on router: RPCRouter) {
        let registry = registry, projects = projects
        router.register(.streamAttach) { (connection, p: HostRPC.StreamAttachParams) -> HostRPC.StreamAttachResult in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            if let stream = registry.stream(p.streamID) { try projects.checkProcess(cwd: stream.root, from: connection) }
            // Checked again once subscribed: a takeover between the check above and the subscribe leaves no subscriber behind.
            let (result, activate) = try await registry.attachDeferred(p.streamID, epoch: p.epoch, after: p.after, connection: connection, recheck: {
                if let stream = registry.stream(p.streamID) { try projects.checkProcess(cwd: stream.root, from: connection) }
            })
            RequestContext.afterReply(activate)
            return result
        }
        router.register(.streamAck) { (connection, p: HostRPC.StreamAckParams) -> HostRPC.Empty in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            // After a takeover the losing client is told so (not `notAttached`), like for `stream.attach`.
            if let stream = registry.stream(p.streamID) { try projects.checkProcess(cwd: stream.root, from: connection) }
            try registry.acknowledge(p.streamID, through: p.through, connection: connection)
            return HostRPC.Empty()
        }
        router.register(.streamClose) { (connection, p: HostRPC.StreamCloseParams) -> HostRPC.Empty in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            if let stream = registry.stream(p.streamID) { try projects.checkProcess(cwd: stream.root, from: connection) }
            registry.close(p.streamID, connection: connection, channel: p.channel)
            return HostRPC.Empty()
        }
    }
}
