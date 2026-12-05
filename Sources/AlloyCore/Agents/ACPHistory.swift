import Foundation

/// Alloy's own history file of one ACP session: the translated wire lines, appended as they arrive, one JSON object
/// per line in the shape of the CLI's transcript (so `InboundDecoder` reads them), plus `alloy_notice` lines.
/// A restored ACP session shows it without starting the agent. Lives in AlloyCore because the transport (AlloyACP)
/// writes it and the workspace reads it, and AlloyCore cannot import AlloyACP.
public final class ACPHistory: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private var handle: FileHandle?
    /// With a host file system (a project not on this Mac): lines go through it, in order, on one writer task.
    private let queue: AsyncStream<Job>.Continuation?

    private enum Job: Sendable { case line(Data), flush(CheckedContinuation<Void, Never>) }

    /// `writable` is asked before each line reaches a host file system (a remote project's window that is offline or
    /// taken over drops the line); nil for this Mac's.
    public init(directory: URL, sessionID: UUID, fs: any HostFileSystem, writable: (@Sendable () async -> Bool)?) {
        let url = directory.appendingHostPath("\(sessionID.uuidString.lowercased()).jsonl")
        self.url = url
        // Asked of `fs.isLocal`: this type is built from a file system alone (no `ProjectHost` here).
        if !fs.isLocal {
            let (jobs, continuation) = AsyncStream<Job>.makeStream()
            queue = continuation
            Task.detached {
                for await job in jobs {
                    switch job {
                    case .line(let data):
                        if let writable, !(await writable()) { continue }
                        try? await fs.append(data, to: url, mode: 0o600)
                    case .flush(let done): done.resume()
                    }
                }
            }
        } else {
            queue = nil
        }
    }

    public static func url(directory: URL, sessionID: UUID) -> URL {
        directory.appendingHostPath("\(sessionID.uuidString.lowercased()).jsonl")
    }

    deinit { try? handle?.close(); queue?.finish() }

    /// Returns once every line appended so far has reached the host's file.
    public func flush() async {
        guard let queue else { return }
        await withCheckedContinuation { queue.yield(.flush($0)) }
    }

    /// Appends one line (a newline is added). Failures are silent: history is a convenience, never a reason to fail a turn.
    public func append(_ line: Data) {
        if let queue {
            var out = line
            out.append(0x0A)
            queue.yield(.line(out))
            return
        }
        lock.withLock {
            if handle == nil {
                // host-local: local history file; a remote project's history goes through the host queue and read(fs:)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                // host-local: local history file; a remote project's history goes through the host queue and read(fs:)
                if !FileManager.default.fileExists(atPath: url.path) {
                    // host-local: local history file; a remote project's history goes through the host queue and read(fs:)
                    FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
                }
                // host-local: local history file; a remote project's history goes through the host queue and read(fs:)
                handle = try? FileHandle(forWritingTo: url)
                _ = try? handle?.seekToEnd()
            }
            guard let handle else { return }
            var out = line
            out.append(0x0A)
            try? handle.write(contentsOf: out)
        }
    }

    /// Every complete or cut-off line of the file; an empty list when the file is missing.
    public func read() -> [Data] {
        // host-local: local history file; a remote project's history goes through the host queue and read(fs:)
        guard let data = try? Data(contentsOf: url) else { return [] }
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    }

    /// As `read()`, from the project's host.
    public func read(fs: any HostFileSystem) async -> [Data] {
        guard let data = try? await fs.read(url, limit: nil) else { return [] }
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    }

    // MARK: encoding

    /// The history line for a message, or nil for messages history does not keep (deltas, controls, state).
    public static func encode(_ message: InboundMessage) -> Data? {
        let value: JSONValue
        switch message {
        case .userEcho(let text, let images, let uuid, let isReplay):
            guard !isReplay, !text.isEmpty || images > 0 else { return nil }
            var content: [JSONValue] = [.object(["type": .string("text"), "text": .string(text)])]
            for _ in 0..<images { content.append(.object(["type": .string("image")])) }
            var o: [String: JSONValue] = ["type": .string("user"),
                                          "message": .object(["role": .string("user"), "content": .array(content)])]
            if let uuid { o["uuid"] = .string(uuid) }
            value = .object(o)
        case .assistantBlock(let id, let block):
            let item: JSONValue
            switch block {
            case .text(let t): item = .object(["type": .string("text"), "text": .string(t)])
            case .thinking(let t): item = .object(["type": .string("thinking"), "thinking": .string(t)])
            case .toolUse(let tid, let name, let input, _):
                item = .object(["type": .string("tool_use"), "id": .string(tid), "name": .string(name), "input": input])
            }
            value = .object(["type": .string("assistant"),
                             "message": .object(["id": .string(id), "role": .string("assistant"), "content": .array([item])])])
        case .toolResult(let r):
            var block: [String: JSONValue] = ["type": .string("tool_result"), "tool_use_id": .string(r.toolUseID),
                                              "content": .string(r.text)]
            if r.isError { block["is_error"] = .bool(true) }
            var o: [String: JSONValue] = ["type": .string("user"),
                                          "message": .object(["role": .string("user"), "content": .array([.object(block)])])]
            if let raw = r.raw { o["tool_use_result"] = raw }
            value = .object(o)
        case .compactBoundary(let pre, let post):
            var meta: [String: JSONValue] = [:]
            if let pre { meta["pre_tokens"] = .number(Double(pre)) }
            if let post { meta["post_tokens"] = .number(Double(post)) }
            value = .object(["type": .string("system"), "subtype": .string("compact_boundary"), "compact_metadata": .object(meta)])
        case .notice(let kind, let text):
            value = .object(["type": .string("system"), "subtype": .string("alloy_notice"),
                             "kind": .string(kind.rawValue), "text": .string(text)])
        default:
            return nil
        }
        return try? JSONEncoder().encode(value)
    }

    /// Streams the file's messages as the live stream would have given them. Returns the number of lines that are not
    /// JSON objects (a last line cut off mid-write counts).
    public static func forEachMessage(in data: Data, _ emit: (InboundMessage) -> Void) -> Int {
        var skipped = 0
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard let root = JSONValue.parse(line), case .object = root, let type = root["type"]?.stringValue else {
                skipped += 1
                continue
            }
            if type == "system", root["subtype"]?.stringValue == "alloy_notice" {
                let kind = root["kind"]?.stringValue.flatMap(NoticeKind.init(rawValue:)) ?? .commandOutput
                emit(.notice(kind: kind, text: root["text"]?.stringValue ?? ""))
                continue
            }
            switch InboundDecoder.decode(root) {
            case .userEcho(let text, let images, let uuid, _):
                if text.isEmpty && images == 0 { continue }
                emit(.userEcho(text: text, imageCount: images, uuid: uuid, isReplay: false))
            case let m: if m.isHistoryKept { emit(m) }
            }
        }
        return skipped
    }
}

private extension InboundMessage {
    var isHistoryKept: Bool {
        switch self {
        case .assistantBlock, .toolResult, .compactBoundary: true
        default: false
        }
    }
}
