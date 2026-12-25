import AlloyCore
import Foundation
#if canImport(Compression)
import Compression
#endif

/// Reads a gzip file (one member) as its decompressed bytes, a chunk at a time, never holding more than a few chunks and never
/// writing the result anywhere. The Mac app ships the Linux server programs as `.gz` (`gzip -9n`); the installer hashes them
/// and, for a server without `gzip`, uploads them, both through this. Apple's Compression framework does the inflating where it
/// exists; elsewhere (the Linux test runs of the same installer code) a small portable inflater (`Inflater`) does, which is also
/// what `portable: true` asks for on a Mac (the tests compare the two).
enum GzipFile {
    enum Failure: Error, Equatable { case notGzip, truncated, unsupported }

    /// Calls `body` with each decompressed chunk, in order. The CRC trailer is not checked here: what is uploaded is verified
    /// against the SHA-256 of these same bytes on the server.
    static func forEachChunk(of url: URL, chunkSize: Int = 256 * 1024, portable: Bool = false,
                             _ body: (Data) async throws -> Void) async throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }

        // The header: 10 bytes, then the optional extra field, name, comment and header CRC its flags announce.
        var head = Data()
        while head.count < 10 {
            guard let more = try file.read(upToCount: 4096), !more.isEmpty else { throw Failure.notGzip }
            head.append(more)
        }
        let h = [UInt8](head.prefix(10))
        guard h[0] == 0x1f, h[1] == 0x8b, h[2] == 8 else { throw Failure.notGzip }
        let flags = h[3]
        guard flags & 0xe0 == 0 else { throw Failure.unsupported }
        var index = 10
        func need(_ count: Int) throws {
            while head.count < index + count {
                guard let more = try file.read(upToCount: 4096), !more.isEmpty else { throw Failure.truncated }
                head.append(more)
            }
        }
        func byte(at i: Int) throws -> UInt8 { try need(i - index + 1); return head[head.startIndex + i] }
        if flags & 0x04 != 0 {  // FEXTRA
            let length = Int(try byte(at: index)) | Int(try byte(at: index + 1)) << 8
            try need(2 + length)
            index += 2 + length
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {  // FNAME, FCOMMENT: zero-terminated
            while try byte(at: index) != 0 { index += 1 }
            index += 1
        }
        if flags & 0x02 != 0 { try need(2); index += 2 }  // FHCRC

        #if canImport(Compression)
        if !portable {
            try await inflateWithCompression(file: file, head: head, from: index, chunkSize: chunkSize, body)
            return
        }
        #endif
        var rest = [UInt8](head.dropFirst(index))
        if let more = try file.readToEnd() { rest.append(contentsOf: more) }
        try await Inflater.inflate(rest, chunkSize: chunkSize, body)
    }

    #if canImport(Compression)
    private static func inflateWithCompression(file: FileHandle, head: Data, from index: Int, chunkSize: Int,
                                               _ body: (Data) async throws -> Void) async throws {
        let source = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { source.deallocate(); output.deallocate() }
        var stream = compression_stream(dst_ptr: output, dst_size: 0, src_ptr: UnsafePointer(source), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw Failure.unsupported
        }
        defer { compression_stream_destroy(&stream) }

        var pending = head.dropFirst(index)
        var ended = false, finished = false
        while !finished {
            var count = 0
            if !pending.isEmpty {
                count = min(pending.count, chunkSize)
                pending.copyBytes(to: source, count: count)
                pending = pending.dropFirst(count)
            } else if let more = try file.read(upToCount: chunkSize), !more.isEmpty {
                count = more.count
                more.copyBytes(to: source, count: count)
            } else {
                ended = true
            }
            stream.src_ptr = UnsafePointer(source)
            stream.src_size = count
            // The decoder hands out at most some tens of KiB a call, whatever room the buffer has: call it until a call produces
            // nothing and has taken all of its input.
            while true {
                let before = stream.src_size
                stream.dst_ptr = output
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, ended ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                guard status != COMPRESSION_STATUS_ERROR else { throw Failure.notGzip }
                let produced = chunkSize - stream.dst_size
                if produced > 0 { try await body(Data(bytes: output, count: produced)) }
                if status == COMPRESSION_STATUS_END { finished = true; break }
                if produced == 0 {
                    if stream.src_size == 0 { break }
                    if stream.src_size == before { throw Failure.notGzip }  // no progress: not a deflate stream
                }
            }
            if ended && !finished { throw Failure.truncated }
        }
    }
    #endif

    /// The SHA-256 (hex) of the decompressed bytes.
    static func sha256Hex(of url: URL, portable: Bool = false) async throws -> String {
        var hasher = SHA256Digest.Hasher()
        try await forEachChunk(of: url, portable: portable) { hasher.update($0) }
        return SHA256Digest.hexString(ofDigest: hasher.finalize())
    }
}

/// A small, portable inflater for raw deflate data (RFC 1951), in the manner of zlib's `puff.c`: canonical Huffman codes decoded a bit
/// at a time. Slow, but exact and with no platform dependency; it only runs where Apple's Compression framework does not exist
/// (and in the tests that compare the two). The output goes to `body` in chunks of `chunkSize`; the last 32 KiB are kept as the
/// window for back references.
private enum Inflater {
    private struct Huffman {
        var count = [Int](repeating: 0, count: 16)
        var symbol: [Int]

        init(lengths: [Int]) throws {
            symbol = [Int](repeating: 0, count: lengths.count)
            for length in lengths { count[length] += 1 }
            var left = 1
            for len in 1...15 {
                left <<= 1
                left -= count[len]
                if left < 0 { throw GzipFile.Failure.notGzip }  // over-subscribed
            }
            var offsets = [Int](repeating: 0, count: 16)
            for len in 1..<15 { offsets[len + 1] = offsets[len] + count[len] }
            for (s, length) in lengths.enumerated() where length != 0 {
                symbol[offsets[length]] = s
                offsets[length] += 1
            }
        }
    }

    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
                                   4097, 6145, 8193, 12289, 16385, 24577]
    private static let distExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    private static let codeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    static func inflate(_ input: [UInt8], chunkSize: Int, _ body: (Data) async throws -> Void) async throws {
        var position = 0, bitBuffer = 0, bitCount = 0
        var window = [UInt8](repeating: 0, count: 32768)
        var written = 0
        var chunk = [UInt8]()
        chunk.reserveCapacity(chunkSize)

        func bits(_ need: Int) throws -> Int {
            while bitCount < need {
                guard position < input.count else { throw GzipFile.Failure.truncated }
                bitBuffer |= Int(input[position]) << bitCount
                position += 1
                bitCount += 8
            }
            let value = bitBuffer & ((1 << need) - 1)
            bitBuffer >>= need
            bitCount -= need
            return value
        }
        func decode(_ h: Huffman) throws -> Int {
            var code = 0, first = 0, index = 0
            for len in 1...15 {
                code |= try bits(1)
                let count = h.count[len]
                if code - count < first { return h.symbol[index + (code - first)] }
                index += count
                first += count
                first <<= 1
                code <<= 1
            }
            throw GzipFile.Failure.notGzip
        }
        func put(_ byte: UInt8) {
            chunk.append(byte)
            window[written & 32767] = byte
            written += 1
        }
        func flush() async throws {
            let data = Data(chunk)
            chunk.removeAll(keepingCapacity: true)
            try await body(data)
        }
        func codes(_ lit: Huffman, _ dist: Huffman) async throws {
            while true {
                let symbol = try decode(lit)
                if symbol < 256 {
                    put(UInt8(symbol))
                } else if symbol == 256 {
                    return
                } else {
                    let s = symbol - 257
                    guard s < 29 else { throw GzipFile.Failure.notGzip }
                    let length = lengthBase[s] + (try bits(lengthExtra[s]))
                    let d = try decode(dist)
                    guard d < 30 else { throw GzipFile.Failure.notGzip }
                    let distance = distBase[d] + (try bits(distExtra[d]))
                    guard distance <= written else { throw GzipFile.Failure.notGzip }
                    for _ in 0..<length { put(window[(written - distance) & 32767]) }
                }
                if chunk.count >= chunkSize { try await flush() }
            }
        }

        let fixedLit = try Huffman(lengths: (0..<288).map { $0 < 144 ? 8 : $0 < 256 ? 9 : $0 < 280 ? 7 : 8 })
        let fixedDist = try Huffman(lengths: [Int](repeating: 5, count: 30))
        var last = false
        while !last {
            last = try bits(1) == 1
            switch try bits(2) {
            case 0:  // stored
                bitBuffer = 0; bitCount = 0
                guard position + 4 <= input.count else { throw GzipFile.Failure.truncated }
                let length = Int(input[position]) | Int(input[position + 1]) << 8
                let inverse = Int(input[position + 2]) | Int(input[position + 3]) << 8
                guard length == (~inverse & 0xffff) else { throw GzipFile.Failure.notGzip }
                position += 4
                guard position + length <= input.count else { throw GzipFile.Failure.truncated }
                for byte in input[position..<(position + length)] {
                    put(byte)
                    if chunk.count >= chunkSize { try await flush() }
                }
                position += length
            case 1:
                try await codes(fixedLit, fixedDist)
            case 2:
                let nlen = try bits(5) + 257, ndist = try bits(5) + 1, ncode = try bits(4) + 4
                guard nlen <= 286, ndist <= 30 else { throw GzipFile.Failure.notGzip }
                var lengths = [Int](repeating: 0, count: 19)
                for i in 0..<ncode { lengths[codeLengthOrder[i]] = try bits(3) }
                let lengthCode = try Huffman(lengths: lengths)
                var all = [Int]()
                while all.count < nlen + ndist {
                    let symbol = try decode(lengthCode)
                    if symbol < 16 {
                        all.append(symbol)
                    } else {
                        var repeatValue = 0, count: Int
                        switch symbol {
                        case 16:
                            guard let previous = all.last else { throw GzipFile.Failure.notGzip }
                            repeatValue = previous; count = 3 + (try bits(2))
                        case 17: count = 3 + (try bits(3))
                        default: count = 11 + (try bits(7))
                        }
                        guard all.count + count <= nlen + ndist else { throw GzipFile.Failure.notGzip }
                        all.append(contentsOf: [Int](repeating: repeatValue, count: count))
                    }
                }
                try await codes(Huffman(lengths: Array(all[0..<nlen])), Huffman(lengths: Array(all[nlen...])))
            default:
                throw GzipFile.Failure.notGzip
            }
        }
        if !chunk.isEmpty { try await flush() }
    }
}
