import XCTest

@testable import TurmiteCore

/// World checkpointing: a restored simulator's future evolution must be
/// bit-identical to the uninterrupted run's (digest + stats, which the
/// digest's track-plane exclusion would otherwise let slip).
final class CheckpointTests: XCTestCase {
    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ckpt-\(UUID().uuidString).bin")
    }

    private func assertSameState(
        _ a: Simulator, _ b: Simulator, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(a.digest(), b.digest(), file: file, line: line)
        XCTAssertEqual(a.stepCount, b.stepCount, file: file, line: line)
        XCTAssertEqual(a.heads, b.heads, file: file, line: line)
        XCTAssertEqual(
            a.stats.distinctCellsVisited, b.stats.distinctCellsVisited,
            file: file, line: line)
        XCTAssertEqual(
            a.stats.trackBoundingBox, b.stats.trackBoundingBox, file: file, line: line)
        XCTAssertEqual(a.symbolCounts, b.symbolCounts, file: file, line: line)
    }

    func testRoundTripContinuitySingleHead() throws {
        let rule = try RuleStringCodec.parse("LRR")
        let straight = try Simulator(rule: rule)
        _ = straight.step(1_000_000)

        let interrupted = try Simulator(rule: rule)
        _ = interrupted.step(500_000)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try interrupted.writeCheckpoint(to: url)
        let restored = try Simulator.restoreCheckpoint(from: url)
        assertSameState(interrupted, restored)
        _ = restored.step(500_000)
        assertSameState(straight, restored)
    }

    func testRoundTripContinuityMultiHeadGeneralPath() throws {
        // Two LR heads: multi-head forces the general path + undo ring —
        // the code paths the single-head fast case never touches.
        let rule = try RuleStringCodec.parse("LR")
        let heads = [
            Head(id: 0, position: CellCoord(x: 0, y: 0), direction: .north, state: 1),
            Head(id: 1, position: CellCoord(x: 7, y: 3), direction: .east, state: 1),
        ]
        let straight = try Simulator(rule: rule, heads: heads)
        _ = straight.step(200_000)

        let interrupted = try Simulator(rule: rule, heads: heads)
        _ = interrupted.step(100_000)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try interrupted.writeCheckpoint(to: url)
        let restored = try Simulator.restoreCheckpoint(from: url)
        assertSameState(interrupted, restored)
        XCTAssertEqual(restored.nextHeadID, interrupted.nextHeadID)
        _ = restored.step(100_000)
        assertSameState(straight, restored)
    }

    func testDetectorsReprimeAfterRestore() throws {
        // LLR builds its highway from step 128 and never breaks: a restored
        // simulator with freshly attached detectors must re-detect it.
        let rule = try RuleStringCodec.parse("LLR")
        let simulator = try Simulator(rule: rule)
        _ = simulator.step(10_000)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try simulator.writeCheckpoint(to: url)
        let restored = try Simulator.restoreCheckpoint(from: url)
        restored.attachDetectors(.standard)
        _ = restored.step(100_000)
        let detected = restored.drainEvents().contains { event in
            if case .highwayDetected = event { return true }
            return false
        }
        XCTAssertTrue(detected, "restored run should re-detect LLR's highway")
    }

    func testCorruptionThrowsChecksumMismatch() throws {
        let rule = try RuleStringCodec.parse("LR")
        let simulator = try Simulator(rule: rule)
        _ = simulator.step(10_000)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try simulator.writeCheckpoint(to: url)
        var bytes = try Data(contentsOf: url)
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: url)
        XCTAssertThrowsError(try Simulator.restoreCheckpoint(from: url)) { error in
            XCTAssertEqual(error as? CheckpointError, .checksumMismatch)
        }
    }

    func testHeadCapRoundTrips() throws {
        // headCap gates spawns, so it is dynamical state: restore must
        // adopt the writer's cap, not a caller default (review).
        let rule = try RuleStringCodec.parse("LR")
        let simulator = try Simulator(rule: rule, headCap: 512)
        _ = simulator.step(1_000)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try simulator.writeCheckpoint(to: url)
        let restored = try Simulator.restoreCheckpoint(from: url)
        XCTAssertEqual(restored.headCap, 512)
    }

    func testOutOfRangeTileSymbolRejected() throws {
        // A checksum-valid file whose tile bytes exceed the rule's symbol
        // count must throw, not trap later in the compiled table (review).
        let rule = try RuleStringCodec.parse("LR")
        let simulator = try Simulator(rule: rule)
        _ = simulator.step(1_000)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try simulator.writeCheckpoint(to: url)
        var bytes = try Data(contentsOf: url)
        // Corrupt one byte in the tile payload region to an out-of-range
        // symbol, then recompute the trailing FNV-1a so only the semantic
        // check can reject it.
        let index = bytes.count - 8 - 600  // inside the last tile's planes
        bytes[index] = 0xEE
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes.prefix(bytes.count - 8) {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        withUnsafeBytes(of: hash.littleEndian) {
            bytes.replaceSubrange(bytes.count - 8..<bytes.count, with: $0)
        }
        try bytes.write(to: url)
        XCTAssertThrowsError(try Simulator.restoreCheckpoint(from: url)) { error in
            XCTAssertEqual(error as? CheckpointError, .malformed)
        }
    }

    /// Recomputes the trailing FNV-1a so only the semantic checks can
    /// reject a crafted file.
    private func resealed(_ payload: Data) -> Data {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in payload {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        var out = payload
        withUnsafeBytes(of: hash.littleEndian) { out.append(contentsOf: $0) }
        return out
    }

    /// The byte offsets of the fields the crafted-file tests patch, read
    /// from the file itself (the rule JSON's length varies).
    private struct Layout {
        let headCap: Int, headCount: Int, heads: Int, visited: Int, nextID: Int
        let symbolCountCount: Int, hasBox: Int, tileCount: Int
        init(_ bytes: Data, headCount count: Int, symbols: Int) {
            let ruleLength = Int(bytes[4]) | Int(bytes[5]) << 8 | Int(bytes[6]) << 16 | Int(bytes[7]) << 24
            headCap = 8 + ruleLength + 8
            headCount = headCap + 8
            heads = headCount + 4
            let hasFirst = heads + 14 * count
            let first = hasFirst + 1 + (bytes[hasFirst] == 1 ? 14 : 0)
            visited = first
            nextID = visited + 24
            symbolCountCount = nextID + 4
            hasBox = symbolCountCount + 4 + 8 * symbols
            tileCount = hasBox + 1 + (bytes[hasBox] == 1 ? 16 : 0)
        }
    }

    private func patch<T: FixedWidthInteger>(_ bytes: inout Data, at offset: Int, _ value: T) {
        withUnsafeBytes(of: value.littleEndian) { raw in
            bytes.replaceSubrange(offset..<offset + raw.count, with: raw)
        }
    }

    /// F033/F041/F034/F084: every crafted field the validator must refuse
    /// — each a thrown `CheckpointError`, never a trap — and truncation at
    /// several offsets.
    func testCraftedFilesAreRefusedNotTrapped() throws {
        let rule = try RuleStringCodec.parse("RL")
        let simulator = try Simulator(
            rule: rule,
            heads: [
                Head(id: 0, position: CellCoord(x: 0, y: 0), direction: .north, state: 1),
                Head(id: 1, position: CellCoord(x: 9, y: 9), direction: .south, state: 1),
            ])
        _ = simulator.step(2_000)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try simulator.writeCheckpoint(to: url)
        let original = try Data(contentsOf: url)
        let payload = original.prefix(original.count - 8)
        let layout = Layout(payload, headCount: 2, symbols: 2)

        func expectMalformed(_ name: String, _ mutate: (inout Data) -> Void) {
            var bytes = Data(payload)
            mutate(&bytes)
            try? resealed(bytes).write(to: url)
            XCTAssertThrowsError(try Simulator.restoreCheckpoint(from: url), name) { error in
                XCTAssertEqual(error as? CheckpointError, .malformed, name)
            }
        }
        expectMalformed("headCap = UInt64.max") { patch(&$0, at: layout.headCap, UInt64.max) }
        expectMalformed("headCap = 0") { patch(&$0, at: layout.headCap, UInt64(0)) }
        expectMalformed("headCount > headCap") { patch(&$0, at: layout.headCap, UInt64(1)) }
        expectMalformed("duplicate head ids") { patch(&$0, at: layout.heads + 14, UInt32(0)) }
        expectMalformed("descending head ids") {
            patch(&$0, at: layout.heads, UInt32(5))
            patch(&$0, at: layout.heads + 14, UInt32(3))
            patch(&$0, at: layout.nextID, UInt32(9))
        }
        expectMalformed("nextHeadID ≤ the last id") { patch(&$0, at: layout.nextID, UInt32(1)) }
        expectMalformed("negative visited count") { patch(&$0, at: layout.visited, Int64(-1)) }
        expectMalformed("negative symbol count") { patch(&$0, at: layout.symbolCountCount + 4, Int64(-7)) }
        expectMalformed("symbol count mismatch") { patch(&$0, at: layout.symbolCountCount, UInt32(3)) }
        expectMalformed("inverted bounding box") {
            XCTAssertEqual($0[layout.hasBox], 1)
            patch(&$0, at: layout.hasBox + 1, UInt32(bitPattern: 10))
            patch(&$0, at: layout.hasBox + 9, UInt32(bitPattern: -10))
        }
        expectMalformed("tileCount past the bytes present") {
            patch(&$0, at: layout.tileCount, UInt32.max)
        }
        // Truncation anywhere throws some CheckpointError.
        for length in [3, 13, 40, layout.heads + 5, layout.tileCount + 2, original.count / 2, original.count - 9] {
            try original.prefix(length).write(to: url)
            XCTAssertThrowsError(try Simulator.restoreCheckpoint(from: url), "truncated to \(length)") { error in
                XCTAssertNotNil(error as? CheckpointError, "truncated to \(length): \(error)")
            }
        }
        // The untouched file still restores.
        try original.write(to: url)
        XCTAssertEqual(try Simulator.restoreCheckpoint(from: url).digest(), simulator.digest())
    }

    func testBackoffOffUncensorsRepeatEpisodes() throws {
        // The square filler is the Q20 chatter fixture: straight-run arms
        // re-enter the same short periods constantly. With backoff ON the
        // suppression keeps the log sparse; OFF must re-announce repeats
        // (uncensored episode statistics for the deep hunts) while the
        // evidence floor still gates each individual announcement.
        func detectionCount(_ options: DetectorOptions) throws -> Int {
            let rule = try RuleStringCodec.parse("LRRRRRLLR")
            let simulator = try Simulator(rule: rule)
            simulator.attachDetectors(options)
            _ = simulator.step(1_000_000)
            return simulator.drainEvents().filter { event in
                if case .highwayDetected = event { return true }
                return false
            }.count
        }
        let censored = try detectionCount(.standard)
        let uncensored = try detectionCount(.uncensoredEpisodes)
        XCTAssertGreaterThan(
            uncensored, censored * 4,
            "backoff off should re-announce repeat-period episodes")
        XCTAssertLessThan(censored, 40, "Q20 backoff behaviour must be unchanged")
    }

    /// F031: a 256-symbol rule's cells legally hold symbol 255; the restore
    /// guard compared against `UInt8(clamping: 256)` = 255 and refused them.
    func testTwoHundredFiftySixSymbolWorldRoundTrips() throws {
        var table: [RuleEntry] = []
        for symbol in 0..<256 {
            table.append(.turn(.right, write: UInt8(truncatingIfNeeded: symbol + 1), next: 1))
        }
        let rule = try MachineRule(stateCount: 1, symbolCount: 256, table: table)
        let simulator = try Simulator(rule: rule)
        try simulator.editCells([(cell: CellCoord(x: 3, y: 3), symbol: 255)])
        _ = simulator.step(500)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try simulator.writeCheckpoint(to: url)
        let restored = try Simulator.restoreCheckpoint(from: url)
        assertSameState(restored, simulator)
        XCTAssertEqual(restored.symbol(at: CellCoord(x: 3, y: 3)), 255)
        _ = restored.step(500)
        _ = simulator.step(500)
        assertSameState(restored, simulator)
    }

    // MARK: Document format v3 (QUESTIONS.md Q29): format v2 tori, v1 stability

    /// Format v2: a torus serializes its flat buffers and continues
    /// bit-identically; the mirror sees every block as dirty afterwards.
    func testTorusRoundTripContinuity() throws {
        let rule = try RuleStringCodec.parse("LR")
        let heads = [
            Head(id: 0, position: CellCoord(x: 5, y: 5), direction: .north, state: 1),
            Head(id: 1, position: CellCoord(x: 40, y: 17), direction: .east, state: 1),
        ]
        let topology = Topology.torus(width: 64, height: 48)
        let straight = try Simulator(rule: rule, heads: heads, topology: topology)
        _ = straight.step(60_000)
        let interrupted = try Simulator(rule: rule, heads: heads, topology: topology)
        _ = interrupted.step(30_000)
        let bytes = try interrupted.checkpointData()
        XCTAssertEqual(bytes[bytes.startIndex], 2, "format v2 carries the torus")
        let restored = try Simulator.restoreCheckpoint(from: bytes)
        XCTAssertEqual(restored.topology, topology)
        assertSameState(interrupted, restored)
        XCTAssertFalse(restored.snapshot(dirtySince: 0).dirtyTiles.isEmpty)
        _ = restored.step(30_000)
        assertSameState(straight, restored)
    }

    /// Infinite worlds still write format v1 byte for byte, and a v1
    /// checkpoint captured from the hunts' writer still restores.
    func testFormatV1StaysTheInfiniteFormatAndTheHuntFixtureRestores() throws {
        let simulator = try Simulator(rule: RuleStringCodec.parse("RL"))
        _ = simulator.step(1_000)
        let bytes = try simulator.checkpointData()
        XCTAssertEqual(bytes[bytes.startIndex], 1)
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "rl-1000", withExtension: "tmk", subdirectory: "Fixtures"))
        let fixture = try Data(contentsOf: url)
        XCTAssertEqual(fixture, bytes, "the v1 byte stream is unchanged")
        let restored = try Simulator.restoreCheckpoint(from: url)
        assertSameState(simulator, restored)
        XCTAssertEqual(restored.digest(), 0x9CD7_0F47_2DAA_0BD0)
        // The file and data forms are the same bytes.
        let file = temporaryURL()
        defer { try? FileManager.default.removeItem(at: file) }
        try simulator.writeCheckpoint(to: file)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    /// A world restored at its cap does not re-announce the episode its
    /// writer already announced: the latch is derived from the population.
    func testRestoreDerivesTheCapLatch() throws {
        let rule = try RuleTableCodec.parse("Fb1[B1] Fa1[B1]")
        let simulator = try Simulator(rule: rule, headCap: 8)
        _ = simulator.step(20)
        XCTAssertEqual(simulator.heads.count, 8)
        XCTAssertEqual(simulator.headCapEpisodeCount, 1)
        _ = simulator.drainEvents()
        let restored = try Simulator.restoreCheckpoint(from: try simulator.checkpointData())
        _ = restored.step(20)
        XCTAssertEqual(restored.headCapEpisodeCount, 0, "no spurious cap episode after a restore at the cap")
        XCTAssertFalse(
            restored.drainEvents().contains { event in
                if case .headCapReached = event { return true }
                return false
            })
    }

    /// The latch carried beside the checkpoint (a document's `capAnnounced`,
    /// v3 review): a population that reached the cap by a SUCCESSFUL spawn
    /// has not been announced yet, and the restored world must announce it
    /// exactly as the writer does; a population already announced stays
    /// silent. Both directions, at the exact step the cap fills.
    func testCarriedCapLatchReproducesTheWritersEpisodes() throws {
        let rule = try RuleTableCodec.parse("Fb1[B1] Fa1[B1]")
        for cap in [4, 8, 16, 64] {
            let writer = try Simulator(rule: rule, headCap: cap)
            while writer.heads.count < cap { _ = writer.step(1) }
            XCTAssertEqual(writer.headCapEpisodeCount, 0, "cap \(cap): filled by a spawn, nothing announced yet")
            XCTAssertFalse(writer.capAnnounced)
            _ = writer.drainEvents()
            let filled = try writer.checkpointData()

            // Carried false (the writer's latch): the first suppressed
            // spawn announces, like the writer's own continuation.
            let carried = try Simulator.restoreCheckpoint(from: filled, capAnnounced: false)
            _ = writer.step(200)
            _ = carried.step(200)
            XCTAssertEqual(writer.headCapEpisodeCount, 1, "cap \(cap): the writer announces once")
            XCTAssertEqual(carried.headCapEpisodeCount, 1, "cap \(cap): so does the restored world")
            XCTAssertEqual(carried.digest(), writer.digest())
            let announced = { (events: [SimulationEvent]) in
                events.filter { event in
                    if case .headCapReached = event { return true }
                    return false
                }.count
            }
            XCTAssertEqual(announced(writer.drainEvents()), 1)
            XCTAssertEqual(announced(carried.drainEvents()), 1)

            // Carried true (the writer announced before saving): silent.
            XCTAssertTrue(writer.capAnnounced)
            let later = try Simulator.restoreCheckpoint(from: try writer.checkpointData(), capAnnounced: true)
            _ = later.step(200)
            XCTAssertEqual(later.headCapEpisodeCount, 0, "cap \(cap): an announced episode is not re-announced")
            XCTAssertEqual(announced(later.drainEvents()), 0)
        }
    }

    /// The header's magnitudes are bounded and its counters checked against
    /// the grid (v3 review): a crafted step near 2⁶⁴ trapped the detectors'
    /// growth schedule the moment they attached, and crafted symbol counts
    /// of 2⁶² trapped the first save point's cell sum.
    func testCraftedHeaderMagnitudesAreRefused() throws {
        let rule = try RuleStringCodec.parse("RL")
        let simulator = try Simulator(rule: rule)
        _ = simulator.step(1_000)
        let original = try simulator.checkpointData()
        let payload = original.prefix(original.count - 8)
        let layout = Layout(payload, headCount: 1, symbols: 2)
        func expectMalformed(_ name: String, _ mutate: (inout Data) -> Void) {
            var bytes = Data(payload)
            mutate(&bytes)
            XCTAssertThrowsError(try Simulator.restoreCheckpoint(from: resealed(bytes)), name) { error in
                XCTAssertEqual(error as? CheckpointError, .malformed, name)
            }
        }
        let step = layout.headCap - 8
        expectMalformed("step past 2⁶²") { patch(&$0, at: step, UInt64(1) << 62 + 1) }
        expectMalformed("step = UInt64.max") { patch(&$0, at: step, UInt64.max) }
        expectMalformed("step = 18446742974197925840") { patch(&$0, at: step, UInt64(18_446_742_974_197_925_840)) }
        expectMalformed("visited disagrees with the track plane") { patch(&$0, at: layout.visited, Int64(1_001)) }
        expectMalformed("halted = Int64.max") { patch(&$0, at: layout.visited + 8, Int64.max) }
        expectMalformed("halted past the id space") { patch(&$0, at: layout.visited + 8, Int64(2)) }
        expectMalformed("spawned past the id space") { patch(&$0, at: layout.visited + 16, Int64(2)) }
        expectMalformed("symbol count off by one") {
            let offset = layout.symbolCountCount + 4 + 8
            let count = Int64(simulator.symbolCounts[1])
            patch(&$0, at: offset, count + 1)
        }
        expectMalformed("symbol counts of 2⁶²") {
            patch(&$0, at: layout.symbolCountCount + 4, Int64(1) << 62)
            patch(&$0, at: layout.symbolCountCount + 4 + 8, Int64(1) << 62)
        }
        expectMalformed("blank count claimed") { patch(&$0, at: layout.symbolCountCount + 4, Int64(5)) }
        // The home head's state indexes the table (RL has one state).
        let first = layout.heads + 14 + 1
        XCTAssertEqual(payload[layout.heads + 14], 1, "the home head is present")
        expectMalformed("home head state 0") { $0[first + 13] = 0 }
        expectMalformed("home head state past the rule") { $0[first + 13] = 2 }
        expectMalformed("home head flag 2") { $0[layout.heads + 14] = 2 }
        expectMalformed("box flag 2") { $0[layout.hasBox] = 2 }

        // Exactly 2⁶² is accepted, and the accepted world is safe to use —
        // detectors attached (the growth schedule's `Double(step) * 1.05`),
        // summed, digested, re-serialized and stepped.
        var deep = Data(payload)
        patch(&deep, at: step, UInt64(1) << 62)
        let restored = try Simulator.restoreCheckpoint(from: resealed(deep))
        XCTAssertEqual(restored.stepCount, 1 << 62)
        restored.attachDetectors(.standard)
        XCTAssertEqual(restored.stats.nonBlankCellCount, simulator.stats.nonBlankCellCount)
        XCTAssertEqual(restored.symbolCounts, simulator.symbolCounts)
        XCTAssertEqual(restored.heads, simulator.heads)
        _ = restored.digest()  // the digest covers the step, so it differs by design
        _ = restored.step(100)
        XCTAssertEqual(restored.stepCount, (1 << 62) + 100)
        _ = try restored.checkpointData()
        // A saturating sum never traps on counts the engine did not write.
        var stats = SimulationStats()
        stats.nonBlankCellCounts = [0, Int.max, 7]
        XCTAssertEqual(stats.nonBlankCellCount, Int.max)
    }

    /// Everything the reader ACCEPTS must be safe to use: mutated and
    /// resealed v1 and v2 payloads — random bytes, random header words and
    /// targeted magnitude fields — are restored, and each accepted world has
    /// detectors attached, is summed, digested, walked for its contour,
    /// re-serialized and stepped. The existing crafted tests only pin that
    /// the reader throws (v3 review).
    func testAcceptedMutatedPayloadsAreSafeToUse() throws {
        let colony = try RuleTableCodec.parse("Fb1[B1] Fa1[B1]")
        let worlds: [(name: String, simulator: Simulator)] = [
            ("RL plane", try Simulator(rule: RuleStringCodec.parse("RL"))),
            ("colony plane", try Simulator(rule: colony, headCap: 32)),
            ("LR torus", try Simulator(rule: RuleStringCodec.parse("LR"), topology: .torus(width: 16, height: 8))),
            ("RL torus", try Simulator(rule: RuleStringCodec.parse("RL"), topology: .torus(width: 24, height: 24))),
            ("colony torus 9×3", try Simulator(rule: colony, topology: .torus(width: 9, height: 3), headCap: 8)),
        ]
        var rng = SplitMix64(seed: 0x5EED_C0DE)
        let iterations = TestSupport.isDebug ? 300 : 1_500
        var accepted = 0, refused = 0
        for (name, simulator) in worlds {
            _ = simulator.step(name.contains("colony") ? 120 : 600)
            _ = simulator.drainEvents()
            let original = try simulator.checkpointData()
            let payload = Data(original.prefix(original.count - 8))
            let header = HeaderLayout(payload)
            let magnitudes: [UInt64] = [
                .max, UInt64(Int64.max), 1 << 63, 1 << 62, (1 << 62) + 1, 1 << 32, (1 << 32) - 1,
                1 << 31, 1 << 24, 4_096, 1_000, 2, 1, 0, 18_446_742_974_197_925_840,
            ]
            for _ in 0..<iterations {
                var bytes = payload
                switch rng.next() % 4 {
                case 0:
                    // A random byte anywhere.
                    let offset = Int(rng.next() % UInt64(bytes.count))
                    bytes[offset] = UInt8(truncatingIfNeeded: rng.next())
                case 1:
                    // A random word in the header.
                    let offset = Int(rng.next() % UInt64(max(1, header.end - 8)))
                    patch(&bytes, at: offset, rng.next())
                case 2:
                    // A magnitude field set to an edge value.
                    let field = header.magnitudeFields[Int(rng.next() % UInt64(header.magnitudeFields.count))]
                    let value = magnitudes[Int(rng.next() % UInt64(magnitudes.count))]
                    if field.width == 8 { patch(&bytes, at: field.offset, value) } else {
                        patch(&bytes, at: field.offset, UInt32(truncatingIfNeeded: value))
                    }
                default:
                    // Two fields at once (a counter and the step, say).
                    for _ in 0..<2 {
                        let field = header.magnitudeFields[Int(rng.next() % UInt64(header.magnitudeFields.count))]
                        let value = magnitudes[Int(rng.next() % UInt64(magnitudes.count))]
                        if field.width == 8 { patch(&bytes, at: field.offset, value) } else {
                            patch(&bytes, at: field.offset, UInt32(truncatingIfNeeded: value))
                        }
                    }
                }
                let restored: Simulator
                do {
                    restored = try Simulator.restoreCheckpoint(from: resealed(bytes))
                } catch let error as CheckpointError {
                    XCTAssertNotEqual(error, .checksumMismatch, "\(name): the reseal keeps the checksum valid")
                    refused += 1
                    continue
                } catch {
                    XCTFail("\(name): a non-CheckpointError escaped: \(error)")
                    continue
                }
                accepted += 1
                restored.attachDetectors(.standard)
                _ = restored.stats.nonBlankCellCount
                _ = restored.digest()
                _ = restored.truchetContour(maxArcs: 256)
                // The Measure tab's own valves (v3 fix-layer review: a
                // crafted torus box passed every other use and trapped the
                // entropy walk).
                _ = restored.blockEntropy(maxTiles: 1 << 16, maxCells: 1 << 22)
                _ = restored.boxCountingDimension(maxCells: 1 << 22)
                _ = restored.windowCensus(centre: restored.heads.first?.position ?? CellCoord(x: 0, y: 0), radius: 10)
                _ = try restored.checkpointData()
                // A spawning colony doubles every step, and a legitimately
                // raised cap (2³² is in range) lets it: a handful of steps is
                // the test, forty would be a memory bomb in any engine.
                _ = restored.step(name.contains("colony") ? 5 : 40)
                _ = restored.drainEvents()
                XCTAssertLessThanOrEqual(restored.heads.count, restored.headCap, "\(name): the cap holds")
            }
            // The untouched payload still restores to the same world.
            XCTAssertEqual(try Simulator.restoreCheckpoint(from: original).digest(), simulator.digest(), name)
        }
        XCTAssertGreaterThan(accepted, 0, "some mutations are legitimate states (a deeper step, say)")
        XCTAssertGreaterThan(refused, accepted, "most random mutations are refused")
    }

    /// Offsets of the shared header's magnitude fields, read from the
    /// payload itself (v1 or v2; the rule JSON's length varies).
    private struct HeaderLayout {
        struct Field { let offset: Int, width: Int }
        /// Where the grid payload begins (the tile count or the buffers).
        let end: Int
        let magnitudeFields: [Field]
        init(_ bytes: Data) {
            let base = bytes[0] == 1 ? 4 : 12  // v2 carries width and height after the magic
            let ruleLength =
                Int(bytes[base]) | Int(bytes[base + 1]) << 8 | Int(bytes[base + 2]) << 16 | Int(bytes[base + 3]) << 24
            let step = base + 4 + ruleLength
            let cap = step + 8
            let headCount = cap + 8
            let count = Int(bytes[headCount]) | Int(bytes[headCount + 1]) << 8
            let hasFirst = headCount + 4 + 14 * count
            let visited = hasFirst + 1 + (bytes[hasFirst] == 1 ? 14 : 0)
            let nextID = visited + 24
            let symbolCountCount = nextID + 4
            let symbols = Int(bytes[symbolCountCount]) | Int(bytes[symbolCountCount + 1]) << 8
            var fields = [
                Field(offset: step, width: 8), Field(offset: cap, width: 8),
                Field(offset: visited, width: 8), Field(offset: visited + 8, width: 8),
                Field(offset: visited + 16, width: 8), Field(offset: nextID, width: 4),
            ]
            for i in 0..<symbols { fields.append(Field(offset: symbolCountCount + 4 + 8 * i, width: 8)) }
            let hasBox = symbolCountCount + 4 + 8 * symbols
            if bytes[hasBox] == 1 {
                for i in 0..<4 { fields.append(Field(offset: hasBox + 1 + 4 * i, width: 4)) }
            }
            magnitudeFields = fields
            end = hasBox + 1 + (bytes[hasBox] == 1 ? 16 : 0)
        }
    }

    /// Crafted torus records are refused, never trapped.
    func testCraftedTorusRecordsAreRefusedNotTrapped() throws {
        let rule = try RuleStringCodec.parse("LR")
        let simulator = try Simulator(rule: rule, topology: .torus(width: 16, height: 8))
        _ = simulator.step(500)
        let original = try simulator.checkpointData()
        let payload = original.prefix(original.count - 8)
        let ruleLength =
            Int(payload[12]) | Int(payload[13]) << 8 | Int(payload[14]) << 16 | Int(payload[15]) << 24
        func expectMalformed(_ name: String, _ mutate: (inout Data) -> Void) {
            var bytes = Data(payload)
            mutate(&bytes)
            XCTAssertThrowsError(try Simulator.restoreCheckpoint(from: resealed(bytes)), name) { error in
                XCTAssertEqual(error as? CheckpointError, .malformed, name)
            }
        }
        expectMalformed("zero width") { patch(&$0, at: 4, UInt32(0)) }
        expectMalformed("oversized torus") {
            patch(&$0, at: 4, UInt32(1 << 20))
            patch(&$0, at: 8, UInt32(1 << 20))
        }
        expectMalformed("dimensions disagree with the buffers") { patch(&$0, at: 4, UInt32(17)) }
        expectMalformed("trailing bytes") { $0.append(0) }
        expectMalformed("symbol past the rule") { $0[$0.count - 16 - 1] = 7 }
        expectMalformed("head outside the torus") {
            // magic, width, height, rule length, the rule, step, cap, head
            // count, the head's id — then its x.
            patch(&$0, at: 16 + ruleLength + 8 + 8 + 4 + 4, UInt32(bitPattern: 16))
        }
        expectMalformed("home head outside the torus") {
            // After the one live head (14 bytes) and the presence flag: the
            // home head's id, then its x and y (v3 review: the Truchet
            // contour walk starts at its cell and read past the buffers).
            let home = 16 + ruleLength + 8 + 8 + 4 + 14 + 1
            XCTAssertEqual($0[home - 1], 1)
            patch(&$0, at: home + 4, UInt32(bitPattern: 10_000))
            patch(&$0, at: home + 8, UInt32(bitPattern: 10_000))
        }
        expectMalformed("track box outside the torus") {
            // Home head (14), the three counters (24), nextID (4), the
            // symbol-count count (4) and two counts (16), then the box flag.
            let hasBox = 16 + ruleLength + 8 + 8 + 4 + 14 + 1 + 14 + 24 + 4 + 4 + 16
            XCTAssertEqual($0[hasBox], 1, "the box is present")
            patch(&$0, at: hasBox + 1 + 8, UInt32(bitPattern: 1_000))  // maxX
            patch(&$0, at: hasBox + 1 + 12, UInt32(bitPattern: 1_000))  // maxY
        }
        // A 9×3 torus has five padding bits in its last track byte; the
        // writer never sets them.
        let odd = try Simulator(rule: rule, topology: .torus(width: 9, height: 3))
        _ = odd.step(100)
        let oddBytes = try odd.checkpointData()
        var padded = Data(oddBytes.prefix(oddBytes.count - 8))
        padded[padded.count - 1] |= 0x80
        XCTAssertThrowsError(try Simulator.restoreCheckpoint(from: resealed(padded)), "padding bit set") { error in
            XCTAssertEqual(error as? CheckpointError, .malformed)
        }
        XCTAssertEqual(try Simulator.restoreCheckpoint(from: oddBytes).digest(), odd.digest())
        for length in [3, 11, 40, original.count / 2, original.count - 9] {
            XCTAssertThrowsError(
                try Simulator.restoreCheckpoint(from: original.prefix(length)), "truncated to \(length)"
            ) { error in
                XCTAssertNotNil(error as? CheckpointError, "truncated to \(length): \(error)")
            }
        }
        XCTAssertEqual(try Simulator.restoreCheckpoint(from: original).digest(), simulator.digest())
    }
}
