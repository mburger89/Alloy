import Foundation
import Testing
@testable import AlloyCore

@Suite struct WireCodingTests {
    private let hunk = PatchHunk(oldStart: 1, oldLines: 2, newStart: 3, newLines: 4, lines: [" a", "-b", "+c"])
    private let json: JSONValue = .object(["k": .array([.number(1.5), .null, .bool(true), .string("s")])])

    /// One value per case. The exhaustive switch stops compiling when a case is added without a sample.
    private func samples(for message: InboundMessage) -> [InboundMessage] {
        switch message {
        case .systemInit:
            return [.systemInit(SystemInit(model: "m", permissionMode: "default", sessionID: "s", tools: ["Read"],
                                           slashCommands: ["/x"], skills: ["sk"], agents: ["ag"],
                                           terminalSlashCommands: ["/doctor"], claudeCodeVersion: "2.1", cwd: "/p")),
                    .systemInit(SystemInit(model: "", permissionMode: "", sessionID: "", tools: [], slashCommands: []))]
        case .delta:
            return [.delta(.blockStart(index: 1, kind: "text")), .delta(.text(index: 0, "hi")),
                    .delta(.thinking(index: 2, "hm", estimatedTokens: 7)),
                    .delta(.thinking(index: 2, "hm", estimatedTokens: nil)),
                    .delta(.toolInput(index: 3, partialJSON: "{\"a\"")), .delta(.blockStop(index: 4))]
        case .assistantBlock:
            return [.assistantBlock(messageID: "m", block: .text("t")),
                    .assistantBlock(messageID: "m", block: .thinking("th")),
                    .assistantBlock(messageID: "m", block: .toolUse(id: "i", name: "n", input: json, parentToolUseID: "p")),
                    .assistantBlock(messageID: "m", block: .toolUse(id: "i", name: "n", input: .null))]
        case .toolResult:
            let results: [ToolUseResult] = [
                .edit(filePath: "/a", originalFile: "o", hunks: [hunk]), .edit(filePath: "/a", originalFile: nil, hunks: []),
                .write(filePath: "/b", isCreate: true, content: "c", originalFile: nil, hunks: [hunk]),
                .message("failed"), .other(json), .none,
            ]
            return results.map {
                .toolResult(ToolResultMessage(toolUseID: "t", isError: true, text: "x", result: $0, raw: json,
                                              parentToolUseID: "p"))
            } + [.toolResult(ToolResultMessage(toolUseID: "t", isError: false, text: "", result: .none)),
                 // A raw result that is JSON null itself is not an absent one (B2): both survive the wire as they were.
                 .toolResult(ToolResultMessage(toolUseID: "t", isError: false, text: "", result: .none, raw: .null))]
        case .userEcho:
            return [.userEcho(text: "u", imageCount: 2, uuid: "id", isReplay: true),
                    .userEcho(text: "", imageCount: 0, uuid: nil, isReplay: false)]
        case .result:
            return [.result(TurnResult(subtype: "success", isError: false, costUSD: 0.25, inputTokens: 1, outputTokens: 2,
                                       sessionID: "s", terminalReason: "r", durationMS: 5, numTurns: 3,
                                       cacheCreationTokens: 4, cacheReadTokens: 5)),
                    .result(TurnResult(subtype: "", isError: true, costUSD: 0, inputTokens: 0, outputTokens: 0,
                                       sessionID: "", terminalReason: nil))]
        case .controlRequest:
            return [.controlRequest(ControlRequest(requestID: "r", kind: .canUseTool(
                        toolName: "Bash", input: json, description: "d", toolUseID: "u", suggestions: [json]))),
                    .controlRequest(ControlRequest(requestID: "r", kind: .canUseTool(
                        toolName: "Bash", input: .null, description: nil, toolUseID: nil, suggestions: []))),
                    .controlRequest(ControlRequest(requestID: "r", kind: .other(subtype: "hook", body: json)))]
        case .controlCancel: return [.controlCancel(requestID: "r")]
        case .permissionDenied: return [.permissionDenied(toolName: "t", toolUseID: "u", message: "m")]
        case .compactBoundary: return [.compactBoundary(preTokens: 9, postTokens: 1), .compactBoundary(preTokens: nil, postTokens: nil)]
        case .compactSummary: return [.compactSummary]
        case .usageUpdate:
            return [.usageUpdate(messageID: "m", input: 1, cacheCreation: 2, output: 3),
                    .usageUpdate(messageID: nil, input: nil, cacheCreation: nil, output: nil)]
        case .thinkingTokens: return [.thinkingTokens(12)]
        case .commandsChanged:
            return [.commandsChanged([SlashCommandInfo(name: "n", description: "d", argumentHint: "h"),
                                      SlashCommandInfo(name: "n", description: "", argumentHint: nil)]), .commandsChanged([])]
        case .statusChanged: return [.statusChanged(permissionMode: "plan"), .statusChanged(permissionMode: nil)]
        case .conversationReset: return [.conversationReset(newSessionID: "n")]
        case .localCommandOutput: return [.localCommandOutput(text: "out")]
        case .controlResponse:
            return [.controlResponse(requestID: "r", result: .success(json)),
                    .controlResponse(requestID: "r", result: .error(message: "m", code: "c")),
                    .controlResponse(requestID: "r", result: .error(message: "m", code: nil))]
        case .notice:
            return [.notice(kind: .warning, text: "w"), .notice(kind: .modelChanged, text: "")]
        case .agentState:
            let choices = [AgentChoice(id: "a", name: "A", description: "d"), AgentChoice(id: "b", name: "B")]
            return [.agentState(.modes(current: "a", available: choices)), .agentState(.models(current: nil, available: [])),
                    .agentState(.usage(SessionUsage(used: 1, size: 2, cost: 0.5, currency: "USD"))),
                    .agentState(.usage(SessionUsage()))]
        case .ignored: return [.ignored(type: "system/hook")]
        case .unknown: return [.unknown(type: "<malformed>")]
        }
    }

    private var everyInbound: [InboundMessage] {
        // Seed values: one per case, so `samples(for:)` expands each into its variants.
        let seeds: [InboundMessage] = [
            .systemInit(SystemInit(model: "", permissionMode: "", sessionID: "", tools: [], slashCommands: [])),
            .delta(.blockStop(index: 0)), .assistantBlock(messageID: "", block: .text("")),
            .toolResult(ToolResultMessage(toolUseID: "", isError: false, text: "", result: .none)),
            .userEcho(text: "", imageCount: 0, uuid: nil, isReplay: false),
            .result(TurnResult(subtype: "", isError: false, costUSD: 0, inputTokens: 0, outputTokens: 0, sessionID: "", terminalReason: nil)),
            .controlRequest(ControlRequest(requestID: "", kind: .other(subtype: "", body: .null))),
            .controlCancel(requestID: ""), .permissionDenied(toolName: "", toolUseID: "", message: ""),
            .compactBoundary(preTokens: nil, postTokens: nil), .compactSummary, .thinkingTokens(0), .commandsChanged([]),
            .usageUpdate(messageID: nil, input: nil, cacheCreation: nil, output: nil),
            .statusChanged(permissionMode: nil), .conversationReset(newSessionID: ""), .localCommandOutput(text: ""),
            .controlResponse(requestID: "", result: .success(.null)), .notice(kind: .error, text: ""),
            .agentState(.usage(SessionUsage())), .ignored(type: ""), .unknown(type: ""),
        ]
        return seeds.flatMap(samples(for:))
    }

    @Test func everyInboundCaseRoundTrips() throws {
        #expect(everyInbound.count > 40)
        for message in everyInbound {
            let event = ProcessEvent.message(message)
            let back = try WireCoding.decodeEvent(try WireCoding.encode(event))
            #expect(back == event)
        }
    }

    @Test func fixtureTranscriptsRoundTrip() throws {
        let urls = try #require(Bundle.module.urls(forResourcesWithExtension: "jsonl", subdirectory: "Fixtures"))
        var total = 0
        for url in urls {
            let data = try Data(contentsOf: url)
            for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
                let event = ProcessEvent.message(InboundDecoder.decode(Data(line)))
                let back = try WireCoding.decodeEvent(try WireCoding.encode(event))
                #expect(back == event, "\(url.lastPathComponent)")
                total += 1
            }
        }
        #expect(total > 100)
    }

    @Test func everyOutboundCaseRoundTrips() throws {
        let id = UUID()
        let messages: [OutboundMessage] = [
            .user(content: [.text("a"), .image(mediaType: "image/png", base64: "AAAA")], uuid: id, priority: .now),
            .user(content: [], uuid: id, priority: nil),
            .user(text: "t", uuid: id, priority: .later), .user(text: "t", uuid: id, priority: .next),
            .allow(requestID: "r", updatedInput: json), .allow(requestID: "r", updatedInput: .null, updatedPermissions: [json]),
            .deny(requestID: "r", message: "no"),
            .control(requestID: "r", .interrupt), .control(requestID: "r", .initialize),
            .control(requestID: "r", .setPermissionMode("plan")), .control(requestID: "r", .setModel("m")),
            .control(requestID: "r", .setEffort("high")), .control(requestID: "r", .setEffort(nil)),
            .control(requestID: "r", .cancelAsyncMessage(id)),
            .controlError(requestID: "r", message: "m"),
        ]
        for message in messages {
            #expect(try WireCoding.decodeOutbound(try WireCoding.encode(message)) == message)
        }
        // The CLI line is what the agent sees: it must be identical after the trip.
        let m = OutboundMessage.allow(requestID: "r", updatedInput: json, updatedPermissions: [.object(["destination": .string("session")])])
        let echoed = try WireCoding.decodeOutbound(try WireCoding.encode(m))
        #expect(echoed.line() == m.line())
    }

    @Test func exitedEventRoundTrips() throws {
        for status in [Int32(0), 1, -9, Int32.max] {
            let event = ProcessEvent.exited(status: status, stderrTail: "boom\nline \"2\" é")
            #expect(try WireCoding.decodeEvent(try WireCoding.encode(event)) == event)
        }
    }

    @Test func encodingIsStableAndDiscriminated() throws {
        let data = try WireCoding.encode(ProcessEvent.exited(status: 2, stderrTail: "x"))
        #expect(String(decoding: data, as: UTF8.self) == #"{"status":2,"stderrTail":"x","type":"exited"}"#)
        #expect(throws: (any Error).self) { try WireCoding.decodeEvent(Data(#"{"type":"bogus"}"#.utf8)) }
    }

    @Test func launchConfigurationRoundTripsAndArgumentsMatch() throws {
        let full = LaunchConfiguration(
            executable: URL(fileURLWithPath: "/usr/local/bin/claude"), projectDirectory: URL(fileURLWithPath: "/srv/my project"),
            sessionID: UUID(), resume: true, resumeID: "abc", settingsArgument: "/tmp/s.json", mcpConfigArgument: "/tmp/m.json",
            loginPATH: "/usr/bin", appendSystemPrompt: "be brief", allowedTools: ["Read", "Edit"], forkSession: true)
        var forked = full
        forked.resumeSessionAt = "uuid-1"
        forked.effort = "high"
        let bare = LaunchConfiguration(executable: URL(fileURLWithPath: "/c"), projectDirectory: URL(fileURLWithPath: "/p"),
                                       sessionID: UUID(), resume: false)
        for original in [full, forked, bare] {
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(LaunchConfiguration.self, from: data)
            #expect(decoded == original)
            #expect(decoded.arguments() == original.arguments())
            #expect(String(decoding: data, as: UTF8.self).contains("file://") == false)
        }
    }

    private func decoded(_ json: String) throws -> ProcessEvent { try WireCoding.decodeEvent(Data(json.utf8)) }

    @Test func unknownDiscriminatorsDegradeInsteadOfThrowing() throws {
        #expect(try decoded(#"{"type":"message","message":{"type":"someFutureCase","x":1}}"#)
                == .message(.unknown(type: "someFutureCase")))
        // Nested enums with no honest fallback turn the whole message into `.unknown`.
        #expect(try decoded(#"{"type":"message","message":{"type":"delta","value":{"type":"future","index":0}}}"#)
                == .message(.unknown(type: "delta")))
        #expect(try decoded(#"{"type":"message","message":{"type":"assistantBlock","messageID":"m","block":{"type":"future"}}}"#)
                == .message(.unknown(type: "assistantBlock")))
        #expect(try decoded(#"{"type":"message","message":{"type":"controlResponse","requestID":"r","result":{"type":"future"}}}"#)
                == .message(.unknown(type: "controlResponse")))
        #expect(try decoded(#"{"type":"message","message":{"type":"agentState","value":{"type":"future"}}}"#)
                == .message(.unknown(type: "agentState")))
        // Fallbacks that keep the message.
        #expect(try decoded(#"{"type":"message","message":{"type":"notice","kind":"future","text":"t"}}"#)
                == .message(.notice(kind: .commandOutput, text: "t")))
        #expect(try decoded(#"{"type":"message","message":{"type":"toolResult","value":{"toolUseID":"t","result":{"type":"future"}}}}"#)
                == .message(.toolResult(ToolResultMessage(toolUseID: "t", isError: false, text: "", result: .none))))
        #expect(try WireCoding.decodeOutbound(Data(#"{"type":"user","content":[],"uuid":"\#(UUID().uuidString)","priority":"future"}"#.utf8))
                .priorityForTest == .next)
        // OutboundMessage stays strict.
        #expect(throws: (any Error).self) { try WireCoding.decodeOutbound(Data(#"{"type":"future"}"#.utf8)) }
    }

    @Test func olderPayloadsMissingFieldsDecodeWithDefaults() throws {
        #expect(try decoded(#"{"type":"message","message":{"type":"systemInit","value":{}}}"#)
                == .message(.systemInit(SystemInit(model: "", permissionMode: "", sessionID: "", tools: [], slashCommands: []))))
        #expect(try decoded(#"{"type":"message","message":{"type":"result","value":{"sessionID":"s"}}}"#)
                == .message(.result(TurnResult(subtype: "", isError: false, costUSD: 0, inputTokens: 0, outputTokens: 0,
                                               sessionID: "s", terminalReason: nil))))
        #expect(try decoded(#"{"type":"message","message":{"type":"agentState","value":{"type":"usage","usage":{}}}}"#)
                == .message(.agentState(.usage(SessionUsage()))))
        #expect(try decoded(#"{"type":"message","message":{"type":"commandsChanged","commands":[{"name":"n"}]}}"#)
                == .message(.commandsChanged([SlashCommandInfo(name: "n", description: "", argumentHint: nil)])))
        #expect(try decoded(#"{"type":"message","message":{"type":"controlRequest","value":{"requestID":"r","kind":{"type":"canUseTool","toolName":"B","input":null,"suggestions":[]}}}}"#)
                == .message(.controlRequest(ControlRequest(requestID: "r", kind: .canUseTool(
                    toolName: "B", input: .null, description: nil, toolUseID: nil, suggestions: [])))))
    }
}

private extension OutboundMessage {
    var priorityForTest: Priority? { if case .user(_, _, let p) = self { p } else { nil } }
}
