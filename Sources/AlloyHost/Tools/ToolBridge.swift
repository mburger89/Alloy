import AlloyCore
import AlloyRemote
import AlloyRPC
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// `alloy-host mcp --session <id>` and `alloy-host hook --session <id>`: the two commands an agent that runs on this host starts
/// to reach Alloy's tools (its stdio MCP server, its command hooks). Each connects to the daemon's socket and says who it is with
/// the session's token, which it reads from the session's 0600 launch file. The token is in no argument, no environment variable
/// and no output: it only passes from that file to the socket. Both commands are silent on stderr.
///
///  - `mcp` relays the agent's stdio to the socket as it is (JSON-RPC, one message per line); the daemon does the framing and
///    holds the limits, so nothing is buffered here beyond one read. It ends when stdin closes, or with status 1 when the daemon
///    closes the connection first (a refused token, a daemon that stopped).
///  - `hook` sends the hook JSON it reads on stdin, prints the answer and always exits 0. Whatever goes wrong (no token, no
///    daemon, no laptop, a late or unreadable answer) it prints `{}` at the latest after `LocalServer`'s hook deadline (1 s).
enum ToolBridge {
    /// Where the token is read from: the session's launch file under this host's home.
    private static func token(session: UUID) -> String? {
        let url = HostLaunchFiles().directory(for: session).appendingPathComponent("token")
        guard let handle = try? FileHandle(forReadingFrom: url), let data = try? handle.read(upToCount: 256) else { return nil }
        try? handle.close()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count == 64 && text.allSatisfy(\.isHexDigit) ? text : nil
    }

    private static func sessionID(_ arguments: [String]) -> UUID? {
        guard arguments.count == 2, arguments[0] == "--session" else { return nil }
        return UUID(uuidString: arguments[1])
    }

    /// A connection to the daemon that has sent its hello, or nil.
    private static func connect(_ kind: ToolHello.Kind, session: UUID) -> Int32? {
        guard let token = token(session: session), let fd = (try? UnixSocket.connect(HostPaths.socket())) ?? nil else { return nil }
        let hello = ToolHello(tool: kind, session: session.uuidString.lowercased(), token: token)
        do { try fdWriteAll(fd, hello.line()) } catch { close(fd); return nil }
        return fd
    }

    // MARK: mcp

    static func runMCP(arguments: [String]) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        guard let session = sessionID(arguments), let fd = connect(.mcp, session: session) else { return 1 }
        let stdinClosed = Locked(false)
        // The socket to stdout. Exit is driven by this thread's `_exit`: when the daemon closes first, the agent's server is gone: status 1.
        let thread = Thread {
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                do { try fdWriteAll(STDOUT_FILENO, Data(chunk[0 ..< n])) } catch { break }
            }
            _exit(stdinClosed.withLock { $0 } ? 0 : 1)
        }
        thread.stackSize = 256 * 1024
        thread.start()
        // Stdin to the socket.
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(STDIN_FILENO, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            if (try? fdWriteAll(fd, Data(chunk[0 ..< n]))) == nil { return 1 }
        }
        stdinClosed.withLock { $0 = true }
        shutdown(fd, SHUT_WR)
        // Give the daemon 2 s to close its side (the reader thread's `_exit(0)` ends the process sooner); then leave anyway.
        Thread.sleep(forTimeInterval: 2)
        return 0
    }

    // MARK: hook

    static func runHook(arguments: [String]) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let lock = NSLock()
        /// Prints `reply` and ends the process, once: a second caller waits for the exit.
        func finish(_ reply: Data) -> Never {
            lock.lock()
            try? fdWriteAll(STDOUT_FILENO, reply + Data([0x0A]))
            _exit(0)
        }
        let empty = Data("{}".utf8)
        let deadline = LocalServer.Limits().hookDeadline
        let millis = Int(deadline.components.seconds * 1000 + deadline.components.attoseconds / 1_000_000_000_000_000)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(millis)) { finish(empty) }

        guard let session = sessionID(arguments) else { finish(empty) }
        var body = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(STDIN_FILENO, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            body.append(contentsOf: chunk[0 ..< n])
            if body.count > LocalServer.maxBodyBytes { finish(empty) }
        }
        guard let fd = connect(.hook, session: session) else { finish(empty) }
        guard (try? fdWriteAll(fd, body)) != nil else { finish(empty) }
        shutdown(fd, SHUT_WR)
        var reply = Data()
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            reply.append(contentsOf: chunk[0 ..< n])
            if reply.count > 1 << 20 { finish(empty) }
        }
        if let json = JSONValue.parse(reply), case .object = json { finish(reply.filter { $0 != 0x0A && $0 != 0x0D }) }
        finish(empty)
    }
}
