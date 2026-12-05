#if DEBUG
import AlloyCore
import AlloyRemote
import Foundation

/// TEST ONLY (debug builds only: a release daemon has none of this): methods outside `HostRPC.Method` that let a test drive the daemon's stream registry and its requests to a client
/// from the other side of a real connection. Registered only when `ALLOY_HOST_TEST_HOOKS=1`, which no production launch sets.
/// (Ptys and agents create the daemon's real streams; these make bare ones.)
struct TestHooks: HostService {
    static var enabled: Bool { ProcessInfo.processInfo.environment["ALLOY_HOST_TEST_HOOKS"] == "1" }

    let projects: Projects
    let streams: StreamRegistry
    private let inputs = Locked<[UUID: [String]]>([:])

    init(projects: Projects, streams: StreamRegistry) {
        self.projects = projects
        self.streams = streams
    }

    struct CreateParams: Codable, Sendable { var kind: HostRPC.StreamKind; var root: String; var ringCap: Int? }
    struct CreateResult: Codable, Sendable { var id: UUID; var epoch: UInt64 }
    struct PublishParams: Codable, Sendable { var id: UUID; var texts: [String]; var note: Bool? }
    struct EndParams: Codable, Sendable { var id: UUID; var status: Int32; var detail: String }
    struct IDParams: Codable, Sendable { var id: UUID }
    struct InputsResult: Codable, Sendable { var texts: [String] }
    struct RingResult: Codable, Sendable { var bytes: Int; var oldest: UInt64; var lastSeq: UInt64 }
    struct RequestParams: Codable, Sendable { var root: String; var method: HostRPC.ClientMethod; var params: JSONValue; var timeoutMillis: Int }
    struct RequestResult: Codable, Sendable { var reply: JSONValue }

    func register(on router: RPCRouter) {
        let streams = streams, projects = projects, inputs = inputs
        router.register(name: "test.stream.create") { (_, p: CreateParams) -> CreateResult in
            let stream = streams.create(kind: p.kind, root: p.root, ringCap: p.ringCap ?? ReplayRing.terminalCap)
            stream.onInput = { data in
                inputs.withLock { $0[stream.id, default: []].append(String(decoding: data, as: UTF8.self)) }
            }
            return CreateResult(id: stream.id, epoch: stream.epoch)
        }
        router.register(name: "test.stream.publish") { (_, p: PublishParams) -> HostRPC.Empty in
            guard let stream = streams.stream(p.id) else { throw HostRPCError.unknownStream }
            for text in p.texts { stream.publish(p.note == true ? StreamItem.noteKind : StreamItem.dataKind, Data(text.utf8)) }
            return HostRPC.Empty()
        }
        router.register(name: "test.stream.end") { (_, p: EndParams) -> HostRPC.Empty in
            guard let stream = streams.stream(p.id) else { throw HostRPCError.unknownStream }
            stream.end(status: p.status, detail: p.detail)
            return HostRPC.Empty()
        }
        router.register(name: "test.stream.drop") { (_, p: IDParams) -> HostRPC.Empty in
            streams.drop(p.id)
            return HostRPC.Empty()
        }
        router.register(name: "test.stream.ring") { (_, p: IDParams) -> RingResult in
            guard let stream = streams.stream(p.id) else { throw HostRPCError.unknownStream }
            let ring = stream.ring
            return RingResult(bytes: ring.byteCount, oldest: ring.oldestSeq, lastSeq: ring.lastSeq)
        }
        router.register(name: "test.stream.inputs") { (_, p: IDParams) -> InputsResult in
            InputsResult(texts: inputs.withLock { $0[p.id] ?? [] })
        }
        router.register(name: "test.client.request") { (_, p: RequestParams) -> RequestResult in
            guard let owner = projects.ownerConnection(root: p.root) else { throw HostRPCError.notAttached }
            let reply: JSONValue = try await owner.request(p.method, p.params, timeout: .milliseconds(p.timeoutMillis))
            return RequestResult(reply: reply)
        }
    }
}
#endif
