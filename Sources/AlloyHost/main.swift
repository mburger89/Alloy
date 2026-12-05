import AlloyCore
import AlloyRemote
import AlloyRPC
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// alloy-host daemon | bridge | stop | mcp --session <id> | hook --session <id> | --version
let args = CommandLine.arguments.dropFirst()
switch args.first {
case "daemon": Daemon.run()
case "bridge": Bridge.run()
case "stop": exit(Stop.run())
case "mcp": exit(ToolBridge.runMCP(arguments: Array(args.dropFirst())))
case "hook": exit(ToolBridge.runHook(arguments: Array(args.dropFirst())))
case "--version": print(HostPaths.version)  // stderr-ok: user-facing CLI output (stdout), read by the installer's version probe
default:
    // stderr-ok: user-facing CLI usage text
    FileHandle.standardError.write(Data("usage: alloy-host daemon | bridge | stop | mcp --session <id> | hook --session <id> | --version\n".utf8))
    exit(2)
}

/// `alloy-host stop`: asks the running daemon to stop. Exits 0 when it is gone (or was never running).
enum Stop {
    static func run() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        // One budget for everything below (launchctl calls included): a hung daemon or launchctl must not hang `stop`
        // (or whoever waits for it). Give up after 5 s.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { exit(1) }
        // Delete the plist first, so the stop holds across logins even when a slow launchctl below runs out the budget; then
        // boot the launchd agent out.
        if LaunchAgent.isEnabled() { LaunchAgent.removePlist() }
        LaunchAgent.bootOut()
        let fd: Int32
        do {
            guard let connected = try UnixSocket.connect(HostPaths.socket()) else { return 0 }
            fd = connected
        } catch {
            // stderr-ok: user-facing CLI error of `alloy-host stop`
            FileHandle.standardError.write(Data("alloy-host: \(error)\n".utf8))
            return 1
        }
        let hello = Handshake(appVersion: HostPaths.version, role: .client)
        try? fdWriteAll(fd, hello.line())
        let reader = FDReader(fd: fd)
        guard let line = reader.readLine(), let daemon = HandshakeReply.decode(line)?.handshake else { return 1 }
        let gone = DispatchSemaphore(value: 0)
        let incoming = reader.stream(onEnd: { gone.signal() })
        let send: @Sendable (Data) throws -> Void = { try fdWriteAll(fd, $0) }
        Task {
            let mux = Mux(send: send, incoming: incoming, role: .client,
                          localWindow: hello.window, peerWindow: daemon.window)
            let rpc = JSONRPCConnection(channel: await mux.open(Handshake.controlChannel))
            await rpc.start()
            _ = try? await rpc.request("stop", nil)
        }
        gone.wait()  // the daemon closes the socket as it exits
        return 0
    }
}
