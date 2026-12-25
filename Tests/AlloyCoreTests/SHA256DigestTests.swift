import Foundation
import Testing
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import AlloyCore

#if DEBUG
private let isReleaseBuild = false
#else
private let isReleaseBuild = true
#endif

private func portableHex(_ bytes: [UInt8]) -> String {
    var hasher = PortableSHA256()
    bytes.withUnsafeBytes { hasher.update($0) }
    return SHA256Digest.hexString(ofDigest: hasher.finalize())
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

@Suite struct SHA256DigestTests {
    @Test func portableMatchesKnownVectors() {
        #expect(portableHex([]) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(portableHex(Array("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(portableHex(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))
            == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        #expect(portableHex([UInt8](repeating: 0x61, count: 1_000_000))
            == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    #if canImport(CryptoKit)
    @Test func portableMatchesCryptoKitOnRandomInputs() {
        var rng = SeededGenerator(state: 42)
        var lengths = [0, 1, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 4097]
        while lengths.count < 200 { lengths.append(Int.random(in: 0 ... 4097, using: &rng)) }
        for length in lengths {
            let bytes = (0 ..< length).map { _ in UInt8.random(in: 0 ... 255, using: &rng) }
            #expect(portableHex(bytes) == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), "length \(length)")
        }
    }
    #endif

    @Test func incrementalUpdatesMatchOneShot() {
        let bytes = (0 ..< 1000).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        var hasher = PortableSHA256()
        for piece in [0 ..< 3, 3 ..< 70, 70 ..< 71, 71 ..< 500, 500 ..< 1000] {
            Array(bytes[piece]).withUnsafeBytes { hasher.update($0) }
        }
        #expect(SHA256Digest.hexString(ofDigest: hasher.finalize()) == portableHex(bytes))
        #expect(SHA256Digest.hex(bytes) == portableHex(bytes))
    }

    @Test func hashFileStreamsInChunks() throws {
        var rng = SeededGenerator(state: 7)
        let data = Data((0 ..< 5_000_000).map { _ in UInt8.random(in: 0 ... 255, using: &rng) })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sha256-test-\(UUID().uuidString)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try SHA256Digest.hashFile(at: url, chunkSize: 4096) == SHA256Digest.hash(data))
    }

    @Test(.enabled(if: isReleaseBuild)) func portableThroughput() {
        let bytes = [UInt8](repeating: 0x5a, count: 64 << 20)
        let start = ContinuousClock.now
        let digest = portableHex(bytes)
        let elapsed = ContinuousClock.now - start
        print("portable SHA-256 64 MB: \(elapsed) \(digest.prefix(8))")
        #expect(elapsed < .milliseconds(500))
    }
}
