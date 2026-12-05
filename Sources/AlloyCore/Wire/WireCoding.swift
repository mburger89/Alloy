import Foundation

/// The JSON wire format between the host daemon and the laptop for agent sessions: the daemon streams
/// `ProcessEvent`s, the laptop sends `OutboundMessage`s. Every enum below carries a `type` discriminator and explicit
/// keys, so the format does not depend on how the compiler synthesizes enum coding. Round trips are lossless.
public enum WireCoding {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    private static let decoder = JSONDecoder()

    public static func encode(_ event: ProcessEvent) throws -> Data { try encoder.encode(event) }
    public static func decodeEvent(_ data: Data) throws -> ProcessEvent { try decoder.decode(ProcessEvent.self, from: data) }
    public static func encode(_ message: OutboundMessage) throws -> Data { try encoder.encode(message) }
    public static func decodeOutbound(_ data: Data) throws -> OutboundMessage { try decoder.decode(OutboundMessage.self, from: data) }

    /// Thrown for a discriminator this build does not know (a newer peer). `InboundMessage` turns it into `.unknown`.
    struct UnknownWireType: Error { var type: String }

    fileprivate static func unknownType<K: CodingKey>(_ type: String, in container: KeyedDecodingContainer<K>) -> Error {
        UnknownWireType(type: type)
    }
}

// MARK: - ProcessEvent

extension ProcessEvent: Codable {
    private enum CodingKeys: String, CodingKey { case type, message, status, stderrTail }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "message": self = .message(try c.decode(InboundMessage.self, forKey: .message))
        case "exited": self = .exited(status: try c.decode(Int32.self, forKey: .status),
                                      stderrTail: try c.decode(String.self, forKey: .stderrTail))
        case let other: throw WireCoding.unknownType(other, in: c)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .message(let m):
            try c.encode("message", forKey: .type)
            try c.encode(m, forKey: .message)
        case .exited(let status, let tail):
            try c.encode("exited", forKey: .type)
            try c.encode(status, forKey: .status)
            try c.encode(tail, forKey: .stderrTail)
        }
    }
}

// MARK: - InboundMessage

extension InboundMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, value, messageID, block, text, imageCount, uuid, isReplay, requestID, toolName, toolUseID, message
        case preTokens, postTokens, permissionMode, newSessionID, kind, result, tokens, commands
        case input, cacheCreation, output
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        // A newer peer's case, or a nested enum with no safe fallback, becomes `.unknown` instead of an error.
        do { self = try Self.decodeCase(type, from: c) } catch is WireCoding.UnknownWireType { self = .unknown(type: type) }
    }

    private static func decodeCase(_ type: String, from c: KeyedDecodingContainer<CodingKeys>) throws -> InboundMessage {
        let self_: InboundMessage
        switch type {
        case "systemInit": self_ = .systemInit(try c.decode(SystemInit.self, forKey: .value))
        case "delta": self_ = .delta(try c.decode(StreamDelta.self, forKey: .value))
        case "assistantBlock":
            self_ = .assistantBlock(messageID: try c.decode(String.self, forKey: .messageID),
                                   block: try c.decode(ContentBlock.self, forKey: .block))
        case "toolResult": self_ = .toolResult(try c.decode(ToolResultMessage.self, forKey: .value))
        case "userEcho":
            self_ = .userEcho(text: try c.decode(String.self, forKey: .text), imageCount: try c.decode(Int.self, forKey: .imageCount),
                             uuid: try c.decodeIfPresent(String.self, forKey: .uuid),
                             isReplay: try c.decode(Bool.self, forKey: .isReplay))
        case "result": self_ = .result(try c.decode(TurnResult.self, forKey: .value))
        case "controlRequest": self_ = .controlRequest(try c.decode(ControlRequest.self, forKey: .value))
        case "controlCancel": self_ = .controlCancel(requestID: try c.decode(String.self, forKey: .requestID))
        case "permissionDenied":
            self_ = .permissionDenied(toolName: try c.decode(String.self, forKey: .toolName),
                                     toolUseID: try c.decode(String.self, forKey: .toolUseID),
                                     message: try c.decode(String.self, forKey: .message))
        case "compactBoundary":
            self_ = .compactBoundary(preTokens: try c.decodeIfPresent(Int.self, forKey: .preTokens),
                                    postTokens: try c.decodeIfPresent(Int.self, forKey: .postTokens))
        case "compactSummary": self_ = .compactSummary
        case "thinkingTokens": self_ = .thinkingTokens(try c.decode(Int.self, forKey: .tokens))
        case "commandsChanged": self_ = .commandsChanged(try c.decode([SlashCommandInfo].self, forKey: .commands))
        case "statusChanged": self_ = .statusChanged(permissionMode: try c.decodeIfPresent(String.self, forKey: .permissionMode))
        case "conversationReset": self_ = .conversationReset(newSessionID: try c.decode(String.self, forKey: .newSessionID))
        case "localCommandOutput": self_ = .localCommandOutput(text: try c.decode(String.self, forKey: .text))
        case "controlResponse":
            self_ = .controlResponse(requestID: try c.decode(String.self, forKey: .requestID),
                                    result: try c.decode(ControlResult.self, forKey: .result))
        case "notice":
            self_ = .notice(kind: try c.decode(NoticeKind.self, forKey: .kind), text: try c.decode(String.self, forKey: .text))
        case "usageUpdate":
            self_ = .usageUpdate(messageID: try c.decodeIfPresent(String.self, forKey: .messageID),
                                 input: try c.decodeIfPresent(Int.self, forKey: .input),
                                 cacheCreation: try c.decodeIfPresent(Int.self, forKey: .cacheCreation),
                                 output: try c.decodeIfPresent(Int.self, forKey: .output))
        case "agentState": self_ = .agentState(try c.decode(AgentStateUpdate.self, forKey: .value))
        case "ignored": self_ = .ignored(type: try c.decode(String.self, forKey: .kind))
        case "unknown": self_ = .unknown(type: try c.decode(String.self, forKey: .kind))
        case let other: throw WireCoding.unknownType(other, in: c)
        }
        return self_
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .systemInit(let v): try c.encode("systemInit", forKey: .type); try c.encode(v, forKey: .value)
        case .delta(let v): try c.encode("delta", forKey: .type); try c.encode(v, forKey: .value)
        case .assistantBlock(let id, let block):
            try c.encode("assistantBlock", forKey: .type)
            try c.encode(id, forKey: .messageID)
            try c.encode(block, forKey: .block)
        case .toolResult(let v): try c.encode("toolResult", forKey: .type); try c.encode(v, forKey: .value)
        case .userEcho(let text, let images, let uuid, let isReplay):
            try c.encode("userEcho", forKey: .type)
            try c.encode(text, forKey: .text)
            try c.encode(images, forKey: .imageCount)
            try c.encodeIfPresent(uuid, forKey: .uuid)
            try c.encode(isReplay, forKey: .isReplay)
        case .result(let v): try c.encode("result", forKey: .type); try c.encode(v, forKey: .value)
        case .controlRequest(let v): try c.encode("controlRequest", forKey: .type); try c.encode(v, forKey: .value)
        case .controlCancel(let id): try c.encode("controlCancel", forKey: .type); try c.encode(id, forKey: .requestID)
        case .permissionDenied(let tool, let useID, let message):
            try c.encode("permissionDenied", forKey: .type)
            try c.encode(tool, forKey: .toolName)
            try c.encode(useID, forKey: .toolUseID)
            try c.encode(message, forKey: .message)
        case .compactBoundary(let pre, let post):
            try c.encode("compactBoundary", forKey: .type)
            try c.encodeIfPresent(pre, forKey: .preTokens)
            try c.encodeIfPresent(post, forKey: .postTokens)
        case .compactSummary: try c.encode("compactSummary", forKey: .type)
        case .usageUpdate(let id, let input, let cacheCreation, let output):
            try c.encode("usageUpdate", forKey: .type)
            try c.encodeIfPresent(id, forKey: .messageID)
            try c.encodeIfPresent(input, forKey: .input)
            try c.encodeIfPresent(cacheCreation, forKey: .cacheCreation)
            try c.encodeIfPresent(output, forKey: .output)
        case .thinkingTokens(let n): try c.encode("thinkingTokens", forKey: .type); try c.encode(n, forKey: .tokens)
        case .commandsChanged(let v): try c.encode("commandsChanged", forKey: .type); try c.encode(v, forKey: .commands)
        case .statusChanged(let mode):
            try c.encode("statusChanged", forKey: .type)
            try c.encodeIfPresent(mode, forKey: .permissionMode)
        case .conversationReset(let id): try c.encode("conversationReset", forKey: .type); try c.encode(id, forKey: .newSessionID)
        case .localCommandOutput(let text): try c.encode("localCommandOutput", forKey: .type); try c.encode(text, forKey: .text)
        case .controlResponse(let id, let result):
            try c.encode("controlResponse", forKey: .type)
            try c.encode(id, forKey: .requestID)
            try c.encode(result, forKey: .result)
        case .notice(let kind, let text):
            try c.encode("notice", forKey: .type)
            try c.encode(kind, forKey: .kind)
            try c.encode(text, forKey: .text)
        case .agentState(let v): try c.encode("agentState", forKey: .type); try c.encode(v, forKey: .value)
        case .ignored(let t): try c.encode("ignored", forKey: .type); try c.encode(t, forKey: .kind)
        case .unknown(let t): try c.encode("unknown", forKey: .type); try c.encode(t, forKey: .kind)
        }
    }
}

// An unknown delta kind throws, so the enclosing InboundMessage becomes `.unknown`: a made-up delta would corrupt the stream.
extension StreamDelta: Codable {
    private enum CodingKeys: String, CodingKey { case type, index, kind, text, estimatedTokens, partialJSON }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let index = try c.decode(Int.self, forKey: .index)
        switch try c.decode(String.self, forKey: .type) {
        case "blockStart": self = .blockStart(index: index, kind: try c.decode(String.self, forKey: .kind))
        case "text": self = .text(index: index, try c.decode(String.self, forKey: .text))
        case "thinking":
            self = .thinking(index: index, try c.decode(String.self, forKey: .text),
                             estimatedTokens: try c.decodeIfPresent(Int.self, forKey: .estimatedTokens))
        case "toolInput": self = .toolInput(index: index, partialJSON: try c.decode(String.self, forKey: .partialJSON))
        case "blockStop": self = .blockStop(index: index)
        case let other: throw WireCoding.unknownType(other, in: c)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .blockStart(let i, let kind):
            try c.encode("blockStart", forKey: .type); try c.encode(i, forKey: .index); try c.encode(kind, forKey: .kind)
        case .text(let i, let t):
            try c.encode("text", forKey: .type); try c.encode(i, forKey: .index); try c.encode(t, forKey: .text)
        case .thinking(let i, let t, let tokens):
            try c.encode("thinking", forKey: .type); try c.encode(i, forKey: .index); try c.encode(t, forKey: .text)
            try c.encodeIfPresent(tokens, forKey: .estimatedTokens)
        case .toolInput(let i, let json):
            try c.encode("toolInput", forKey: .type); try c.encode(i, forKey: .index); try c.encode(json, forKey: .partialJSON)
        case .blockStop(let i):
            try c.encode("blockStop", forKey: .type); try c.encode(i, forKey: .index)
        }
    }
}

// An unknown block kind throws, so the enclosing InboundMessage becomes `.unknown`: there is nothing honest to render.
extension ContentBlock: Codable {
    private enum CodingKeys: String, CodingKey { case type, text, id, name, input, parentToolUseID }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "text": self = .text(try c.decode(String.self, forKey: .text))
        case "thinking": self = .thinking(try c.decode(String.self, forKey: .text))
        case "toolUse":
            self = .toolUse(id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
                            input: try c.decode(JSONValue.self, forKey: .input),
                            parentToolUseID: try c.decodeIfPresent(String.self, forKey: .parentToolUseID))
        case let other: throw WireCoding.unknownType(other, in: c)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let t): try c.encode("text", forKey: .type); try c.encode(t, forKey: .text)
        case .thinking(let t): try c.encode("thinking", forKey: .type); try c.encode(t, forKey: .text)
        case .toolUse(let id, let name, let input, let parent):
            try c.encode("toolUse", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(name, forKey: .name)
            try c.encode(input, forKey: .input)
            try c.encodeIfPresent(parent, forKey: .parentToolUseID)
        }
    }
}

extension ToolUseResult: Codable {
    private enum CodingKeys: String, CodingKey { case type, filePath, originalFile, hunks, isCreate, content, text, value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "edit":
            self = .edit(filePath: try c.decode(String.self, forKey: .filePath),
                         originalFile: try c.decodeIfPresent(String.self, forKey: .originalFile),
                         hunks: try c.decode([PatchHunk].self, forKey: .hunks))
        case "write":
            self = .write(filePath: try c.decode(String.self, forKey: .filePath), isCreate: try c.decode(Bool.self, forKey: .isCreate),
                          content: try c.decode(String.self, forKey: .content),
                          originalFile: try c.decodeIfPresent(String.self, forKey: .originalFile),
                          hunks: try c.decode([PatchHunk].self, forKey: .hunks))
        case "message": self = .message(try c.decode(String.self, forKey: .text))
        case "other": self = .other(try c.decode(JSONValue.self, forKey: .value))
        case "none": self = .none
        // A newer result shape: the tool result text still reaches the transcript, so degrade to no structured result.
        default: self = .none
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .edit(let path, let original, let hunks):
            try c.encode("edit", forKey: .type)
            try c.encode(path, forKey: .filePath)
            try c.encodeIfPresent(original, forKey: .originalFile)
            try c.encode(hunks, forKey: .hunks)
        case .write(let path, let isCreate, let content, let original, let hunks):
            try c.encode("write", forKey: .type)
            try c.encode(path, forKey: .filePath)
            try c.encode(isCreate, forKey: .isCreate)
            try c.encode(content, forKey: .content)
            try c.encodeIfPresent(original, forKey: .originalFile)
            try c.encode(hunks, forKey: .hunks)
        case .message(let t): try c.encode("message", forKey: .type); try c.encode(t, forKey: .text)
        case .other(let v): try c.encode("other", forKey: .type); try c.encode(v, forKey: .value)
        case .none: try c.encode("none", forKey: .type)
        }
    }
}

extension ToolResultMessage {
    private enum CodingKeys: String, CodingKey { case toolUseID, isError, text, result, raw, parentToolUseID }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // `raw` can be JSON null itself, which `decodeIfPresent` would read as absent.
        self.init(toolUseID: try c.decode(String.self, forKey: .toolUseID), isError: try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false,
                  text: try c.decodeIfPresent(String.self, forKey: .text) ?? "",
                  result: try c.decodeIfPresent(ToolUseResult.self, forKey: .result) ?? .none,
                  raw: c.contains(.raw) ? try c.decode(JSONValue.self, forKey: .raw) : nil,
                  parentToolUseID: try c.decodeIfPresent(String.self, forKey: .parentToolUseID))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(toolUseID, forKey: .toolUseID)
        try c.encode(isError, forKey: .isError)
        try c.encode(text, forKey: .text)
        try c.encode(result, forKey: .result)
        try c.encodeIfPresent(raw, forKey: .raw)
        try c.encodeIfPresent(parentToolUseID, forKey: .parentToolUseID)
    }
}

// An unknown request kind throws, so the enclosing InboundMessage becomes `.unknown`.
extension ControlRequest.Kind: Codable {
    private enum CodingKeys: String, CodingKey { case type, toolName, input, description, toolUseID, suggestions, subtype, body }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "canUseTool":
            self = .canUseTool(toolName: try c.decode(String.self, forKey: .toolName), input: try c.decode(JSONValue.self, forKey: .input),
                               description: try c.decodeIfPresent(String.self, forKey: .description),
                               toolUseID: try c.decodeIfPresent(String.self, forKey: .toolUseID),
                               suggestions: try c.decode([JSONValue].self, forKey: .suggestions))
        case "other": self = .other(subtype: try c.decode(String.self, forKey: .subtype), body: try c.decode(JSONValue.self, forKey: .body))
        case let other: throw WireCoding.unknownType(other, in: c)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .canUseTool(let tool, let input, let description, let useID, let suggestions):
            try c.encode("canUseTool", forKey: .type)
            try c.encode(tool, forKey: .toolName)
            try c.encode(input, forKey: .input)
            try c.encodeIfPresent(description, forKey: .description)
            try c.encodeIfPresent(useID, forKey: .toolUseID)
            try c.encode(suggestions, forKey: .suggestions)
        case .other(let subtype, let body):
            try c.encode("other", forKey: .type)
            try c.encode(subtype, forKey: .subtype)
            try c.encode(body, forKey: .body)
        }
    }
}

// An unknown result throws, so the enclosing InboundMessage becomes `.unknown`: neither success nor error is honest.
extension ControlResult: Codable {
    private enum CodingKeys: String, CodingKey { case type, value, message, code }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "success": self = .success(try c.decode(JSONValue.self, forKey: .value))
        case "error":
            self = .error(message: try c.decode(String.self, forKey: .message), code: try c.decodeIfPresent(String.self, forKey: .code))
        case let other: throw WireCoding.unknownType(other, in: c)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .success(let v): try c.encode("success", forKey: .type); try c.encode(v, forKey: .value)
        case .error(let message, let code):
            try c.encode("error", forKey: .type)
            try c.encode(message, forKey: .message)
            try c.encodeIfPresent(code, forKey: .code)
        }
    }
}

// An unknown state update throws, so the enclosing InboundMessage becomes `.unknown`; the UI keeps its previous state.
extension AgentStateUpdate: Codable {
    private enum CodingKeys: String, CodingKey { case type, current, available, usage }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "modes":
            self = .modes(current: try c.decodeIfPresent(String.self, forKey: .current),
                          available: try c.decode([AgentChoice].self, forKey: .available))
        case "models":
            self = .models(current: try c.decodeIfPresent(String.self, forKey: .current),
                           available: try c.decode([AgentChoice].self, forKey: .available))
        case "usage": self = .usage(try c.decode(SessionUsage.self, forKey: .usage))
        case let other: throw WireCoding.unknownType(other, in: c)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .modes(let current, let available):
            try c.encode("modes", forKey: .type)
            try c.encodeIfPresent(current, forKey: .current)
            try c.encode(available, forKey: .available)
        case .models(let current, let available):
            try c.encode("models", forKey: .type)
            try c.encodeIfPresent(current, forKey: .current)
            try c.encode(available, forKey: .available)
        case .usage(let u): try c.encode("usage", forKey: .type); try c.encode(u, forKey: .usage)
        }
    }
}

// MARK: - OutboundMessage

extension UserContent: Codable {
    private enum CodingKeys: String, CodingKey { case type, text, mediaType, base64 }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "text": self = .text(try c.decode(String.self, forKey: .text))
        case "image": self = .image(mediaType: try c.decode(String.self, forKey: .mediaType), base64: try c.decode(String.self, forKey: .base64))
        case let other: throw WireCoding.unknownType(other, in: c)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let t): try c.encode("text", forKey: .type); try c.encode(t, forKey: .text)
        case .image(let mediaType, let base64):
            try c.encode("image", forKey: .type)
            try c.encode(mediaType, forKey: .mediaType)
            try c.encode(base64, forKey: .base64)
        }
    }
}

extension ControlSubtype: Codable {
    private enum CodingKeys: String, CodingKey { case type, value, uuid }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "interrupt": self = .interrupt
        case "initialize": self = .initialize
        case "setPermissionMode": self = .setPermissionMode(try c.decode(String.self, forKey: .value))
        case "setModel": self = .setModel(try c.decode(String.self, forKey: .value))
        case "setEffort": self = .setEffort(try c.decodeIfPresent(String.self, forKey: .value))
        case "cancelAsyncMessage": self = .cancelAsyncMessage(try c.decode(UUID.self, forKey: .uuid))
        case let other: throw WireCoding.unknownType(other, in: c)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .interrupt: try c.encode("interrupt", forKey: .type)
        case .initialize: try c.encode("initialize", forKey: .type)
        case .setPermissionMode(let m): try c.encode("setPermissionMode", forKey: .type); try c.encode(m, forKey: .value)
        case .setModel(let m): try c.encode("setModel", forKey: .type); try c.encode(m, forKey: .value)
        case .setEffort(let e): try c.encode("setEffort", forKey: .type); try c.encodeIfPresent(e, forKey: .value)
        case .cancelAsyncMessage(let id): try c.encode("cancelAsyncMessage", forKey: .type); try c.encode(id, forKey: .uuid)
        }
    }
}

extension OutboundMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, content, uuid, priority, requestID, updatedInput, updatedPermissions, message, subtype
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "user":
            self = .user(content: try c.decode([UserContent].self, forKey: .content), uuid: try c.decode(UUID.self, forKey: .uuid),
                         priority: try c.decodeIfPresent(Priority.self, forKey: .priority))
        case "allow":
            self = .allow(requestID: try c.decode(String.self, forKey: .requestID),
                          updatedInput: try c.decode(JSONValue.self, forKey: .updatedInput),
                          updatedPermissions: try c.decodeIfPresent([JSONValue].self, forKey: .updatedPermissions))
        case "deny":
            self = .deny(requestID: try c.decode(String.self, forKey: .requestID), message: try c.decode(String.self, forKey: .message))
        case "control":
            self = .control(requestID: try c.decode(String.self, forKey: .requestID),
                            try c.decode(ControlSubtype.self, forKey: .subtype))
        case "controlError":
            self = .controlError(requestID: try c.decode(String.self, forKey: .requestID),
                                 message: try c.decode(String.self, forKey: .message))
        case let other: throw WireCoding.unknownType(other, in: c)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .user(let content, let uuid, let priority):
            try c.encode("user", forKey: .type)
            try c.encode(content, forKey: .content)
            try c.encode(uuid, forKey: .uuid)
            try c.encodeIfPresent(priority, forKey: .priority)
        case .allow(let id, let input, let permissions):
            try c.encode("allow", forKey: .type)
            try c.encode(id, forKey: .requestID)
            try c.encode(input, forKey: .updatedInput)
            try c.encodeIfPresent(permissions, forKey: .updatedPermissions)
        case .deny(let id, let message):
            try c.encode("deny", forKey: .type); try c.encode(id, forKey: .requestID); try c.encode(message, forKey: .message)
        case .control(let id, let subtype):
            try c.encode("control", forKey: .type); try c.encode(id, forKey: .requestID); try c.encode(subtype, forKey: .subtype)
        case .controlError(let id, let message):
            try c.encode("controlError", forKey: .type); try c.encode(id, forKey: .requestID); try c.encode(message, forKey: .message)
        }
    }
}

// MARK: - Fallbacks for raw-value enums

extension NoticeKind {
    // A newer kind shows as neutral command output rather than failing the line.
    public init(from decoder: Decoder) throws {
        self = NoticeKind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .commandOutput
    }
}

extension Priority {
    // A newer priority queues as `.next`, the default position for a message sent mid-turn.
    public init(from decoder: Decoder) throws {
        self = Priority(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .next
    }
}

// MARK: - Structs: explicit keys, tolerant of older peers (missing fields take their defaults)

extension SystemInit {
    private enum CodingKeys: String, CodingKey {
        case model, permissionMode, sessionID, tools, slashCommands, skills, agents, terminalSlashCommands, claudeCodeVersion, cwd
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(model: try c.decodeIfPresent(String.self, forKey: .model) ?? "",
                  permissionMode: try c.decodeIfPresent(String.self, forKey: .permissionMode) ?? "",
                  sessionID: try c.decodeIfPresent(String.self, forKey: .sessionID) ?? "",
                  tools: try c.decodeIfPresent([String].self, forKey: .tools) ?? [],
                  slashCommands: try c.decodeIfPresent([String].self, forKey: .slashCommands) ?? [],
                  skills: try c.decodeIfPresent([String].self, forKey: .skills) ?? [],
                  agents: try c.decodeIfPresent([String].self, forKey: .agents) ?? [],
                  terminalSlashCommands: try c.decodeIfPresent([String].self, forKey: .terminalSlashCommands) ?? [],
                  claudeCodeVersion: try c.decodeIfPresent(String.self, forKey: .claudeCodeVersion),
                  cwd: try c.decodeIfPresent(String.self, forKey: .cwd))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(model, forKey: .model)
        try c.encode(permissionMode, forKey: .permissionMode)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(tools, forKey: .tools)
        try c.encode(slashCommands, forKey: .slashCommands)
        try c.encode(skills, forKey: .skills)
        try c.encode(agents, forKey: .agents)
        try c.encode(terminalSlashCommands, forKey: .terminalSlashCommands)
        try c.encodeIfPresent(claudeCodeVersion, forKey: .claudeCodeVersion)
        try c.encodeIfPresent(cwd, forKey: .cwd)
    }
}

extension TurnResult {
    private enum CodingKeys: String, CodingKey {
        case subtype, isError, costUSD, inputTokens, outputTokens, sessionID, terminalReason, durationMS, numTurns
        case cacheCreationTokens, cacheReadTokens
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(subtype: try c.decodeIfPresent(String.self, forKey: .subtype) ?? "",
                  isError: try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false,
                  costUSD: try c.decodeIfPresent(Double.self, forKey: .costUSD) ?? 0,
                  inputTokens: try c.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0,
                  outputTokens: try c.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0,
                  sessionID: try c.decodeIfPresent(String.self, forKey: .sessionID) ?? "",
                  terminalReason: try c.decodeIfPresent(String.self, forKey: .terminalReason),
                  durationMS: try c.decodeIfPresent(Int.self, forKey: .durationMS),
                  numTurns: try c.decodeIfPresent(Int.self, forKey: .numTurns),
                  cacheCreationTokens: try c.decodeIfPresent(Int.self, forKey: .cacheCreationTokens) ?? 0,
                  cacheReadTokens: try c.decodeIfPresent(Int.self, forKey: .cacheReadTokens) ?? 0)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(subtype, forKey: .subtype)
        try c.encode(isError, forKey: .isError)
        try c.encode(costUSD, forKey: .costUSD)
        try c.encode(inputTokens, forKey: .inputTokens)
        try c.encode(outputTokens, forKey: .outputTokens)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encodeIfPresent(terminalReason, forKey: .terminalReason)
        try c.encodeIfPresent(durationMS, forKey: .durationMS)
        try c.encodeIfPresent(numTurns, forKey: .numTurns)
        try c.encode(cacheCreationTokens, forKey: .cacheCreationTokens)
        try c.encode(cacheReadTokens, forKey: .cacheReadTokens)
    }
}

extension ControlRequest {
    private enum CodingKeys: String, CodingKey { case requestID, kind }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(requestID: try c.decode(String.self, forKey: .requestID), kind: try c.decode(Kind.self, forKey: .kind))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(requestID, forKey: .requestID)
        try c.encode(kind, forKey: .kind)
    }
}

extension SessionUsage {
    private enum CodingKeys: String, CodingKey { case used, size, cost, currency }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(used: try c.decodeIfPresent(Int.self, forKey: .used), size: try c.decodeIfPresent(Int.self, forKey: .size),
                  cost: try c.decodeIfPresent(Double.self, forKey: .cost), currency: try c.decodeIfPresent(String.self, forKey: .currency))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(used, forKey: .used)
        try c.encodeIfPresent(size, forKey: .size)
        try c.encodeIfPresent(cost, forKey: .cost)
        try c.encodeIfPresent(currency, forKey: .currency)
    }
}

extension SlashCommandInfo {
    private enum CodingKeys: String, CodingKey { case name, description, argumentHint }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try c.decode(String.self, forKey: .name),
                  description: try c.decodeIfPresent(String.self, forKey: .description) ?? "",
                  argumentHint: try c.decodeIfPresent(String.self, forKey: .argumentHint))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(description, forKey: .description)
        try c.encodeIfPresent(argumentHint, forKey: .argumentHint)
    }
}
