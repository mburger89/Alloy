import AlloyCore
@testable import AlloyRemote
import AlloyRPC
import Foundation
import Testing

private let stamp = FileStamp(modified: Date(timeIntervalSince1970: 1_700_000_000), size: 12, inode: 7,
                              changed: Date(timeIntervalSince1970: 1_700_000_001))
private let ref = HostRPC.BlobRef(id: 3, size: 100)

/// One value of each method's params and result, so every method has a wire round trip. The switch has no default: a new
/// `Method` case does not compile until it has samples here.
private func samples(_ method: HostRPC.Method) -> (params: any Encodable, result: any Encodable) {
    typealias R = HostRPC
    switch method {
    case .hello: return (R.HelloParams(clientID: UUID(), clientName: "Max's Mac"),
                         R.HelloResult(home: "/home/x", storeRoot: "/home/x/.alloy/store", os: "macOS", arch: "arm64", version: "1.2", agentsAvailable: true))
    case .attach: return (R.AttachParams(root: "/p"), R.AttachResult(takenOverFrom: "Other Mac"))
    case .readForEditing: return (R.ReadForEditingParams(path: "/p/a", limit: 1000),
                                  R.ReadForEditingResult(state: .text, data: ref, stamp: stamp, truncated: true))
    case .read: return (R.ReadParams(path: "/p/a", limit: nil), R.ReadResult(data: ref))
    case .readBytes: return (R.ReadBytesParams(path: "/p/a", limit: 5), R.ReadBytesResult(data: ref))
    case .existingFiles: return (R.ExistingFilesParams(relative: .init(inline: ["a", "b"]), root: "/p"), R.ExistingFilesResult(paths: .init(inline: ["a"])))
    case .walkFiles: return (R.WalkFilesParams(root: "/p", skipping: [".git"], maxPaths: 10),
                             R.WalkFilesResult(paths: .init(blob: ref), truncated: true))
    case .stamp, .lstamp: return (R.PathParams(path: "/p/a"), R.StampResult(stamp: stamp))
    case .replaceAtomically: return (R.ReplaceAtomicallyParams(path: "/p/a", data: ref, unlessMovedFrom: stamp),
                                     R.ReplaceAtomicallyResult(outcome: .moved(current: stamp)))
    case .write: return (R.WriteParams(path: "/p/a", data: ref, mode: 0o600), R.Empty())
    case .append: return (R.AppendParams(path: "/p/a", data: ref, mode: 0o600), R.Empty())
    case .list: return (R.PathParams(path: "/p"),
                        R.ListResult(entries: .init(inline: [HostDirEntry(name: "a", isDirectory: false, isSymlink: false, isRegularFile: true)])))
    case .kind: return (R.PathParams(path: "/p"), R.KindResult(kind: .directory))
    case .isExecutable: return (R.PathParams(path: "/p/a"), R.IsExecutableResult(value: true))
    case .remove, .createDirectory: return (R.PathParams(path: "/p/a"), R.Empty())
    case .move: return (R.MoveParams(from: "/p/a", to: "/p/b"), R.Empty())
    case .realpath: return (R.PathParams(path: "/p/a"), R.RealpathResult(path: "/real/p/a"))
    case .loginPATH: return (R.Empty(), R.LoginPATHResult(path: "/usr/bin:/bin"))
    case .locate: return (R.LocateParams(name: "git", override: nil, extraDirectories: ["/opt/bin"]), R.LocateResult(path: "/usr/bin/git"))
    case .run: return (R.RunParams(executable: "/bin/ls", args: .init(inline: ["-l"]), cwd: "/p", stdin: ref, environment: ["A": "b"], terminateAfter: 5, killAfter: 7),
                       R.RunResult(status: 0, output: ref, stdoutLength: 40, timedOut: false))
    case .git: return (R.GitParams(args: .init(inline: ["status"]), root: "/p", stdin: nil, readOnly: true, terminateAfter: 5, killAfter: 7),
                       R.GitResult(status: 1, output: ref, stdoutLength: 0, timedOut: true))
    case .watch: return (R.WatchStartParams(root: "/p"), R.WatchStartResult(watchID: 1, epoch: UInt64.max, root: "/p"))
    case .watchAck: return (R.WatchAckParams(watchID: 1, through: 9), R.Empty())
    case .watchResume: return (R.WatchResumeParams(watchID: 1, epoch: 5, after: 9, root: "/p"), R.WatchResumeResult(watchID: 2, epoch: 6, resumed: false))
    case .watchStop: return (R.WatchStopParams(watchID: 1), R.Empty())
    case .search: return (R.SearchStartParams(root: "/p", query: SearchQuery(text: "x", regex: true), paths: .init(blob: ref), exclude: .init(inline: ["b"]),
                                              indexTruncated: false, maxResults: 100), R.SearchStartResult(searchID: 2))
    case .searchCancel: return (R.SearchCancelParams(searchID: 2), R.Empty())
    case .streamAttach: return (R.StreamAttachParams(streamID: UUID(), epoch: 7, after: 9),
                                R.StreamAttachResult(channel: 4, epoch: 7, lastSeq: 12, gap: true, oldest: 5))
    case .streamAck: return (R.StreamAckParams(streamID: UUID(), through: 9), R.Empty())
    case .streamClose: return (R.StreamCloseParams(streamID: UUID()), R.Empty())
    case .agentStart: return (R.AgentStartParams(root: "/p", sessionID: UUID(), backend: .acp(
                                  RemoteACPLaunch(agentID: "a", executable: "/bin/a", arguments: ["x"], projectDirectory: "/p", sessionID: UUID(), env: ["K": "v"]),
                                  tools: AlloyToolsRequest(mcp: true, hooks: false, guidance: "g"))),
                              R.AgentStartResult(streamID: UUID(), epoch: 7))
    case .agentAttach: return (R.AgentSessionParams(sessionID: UUID()),
                               R.AgentAttachResult(streamID: UUID(), epoch: 7, status: "running", pending: [Data("{}".utf8)]))
    case .agentStop: return (R.AgentSessionParams(sessionID: UUID()), R.Empty())
    case .agentSend: return (R.AgentSendParams(sessionID: UUID(), message: .deny(requestID: "r", message: "no")), R.Empty())
    case .agentList: return (R.AgentListParams(root: "/p"), [R.AgentInfo(sessionID: UUID(), streamID: UUID(), epoch: 7, running: true)])
    case .agentWhileAway:
        return (R.WhileAwayParams(root: "/p", after: 3), R.WhileAwayResult(entries: [
            WhileAwayEntry(sessionID: UUID(), path: "a.txt", date: Date(timeIntervalSince1970: 100), beforeSHA256: "b", afterSHA256: "a", before: "x", after: "y"),
            WhileAwayEntry(sessionID: UUID(), path: "n.txt", date: Date(timeIntervalSince1970: 200), beforeSHA256: nil, afterSHA256: "c")]))
    case .agentWhileAwayClear: return (R.WhileAwayClearParams(root: "/p", through: 3), R.Empty())
    case .hostSessions: return (R.Empty(), R.SessionsResult(count: 2))
    case .hostStopSessions: return (R.Empty(), R.StopSessionsResult(stopped: 2))
    case .hostEnableLinger: return (R.Empty(), R.Empty())
    case .ptyStart: return (R.PtyStartParams(root: "/p", paneID: UUID(), executable: "/bin/sh", argv: ["-sh"], cwd: "/p",
                                             envOverrides: ["TERM": "xterm-256color"], cols: 80, rows: 24, scrollbackLines: 10_000),
                            R.PtyStartResult(streamID: UUID(), epoch: 9, processID: 123))
    case .ptyResize: return (R.PtyResizeParams(streamID: UUID(), cols: 100, rows: 30), R.Empty())
    case .ptySignal: return (R.PtySignalParams(streamID: UUID(), signal: .interrupt), R.Empty())
    case .ptyList: return (R.PtyListParams(root: "/p"), [R.PtyInfo(streamID: UUID(), epoch: 9, paneID: UUID(), processID: 123, running: true)])
    case .stop, .ping: return (R.Empty(), R.Empty())
    case .upgrade: return (R.UpgradeParams(version: "1.3"), R.UpgradeResult(state: "deferred"))
    }
}

private func encoded(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
}

private func reencoded<T: Decodable & Encodable>(_ type: T.Type, from data: Data) throws -> Data {
    try encoded(try JSONDecoder().decode(type, from: data))
}

@Suite struct HostRPCTests {
    @Test func everyMethodHasParamsAndResultRoundTrip() throws {
        #expect(Set(HostRPC.Method.allCases.map(\.rawValue)).count == HostRPC.Method.allCases.count)
        for method in HostRPC.Method.allCases {
            let (params, result) = samples(method)
            let paramsJSON = try encoded(params), resultJSON = try encoded(result)
            #expect(try reencoded(method.paramsType, from: paramsJSON) == paramsJSON, "params of \(method.rawValue)")
            #expect(try reencoded(method.resultType, from: resultJSON) == resultJSON, "result of \(method.rawValue)")
            #expect(type(of: params) == method.paramsType, "params type of \(method.rawValue)")
            #expect(type(of: result) == method.resultType, "result type of \(method.rawValue)")
        }
    }

    /// NB4: `agent.whileAway`'s cursor is optional on the wire: an older client's `{root}` reads as "from the start".
    @Test func whileAwayParamsWithoutACursorReadAsFromTheStart() throws {
        let old = try JSONEncoder().encode(HostRPC.AgentListParams(root: "/p"))
        #expect(try JSONDecoder().decode(HostRPC.WhileAwayParams.self, from: old) == HostRPC.WhileAwayParams(root: "/p", after: nil))
        let fresh = try JSONEncoder().encode(HostRPC.WhileAwayParams(root: "/p"))
        #expect(!String(decoding: fresh, as: UTF8.self).contains("after"), "no cursor is sent as none")
    }

    @Test func notificationsAndErrorCodesAreStable() throws {
        #expect(HostRPC.Notification.watchBatch.rawValue == "watch.batch")
        #expect(HostRPC.Notification.searchBatch.rawValue == "search.batch")
        #expect(HostRPC.Notification.takenOver.rawValue == "project.takenOver")
        #expect(HostRPC.blobChannel == 2)
        #expect(HostRPCError.takenOver.code == HostRPC.ErrorCode.takenOver.rawValue)
        #expect(HostRPCError.unknownWatch.code == -33006)
        #expect(HostRPCError.unknownStream.code == -33008)
        #expect(HostRPC.ErrorCode.clientBusy.rawValue == -33009)
        // Every host error comes back from its code, so `RemoteHost.mapped` sees each one.
        for error in [HostRPCError.hostUnavailable, .blobMissing, .notAttached, .takenOver, .unknownWatch, .writeInProgress, .blobTooLarge, .unknownStream] {
            #expect(HostRPCRemoteError(code: error.code, message: "").hostError == error)
        }
        // A per-call failure on a working link is that call's error, not `HostUnavailable` (which turns a window offline).
        for error in [HostRPCError.blobMissing, .unknownWatch, .unknownStream] {
            let mapped = RemoteHost.mapped(HostRPCRemoteError(code: error.code, message: "gone"))
            #expect(!(mapped is HostUnavailable), "\(error)")
            #expect((mapped as NSError).domain == "AlloyRemote" && (mapped as NSError).code == error.code, "\(error)")
            #expect(!(mapped is HostAccessError), "\(error)")
        }
        #expect(RemoteHost.mapped(HostRPCRemoteError(code: HostRPCError.hostUnavailable.code, message: "")) is HostUnavailable)
        // A run the host refused as taken over says so (GitService then marks the window); a dropped link is unreachable.
        let refused = RemoteProcesses.failedRun(HostAccessError.takenOver(by: "Other Mac"))
        #expect(refused.status == -1 && !refused.unreachable && refused.refusal == .takenOver(by: "Other Mac"))
        let down = RemoteProcesses.failedRun(HostUnavailable())
        #expect(down.unreachable && down.refusal == nil)
        #expect(RemoteProcesses.failedRun(HostAccessError.notAttached).refusal == nil)
        let noRoot = try JSONDecoder().decode(HostRPC.WatchResumeParams.self, from: Data(#"{"watchID":1,"epoch":2,"after":3}"#.utf8))
        #expect(noRoot.root == nil)
        let batch = HostRPC.WatchBatch(watchID: 1, seq: 2, paths: ["/p/"])
        #expect(try reencoded(HostRPC.WatchBatch.self, from: try encoded(batch)) == (try encoded(batch)))
        let taken = HostRPC.TakenOver(root: "/p", by: "Mac")
        #expect(try JSONDecoder().decode(HostRPC.TakenOver.self, from: try encoded(taken)) == taken)
    }

    @Test func searchBatchIsCodable() throws {
        var facts = SearchSummaryFacts()
        facts.totalMatches = 3; facts.cappedFiles = true; facts.skipped = 2
        let match = SearchMatch(line: 4, lineStart: 30, range: 34..<39, preview: "let hello = 1", previewMatch: 4..<9)
        let batch = SearchBatch(files: [SearchFileResult(index: 0, path: "a.swift", matches: [match], isUTF8: true)], finished: facts)
        let message = HostRPC.SearchBatchMessage(searchID: 9, batch: batch)
        let back = try JSONDecoder().decode(HostRPC.SearchBatchMessage.self, from: try encoded(message))
        #expect(back.searchID == 9)
        #expect(back.batch.files == batch.files)
        #expect(back.batch.finished == facts)
        let open = try JSONDecoder().decode(SearchBatch.self, from: try encoded(SearchBatch(files: [])))
        #expect(open.files.isEmpty && open.finished == nil)
    }

    @Test func coreTypesAreCodable() throws {
        let entry = HostDirEntry(name: "a", isDirectory: false, isSymlink: true, isRegularFile: false)
        #expect(try JSONDecoder().decode(HostDirEntry.self, from: try encoded(entry)) == entry)
        for kind in [HostPathKind.missing, .file, .directory, .other] {
            #expect(try JSONDecoder().decode(HostPathKind.self, from: try encoded(kind)) == kind)
        }
        for outcome in [ReplaceOutcome.wrote(stamp), .moved(current: stamp)] {
            #expect(try JSONDecoder().decode(ReplaceOutcome.self, from: try encoded(outcome)) == outcome)
        }
        let run = HostRun(status: 2, stdout: Data([0, 255, 10]), stderr: Data("e".utf8), timedOut: true)
        let runBack = try JSONDecoder().decode(HostRun.self, from: try encoded(run))
        #expect(runBack.status == 2 && runBack.stdout == run.stdout && runBack.stderr == run.stderr && runBack.timedOut)
        guard case let .text(bytes, readStamp, truncated) = try JSONDecoder().decode(
            EditorFileRead.self, from: try encoded(EditorFileRead.text([104, 105], stamp, truncated: true))) else {
            Issue.record("not text"); return
        }
        #expect(bytes == [104, 105] && readStamp == stamp && truncated)
        for read in [EditorFileRead.unreadable, .binary] {
            let back = try JSONDecoder().decode(EditorFileRead.self, from: try encoded(read))
            switch (read, back) {
            case (.unreadable, .unreadable), (.binary, .binary): break
            default: Issue.record("changed in transit")
            }
        }
    }

    @Test func listingIsInlineUpToTheLimitAndABlobBeyond() async throws {
        let p = await BlobPair.make()
        let small = (0..<HostRPC.Listing<String>.inlineLimit).map { "f\($0)" }
        let inline = try await HostRPC.Listing.encode(small, blobs: p.storeA, over: p.blobA)
        #expect(inline.inline == small && inline.blob == nil)
        #expect(try await inline.decode(blobs: p.storeB) == small)
        let large = small + ["one more"]
        let spilled = try await HostRPC.Listing.encode(large, blobs: p.storeA, over: p.blobA)
        #expect(spilled.inline == nil && spilled.blob != nil)
        #expect(try await spilled.decode(blobs: p.storeB) == large)
        await #expect(throws: HostRPCError.blobMissing) { _ = try await JSONDecoder().decode(HostRPC.Listing<String>.self, from: Data("{}".utf8)).decode(blobs: p.storeB) }
        await p.a.close(); await p.b.close()
    }

    @Test func listingWithBothFormsIsRejected() throws {
        let both = Data(#"{"inline":["a"],"blob":{"id":1,"size":3}}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(HostRPC.Listing<String>.self, from: both) }
        let only = Data(#"{"inline":["a"]}"#.utf8)
        #expect(try JSONDecoder().decode(HostRPC.Listing<String>.self, from: only).inline == ["a"])
    }

    @Test func runOutputIsAlwaysBlobs() async throws {
        let p = await BlobPair.make()
        let run = HostRun(status: 3, stdout: Data([0, 1, 2, 255]), stderr: Data(), timedOut: false)
        let result = try await HostRPC.RunResult.make(run, blobs: p.storeA, over: p.blobA)
        #expect(result.output.size == 4 && result.stdoutLength == 4)
        let back = try await result.hostRun(blobs: p.storeB)
        #expect(back.status == 3 && back.stdout == run.stdout && back.stderr.isEmpty && !back.timedOut)
        await p.a.close(); await p.b.close()
    }

    @Test func readForEditingTextTravelsAsABlob() async throws {
        let p = await BlobPair.make()
        let read = EditorFileRead.text(Array("héllo".utf8), stamp, truncated: false)
        let result = try await HostRPC.ReadForEditingResult.make(read, blobs: p.storeA, over: p.blobA)
        #expect(result.data != nil)
        guard case let .text(bytes, readStamp, truncated) = try await result.editorFileRead(blobs: p.storeB) else { Issue.record("not text"); return }
        #expect(bytes == Array("héllo".utf8) && readStamp == stamp && !truncated)
        await p.a.close(); await p.b.close()
    }

    /// 120,000 paths (over 6 MB of JSON, more than the 4 MiB blob window) go as a blob. The client does not read channel 2
    /// at first, so its channel-2 inbox fills to the window and the server's send is stalled by mux flow control mid-transfer.
    /// Small calls on channel 1 (a real `JSONRPCConnection` pair over the mux) are answered meanwhile. Reading then finishes
    /// the transfer.
    @Test func largeListResultTravelsAsBlobAndSmallCallsAreNotBlocked() async throws {
        let p = await BlobPair.make(receiveOnA: false)
        let paths = (0..<120_000).map { "Sources/Module\($0 % 97)/Group\($0 % 13)/File\($0).swift" }
        let ctrlA = JSONRPCConnection(channel: await p.a.open(Handshake.controlChannel))
        let ctrlB = JSONRPCConnection(channel: await p.b.open(Handshake.controlChannel))
        let (started, startedSink) = AsyncStream<Void>.makeStream()
        await ctrlB.onRequest { method, _ in
            do {
                switch method {
                case HostRPC.Method.ping.rawValue: return .success(.object([:]))
                case HostRPC.Method.walkFiles.rawValue:
                    startedSink.yield()
                    let listing = try await HostRPC.Listing.encode(paths, blobs: p.storeB, over: p.blobB)
                    let result = HostRPC.WalkFilesResult(paths: listing, truncated: false)
                    return .success(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(result)))
                default: return .failure(JSONRPCError(code: -32601, message: "no"))
                }
            } catch { return .failure(JSONRPCError(code: -32000, message: "\(error)")) }
        }
        await ctrlA.start(); await ctrlB.start()

        let walk = Task { try await ctrlA.request(HostRPC.Method.walkFiles.rawValue, .object([:]), timeout: .seconds(60)) }
        _ = await started.first { true }
        // The blob (6 MB+) cannot finish while nobody reads channel 2: A's inbox for it is full (the window), so B stalls.
        let window = Handshake.Windows().blob
        #expect(await eventually { await p.a.inboxBytes(HostRPC.blobChannel) >= window })
        for _ in 0..<20 {
            let reply = try await within(5) { try await ctrlA.request(HostRPC.Method.ping.rawValue, nil) }
            #expect(reply == .object([:]))
        }
        #expect(await p.a.inboxBytes(HostRPC.blobChannel) >= window)

        await p.storeA.receive(from: p.blobA)
        let value = try await within(30) { try await walk.value }
        let result = try JSONDecoder().decode(HostRPC.WalkFilesResult.self, from: JSONEncoder().encode(value))
        #expect(result.paths.inline == nil && result.paths.blob != nil)
        #expect(try await result.paths.decode(blobs: p.storeA) == paths)
        await ctrlA.close(); await ctrlB.close()
        await p.a.close(); await p.b.close()
    }

    /// The replace-fault test hook is compiled into debug builds only: every mention of it in AlloyRemote's sources sits
    /// inside `#if DEBUG`, so a release save takes no extra lock.
    @Test func replaceFaultHookIsDebugOnly() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AlloyRemote")
        var mentions = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix(".swift") {
            var depth = 0, debug: [Bool] = []
            for line in try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("#if") { debug.append(t == "#if DEBUG"); depth += 1; continue }
                if t.hasPrefix("#endif") { _ = debug.popLast(); depth -= 1; continue }
                guard line.contains("failNextReplaces") || line.contains("takeReplaceFault") || line.contains("replaceFaults") else { continue }
                mentions += 1
                #expect(debug.contains(true), "\(name): \(t)")
            }
        }
        #expect(mentions >= 5, "the hook was found (\(mentions) mentions)")
    }
}
