@testable import AlloyCore
@testable import AlloyKit
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing

/// The AlloyKit services (plugin project access, composer attachments, rename) on a host whose paths never exist locally.
@MainActor
@Suite(.serialized) struct HostStoreServicesKitTests {
    private static let id = "dev.test.hostproject"

    private func remoteRig(files: [String: String]) throws -> (PluginRig, real: URL) {
        let (host, v, r) = TranslatingHost.make()
        for (name, text) in files {
            let url = r.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let rig = Rig(remote: (host, v, r))
        return (PluginRig(rig: rig, pathDirs: [fakePluginDirectory, "/usr/bin", "/bin"]), r)
    }

    @Test func pluginProjectWriteThroughHost() async throws {
        let (p, real) = try remoteRig(files: ["notes.txt": "one\n"])
        let read = await p.coordinator.answerRequest(from: Self.id, "project/read", .object(["path": .string("notes.txt")]))
        guard case .success(let value) = read else { Issue.record("read failed: \(read)"); return }
        #expect(value["text"]?.stringValue == "one\n")
        let wrote = await p.coordinator.answerRequest(from: Self.id, "project/write",
                                                      .object(["path": .string("sub/new.txt"), "text": .string("fresh\n")]))
        guard case .success = wrote else { Issue.record("write failed: \(wrote)"); return }
        #expect(try String(contentsOf: real.appendingPathComponent("sub/new.txt"), encoding: .utf8) == "fresh\n")
    }

    @Test func composerAttachmentReadThroughHost() async throws {
        let (p, real) = try remoteRig(files: [:])
        // A tiny PNG inside the remote project: only the host can read it.
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!
        try png.write(to: real.appendingPathComponent("pic.png"))
        let ws = p.rig.workspace
        await ws.prepareStore()
        let session = await ws.newSession(name: "A")
        let model = ComposerModel(workspace: ws, sessionID: session.id)
        model.handleDrop(fileURLs: [p.rig.root.appendingPathComponent("pic.png")])
        for _ in 0..<20_000 where model.attachments.isEmpty && model.error == nil { await Task.yield(); try await Task.sleep(nanoseconds: 100_000) }
        #expect(model.error == nil)
        #expect(model.attachments.count == 1)
    }

    @Test func renameEditsThroughHost() async throws {
        let (p, real) = try remoteRig(files: ["a.swift": "let old = 1\n"])
        let ws = p.rig.workspace
        let uri = p.rig.root.appendingPathComponent("a.swift").absoluteString
        let edit: JSONValue = .object(["changes": .object([uri: .array([.object([
            "range": .object(["start": .object(["line": .number(0), "character": .number(4)]),
                              "end": .object(["line": .number(0), "character": .number(7)])]),
            "newText": .string("new")])])])])
        let read = await ws.readEditTargets(edit)
        #expect(read["a.swift"].map { String(decoding: $0, as: UTF8.self) } == "let old = 1\n")
        _ = real
    }
}
