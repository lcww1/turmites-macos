import Compression
import Foundation

/// A `.turmite` document's saved state (format v3, QUESTIONS.md Q29): the
/// engine's checkpoint bytes, LZFSE-compressed. Shared by the app, both
/// Quick Look extensions and the hostless tests. Decompression is capped at
/// the writer's valve: a blob that would expand past it is refused rather
/// than allowed to allocate without bound (a crafted file).
enum DocumentState {
    /// Raw checkpoint bytes above this are not written into a document —
    /// the reader re-runs the initial condition to the saved step instead.
    static let rawByteValve = 64 << 20

    /// LZFSE-compressed `checkpoint`; nil for empty input or an encoder
    /// failure.
    static func compress(_ checkpoint: Data) -> Data? {
        guard !checkpoint.isEmpty else { return nil }
        // Incompressible input can grow slightly (block headers): headroom.
        let capacity = checkpoint.count + checkpoint.count / 8 + 4_096
        var output = [UInt8](repeating: 0, count: capacity)
        let written = checkpoint.withUnsafeBytes { source -> Int in
            output.withUnsafeMutableBufferPointer { destination in
                compression_encode_buffer(
                    destination.baseAddress!, destination.count,
                    source.bindMemory(to: UInt8.self).baseAddress!, checkpoint.count,
                    nil, COMPRESSION_LZFSE)
            }
        }
        guard written > 0 else { return nil }
        return Data(output[0..<written])
    }

    /// The checkpoint bytes of `blob`; nil for a corrupt stream or one that
    /// expands past `capacity` bytes. The output buffer is sized from the
    /// blob and grown geometrically — never the whole valve up front (v3
    /// review: 64 MiB allocated and zero-filled per Finder icon, inside the
    /// memory-limited Quick Look extensions). The last size tried is one
    /// byte past the cap, so a decode that fills it expands past the cap.
    static func decompress(_ blob: Data, capacity: Int = rawByteValve) -> Data? {
        guard !blob.isEmpty, capacity > 0 else { return nil }
        // Sparse checkpoints compress 50–200:1, so the first try is generous.
        var size = min(capacity + 1, max(1 << 20, 64 * blob.count))
        while true {
            var output = [UInt8](repeating: 0, count: size)
            let written = blob.withUnsafeBytes { source -> Int in
                output.withUnsafeMutableBufferPointer { destination in
                    compression_decode_buffer(
                        destination.baseAddress!, destination.count,
                        source.bindMemory(to: UInt8.self).baseAddress!, blob.count,
                        nil, COMPRESSION_LZFSE)
                }
            }
            guard written > 0 else { return nil }
            if written < size { return Data(output[0..<written]) }
            // The buffer filled: the stream was cut by it (or is exactly its
            // length) — try larger, up to one byte past the cap.
            guard size < capacity + 1 else { return nil }
            size = min(capacity + 1, size * 8)
        }
    }
}
