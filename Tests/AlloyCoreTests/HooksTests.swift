import Foundation
import Testing
@testable import AlloyCore

@Suite struct HooksTests {
    private func hooks(_ json: String, _ event: HookEvent) throws -> [[String: Any]] {
        let root = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let all = try #require(root["hooks"] as? [String: Any])
        return try #require(all[event.rawValue] as? [[String: Any]])
    }

    @Test func commandHookSettingsJSON() throws {
        let command = "/home/u/.alloy/host/abc/alloy-host hook --session 5fd3ebc9-a5ca-4c24-aee8-0abd3ed4a8ba"
        let json = Hooks.settingsJSON(command: command)
        for event in [HookEvent.preToolUse, .postToolUse] {
            let entries = try hooks(json, event)
            #expect(entries.count == 1)
            #expect(entries[0]["matcher"] as? String == Hooks.matcher)
            let inner = try #require(entries[0]["hooks"] as? [[String: Any]])
            #expect(inner.count == 1)
            #expect(inner[0]["type"] as? String == "command")
            #expect(inner[0]["command"] as? String == command)
            #expect(inner[0]["timeout"] as? Int == Hooks.timeoutSeconds && Hooks.timeoutSeconds == 3)
            // No URL and no credentials: a command hook carries neither.
            #expect(inner[0]["url"] == nil && inner[0]["headers"] == nil)
        }
        // Paths are not escaped, and the output is stable.
        #expect(json.contains("/home/u/.alloy/host/abc/alloy-host"))
        #expect(json == Hooks.settingsJSON(command: command))
    }

    @Test func httpHookSettingsJSONIsUnchanged() throws {
        let json = Hooks.settingsJSON(url: URL(string: "http://127.0.0.1:5000/mcp")!, token: "tok")
        let inner = try #require(try hooks(json, .preToolUse)[0]["hooks"] as? [[String: Any]])
        #expect(inner[0]["type"] as? String == "http")
        #expect(inner[0]["url"] as? String == "http://127.0.0.1:5000/hooks/pre-tool-use")
        #expect((inner[0]["headers"] as? [String: String])?["Authorization"] == "Bearer tok")
        #expect(inner[0]["timeout"] as? Int == 3 && inner[0]["command"] == nil)
    }
}
