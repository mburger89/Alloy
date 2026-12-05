import AlloyCore
import AlloyRPC
import Foundation

// The error contract of calls to the host
// ----------------------------------------
// `HostRPC.call` throws:
// - `HostRPCRemoteError(code:message:data:)` for EVERY error the host answered with (and only for those). `hostError` maps the
//   code to a `HostRPCError` when it is one of `HostRPC.ErrorCode`:
//     -33001 hostUnavailable  the host or its link is down
//     -33002 blobMissing      a blob the call named never arrived (or was discarded)
//     -33003 notAttached      the path is under no attached root, or `host.hello` has not been sent ("hello first")
//     -33004 takenOver        another client owns the root: `data.by` is that client's name
//     -33005 blobTooLarge     one blob (a read, a listing, run output) is over the 64 MiB cap
//     -33006 unknownWatch     `watch.resume` named a watch the daemon does not have, and gave no `root` to start a fresh one
//     -33007 writeInProgress  `attach` waited 10 s for a write of the previous owner that is still running ("a write on the
//                             server is still running"); the owner has switched, retrying `attach` waits again
//     -33008 unknownStream    `stream.attach` named a stream the host does not have (ended and dropped, or the host restarted)
//                             or whose epoch differs
//   Other codes are JSON-RPC's (-32602 invalid params, -32601 unknown method) or -32000 (an error from the file system or a
//   process: `message` is its description and `data` has `domain` and `code`).
// - `HostRPCError` is never thrown by it: that type is for failures of the client's own side, such as its `BlobStore` reporting
//   `blobMissing` or `blobTooLarge` when claiming or sending a blob.
// - Transport failures stay `JSONRPCError` (`.connectionClosed`, `.timedOut`) or `CancellationError`.
// - Sign-in failures (`authFailed` and the like) come from `SSHError`, not from here.

/// An error the host answered a call with.
public struct HostRPCRemoteError: Error, Equatable, Sendable {
    public var code: Int
    public var message: String
    public var data: JSONValue?
    public init(code: Int, message: String, data: JSONValue? = nil) { self.code = code; self.message = message; self.data = data }
    /// The host error this code stands for, if it is one (`.takenOver` carries `data.by`).
    public var hostError: HostRPCError? { HostRPCError(code: code) }
}

extension HostRPCError {
    init?(code: Int) {
        switch code {
        case HostRPC.ErrorCode.hostUnavailable.rawValue: self = .hostUnavailable
        case HostRPC.ErrorCode.blobMissing.rawValue: self = .blobMissing
        case HostRPC.ErrorCode.notAttached.rawValue: self = .notAttached
        case HostRPC.ErrorCode.takenOver.rawValue: self = .takenOver
        case HostRPC.ErrorCode.blobTooLarge.rawValue: self = .blobTooLarge
        case HostRPC.ErrorCode.unknownWatch.rawValue: self = .unknownWatch
        case HostRPC.ErrorCode.writeInProgress.rawValue: self = .writeInProgress
        case HostRPC.ErrorCode.unknownStream.rawValue: self = .unknownStream
        default: return nil
        }
    }
}

extension HostRPC {
    private struct Reply<R: Decodable>: Decodable { var result: R }

    /// The way clients call the host: the only one that keeps integers above 2^53 exact (a `JSONValue` holds numbers as
    /// `Double`). The params go out as the JSON text `Codable` produced and the result is decoded from the reply message itself.
    /// See the error contract at the top of this file.
    ///
    /// `timeout`: `nil` means the connection's `requestTimeout` (10 s by default). A long operation must pass at least its own
    /// deadline plus a margin, or the call fails with `JSONRPCError.timedOut` while the host is still working: `proc.run` and
    /// `proc.git` (use `HostRPC.timeout(for:)`), `walkFiles` on a big tree, `search.start`.
    public static func call<P: Encodable, R: Decodable>(_ method: Method, _ params: P, on rpc: JSONRPCConnection,
                                                         timeout: Duration? = nil) async throws -> R {
        let reply: Data
        do {
            reply = try await rpc.requestRaw(method.rawValue, paramsBody: try JSONEncoder().encode(params), timeout: timeout)
        } catch let error as JSONRPCError where !isLocal(error) {
            throw HostRPCRemoteError(code: error.code, message: error.message, data: error.data)
        }
        return try JSONDecoder().decode(Reply<R>.self, from: reply).result
    }

    /// How long a `proc.run` call must be allowed to take: its kill deadline plus a margin for the host to answer and the blob
    /// to arrive. Pass it as `call`'s `timeout`.
    public static func timeout(for params: RunParams) -> Duration { .seconds(max(params.terminateAfter, params.killAfter)) + replyMargin }

    /// The same for `proc.git`.
    public static func timeout(for params: GitParams) -> Duration { .seconds(max(params.terminateAfter, params.killAfter)) + replyMargin }

    private static let replyMargin: Duration = .seconds(10)

    private static func isLocal(_ error: JSONRPCError) -> Bool {
        error == .connectionClosed || error == .timedOut || error == .queueFull
    }
}
