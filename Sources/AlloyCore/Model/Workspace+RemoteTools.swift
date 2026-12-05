import Foundation

/// What the laptop answers when an agent that runs on a host reaches Alloy's tools: the host's `alloy-host mcp` and
/// `alloy-host hook` forward each message here through the daemon. The tools and the answers are the ones the local server
/// gives a session on this Mac; only the transport differs. No `LocalServer` token exists for such a session.
extension Workspace {
    /// The answer to one MCP JSON-RPC message from `session`'s agent, or nil when there is none (a notification). The scopes are
    /// the ones the session launched with (`remoteLaunchScopes`, frozen at launch minus revoked ones, as a local session's token
    /// is), so a session without sharing or of another purpose sees what a local one would. A session with none recorded sees no tools.
    public func remoteToolCall(session: UUID, message: JSONValue) async -> JSONValue? {
        let scopes = remoteLaunchScopes[session] ?? []
        let caller = MCPCaller(sessionID: session, scopes: scopes)
        switch await MCPServer.handle(message, tools: allMCPTools, caller: caller) {
        case .accepted: return nil
        case .json(let data): return JSONValue.parse(data)
        }
    }

    /// The reply body for one hook of `session`'s agent: exactly what the local server's hook route answers (`{}` when there is
    /// nothing to say, or the body cannot be read).
    public func remoteHook(session: UUID, event: HookEvent, body: JSONValue) async -> JSONValue {
        let empty = JSONValue.object([:])
        guard let data = try? JSONEncoder().encode(body), let request = HookRequest(body: data), request.event == event else { return empty }
        let scopes = remoteLaunchScopes[session] ?? []
        let reply = await answerHook(request, MCPCaller(sessionID: session, scopes: scopes))
        return JSONValue.parse(reply.json(for: event)) ?? empty
    }
}
