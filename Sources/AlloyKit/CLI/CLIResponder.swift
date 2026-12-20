import AlloyCLIProtocol
import Foundation

/// Answers the `alloy` command for one running Alloy process. Every ping gets a pong, so the command can tell a busy or quitting
/// main from no main: `answers` is false for a New Window, a remote window and a process that is shutting down, `quitting` is true
/// while it shuts down. An open aimed at this pid runs `handle` and is acked.
/// A cold launch calls `handleColdRequest` with the request from `ALLOY_CLI_REQUEST`. The observers are added once, by the
/// transport owner, and call `received(name:payload:)` on the main actor.
/// The targeted open is a session-wide distributed notification, so the paths are visible to other processes of this user; nothing
/// more sensitive than paths may ever go in the payload.
@MainActor
public final class CLIResponder {
    private let transport: CLITransport
    private let names: (ping: String, pong: String, open: String, opened: String)
    private let pid: Int32
    private let launched: Date
    private let answers: () -> Bool
    private let quitting: () -> Bool
    private let handle: (CLIOpenRequest) async -> CLIOpenOutcome

    public init(
        transport: CLITransport, bundleID: String, pid: Int32, launched: Date,
        answers: @escaping () -> Bool, quitting: @escaping () -> Bool = { false },
        handle: @escaping (CLIOpenRequest) async -> CLIOpenOutcome
    ) {
        self.transport = transport
        self.names = CLIChannel.names(bundleID: bundleID)
        self.pid = pid
        self.launched = launched
        self.answers = answers
        self.quitting = quitting
        self.handle = handle
    }

    /// Every notification name the responder reacts to.
    public var listenedNames: [String] { [names.ping, names.open] }

    /// One delivered notification: its name and JSON payload. Anything that does not decode is ignored.
    public func received(name: String, payload: String) async {
        if name == names.ping {
            guard let ping = try? CLIPing.decode(payload) else { return }
            let pong = CLIPong(nonce: ping.nonce, pid: pid, launched: launched.timeIntervalSince1970,
                               answers: answers(), quitting: quitting())
            if let json = try? pong.encode() { transport.post(name: names.pong, payload: json) }
        } else if name == names.open {
            guard let open = try? CLITargetedOpen.decode(payload), open.target == pid else { return }
            await run(open.request)
        }
    }

    /// The cold-launch path: the request the command put in `ALLOY_CLI_REQUEST`. Ignored when it does not decode.
    public func handleColdRequest(_ json: String) async {
        guard let request = try? CLIOpenRequest.decode(json) else { return }
        await run(request)
    }

    private func run(_ request: CLIOpenRequest) async {
        let outcome = await handle(request)
        if let json = try? CLIAck(id: request.id, outcome: outcome).encode() { transport.post(name: names.opened, payload: json) }
    }
}
