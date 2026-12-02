import Foundation
import libzstd

public enum LineReaderError: Error, Equatable {
    case zstdInitFailed
    case zstdCorrupt(String)
    case zstdTruncated
}

public enum LineReader {
    static let chunkSize = 64 * 1024

    /// Reads `.jsonl` as is and `.jsonl.zst` through libzstd streaming decompression, handing over one line at a time
    /// without loading the file into memory. A trailing "\n" or "\r\n" is stripped; a final line without newline is delivered.
    public static func forEachLine(in url: URL, _ body: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var splitter = LineSplitter()
        if url.pathExtension.lowercased() == "zst" {
            try readZstd(handle, into: &splitter, body)
        } else {
            // Each chunk read is autoreleased; drain per chunk so a large file doesn't pile them up.
            while try autoreleasepool(invoking: {
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { return false }
                try splitter.feed(chunk, body)
                return true
            }) {}
        }
        try splitter.finish(body)
    }

    private static func readZstd(_ handle: FileHandle, into splitter: inout LineSplitter, _ body: (Data) throws -> Void) throws {
        guard let stream = ZSTD_createDStream() else { throw LineReaderError.zstdInitFailed }
        defer { ZSTD_freeDStream(stream) }
        let initResult = ZSTD_initDStream(stream)
        if ZSTD_isError(initResult) != 0 { throw LineReaderError.zstdInitFailed }

        var output = [UInt8](repeating: 0, count: ZSTD_DStreamOutSize())
        var lastHint = 0
        var sawInput = false
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { return false }
            sawInput = true
            try chunk.withUnsafeBytes { raw in
                var input = ZSTD_inBuffer(src: raw.baseAddress, size: raw.count, pos: 0)
                while input.pos < input.size {
                    var produced = 0
                    var hint = 0
                    try output.withUnsafeMutableBytes { out in
                        var outBuffer = ZSTD_outBuffer(dst: out.baseAddress, size: out.count, pos: 0)
                        hint = ZSTD_decompressStream(stream, &outBuffer, &input)
                        if ZSTD_isError(hint) != 0 {
                            throw LineReaderError.zstdCorrupt(String(cString: ZSTD_getErrorName(hint)))
                        }
                        produced = outBuffer.pos
                    }
                    lastHint = hint
                    if produced > 0 {
                        try splitter.feed(Data(output[0..<produced]), body)
                    }
                }
            }
            return true
        }) {}
        // hint 0 means a frame ended exactly; anything else means the stream was cut short.
        if sawInput && lastHint != 0 { throw LineReaderError.zstdTruncated }
    }
}

/// Splits a byte stream on "\n". Only newly appended bytes are scanned, so a very long line stays linear.
struct LineSplitter {
    private var buffer: [UInt8] = []
    private var scanned = 0

    mutating func feed(_ chunk: Data, _ body: (Data) throws -> Void) throws {
        buffer.append(contentsOf: chunk)
        var lineStart = 0
        while let newline = nextNewline(from: scanned) {
            try body(Self.lineData(buffer, lineStart, newline))
            lineStart = newline + 1
            scanned = lineStart
        }
        if lineStart > 0 {
            buffer.removeSubrange(0..<lineStart)
            scanned -= lineStart
        }
        scanned = buffer.count
    }

    mutating func finish(_ body: (Data) throws -> Void) throws {
        if !buffer.isEmpty {
            try body(Self.lineData(buffer, 0, buffer.count))
        }
        buffer.removeAll()
        scanned = 0
    }

    private func nextNewline(from start: Int) -> Int? {
        guard start < buffer.count else { return nil }
        return buffer.withUnsafeBytes { raw -> Int? in
            guard let base = raw.baseAddress,
                  let hit = memchr(base + start, 0x0A, raw.count - start) else { return nil }
            return base.distance(to: UnsafeRawPointer(hit))
        }
    }

    private static func lineData(_ bytes: [UInt8], _ start: Int, _ end: Int) -> Data {
        var end = end
        if end > start, bytes[end - 1] == 0x0D { end -= 1 }
        return Data(bytes[start..<end])
    }
}
