import Foundation
import libzstd

/// Decode from the already verified descriptor. No temporary plaintext or external process.
enum TokenLogStream {
    static func read(_ file: FileHandle, size: Int64, compressed: Bool,
                     consume: (Data) throws -> Void) throws {
        let block = 131_072
        var remaining = size
        func next() throws -> Data {
            try Task.checkCancellation()
            guard let data = try file.read(upToCount: min(Int(remaining), block)), !data.isEmpty else {
                throw CodexReadError.transitioning
            }
            remaining -= Int64(data.count)
            return data
        }
        guard compressed else {
            while remaining > 0 { try autoreleasepool { try consume(next()) } }
            return
        }

        guard let stream = ZSTD_createDStream() else { throw CodexReadError.unavailable }
        defer { ZSTD_freeDStream(stream) }
        // Limit both window memory and total expansion per rollout.
        guard ZSTD_isError(ZSTD_DCtx_setParameter(stream, ZSTD_d_windowLogMax, 26)) == 0 else {
            throw CodexReadError.invalid
        }
        var budget = 512 * 1024 * 1024
        var buffer = Data(count: block)
        var finished = false
        while remaining > 0 {
            try autoreleasepool {
                let data = try next()
                try data.withUnsafeBytes { bytes in
                    var input = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: 0)
                    while input.pos < input.size {
                        try Task.checkCancellation()
                        let written = try buffer.withUnsafeMutableBytes { target in
                            var output = ZSTD_outBuffer(dst: target.baseAddress, size: target.count, pos: 0)
                            let status = ZSTD_decompressStream(stream, &output, &input)
                            guard ZSTD_isError(status) == 0, output.pos <= budget else { throw CodexReadError.invalid }
                            finished = status == 0
                            return output.pos
                        }
                        budget -= written
                        if written > 0 { try consume(buffer.prefix(written)) }
                    }
                }
            }
        }
        guard finished else { throw CodexReadError.invalid }
    }
}
