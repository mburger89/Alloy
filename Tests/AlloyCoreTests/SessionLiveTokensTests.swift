@testable import AlloyCore
import Foundation
import Testing

/// UX package W1 (#7): the session row's token count is new tokens only (no cache reads) and moves during a turn.
@MainActor
@Suite struct SessionLiveTokensTests {
    private func session() -> Session {
        Session(id: UUID(), name: "S", colorIndex: 0, projectRoot: URL(fileURLWithPath: "/tmp"))
    }

    private func feed(_ s: Session, _ json: String) {
        s.handle(.message(InboundDecoder.decode(Data(json.utf8))))
    }

    private func result(_ s: Session, input: Int = 10, creation: Int = 3, read: Int = 7, output: Int = 5) {
        s.handle(.message(.result(TurnResult(subtype: "success", isError: false, costUSD: 0.1, inputTokens: input, outputTokens: output,
                                            sessionID: "x", terminalReason: nil, cacheCreationTokens: creation, cacheReadTokens: read))))
    }

    @Test func aResultCountsNewTokensButNotCacheReads() {
        let s = session()
        result(s)
        #expect(s.totalTokens == 18, "10 uncached + 3 cache-creation + 5 output; the 7 cache reads are left out")
    }

    @Test func tokensMoveDuringATurnAndTheResultReplacesTheLiveCount() {
        let s = session()
        result(s)   // an earlier turn: 18
        feed(s, #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m1","usage":{"input_tokens":4,"cache_creation_input_tokens":6,"cache_read_input_tokens":90000,"output_tokens":1}}}}"#)
        #expect(s.totalTokens == 18 + 4 + 6 + 1)
        feed(s, #"{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":40}}}"#)
        #expect(s.totalTokens == 18 + 4 + 6 + 40)
        // A second API call of the same turn adds to the first.
        feed(s, #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m2","usage":{"input_tokens":2,"cache_creation_input_tokens":0,"cache_read_input_tokens":90000,"output_tokens":1}}}}"#)
        #expect(s.totalTokens == 18 + 50 + 3)
        // The result is the turn's total: it replaces the live count rather than adding to it.
        result(s, input: 6, creation: 6, read: 180_000, output: 50)
        #expect(s.totalTokens == 18 + 62)
    }
}
