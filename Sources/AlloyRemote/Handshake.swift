import Foundation

/// The first line each side sends on a new connection to `alloy-host` (one JSON object and a newline), before the mux starts.
/// The client sends a `Handshake`; the daemon answers with a `HandshakeReply`, then both speak frames (see `Mux`).
///
/// Control RPC (JSON-RPC: "ping" -> "pong", "stop") runs on mux channel `Handshake.controlChannel` (1), because channel 0 is
/// the mux's own control-frame channel (credit grants, channel close, close acks). Channel 2 (`blobChannel`) carries bulk
/// data. Channels 3 and up are allocated dynamically: odd ids by the client, even ids by the daemon, never reused.
public struct Handshake: Codable, Sendable, Equatable {
    public static let protocolMajor = 1
    /// The mux channel that carries the control JSON-RPC.
    public static let controlChannel: UInt32 = 1
    /// The mux channel that carries bulk data (the blob layer builds on it).
    public static let blobChannel: UInt32 = 2

    public var protocolMajor: Int
    public var appVersion: String
    public var role: Role
    /// This side's receive window per channel kind. The peer uses it as its initial send credit.
    public var window: Windows

    public enum Role: String, Codable, Sendable { case client, daemon }

    /// Receive windows in bytes: the most a peer may have unconsumed on a channel. `control` is channel 1, `blob` channel 2,
    /// `other` every other channel (those keep the 256 KiB default unless a handshake says otherwise).
    public struct Windows: Codable, Sendable, Equatable {
        public static let controlDefault = 256 * 1024
        public static let blobDefault = 4 * 1024 * 1024
        public static let otherDefault = 256 * 1024
        /// A window outside this range is refused in the handshake (a tiny one stalls, a huge one defeats bounded buffering).
        public static let allowed = (4 * 1024)...(64 * 1024 * 1024)

        public var control: Int
        public var blob: Int
        public var other: Int

        public init(control: Int = Windows.controlDefault, blob: Int = Windows.blobDefault, other: Int = Windows.otherDefault) {
            self.control = control
            self.blob = blob
            self.other = other
        }

        public func size(for channel: UInt32) -> Int {
            switch channel {
            case Handshake.controlChannel: control
            case Handshake.blobChannel: blob
            default: other
            }
        }

        public var isValid: Bool { Self.allowed.contains(control) && Self.allowed.contains(blob) && Self.allowed.contains(other) }
    }

    /// `appVersion` has no default: `HostPaths.version` exits when it can't be read, which only the daemon may do, so every
    /// caller says which version it speaks for (the app passes its own).
    public init(protocolMajor: Int = Handshake.protocolMajor, appVersion: String, role: Role,
                window: Windows = Windows()) {
        self.protocolMajor = protocolMajor
        self.appVersion = appVersion
        self.role = role
        self.window = window
    }

    private enum CodingKeys: String, CodingKey { case protocolMajor, appVersion, role, window }

    /// A handshake without `window` (an older peer) means the defaults.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try c.decode(Int.self, forKey: .protocolMajor)
        appVersion = try c.decode(String.self, forKey: .appVersion)
        role = try c.decode(Role.self, forKey: .role)
        window = try c.decodeIfPresent(Windows.self, forKey: .window) ?? Windows()
    }

    public static func decode(_ line: Data) -> Handshake? { try? JSONDecoder().decode(Handshake.self, from: line) }

    public func line() -> Data { (try? JSONEncoder().encode(self)).map { $0 + Data([0x0A]) } ?? Data() }
}

/// The daemon's answer: its own handshake, or the reason it refused the connection (after which it closes).
public struct HandshakeReply: Codable, Sendable, Equatable {
    public var handshake: Handshake?
    public var error: String?

    public init(handshake: Handshake? = nil, error: String? = nil) {
        self.handshake = handshake
        self.error = error
    }

    public func line() -> Data { (try? JSONEncoder().encode(self)).map { $0 + Data([0x0A]) } ?? Data() }

    public static func decode(_ line: Data) -> HandshakeReply? { try? JSONDecoder().decode(HandshakeReply.self, from: line) }

    /// What the daemon answers to a client's first line.
    public static func answer(to line: Data) -> HandshakeReply {
        guard let client = try? JSONDecoder().decode(Handshake.self, from: line), client.role == .client else {
            return HandshakeReply(error: "malformed handshake")
        }
        guard client.protocolMajor == Handshake.protocolMajor else {
            return HandshakeReply(error: "protocol major \(client.protocolMajor) is not supported (host speaks \(Handshake.protocolMajor))")
        }
        guard client.window.isValid else { return HandshakeReply(error: "receive window out of range") }
        return HandshakeReply(handshake: Handshake(appVersion: HostPaths.version, role: .daemon))
    }
}
