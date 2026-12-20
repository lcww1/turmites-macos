import Foundation

// TwinRun — SPEC.md §4.5's divergence (perturbation) harness, after
// Wolfram 1983 §IV: run two simulators in lockstep from initial conditions
// differing in a chosen set of cells, and report the Hamming distance
// H(step) — the count of differing cells — plus the differing-cell set for
// the canvas's difference view. Determinism means H ≡ 0 for identical
// initial conditions (§11.12 pins this).

/// One Hamming-distance sample, recorded on the same geometric schedule as
/// the growth series.
public struct HammingSample: Hashable, Codable, Sendable {
    public let step: UInt64
    public let distance: Int
}

/// One region of the twins' symbol difference: a 1-bit-per-cell mask over
/// the region (row-major, same packing as `TileSnapshot.track`).
public struct DifferenceTile: Hashable, Sendable {
    public let origin: CellCoord
    public let width: Int
    public let height: Int
    public let mask: [UInt8]
}

/// Two simulators stepped in lockstep (§4.5). Not Sendable — owned by one
/// execution context, like `Simulator` itself.
public final class TwinRun {
    public let baseline: Simulator
    public let perturbed: Simulator
    public private(set) var hammingSeries: [HammingSample] = []
    private var nextSampleStep: UInt64 = 1

    /// Both simulators must share topology and step count (normally both
    /// freshly built at step 0).
    public init(baseline: Simulator, perturbed: Simulator) {
        precondition(baseline.stepCount == perturbed.stepCount, "twins must start in lockstep")
        precondition(baseline.topology == perturbed.topology, "twins must share a topology")
        self.baseline = baseline
        self.perturbed = perturbed
        recordSample()
    }

    /// Builds the canonical §6.4 comparison: the same experiment twice, with
    /// `flips` applied on top of the copy's initial condition.
    public convenience init(
        rule: MachineRule,
        initialCondition: InitialCondition,
        flips: [PlacedCell],
        topology: Topology = .infinite,
        headCap: Int = 1 << 20,
        detectors: DetectorOptions? = nil
    ) throws {
        // No step-back during a comparison (QUESTIONS.md Q16), so neither
        // twin records an undo ring (review F032: the convenience init used
        // to inherit the 2²⁴-entry default — ~1 GB of unreadable history on
        // the 8-vant perturbation, invisible to the §7.8 valve).
        let base = try Simulator(
            rule: rule, initialCondition: initialCondition, topology: topology,
            headCap: headCap, undoCapacity: 0)
        let twin = try Simulator(
            rule: rule, initialCondition: initialCondition, topology: topology,
            headCap: headCap, undoCapacity: 0)
        try twin.editCells(flips.map { (CellCoord(x: $0.x, y: $0.y), $0.symbol) })
        base.attachDetectors(detectors)
        twin.attachDetectors(detectors)
        self.init(baseline: base, perturbed: twin)
    }

    public var stepCount: UInt64 { baseline.stepCount }
    /// The comparison ends when either twin dies.
    public var isDead: Bool { baseline.isDead || perturbed.isDead }
    /// True while both twins stand at the same step. A twin that dies
    /// inside a chunk leaves the other up to a chunk ahead (review F057:
    /// H was then sampled across unequal steps); every readout freezes at
    /// the last lockstep sample from that moment on.
    public var inLockstep: Bool { baseline.stepCount == perturbed.stepCount }
    /// The step at which a twin died and the comparison ended, if any.
    public private(set) var endedAtStep: UInt64?

    /// Steps both twins in lockstep, sampling H on the geometric schedule.
    /// Returns the steps both executed. `stopOnFirstEvent` applies to the
    /// baseline at step granularity and to the perturbed twin at chunk
    /// granularity. The comparison ends at the first death; the survivor
    /// may have run on to the end of that chunk (`inLockstep` false).
    @discardableResult
    public func step(_ n: Int, stopOnFirstEvent: Bool = false) -> Int {
        var executed = 0
        let baseEventCount = baseline.pendingEvents.count
        let twinEventCount = perturbed.pendingEvents.count
        while executed < n, !isDead, inLockstep {
            let untilSample = nextSampleStep > stepCount
                ? nextSampleStep - stepCount : 1
            let chunk = Int(min(UInt64(n - executed), min(untilSample, 1 << 20)))
            let ranBase = baseline.step(chunk, stopOnFirstEvent: stopOnFirstEvent)
            let ranTwin = ranBase > 0 ? perturbed.step(ranBase) : 0
            executed += min(ranBase, ranTwin)
            if perturbed.isDead || baseline.isDead {
                endedAtStep = min(baseline.stepCount, perturbed.stepCount)
            }
            if ranTwin < ranBase || ranBase == 0 {
                // A twin died: the comparison ends at the shortest common
                // prefix (H beyond a death is undefined).
                break
            }
            if stepCount >= nextSampleStep {
                recordSample()
            }
            if stopOnFirstEvent,
                baseline.pendingEvents.count > baseEventCount
                    || perturbed.pendingEvents.count > twinEventCount
            {
                break
            }
        }
        return executed
    }

    /// Records an H sample now (deduplicated by step) — the controller calls
    /// this on pause so the chart always ends at the current step. Nothing
    /// is recorded once the twins have left lockstep (F057).
    public func recordSample() {
        guard inLockstep else { return }
        let step = stepCount
        if let last = hammingSeries.last, last.step == step { return }
        hammingSeries.append(HammingSample(step: step, distance: hammingDistance()))
        nextSampleStep = max(step + 1, UInt64(Double(step) * 1.05))
    }

    /// The current Hamming distance: cells whose symbols differ between the
    /// twins — the last lockstep value once the comparison has ended.
    /// O(regions) per call with the per-region cache; O(cells) only over
    /// regions a twin has written since the previous call (review F078:
    /// every pause, step and sample walked every cell of both twins).
    public func hammingDistance() -> Int {
        if inLockstep { refreshDifferences() }
        return cachedDistance
    }

    /// The differing-cell set as per-region bit masks, for the difference
    /// view (§6.4). Regions with no differences are omitted; the last
    /// lockstep masks once the comparison has ended.
    public func differenceTiles() -> [DifferenceTile] {
        if inLockstep { refreshDifferences() }
        return cachedTiles
    }

    /// Drains the perturbed twin's engine/detector events (the baseline's
    /// drain through the normal snapshot path).
    public func drainPerturbedEvents() -> [SimulationEvent] {
        perturbed.drainEvents()
    }

    /// Combined footprint for §7.8 memory budgets: both twins' grids, undo
    /// rings and detector layers, plus the difference cache.
    public var memoryBytes: Int {
        baseline.memoryFootprint + perturbed.memoryFootprint + regionDiffs.count * 64
            + cachedMaskBytes
    }

    // MARK: Difference cache (F078)

    /// One region's cached difference, valid while both twins' region
    /// generations match the stamps. Generations only grow in a comparison
    /// (step-back is refused, Q16), so a pair's content can change only
    /// when one side is restamped. Count and mask come from one pass, so
    /// the frozen readout after a death stays self-consistent.
    private struct RegionDiff {
        var generationA: UInt64
        var generationB: UInt64
        var count: Int
        /// The 1-bit mask, kept for differing regions only.
        var mask: [UInt8]?
    }

    private var regionDiffs: [CellCoord: RegionDiff] = [:]
    private var cachedDistance = 0
    private var cachedTiles: [DifferenceTile] = []
    private var cachedMaskBytes = 0

    /// Recomputes the regions whose stamps moved and re-sums the rest from
    /// the cache.
    private func refreshDifferences() {
        var distance = 0
        var tiles: [DifferenceTile] = []
        var maskBytes = 0

        func visit(
            origin: CellCoord, width: Int, height: Int, generationA: UInt64, generationB: UInt64,
            compare: () -> (count: Int, mask: [UInt8]?)
        ) {
            let entry: RegionDiff
            if let cached = regionDiffs[origin], cached.generationA == generationA,
                cached.generationB == generationB
            {
                entry = cached
            } else {
                let fresh = compare()
                entry = RegionDiff(
                    generationA: generationA, generationB: generationB, count: fresh.count,
                    mask: fresh.count > 0 ? fresh.mask : nil)
                regionDiffs[origin] = entry
            }
            distance += entry.count
            if entry.count > 0, let mask = entry.mask {
                tiles.append(DifferenceTile(origin: origin, width: width, height: height, mask: mask))
                maskBytes += mask.count
            }
        }

        /// Counts differing cells between two buffers (nil = all blank) and
        /// builds the mask. Pointer walks: the optional-chained per-cell
        /// loop was the cost.
        func compareBuffers(
            _ a: UnsafePointer<UInt8>?, _ b: UnsafePointer<UInt8>?, count cells: Int
        ) -> (count: Int, mask: [UInt8]?) {
            var count = 0
            // The mask is allocated at the FIRST difference: identical
            // twins used to pay a 512-byte allocation and a per-cell compare
            // for every region (review F067: 2 MB of mask churn per refresh
            // on equal 4,096-tile twins).
            var mask: [UInt8]?
            func note(_ i: Int) {
                count += 1
                if mask == nil { mask = [UInt8](repeating: 0, count: (cells + 7) / 8) }
                mask![i >> 3] |= 1 << (UInt8(truncatingIfNeeded: i) & 7)
            }
            switch (a, b) {
            case (let a?, let b?):
                // memcmp first: an equal region (the common case) costs one
                // vectorised compare and no per-cell loop.
                if memcmp(a, b, cells) == 0 { return (0, nil) }
                var i = 0
                while i < cells {
                    if a[i] != b[i] { note(i) }
                    i += 1
                }
            case (let only?, nil), (nil, let only?):
                var i = 0
                while i < cells {
                    if only[i] != 0 { note(i) }
                    i += 1
                }
            case (nil, nil):
                break
            }
            return (count, mask)
        }

        switch (baseline.storage, perturbed.storage) {
        case (.sparse(let a), .sparse(let b)):
            for (coord, tileA) in a.tiles {
                let origin = CellCoord(x: coord.tx << Tile.shift, y: coord.ty << Tile.shift)
                let tileB = b.tiles[coord]
                visit(
                    origin: origin, width: Tile.size, height: Tile.size,
                    generationA: tileA.generation, generationB: tileB?.generation ?? 0
                ) {
                    compareBuffers(
                        UnsafePointer(tileA.symbols), tileB.map { UnsafePointer($0.symbols) },
                        count: Tile.cellCount)
                }
            }
            for (coord, tileB) in b.tiles where a.tiles[coord] == nil {
                let origin = CellCoord(x: coord.tx << Tile.shift, y: coord.ty << Tile.shift)
                visit(
                    origin: origin, width: Tile.size, height: Tile.size,
                    generationA: 0, generationB: tileB.generation
                ) {
                    compareBuffers(nil, UnsafePointer(tileB.symbols), count: Tile.cellCount)
                }
            }
        case (.torus(let a), .torus(let b)):
            // Per 64-aligned block, the regions a torus publishes (F008).
            for by in 0..<a.blocksHigh {
                for bx in 0..<a.blocksWide {
                    let r = a.blockRect(bx, by)
                    visit(
                        origin: CellCoord(x: r.x, y: r.y), width: r.width, height: r.height,
                        generationA: a.blockGeneration(bx, by), generationB: b.blockGeneration(bx, by)
                    ) {
                        let symbolsA = a.copyBlock(bx, by).symbols
                        let symbolsB = b.copyBlock(bx, by).symbols
                        return symbolsA.withUnsafeBufferPointer { bufferA in
                            symbolsB.withUnsafeBufferPointer { bufferB in
                                compareBuffers(
                                    bufferA.baseAddress, bufferB.baseAddress,
                                    count: symbolsA.count)
                            }
                        }
                    }
                }
            }
        default:
            preconditionFailure("twins must share a topology")
        }
        cachedDistance = distance
        cachedTiles = tiles
        cachedMaskBytes = maskBytes
    }
}
