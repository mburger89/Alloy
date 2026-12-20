import Foundation

public protocol CLITransport: Sendable {
    func post(name: String, payload: String)
    /// The first payload under `name` that `matching` accepts, or nil on timeout.
    func wait(name: String, timeout: Duration, matching: @Sendable (String) -> Bool) async -> String?
}

public protocol CLIAppLauncher: Sendable {
    func launch(environment: [String: String], newInstance: Bool) async throws
    /// The pids of every running Alloy process (main, New Window and remote ones alike).
    var runningInstancePIDs: [Int32] { get }
    /// Asks LaunchServices to bring the running process `pid` to the front. Since macOS 14 an app's own activation can be refused
    /// while it is in the background, so the command does it from its side after a warm open.
    func activate(pid: Int32) async
}

extension CLIAppLauncher {
    public var anyInstanceRunning: Bool { !runningInstancePIDs.isEmpty }
}

public enum CLIClientResult: Equatable, Sendable {
    case opened
    case refused(String)
    case noAnswer
    /// Alloy was launched for this request but has not acked yet (a long restore); the request still opens when it is ready.
    case stillStarting
    case launchFailed(String)
}

public struct CLIClient: Sendable {
    let transport: CLITransport
    let launcher: CLIAppLauncher
    let pongWindow: Duration
    let ackTimeout: Duration
    let coldAckTimeout: Duration
    let discoveryTimeout: Duration
    let bundleID: String
    /// The command's own environment: a cold launch starts Alloy with launchd's environment, so `ALLOY_DATA_DIR` is passed on.
    let environment: [String: String]

    public init(
        transport: CLITransport,
        launcher: CLIAppLauncher,
        pongWindow: Duration = .milliseconds(300),
        ackTimeout: Duration = .seconds(15),
        coldAckTimeout: Duration = .seconds(60),
        discoveryTimeout: Duration = .seconds(10),
        bundleID: String = CLIChannel.defaultBundleID,
        environment: [String: String] = [:]
    ) {
        self.environment = environment
        self.transport = transport
        self.launcher = launcher
        self.pongWindow = pongWindow
        self.ackTimeout = ackTimeout
        self.coldAckTimeout = coldAckTimeout
        self.discoveryTimeout = discoveryTimeout
        self.bundleID = bundleID
    }

    public func run(_ request: CLIOpenRequest) async -> CLIClientResult {
        let names = CLIChannel.names(bundleID: bundleID)
        guard let requestJSON = try? request.encode() else { return .noAnswer }
        // Rounds of ping and pong until a main window answers, or it is clear that none will: the CLI never launches a second main
        // Alloy over a running one that is busy, still starting or quitting.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: discoveryTimeout)
        var quittingSeen = false
        var targetPID: Int32?
        var launchedApp = false
        while true {
            let nonce = UUID().uuidString
            guard let ping = try? CLIPing(nonce: nonce).encode() else { return .noAnswer }
            transport.post(name: names.ping, payload: ping)
            let pongs = await collectPongs(name: names.pong, nonce: nonce)
            quittingSeen = pongs.contains(where: \.quitting)
            if let target = pongs.filter({ $0.answers && !$0.quitting })
                .min(by: { ($0.launched, $0.pid) < ($1.launched, $1.pid) }) {
                guard let open = try? CLITargetedOpen(target: target.pid, request: request).encode() else { return .noAnswer }
                targetPID = target.pid
                transport.post(name: names.open, payload: open)
                break
            }
            let running = launcher.runningInstancePIDs
            let replied = Set(pongs.map(\.pid))
            let launchNew: Bool?
            if running.isEmpty { launchNew = false }
            else if !quittingSeen, running.allSatisfy(replied.contains) { launchNew = true }
            else { launchNew = nil }
            if let newInstance = launchNew {
                var launchEnvironment = [CLIChannel.requestEnvironmentKey: requestJSON]
                if let dataDir = environment["ALLOY_DATA_DIR"] { launchEnvironment["ALLOY_DATA_DIR"] = dataDir }
                do {
                    try await launcher.launch(environment: launchEnvironment, newInstance: newInstance)
                } catch {
                    return .launchFailed(error.localizedDescription)
                }
                launchedApp = true
                break
            }
            if clock.now >= deadline {
                return quittingSeen ? .refused("Alloy is still quitting; try again in a moment") : .noAnswer
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        let id = request.id
        let payload = await transport.wait(name: names.opened, timeout: launchedApp ? coldAckTimeout : ackTimeout) {
            (try? CLIAck.decode($0))?.id == id
        }
        guard let payload, let ack = try? CLIAck.decode(payload) else { return launchedApp ? .stillStarting : .noAnswer }
        switch ack.outcome {
        case .opened:
            if let targetPID { await launcher.activate(pid: targetPID) }
            return .opened
        case .refused(let why):
            // The window shows its alert and any opened files: bring it forward too.
            if let targetPID { await launcher.activate(pid: targetPID) }
            return .refused(why)
        }
    }

    private func collectPongs(name: String, nonce: String) async -> [CLIPong] {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: pongWindow)
        var pongs: [CLIPong] = []
        while true {
            let remaining = clock.now.duration(to: deadline)
            if remaining <= .zero { break }
            let seen = Set(pongs.map(\.pid))
            guard let payload = await transport.wait(name: name, timeout: remaining, matching: {
                guard let pong = try? CLIPong.decode($0) else { return false }
                return pong.nonce == nonce && !seen.contains(pong.pid)
            }), let pong = try? CLIPong.decode(payload) else { break }
            pongs.append(pong)
        }
        return pongs
    }
}
