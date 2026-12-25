import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// SHA-256 for everything the host runs. CryptoKit where it exists; elsewhere (Linux musl) the pure-Swift `PortableSHA256`.
public enum SHA256Digest {
    /// An incremental hasher, for streaming input.
    public struct Hasher {
        #if canImport(CryptoKit)
        private var inner = SHA256()
        #else
        private var inner = PortableSHA256()
        #endif

        public init() {}

        public mutating func update(_ bytes: UnsafeRawBufferPointer) {
            #if canImport(CryptoKit)
            inner.update(bufferPointer: bytes)
            #else
            inner.update(bytes)
            #endif
        }

        public mutating func update(_ data: some DataProtocol) {
            for region in data.regions { region.withUnsafeBytes { update($0) } }
        }

        public mutating func update(_ bytes: [UInt8], count: Int) {
            bytes.withUnsafeBytes { update(UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
        }

        public mutating func finalize() -> [UInt8] {
            #if canImport(CryptoKit)
            Array(inner.finalize())
            #else
            inner.finalize()
            #endif
        }
    }

    /// The 32-byte digest.
    public static func hash(_ data: some DataProtocol) -> [UInt8] {
        var hasher = Hasher()
        hasher.update(data)
        return hasher.finalize()
    }

    /// The digest as 64 lowercase hex characters.
    public static func hex(_ data: some DataProtocol) -> String { hexString(ofDigest: hash(data)) }

    public static func hexString(ofDigest digest: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(digest.count * 2)
        for byte in digest { out.append(digits[Int(byte >> 4)]); out.append(digits[Int(byte & 15)]) }
        return String(decoding: out, as: UTF8.self)
    }

    /// Hashes a file, reading it `chunkSize` bytes at a time (never whole).
    public static func hashFile(at url: URL, chunkSize: Int = 1 << 20) throws -> [UInt8] {
        // host-local: hashes a file on the disk this process runs on (the host daemon hashes its own binary)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hasher = Hasher()
        while let chunk = try file.read(upToCount: max(1, chunkSize)), !chunk.isEmpty { hasher.update(chunk) }
        return hasher.finalize()
    }
}

/// FIPS 180-4 SHA-256 in plain Swift. Internal, but compiled and tested on every platform.
struct PortableSHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    private var h: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]
    private var buffer = [UInt8](repeating: 0, count: 64)
    private var buffered = 0
    private var length: UInt64 = 0

    init() {}

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        length &+= UInt64(bytes.count)
        var offset = 0
        if buffered > 0 {
            let take = min(64 - buffered, bytes.count)
            for i in 0 ..< take { buffer[buffered + i] = bytes[i] }
            buffered += take
            offset = take
            if buffered == 64 {
                buffer.withUnsafeBytes { block in
                    guard let base = block.baseAddress else { preconditionFailure("the 64-byte block buffer is never empty") }
                    compress(base, blocks: 1)
                }
                buffered = 0
            }
        }
        let whole = (bytes.count - offset) / 64
        if whole > 0 {
            guard let base = bytes.baseAddress else { preconditionFailure("input holding a whole block has a base address") }
            compress(base + offset, blocks: whole)
            offset += whole * 64
        }
        while offset < bytes.count { buffer[buffered] = bytes[offset]; buffered += 1; offset += 1 }
    }

    mutating func finalize() -> [UInt8] {
        let bitLength = length &* 8
        var pad: [UInt8] = [0x80]
        let zeros = (buffered < 56 ? 55 - buffered : 119 - buffered)
        pad.append(contentsOf: [UInt8](repeating: 0, count: zeros))
        for shift in stride(from: 56, through: 0, by: -8) { pad.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift))) }
        pad.withUnsafeBytes { update($0) }
        var out = [UInt8]()
        out.reserveCapacity(32)
        for word in h { for shift in stride(from: 24, through: 0, by: -8) { out.append(UInt8(truncatingIfNeeded: word >> UInt32(shift))) } }
        return out
    }

    /// Runs `blocks` consecutive 64-byte blocks from `block` through the compression function, with the state in locals.
    private mutating func compress(_ block: UnsafeRawPointer, blocks: Int) {
        var p = block.assumingMemoryBound(to: UInt8.self)
        var h0 = h[0], h1 = h[1], h2 = h[2], h3 = h[3], h4 = h[4], h5 = h[5], h6 = h[6], h7 = h[7]
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 64) { w in
            Self.k.withUnsafeBufferPointer { k in
                @inline(__always) func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x &>> n) | (x &<< (32 &- n)) }
                for _ in 0 ..< blocks {
                    for t in 0 ..< 16 {
                        let i = t &* 4
                        w[t] = UInt32(p[i]) &<< 24 | UInt32(p[i &+ 1]) &<< 16 | UInt32(p[i &+ 2]) &<< 8 | UInt32(p[i &+ 3])
                    }
                    for t in 16 ..< 64 {
                        let x = w[t &- 15], y = w[t &- 2]
                        let s0 = rotr(x, 7) ^ rotr(x, 18) ^ (x &>> 3)
                        let s1 = rotr(y, 17) ^ rotr(y, 19) ^ (y &>> 10)
                        w[t] = w[t &- 16] &+ s0 &+ w[t &- 7] &+ s1
                    }
                    var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, hh = h7
                    for t in 0 ..< 64 {
                        let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                        let ch = (e & f) ^ (~e & g)
                        let t1 = hh &+ s1 &+ ch &+ k[t] &+ w[t]
                        let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                        let maj = (a & b) ^ (a & c) ^ (b & c)
                        let t2 = s0 &+ maj
                        hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
                    }
                    h0 &+= a; h1 &+= b; h2 &+= c; h3 &+= d; h4 &+= e; h5 &+= f; h6 &+= g; h7 &+= hh
                    p += 64
                }
            }
        }
        h[0] = h0; h[1] = h1; h[2] = h2; h[3] = h3; h[4] = h4; h[5] = h5; h[6] = h6; h[7] = h7
    }
}
