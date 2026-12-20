import Foundation
import Testing
import TurmiteCore
@testable import TurmitesLogic

/// The document's compressed saved state (QUESTIONS.md Q29): a checkpoint
/// round-trips, a corrupt blob is refused, and a stream that expands past
/// the cap is refused rather than allocated.
@Suite struct DocumentStateTests {
    @Test func aCheckpointRoundTrips() throws {
        let simulator = try Simulator(rule: RuleStringCodec.parse("RL"))
        simulator.step(11_200)
        let raw = try simulator.checkpointData()
        let blob = try #require(DocumentState.compress(raw))
        #expect(blob.count < raw.count / 2, "a sparse world compresses well: \(blob.count) of \(raw.count)")
        let back = try #require(DocumentState.decompress(blob))
        #expect(back == raw)
        let restored = try Simulator.restoreCheckpoint(from: back)
        #expect(restored.stepCount == 11_200 && restored.digest() == simulator.digest())
    }

    @Test func corruptAndEmptyBlobsAreRefused() throws {
        #expect(DocumentState.compress(Data()) == nil)
        #expect(DocumentState.decompress(Data()) == nil)
        #expect(DocumentState.decompress(Data([0x62, 0x76, 0x78, 0x2D, 1, 2, 3])) == nil)
        var blob = try #require(DocumentState.compress(Data(repeating: 7, count: 100_000)))
        blob.removeLast(blob.count / 2)
        #expect(DocumentState.decompress(blob) == nil)
    }

    /// The output buffer grows from the blob's size (v3 review: it used to
    /// be the whole 64 MiB valve, zero-filled, per Quick Look render): a
    /// 24 MB stream that compresses to kilobytes comes back whole under the
    /// default valve and exactly at its own size, and is refused one byte
    /// under it; a small blob never needs more than its first buffer.
    @Test func theBufferGrowsFromTheBlobToTheCap() throws {
        let chunk = Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var big = Data(capacity: 24 << 20)
        for _ in 0..<((24 << 20) / 4_096) { big.append(chunk) }
        let blob = try #require(DocumentState.compress(big))
        #expect(blob.count < big.count / 100, "a repeating stream compresses hard: \(blob.count)")
        #expect(DocumentState.decompress(blob) == big)
        #expect(DocumentState.decompress(blob, capacity: big.count) == big)
        #expect(DocumentState.decompress(blob, capacity: big.count - 1) == nil)
        let small = Data(repeating: 9, count: 10_000)
        let smallBlob = try #require(DocumentState.compress(small))
        #expect(DocumentState.decompress(smallBlob, capacity: 10_000) == small)
        #expect(DocumentState.decompress(smallBlob, capacity: 9_999) == nil)
    }

    @Test func expansionPastTheCapIsRefused() throws {
        // A megabyte of zeros compresses to a few hundred bytes; capped
        // below its size, the stream is refused, at its size accepted.
        let big = Data(repeating: 0, count: 1 << 20)
        let blob = try #require(DocumentState.compress(big))
        #expect(blob.count < 4_096)
        #expect(DocumentState.decompress(blob, capacity: (1 << 20) - 1) == nil)
        #expect(DocumentState.decompress(blob, capacity: 1 << 20) == big)
        #expect(DocumentState.decompress(blob, capacity: 0) == nil)
    }
}
