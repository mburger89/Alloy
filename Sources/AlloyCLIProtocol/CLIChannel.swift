import Foundation

public struct CLIPing: Codable, Equatable, Sendable {
    public var nonce: String
    public init(nonce: String) { self.nonce = nonce }
}

/// An Alloy process answering a ping. `launched` is epoch seconds.
/// Every Alloy process replies to a ping. `answers` is true for a main window that can take an open (it may still refuse it with
/// a reason); a New Window or remote process, and one that is shutting down, reply `answers: false`. `quitting` is true while the
/// process is shutting down.
public struct CLIPong: Codable, Equatable, Sendable {
    public var nonce: String
    public var pid: Int32
    public var launched: Double
    public var answers: Bool
    public var quitting: Bool
    public init(nonce: String, pid: Int32, launched: Double, answers: Bool = true, quitting: Bool = false) {
        self.nonce = nonce
        self.pid = pid
        self.launched = launched
        self.answers = answers
        self.quitting = quitting
    }
}

public struct CLITargetedOpen: Codable, Equatable, Sendable {
    public var target: Int32
    public var request: CLIOpenRequest
    public init(target: Int32, request: CLIOpenRequest) {
        self.target = target
        self.request = request
    }
}

public struct CLIAck: Codable, Equatable, Sendable {
    public var id: UUID
    public var outcome: CLIOpenOutcome
    public init(id: UUID, outcome: CLIOpenOutcome) {
        self.id = id
        self.outcome = outcome
    }
}

public enum CLIChannelError: Error { case badPayload }

private let channelEncoder: JSONEncoder = {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys]
    return e
}()

/// The module's own wire payloads. `encode()` / `decode(_:)` are limited to these so importers' types stay clean.
public protocol CLIPayload: Codable {}
extension CLIPing: CLIPayload {}
extension CLIPong: CLIPayload {}
extension CLITargetedOpen: CLIPayload {}
extension CLIAck: CLIPayload {}
extension CLIOpenRequest: CLIPayload {}

extension CLIPayload {
    /// The JSON string carried in a notification's `payload` value.
    public func encode() throws -> String {
        guard let s = String(data: try channelEncoder.encode(self), encoding: .utf8) else { throw CLIChannelError.badPayload }
        return s
    }
}

extension CLIPayload {
    public static func decode(_ json: String) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }
}

public enum CLIChannel {
    public static let defaultBundleID = "com.unicornlabs.Alloy"
    public static let requestEnvironmentKey = "ALLOY_CLI_REQUEST"
    /// The `userInfo` key holding the JSON payload string.
    public static let payloadKey = "payload"

    public static func names(bundleID: String) -> (ping: String, pong: String, open: String, opened: String) {
        ("\(bundleID).cli.ping", "\(bundleID).cli.pong", "\(bundleID).cli.open", "\(bundleID).cli.opened")
    }
}
