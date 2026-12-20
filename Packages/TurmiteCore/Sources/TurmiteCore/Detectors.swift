// Detectors — SPEC.md §4.5: highway / bounded-cycle detection from a pose
// ring buffer, exact-step symmetry detection on the track-with-symbols, and
// the growth series. All of it lives behind `Simulator.attachDetectors`; a
// simulator with no suite attached pays a single predicted branch per step.
//
// Design notes (QUESTIONS.md Q14):
//
// * Symmetric configurations are momentary — RL's central symmetries hold at
//   exactly steps 184/368/472 (engine-verified; GPST Fig. 1) and are gone a
//   couple of steps later. The spec's naïve cadence-1,024 scan would miss
//   them entirely, so the detector instead maintains incremental *moment
//   invariants* of the track set (Σx, Σx², Σx³, cross terms — O(1) wrapping
//   updates per newly visited cell). Symmetry of the set about the bbox
//   centre implies a set of exact integer identities on those moments; the
//   identities are cheap necessary conditions evaluated every step, and only
//   when one kind's conditions all pass does the full O(track) confirming
//   scan run. Confirm scans are additionally rate-limited (`scanGap`) so
//   permanently set-symmetric worlds (RF's two-cell-wide counter column)
//   stay O(1) amortised per step at scale.
//
// * Events are episodes: symmetric moments cluster (RRLL holds mirror-H
//   symmetry dozens of times in the 400 steps around its famous 16,464), so
//   one `symmetryDetected` event opens an episode and re-confirmations
//   within max(`episodeWindow`, 4 × the confirm-scan gap) steps extend it
//   silently. The gap is 1 on a small track with no recent hold,
//   max(32, visited / 16) for a kind that held within the last 256 steps on
//   a track above 1,024 cells, and `visited` beyond 4,096 cells (see
//   `maybeScanSymmetry`) — so the window is 64 only in the first case. The
//   per-step holding state stays queryable (`DetectorReadout`).

/// Which detector layers to run (SPEC.md §4.5). All on by default.
public struct DetectorOptions: Hashable, Codable, Sendable {
    /// Highway / bounded-cycle detection, per head while at most
    /// `highwayMaxHeads` are live (QUESTIONS.md Q19 — a strict superset of
    /// §4.5's single-head detector); suspended above the cap.
    public var highway = true
    /// Symmetry detection on the track-with-symbols.
    public var symmetry = true
    /// The growth series (geometric sampling schedule).
    public var growth = true
    /// Largest pose period the highway detector can find. Clamped to
    /// 1…1,048,576 at use: each head's ring holds ~3× this many poses, and
    /// an unbounded value allocated gigabytes per head or overflowed the
    /// capacity arithmetic (review F030).
    public var highwayMaxPeriod = 4096
    public static let highwayMaxPeriodLimit = 1 << 20
    /// Most live heads that still get per-head highway detection (each
    /// head's pose ring costs ~196 KB; spawn-heavy worlds must not pay
    /// that per head). Clamped to ≥ 1 at use. No persisted encodings of
    /// DetectorOptions exist, so changing this shape needs no migration.
    public var highwayMaxHeads = 16
    /// Q20's per-period re-announcement backoff. ON (the default) keeps
    /// straight-run construction rules from flooding the log with
    /// detect/broken chatter. OFF makes the event stream a memoryless
    /// function of the pose trajectory — every transient episode is
    /// announced, episode statistics are uncensored, and an interrupted
    /// run's events match an uninterrupted one's (deep-hunt research
    /// mode; the ant-4 hunt's original six "episodes" were the censored
    /// view of a ~1.5×10⁹-step transient cadence). The soundness pieces —
    /// the 64-step evidence floor and divisor matching — are unaffected.
    public var highwayReannouncementBackoff = true

    public init() {}
    public static let standard = DetectorOptions()
    /// `.standard` with the re-announcement backoff off (uncensored
    /// episode logging for long headless hunts).
    public static var uncensoredEpisodes: DetectorOptions {
        var options = DetectorOptions()
        options.highwayReannouncementBackoff = false
        return options
    }
}

/// One head's highway/bounded-cycle detection in a readout (Q19).
public struct HeadHighway: Hashable, Sendable {
    /// nil when the detection was announced in a single-head world (the
    /// pre-Q19 wording); otherwise the head's id. A colony that collapsed
    /// to one head keeps its id-stamped detection.
    public let head: UInt32?
    public let readout: HighwayReadout
}

/// One growth-series sample (SPEC.md §4.5): recorded on a geometric step
/// schedule (ratio ≈ 1.05, so ~380 points cover a 10⁸-step run).
public struct GrowthSample: Hashable, Codable, Sendable {
    public let step: UInt64
    public let trackBoundingBoxArea: Int
    public let cellsVisited: Int
    public let liveHeads: Int
    /// Euclidean distance of the farthest live head from the world origin
    /// (0,0) — §2.5's default start cell.
    public let distanceFromOrigin: Double
    /// Live heads per state, index = state − 1 (M6: Turk's SIR model reads
    /// its susceptible/infectious/recovered counts off the head states —
    /// acceptance H's chart). Empty for samples recorded before M6.
    public var headsByState: [Int] = []
}

/// A live highway / bounded-cycle detection.
public struct HighwayReadout: Hashable, Sendable {
    public let period: Int
    /// Pose displacement per period; zero for a bounded cycle.
    public let drift: CellCoord
    /// Step at which the detection event fired.
    public let detectedAtStep: UInt64
    public var isBoundedCycle: Bool { drift.x == 0 && drift.y == 0 }
}

/// A snapshot of detector state for the UI and tests.
public struct DetectorReadout: Hashable, Sendable {
    public let options: DetectorOptions
    /// Current detections, one entry per head with a live highway or
    /// bounded cycle, ordered by head id (Q19).
    public let highways: [HeadHighway]
    /// False while the highway detector is suspended (more live heads than
    /// `options.highwayMaxHeads`).
    public let highwayActive: Bool
    /// Last step at which each symmetry kind was confirmed to hold. Exact
    /// at every step while the track has ≤ 4,096 cells and on the
    /// incremental continuation path (a hold carried from the step before
    /// — including through a bbox that grows symmetrically); on larger
    /// tracks confirmations are amortised with a track-scaled gap, so a
    /// reported hold is always sound but may have begun earlier (QUESTIONS
    /// Q14 as amended by the fix phase, review F083).
    public let symmetryLastHold: [SymmetryKind: UInt64]
    /// Number of growth samples recorded so far.
    public let growthSampleCount: Int
}

/// The per-simulator detector layer. Internal mutable state; owned by (and
/// reached through) a `Simulator`.
final class DetectorSuite {
    let options: DetectorOptions
    unowned let simulator: Simulator

    /// Steps a symmetry episode may go unconfirmed before the next hold
    /// starts a new episode (and a new event). Chosen against RL's central
    /// symmetries — the gaps 97→184 and 385→472 are 87 steps and must
    /// separate into distinct events, while 368→369→384→385 (gaps ≤ 15)
    /// must coalesce.
    static let episodeWindow: UInt64 = 64
    /// Minimum track size before symmetry events fire (tiny tracks are
    /// symmetric by accident; matches the M3 diagnostic's threshold).
    static let symmetryMinimumTrack = 20

    init(options: DetectorOptions, simulator: Simulator) {
        self.options = options
        self.simulator = simulator
        let maxPeriod = min(max(options.highwayMaxPeriod, 1), DetectorOptions.highwayMaxPeriodLimit)
        ringCapacity = max(64, (3 * maxPeriod + 66).nextPowerOfTwo)
        highwayMaxHeads = max(1, options.highwayMaxHeads)
        highwaySuspended = simulator.heads.count > highwayMaxHeads
        stepChangesBuffer = .allocate(capacity: Self.stepChangesLimit)
        witnessCells = .allocate(capacity: 5)
        witnessCells.initialize(repeating: (0, 0, 0, 0), count: 5)
        lastScanMutation = .allocate(capacity: 5)
        lastScanMutation.initialize(repeating: 0, count: 5)
        lastScanStep = .allocate(capacity: 5)
        lastScanStep.initialize(repeating: 0, count: 5)
        lastHoldStep = .allocate(capacity: 5)
        lastHoldStep.initialize(repeating: .max, count: 5)
        lastEventHold = .allocate(capacity: 5)
        lastEventHold.initialize(repeating: .max, count: 5)
        if case .torus(let width, let height) = simulator.topology {
            torusWidth = Int32(width)
            torusHeight = Int32(height)
            if width <= Self.torusFrameSideLimit, height <= Self.torusFrameSideLimit {
                torusFrameEnabled = true
                columnCounts = [Int32](repeating: 0, count: width)
                rowCounts = [Int32](repeating: 0, count: height)
            }
        } else {
            torusWidth = 0
            torusHeight = 0
        }
    }

    /// Torus dimensions (0 = infinite plane). Pose rings hold wrapped
    /// coordinates, so on a torus pose differences are compared modulo the
    /// world: a highway keeps its detection across every wrap instead of
    /// breaking (and, under Q20, being backed off) at each edge crossing.
    private let torusWidth: Int32
    private let torusHeight: Int32

    deinit {
        stepChangesBuffer.deallocate()
        witnessCells.deallocate()
        lastScanMutation.deallocate()
        lastScanStep.deallocate()
        lastHoldStep.deallocate()
        lastEventHold.deallocate()
    }

    // MARK: Pose rings (highway / bounded cycle, per head — Q19)

    struct Pose: Equatable {
        var x: Int32 = 0
        var y: Int32 = 0
        var direction: UInt8 = 0
        var state: UInt8 = 0
    }

    /// One head's pose ring: a manually managed circular buffer (per-step
    /// appends must not pay Array's uniqueness/bounds machinery) plus that
    /// head's scan schedule and live detection. Rings follow heads by id
    /// through halts, spawns, and the single↔multi transitions; retired
    /// rings return to the suite's pool for reuse.
    final class HeadRing {
        let buffer: UnsafeMutablePointer<Pose>
        let mask: Int
        var next = 0
        var count = 0
        var ownerID: UInt32 = 0
        var nextScanStep: UInt64 = 0
        var detection: HighwayReadout?
        /// The head value the live detection was announced with (nil in a
        /// single-head world — the pre-Q19 wording); the matching broken
        /// event must reuse it.
        var announcedHead: UInt32?
        /// Per-period retraction counts (QUESTIONS.md Q20): a period that
        /// was announced and then broken — or any multiple of it — must
        /// hold for 2ⁿ× the base evidence window before it is announced
        /// again. Straight runs
        /// along a growing structure's edges (the RF counters, the
        /// LRRRRRLLR square, the RRLLLRLLLRRR triangle) satisfy
        /// pose-periodicity honestly for a few hundred steps at a time; a
        /// genuine highway never breaks, so it never pays this. Keyed by
        /// period — the sweep only consults it for candidates that already
        /// pass the base window, so the hot loop is unchanged.
        var retractions: [Int: Int] = [:]

        init(capacity: Int) {
            // No zero-fill: reads never exceed `count`.
            buffer = .allocate(capacity: capacity)
            mask = capacity - 1
        }

        deinit {
            buffer.deallocate()
        }

        func reset(owner: UInt32, afterStep step: UInt64) {
            next = 0
            count = 0
            ownerID = owner
            detection = nil
            announcedHead = nil
            retractions.removeAll(keepingCapacity: true)
            nextScanStep = Self.alignedScan(after: step)
        }

        @inline(__always)
        func append(_ pose: Pose) {
            buffer[next] = pose
            next = (next + 1) & mask
            if count <= mask { count += 1 }
        }

        /// Pose at (currentStep − back); `back` must be < count.
        @inline(__always)
        func pose(back: Int) -> Pose {
            buffer[(next - 1 - back) & mask]
        }

        /// Scan steps align to absolute multiples of the cadence, so a run
        /// rewound to BEFORE a detection re-detects at the same step and the
        /// log's (step, event) dedup absorbs the re-fire. A rewind that
        /// lands after the detection re-announces at the next aligned scan
        /// (Q19's rewind contract; Q20 records that the dedup does not
        /// absorb that row — fix-phase review F020, kept as pinned).
        static func alignedScan(after step: UInt64) -> UInt64 {
            let cadence: UInt64 = step < 4096 ? 32 : 1024
            return (step / cadence + 1) * cadence
        }
    }

    private let ringCapacity: Int
    private let highwayMaxHeads: Int
    /// Live rings, aligned with `simulator.heads` order (ascending id —
    /// an invariant of the engine's head list).
    private var rings: [HeadRing] = []
    /// Retired rings for reuse: allocation happens only when the live
    /// high-water rises (a spawn/halt-churning world below the cap must
    /// not pay 196 KB of allocation per spawn).
    private var ringPool: [HeadRing] = []
    /// True while more live heads than `highwayMaxHeads` (Q19).
    private var highwaySuspended: Bool
    /// Fast-path cache of `rings[0]`'s hot fields: the single-head per-step
    /// append must not pay a second object's property/ARC traffic (routing
    /// it through the HeadRing object halved detectors-on throughput).
    /// Valid only while `fastBuffer` is non-nil; every path that can change
    /// the ring set flushes and invalidates it first. The head set cannot
    /// change mid-batch, so validity spans whole fast batches.
    private var fastBuffer: UnsafeMutablePointer<Pose>?
    private var fastMask = 0
    private var fastNext = 0
    private var fastCount = 0
    private var fastNextScan: UInt64 = 0

    private func adoptFastRing() {
        let ring = rings[0]
        fastBuffer = ring.buffer
        fastMask = ring.mask
        fastNext = ring.next
        fastCount = ring.count
        fastNextScan = ring.nextScanStep
    }

    /// Writes the cached counters back into `rings[0]` (before scans and
    /// before anything that realigns or discards rings).
    private func flushFastRing() {
        guard fastBuffer != nil, let ring = rings.first else { return }
        ring.next = fastNext
        ring.count = fastCount
    }

    private func invalidateFastRing() {
        flushFastRing()
        fastBuffer = nil
    }

    // MARK: Symmetry moment accumulators
    //
    // Wrapping sums over the track set: a true identity over ℤ holds mod
    // 2⁶⁴ too, so the conditions stay *necessary* under overflow; the
    // confirming scan makes the (astronomically unlikely) wrap-collision
    // false positive harmless.

    private var mN: Int64 = 0
    private var mX: Int64 = 0
    private var mY: Int64 = 0
    private var mXX: Int64 = 0
    private var mYY: Int64 = 0
    private var mXY: Int64 = 0
    private var mXXX: Int64 = 0
    private var mYYY: Int64 = 0
    private var mXXY: Int64 = 0
    private var mXYY: Int64 = 0

    /// Bumped on every track visit, un-visit, and symbol write.
    private var mutationCounter: UInt64 = 0
    // Per-kind schedule state as raw buffers, not Arrays: every read or
    // write of an Array ivar on a class pays a dynamic exclusivity check
    // (swift_beginAccess + TLS — the stepChanges lesson, ~29% of a batch),
    // and the continuation path touches these several times per step.
    private let lastScanMutation: UnsafeMutablePointer<UInt64>
    private let lastScanStep: UnsafeMutablePointer<UInt64>
    /// Last step each kind was confirmed to hold; nil encoded as UInt64.max.
    private let lastHoldStep: UnsafeMutablePointer<UInt64>
    /// Last event step per kind (episode anchor), .max = never.
    private let lastEventHold: UnsafeMutablePointer<UInt64>
    /// Bit i ⇔ kind i's set-moment conditions held after the last change to
    /// the track set. The set (and bbox) change only on visits, so symbol
    /// writes cannot newly satisfy a set condition — the common write-only
    /// step checks this cached mask and returns in a few instructions.
    private var setFilterMask: UInt8 = 0
    private var setFilterDirty = true
    /// Cells changed this step on the general path (visits + writes),
    /// consumed by the incremental hold-continuation; overflow (or a bulk
    /// edit) invalidates the continuation for the step. A fixed raw buffer,
    /// not an Array: appends and the per-step clear run on the fast path,
    /// and a mutating Array call on a class ivar costs a dynamic
    /// exclusivity check (swift_beginAccess + TLS) every step — measured at
    /// ~29% of the whole detectors-on batch.
    private let stepChangesBuffer: UnsafeMutablePointer<(x: Int32, y: Int32)>
    private var stepChangesCount = 0
    private var stepChangesOverflow = false
    private static let stepChangesLimit = 64
    /// Earliest step at which any candidate kind's confirming scan can be
    /// due, as of the last pass through the per-kind loop (F028's second
    /// fast exit): while no kind held at the previous step and the mask is
    /// unchanged, steps before it have nothing to do — gaps only grow
    /// between passes (visits raise them, a hold needs a scan), so the
    /// cached value is a lower bound and skipping is exact.
    private var nextScanDue: UInt64 = 0
    /// The frame the mirror maps were last computed against — on the plane
    /// the axis sums (X, Y) the maps are functions of, on a torus the
    /// four extent bounds. Any change shifts the mirror images and
    /// invalidates the incremental continuation and the witnesses; a
    /// bbox that grows symmetrically (the Langton colonies' arms) keeps
    /// (X, Y) and so keeps the continuation (review F083).
    private var lastFrame: (Int64, Int64, Int64, Int64) = (.max, .max, .max, .max)

    // Witness pairs (review F028): after a confirming scan fails, the first
    // violating (cell, mirror) pair is remembered per kind. The pair keeps
    // proving asymmetry — in O(1), without a grid read — until a cell
    // changed by some step is one of the two, the frame changes, a change
    // list overflows, or a bulk mutation / rewind happens. A fully visited
    // torus makes every filter identity hold forever; without witnesses
    // each write step launched a confirm attempt per kind (5–40× slower).
    private var witnessMask: UInt8 = 0
    private var witnessCells: UnsafeMutablePointer<(x: Int32, y: Int32, mx: Int32, my: Int32)>

    // Torus symmetry frame (review F279): the symmetry axes come from the
    // shortest circular cover of the visited columns and rows — the
    // configuration's own centre on the torus — not from the bounding box
    // of wrapped coordinates, which snaps to the grid centre as soon as a
    // track touches both edges (the default (0, 0) start does within a few
    // steps). Per-axis occupancy counts give the cover; the extent is
    // recomputed (O(side)) only when a column or row becomes occupied or
    // empty. Mirrors are formed in the unwrapped frame and wrapped back.
    // For the axis-aligned kinds (mirror-V/H, central) x ↦ (X − x) mod W
    // is an automorphism of the torus for every X, so the confirming
    // scan's answer is a genuine torus symmetry. The diagonal kinds swap
    // the axes, so their wrapped map is injective only when the cover
    // folds onto the torus — its y-extent ≤ W and its x-extent ≤ H — and
    // they are candidates only then (post-batch review: a 1-wide torus
    // sent a 20-cell column onto ONE cell and "confirmed" both diagonals);
    // the axis-parity preconditions that make those maps involutions hold
    // on the torus as on the plane. When the cover straddles the seam the
    // plane moment identities no longer apply (the maps are not polynomial
    // in the wrapped coordinates), so only the identities are bypassed
    // there and the witnesses carry the cost. A torus wider or taller than
    // `torusFrameSideLimit` keeps the plane frame (documented; the grid
    // frame is what such a run reports).
    static let torusFrameSideLimit = 1 << 16
    private var torusFrameEnabled = false
    private var columnCounts: [Int32] = []
    private var rowCounts: [Int32] = []
    private var extentDirty = true
    /// Unwrapped extent per axis: `x1 ≥ torusWidth` when it straddles.
    private var frameX0: Int64 = 0, frameX1: Int64 = -1
    private var frameY0: Int64 = 0, frameY1: Int64 = -1
    private var frameStraddles = false

    // MARK: Growth series

    private(set) var growthSeries: [GrowthSample] = []
    var nextGrowthStep: UInt64 = 1

    /// Approximate bytes held by the layer: every pose ring, live or pooled,
    /// plus the torus frame's occupancy counts (§7.8 accounting, F013).
    var footprintBytes: Int {
        (rings.count + ringPool.count) * ringCapacity * MemoryLayout<Pose>.stride
            + (columnCounts.count + rowCounts.count) * 4
    }

    // MARK: Readout

    var readout: DetectorReadout {
        var holds: [SymmetryKind: UInt64] = [:]
        for (i, kind) in SymmetryKind.allCases.enumerated()
        where lastHoldStep[i] != .max {
            holds[kind] = lastHoldStep[i]
        }
        return DetectorReadout(
            options: options,
            highways: rings.compactMap { ring in
                ring.detection.map { HeadHighway(head: ring.announcedHead, readout: $0) }
            },
            highwayActive: options.highway && !highwaySuspended,
            symmetryLastHold: holds,
            growthSampleCount: growthSeries.count)
    }

    // MARK: Attach-time baseline

    /// Rebuilds the moment accumulators from the full track plane and seeds
    /// the growth series — called once at attach so mid-run attachment (the
    /// Measure tab's detector toggle) starts from a consistent state.
    func rebaseline() {
        mN = 0; mX = 0; mY = 0
        mXX = 0; mYY = 0; mXY = 0
        mXXX = 0; mYYY = 0; mXXY = 0; mXYY = 0
        if torusFrameEnabled {
            for i in columnCounts.indices { columnCounts[i] = 0 }
            for i in rowCounts.indices { rowCounts[i] = 0 }
            extentDirty = true
        }
        witnessMask = 0
        nextScanDue = 0
        lastFrame = (.max, .max, .max, .max)
        simulator.forEachTrackedCell { x, y in
            self.accumulateVisit(x, y)
            return true
        }
        mutationCounter &+= 1
        let step = simulator.stepCount
        nextGrowthStep = max(step + 1, 1)
        if options.growth {
            recordGrowthSample(step: step)
        }
        // Rings build lazily: the first recorded step realigns them to the
        // current head set (mid-run attach included).
        discardRingsSilently()
        highwaySuspended = simulator.heads.count > highwayMaxHeads
    }

    // MARK: Per-step hooks

    /// Fast-path hook: called once per completed single-head step with the
    /// post-step pose and the loop's live statistics (the simulator's stored
    /// stats are stale inside a batch).
    @inline(__always)
    func recordFastStep(
        step: UInt64, x: Int32, y: Int32, direction: UInt8, state: UInt8,
        newlyVisited: Bool, wrote: Bool, writeX: Int32, writeY: Int32,
        minX: Int32, minY: Int32, maxX: Int32, maxY: Int32, visited: Int
    ) {
        if newlyVisited { accumulateVisit(x, y) }
        if newlyVisited || wrote { mutationCounter &+= 1 }
        if options.highway {
            // The cache is adopted on the first fast step after attach,
            // rewind, or any general step (all of which invalidate it); the
            // sole head's ring — history and any live detection — carries
            // over from a colony that collapsed to one head.
            if fastBuffer == nil {
                highwaySuspended = false
                realignRings(atStep: step)
                adoptFastRing()
            }
            fastBuffer.unsafelyUnwrapped[fastNext] = Pose(
                x: x, y: y, direction: direction, state: state)
            fastNext = (fastNext + 1) & fastMask
            if fastCount <= fastMask { fastCount += 1 }
            if step >= fastNextScan {
                flushFastRing()
                let ring = rings[0]
                scanHighway(ring: ring, step: step)
                fastNextScan = ring.nextScanStep
            }
        }
        if options.symmetry {
            // Every step, like the general path: a write-free revisit (an
            // identity-write entry, common in Turk's tables) still extends
            // a hold through the O(0) incremental continuation, so the two
            // paths report the same `symmetryLastHold` for one trajectory
            // (review F023). {L,R,F,B} letter rules write on every step, so
            // their event streams are untouched.
            maybeScanSymmetry(
                step: step, minX: minX, minY: minY, maxX: maxX, maxY: maxY,
                visited: visited,
                wroteCell: wrote ? (writeX, writeY) : nil,
                visitedCell: newlyVisited ? (x, y) : nil)
        }
    }

    /// General-path hook: called once per completed multi-head (or forced
    /// general) step, after heads/spawns/halts are final. Track visits have
    /// already arrived via `noteVisit(_:_:)`.
    func recordGeneralStep(step: UInt64) {
        let heads = simulator.heads
        invalidateFastRing()
        if options.highway {
            if heads.count > highwayMaxHeads {
                // Q19's cap: per-head rings are ~196 KB each; spawn-heavy
                // worlds suspend rather than paying that per head. Every
                // active detection retracts once.
                if !highwaySuspended {
                    for ring in rings {
                        retireRing(ring, step: step)
                    }
                    rings.removeAll(keepingCapacity: true)
                    highwaySuspended = true
                }
            } else {
                highwaySuspended = false
                // Follow the head set by id: halts retire rings (retracting
                // their detections), spawns take pooled rings, survivors —
                // including a colony collapsing to one head — keep their
                // history and any live detection.
                realignRings(atStep: step)
                for (index, head) in heads.enumerated() {
                    let ring = rings[index]
                    ring.append(
                        Pose(
                            x: head.position.x, y: head.position.y,
                            direction: head.direction.rawValue, state: head.state))
                    if step >= ring.nextScanStep {
                        scanHighway(ring: ring, step: step)
                    }
                }
            }
        }
        if options.symmetry, let bbox = simulator.trackBoundingBox {
            maybeScanSymmetry(
                step: step, minX: bbox.minX, minY: bbox.minY,
                maxX: bbox.maxX, maxY: bbox.maxY,
                visited: simulator.distinctCellsVisited,
                wroteCell: nil, visitedCell: nil)
        }
        if options.growth, step >= nextGrowthStep {
            recordGrowthSample(step: step)
        }
    }

    /// The sole fast-path head halted (review F019): the general path
    /// retires a removed head's ring through `realignRings`, but the fast
    /// path's halt epilogue never reached the suite, so a dead world kept
    /// a live highway in its readout and never logged the broken event.
    func recordHalt(step: UInt64) {
        invalidateFastRing()
        for ring in rings {
            retireRing(ring, step: step)
        }
        rings.removeAll(keepingCapacity: true)
        highwaySuspended = false
    }

    /// A track cell was newly visited (general path / initial placement).
    @inline(__always)
    func noteVisit(_ x: Int32, _ y: Int32) {
        accumulateVisit(x, y)
        mutationCounter &+= 1
        guard options.symmetry else { return }
        if stepChangesCount < Self.stepChangesLimit {
            stepChangesBuffer[stepChangesCount] = (x, y)
            stepChangesCount &+= 1
        } else {
            stepChangesOverflow = true
        }
    }

    /// A track bit was cleared by undo-ring step-back (QUESTIONS.md Q2).
    @inline(__always)
    func noteUnvisit(_ x: Int32, _ y: Int32) {
        let X = Int64(x), Y = Int64(y)
        let xx = X &* X, yy = Y &* Y
        mN &-= 1
        mX &-= X; mY &-= Y
        mXX &-= xx; mYY &-= yy; mXY &-= X &* Y
        mXXX &-= xx &* X; mYYY &-= yy &* Y
        mXXY &-= xx &* Y; mXYY &-= X &* yy
        mutationCounter &+= 1
        setFilterDirty = true
        if torusFrameEnabled {
            columnCounts[Int(x)] &-= 1
            if columnCounts[Int(x)] == 0 { extentDirty = true }
            rowCounts[Int(y)] &-= 1
            if rowCounts[Int(y)] == 0 { extentDirty = true }
        }
    }

    /// Recomputes the torus extent per axis: the complement of the largest
    /// circular run of unoccupied columns (rows), the earliest such run on
    /// ties; a fully occupied axis keeps the grid frame [0, side).
    private func recomputeExtent() {
        func cover(_ counts: [Int32]) -> (lo: Int64, hi: Int64) {
            let n = counts.count
            guard let firstOccupied = counts.firstIndex(where: { $0 != 0 }) else {
                return (0, -1)
            }
            var bestStart = -1, bestLength = 0
            var pos = firstOccupied, walked = 0
            while walked < n {
                while walked < n, counts[pos] != 0 {
                    pos += 1
                    if pos == n { pos = 0 }
                    walked += 1
                }
                if walked >= n { break }
                let start = pos
                var length = 0
                while walked < n, counts[pos] == 0 {
                    pos += 1
                    if pos == n { pos = 0 }
                    walked += 1
                    length += 1
                }
                if length > bestLength || (length == bestLength && start < bestStart) {
                    bestLength = length
                    bestStart = start
                }
            }
            if bestLength == 0 { return (0, Int64(n) - 1) }
            let lo = Int64((bestStart + bestLength) % n)
            return (lo, lo + Int64(n - bestLength) - 1)
        }
        let fx = cover(columnCounts)
        let fy = cover(rowCounts)
        frameX0 = fx.lo; frameX1 = fx.hi
        frameY0 = fy.lo; frameY1 = fy.hi
        frameStraddles = fx.hi >= Int64(torusWidth) || fy.hi >= Int64(torusHeight)
        extentDirty = false
    }

    /// True when a cell changed this step is a member of kind `i`'s witness
    /// pair — the only way the pair can stop proving asymmetry.
    @inline(__always)
    private func witnessTouched(
        _ i: Int, wroteCell: (x: Int32, y: Int32)?, visitedCell: (x: Int32, y: Int32)?
    ) -> Bool {
        let w = witnessCells[i]
        @inline(__always)
        func hits(_ x: Int32, _ y: Int32) -> Bool {
            (x == w.x && y == w.y) || (x == w.mx && y == w.my)
        }
        if let c = wroteCell, hits(c.x, c.y) { return true }
        if let c = visitedCell, hits(c.x, c.y) { return true }
        for k in 0..<stepChangesCount {
            let c = stepChangesBuffer[k]
            if hits(c.x, c.y) { return true }
        }
        return false
    }

    /// A symbol changed on the general path: symmetry-with-symbols may have
    /// changed at this cell.
    @inline(__always)
    func noteSymbolMutation(_ x: Int32, _ y: Int32) {
        mutationCounter &+= 1
        guard options.symmetry else { return }
        if stepChangesCount < Self.stepChangesLimit {
            stepChangesBuffer[stepChangesCount] = (x, y)
            stepChangesCount &+= 1
        } else {
            stepChangesOverflow = true
        }
    }

    /// Symbols changed in bulk (pencil edits, undo restores): invalidate
    /// the incremental continuation rather than enumerating cells.
    @inline(__always)
    func noteBulkMutation() {
        mutationCounter &+= 1
        stepChangesOverflow = true
        witnessMask = 0
    }

    /// Transport step-back ran: drop undone poses, truncate the growth
    /// series, and clear detection state that refers to undone steps. The
    /// moment accumulators follow the track plane itself (unchanged under
    /// algebraic reversal per Q2; decremented via `noteUnvisit` under the
    /// ring path), so they need no correction here.
    func rewind(toStep step: UInt64) {
        // Drop the per-head layer wholesale, silently: undo reuses head ids
        // (nextHeadID rewinds with the spawn records), so a kept id-keyed
        // ring could adopt stale poses or a stale detection on re-step.
        discardRingsSilently()
        // The rings are gone, but the suspension is a property of the head
        // count, which the undo has already restored (review F022: a
        // step-back on a colony above the cap read "watching" until the
        // next general step).
        highwaySuspended = simulator.heads.count > highwayMaxHeads
        if let last = growthSeries.last, last.step > step {
            growthSeries.removeAll { $0.step > step }
        }
        nextGrowthStep = step + 1
        mutationCounter &+= 1
        setFilterDirty = true
        stepChangesCount = 0
        stepChangesOverflow = false
        lastFrame = (.max, .max, .max, .max)
        witnessMask = 0
        nextScanDue = 0
        extentDirty = true
        for i in 0..<5 {
            if lastHoldStep[i] != .max, lastHoldStep[i] > step { lastHoldStep[i] = .max }
            if lastEventHold[i] != .max, lastEventHold[i] > step { lastEventHold[i] = .max }
            lastScanStep[i] = 0
            lastScanMutation[i] = 0
        }
    }

    // MARK: Growth sampling

    /// One axis of a head's distance from the origin in the world's own
    /// metric: on a torus the shorter way round (review F280 — the plane
    /// metric on wrapped coordinates charted a sawtooth).
    @inline(__always)
    private func axisOffset(_ v: Int32, _ size: Int32) -> Double {
        guard size > 0 else { return Double(v) }
        let r = Int(v)  // torus coordinates are already wrapped into [0, size)
        return Double(min(r, Int(size) - r))
    }

    func recordGrowthSample(step: UInt64) {
        let stats = simulator.stats
        var distance = 0.0
        var byState = [Int](repeating: 0, count: simulator.rule.stateCount)
        for head in simulator.heads {
            let dx = axisOffset(head.position.x, torusWidth)
            let dy = axisOffset(head.position.y, torusHeight)
            let d = dx * dx + dy * dy
            if d > distance { distance = d }
            let index = Int(head.state) - 1
            if index >= 0, index < byState.count { byState[index] += 1 }
        }
        growthSeries.append(
            GrowthSample(
                step: step,
                trackBoundingBoxArea: stats.trackBoundingBox?.area ?? 0,
                cellsVisited: stats.distinctCellsVisited,
                liveHeads: stats.liveHeadCount,
                distanceFromOrigin: distance.squareRoot(),
                headsByState: byState))
        nextGrowthStep = max(step + 1, UInt64(Double(step) * 1.05))
    }

    /// Fast-path growth sampling with the loop's live values.
    @inline(__always)
    func recordGrowthSampleFast(
        step: UInt64, x: Int32, y: Int32, state: UInt8,
        minX: Int32, minY: Int32, maxX: Int32, maxY: Int32, visited: Int
    ) {
        let (product, overflow) = (Int(maxX) - Int(minX) + 1).multipliedReportingOverflow(
            by: Int(maxY) - Int(minY) + 1)
        let area = overflow ? Int.max : product  // a placed corner head (F005)
        let dx = axisOffset(x, torusWidth), dy = axisOffset(y, torusHeight)
        let d = dx * dx + dy * dy
        var byState = [Int](repeating: 0, count: simulator.rule.stateCount)
        let index = Int(state) - 1
        if index >= 0, index < byState.count { byState[index] = 1 }
        growthSeries.append(
            GrowthSample(
                step: step,
                trackBoundingBoxArea: area,
                cellsVisited: visited,
                liveHeads: 1,
                distanceFromOrigin: d.squareRoot(),
                headsByState: byState))
        nextGrowthStep = max(step + 1, UInt64(Double(step) * 1.05))
    }

    // MARK: Highway detection (per head — Q19)

    /// Aligns `rings` with the current head list by id (both are always
    /// ascending: initial ids 0..<n, spawns monotone, halts preserve order,
    /// undo's merge restores order). Survivors keep their rings — history
    /// and live detections included; removed heads' rings retire (emitting
    /// broken events stamped with `step`, the step whose head-set change
    /// retired them — the halt's own step, review F021); new heads take
    /// pooled rings whose scan schedule seeds from the step before.
    private func realignRings(atStep step: UInt64) {
        let heads = simulator.heads
        if rings.count == heads.count {
            var aligned = true
            for index in 0..<rings.count where rings[index].ownerID != heads[index].id {
                aligned = false
                break
            }
            if aligned { return }
        }
        var newRings: [HeadRing] = []
        newRings.reserveCapacity(heads.count)
        var old = 0
        for head in heads {
            while old < rings.count, rings[old].ownerID < head.id {
                retireRing(rings[old], step: step)
                old += 1
            }
            if old < rings.count, rings[old].ownerID == head.id {
                newRings.append(rings[old])
                old += 1
            } else {
                let ring = ringPool.popLast() ?? HeadRing(capacity: ringCapacity)
                ring.reset(owner: head.id, afterStep: step &- 1)
                newRings.append(ring)
            }
        }
        while old < rings.count {
            retireRing(rings[old], step: step)
            old += 1
        }
        rings = newRings
    }

    /// Retires a removed head's ring to the pool, retracting its live
    /// detection with the head value it was announced under.
    private func retireRing(_ ring: HeadRing, step: UInt64) {
        if let d = ring.detection {
            simulator.pendingEvents.append(
                d.isBoundedCycle
                    ? .boundedCycleBroken(step: step, period: d.period, head: ring.announcedHead)
                    : .highwayBroken(step: step, period: d.period, head: ring.announcedHead))
            ring.detection = nil
        }
        ringPool.append(ring)
    }

    /// Pools every ring without emitting events (rewind, re-attach).
    private func discardRingsSilently() {
        fastBuffer = nil
        for ring in rings {
            ring.detection = nil
            ringPool.append(ring)
        }
        rings.removeAll(keepingCapacity: true)
        highwaySuspended = false
    }

    private func scanHighway(ring: HeadRing, step: UInt64) {
        defer { ring.nextScanStep = HeadRing.alignedScan(after: step) }
        // Detections announce head == nil in a single-head world (the
        // pre-Q19 wording) and the owner id otherwise; the matching broken
        // event reuses whatever was announced.
        let announce: UInt32? = simulator.heads.count == 1 ? nil : ring.ownerID

        if let d = ring.detection {
            if verifyPeriod(ring: ring, period: d.period, drift: d.drift) { return }
            simulator.pendingEvents.append(
                d.isBoundedCycle
                    ? .boundedCycleBroken(step: step, period: d.period, head: ring.announcedHead)
                    : .highwayBroken(step: step, period: d.period, head: ring.announcedHead))
            ring.detection = nil
            ring.announcedHead = nil
            ring.retractions[d.period, default: 0] += 1
            // Fall through: a different (longer) period may hold already.
        }

        let maxPeriod = min(options.highwayMaxPeriod, (ring.count - 1) / 3)
        guard maxPeriod >= 1 else { return }
        let newest = ring.pose(back: 0)
        // Periods that held over the base window this scan but failed their
        // Q20 backoff, with the exact extent of history over which their
        // periodicity holds. On a long straight run every multiple q of
        // such a period also passes the base window, and verifying each
        // one made a scan O(L²/p) (adversarial review, round 1). The base
        // verify of q is IMPLIED — not re-walked — when q's whole base
        // window lies inside p's periodic stretch (base(q) + q ≤ extent +
        // p: every p-step the q-difference sums is a verified one). Its
        // backoff check always runs: skipping multiples outright silenced a
        // genuine highway whose period divides the scan cadence and whose
        // cycle has a straight segment at the scan phase (round 3). The
        // far-end probe keeps that check O(1) on a run shorter than the
        // window.
        var blocked: [(period: Int, extent: Int, exhausted: Bool)] = []
        // The retraction table as a contiguous array: on a long straight
        // run thousands of implied multiples consult it per scan, and
        // Dictionary iteration per candidate dominated the scan.
        let retracted: [(period: Int, count: Int)] = ring.retractions.isEmpty
            ? [] : ring.retractions.map { (period: $0.key, count: $0.value) }
        for period in 1...maxPeriod {
            let anchor = ring.pose(back: period)
            // A period must preserve direction and state exactly.
            guard anchor.direction == newest.direction, anchor.state == newest.state
            else { continue }
            let drift = CellCoord(
                x: normalisedDelta(newest.x &- anchor.x, torusWidth),
                y: normalisedDelta(newest.y &- anchor.y, torusHeight))
            // A root period's extent also pins where every implied
            // multiple's backoff check must fail: the q-difference at
            // k* = extent − q + p sums j p-differences of which exactly the
            // last is the broken one and the rest are verified — a
            // guaranteed mismatch, no walk needed (a square spiral's older
            // arms share the current arm's orientation, so the far-end and
            // halving probes pass by geometry and the linear pass walked
            // the whole arm, for every multiple: turk-spiral at 45% of the
            // pre-Q20 engine). If k* lies beyond q's window the full verify
            // runs — and can pass, legitimately: the run outlasts it.
            var root: (period: Int, extent: Int, exhausted: Bool)?
            if !blocked.isEmpty {
                let base = Self.baseWindow(period)
                for b in blocked where period % b.period == 0 && base + period <= b.extent + b.period {
                    root = b
                    break
                }
            }
            if root == nil {
                guard verifyPeriod(ring: ring, period: period, drift: drift) else { continue }
            }
            // Re-detection backoff (Q20): only consulted for a candidate
            // that already holds over the base window. The retraction
            // counts of every divisor apply (once p is backed off the
            // sweep would otherwise announce 2p, 3p, … in turn).
            // Retractions are still RECORDED with the backoff option off —
            // only the consultation is skipped, so flipping the option
            // mid-run behaves as if it had always been set.
            if options.highwayReannouncementBackoff, !retracted.isEmpty {
                var count = 0
                for r in retracted where period % r.period == 0 { count += r.count }
                if count > 0 {
                    let window = backoffWindow(period: period, retractions: count)
                    if let root {
                        // Exhausted extent: the root ran out of history
                        // before mismatching, so its backoff failed on the
                        // count guard — and q's window is longer still.
                        let kStar = root.extent - period + root.period
                        if root.exhausted || kStar < window { continue }
                    }
                    guard verifyPeriod(ring: ring, period: period, drift: drift, window: window)
                    else {
                        // Only a root period is recorded: an implied
                        // multiple's multiples are already covered, and
                        // measuring every one's extent would be O(L²) again.
                        if root == nil {
                            let (extent, exhausted) = periodicExtent(
                                ring: ring, period: period, drift: drift)
                            blocked.append((period, extent, exhausted))
                        }
                        continue
                    }
                }
            }
            ring.detection = HighwayReadout(
                period: period, drift: drift, detectedAtStep: step)
            ring.announcedHead = announce
            simulator.pendingEvents.append(
                ring.detection!.isBoundedCycle
                    ? .boundedCycleDetected(step: step, period: period, head: announce)
                    : .highwayDetected(step: step, period: period, drift: drift, head: announce))
            return
        }
    }

    /// True when pose(t−k) − pose(t−k−period) == drift (with equal direction
    /// and state) for all k in 0..<window — §4.5's "constant offset v over
    /// 3p steps", hardened with a 64-step evidence floor: chaotic phases
    /// routinely produce short zigzags that satisfy the raw 3p criterion for
    /// tiny p (RL and RLL both do), so small periods must persist for at
    /// least 64 + p steps before they count. Probes a few spread offsets
    /// before the full pass so the per-candidate cost stays O(1) for
    /// aperiodic motion.
    /// §4.5's evidence window: pose-periodicity must hold over 2p steps
    /// (3p of history including the period itself), floored at 64 against
    /// chaos zigzags.
    @inline(__always)
    private static func baseWindow(_ period: Int) -> Int {
        max(2 * period, 64)
    }

    /// The Q20 backoff window for a period retracted `retractions` times:
    /// the base window doubled per retraction, clamped so the ring can
    /// still satisfy it (`count > window + period`, count ≤ capacity). The
    /// clamp is the documented ceiling — a run longer than the ring holds
    /// re-announces once per traversal, as it must: the ring cannot hold
    /// more evidence.
    private func backoffWindow(period: Int, retractions: Int) -> Int {
        let ceiling = ringCapacity - period - 1
        let base = Self.baseWindow(period)
        // Shift by at most enough to exceed the ceiling (avoids << overflow
        // for absurd retraction counts; min(…, 30) keeps the exponent sane).
        let shift = min(retractions, 30)
        let doubled = base << shift
        return doubled < 0 || doubled > ceiling ? ceiling : doubled
    }

    /// A pose-coordinate difference normalised into the torus's shortest
    /// representative, canonical per residue class (identity on the
    /// infinite plane): reduce to the non-negative residue first, then fold
    /// the upper half down — ties go to +size/2. Folding a signed residue
    /// directly was wrong at size 1 (0 ↦ 1: bounded cycles on a 1-wide torus
    /// announced as highways) and non-canonical for odd sizes.
    @inline(__always)
    private func normalisedDelta(_ delta: Int32, _ size: Int32) -> Int32 {
        guard size > 0 else { return delta }
        // Ring poses are wrapped, so a delta lies in (−size, size) and one
        // conditional fold replaces the two divisions that cost a torus
        // scan ~1.9× the plane's at the default period (review F029); the
        // `%` stays only for an out-of-range caller.
        var d = delta
        if d <= -size || d >= size { d %= size }
        if d < 0 { d += size }
        if d > size / 2 { d -= size }
        return d
    }

    /// pose(t − k) − pose(t − k − period) == drift (modulo the torus).
    @inline(__always)
    private func poseMatches(ring: HeadRing, k: Int, period: Int, drift: CellCoord) -> Bool {
        let a = ring.pose(back: k)
        let b = ring.pose(back: k + period)
        guard a.direction == b.direction, a.state == b.state else { return false }
        let dx = a.x &- b.x, dy = a.y &- b.y
        if torusWidth == 0 {
            return dx == drift.x && dy == drift.y
        }
        // dx ∈ (−w, w) and drift ∈ (−w/2, w/2], so the residue is 0 only at
        // 0 or ±w — no division (review F029).
        let rx = dx &- drift.x, ry = dy &- drift.y
        return (rx == 0 || rx == torusWidth || rx == -torusWidth)
            && (ry == 0 || ry == torusHeight || ry == -torusHeight)
    }

    /// The first k at which `poseMatches` fails for a period known to hold
    /// over its base window (so the walk starts there); `exhausted` when
    /// the ring's history ran out first (no mismatch found). Cost
    /// O(extent), paid once per root blocked period per scan.
    private func periodicExtent(
        ring: HeadRing, period: Int, drift: CellCoord
    ) -> (extent: Int, exhausted: Bool) {
        var k = Self.baseWindow(period)
        while ring.count > k + period {
            if !poseMatches(ring: ring, k: k, period: period, drift: drift) {
                return (k, false)
            }
            k += 1
        }
        return (k, true)
    }

    private func verifyPeriod(
        ring: HeadRing, period: Int, drift: CellCoord, window explicitWindow: Int? = nil
    ) -> Bool {
        let window = explicitWindow ?? Self.baseWindow(period)
        guard ring.count > window + period else { return false }
        @inline(__always)
        func matches(_ k: Int) -> Bool {
            poseMatches(ring: ring, k: k, period: period, drift: drift)
        }
        // Far end first: a run shorter than the window (the Q20 backoff's
        // whole purpose) mismatches in O(1) instead of after an O(window)
        // walk; then halving probes, then the full pass.
        if !matches(window - 1) { return false }
        var probe = window >> 1
        while probe > 0 {
            if !matches(probe) { return false }
            probe >>= 1
        }
        for k in 1..<window where !matches(k) {
            return false
        }
        return true
    }

    // MARK: Symmetry detection

    @inline(__always)
    private func accumulateVisit(_ x: Int32, _ y: Int32) {
        let X = Int64(x), Y = Int64(y)
        let xx = X &* X, yy = Y &* Y
        mN &+= 1
        mX &+= X; mY &+= Y
        mXX &+= xx; mYY &+= yy; mXY &+= X &* Y
        mXXX &+= xx &* X; mYYY &+= yy &* Y
        mXXY &+= xx &* Y; mXYY &+= X &* yy
        setFilterDirty = true
        if torusFrameEnabled {
            columnCounts[Int(x)] &+= 1
            if columnCounts[Int(x)] == 1 { extentDirty = true }
            rowCounts[Int(y)] &+= 1
            if rowCounts[Int(y)] == 1 { extentDirty = true }
        }
    }

    @inline(__always)
    private func maybeScanSymmetry(
        step: UInt64, minX: Int32, minY: Int32, maxX: Int32, maxY: Int32, visited: Int,
        wroteCell: (x: Int32, y: Int32)?, visitedCell: (x: Int32, y: Int32)?
    ) {
        defer {
            stepChangesCount = 0
            stepChangesOverflow = false
        }
        guard visited >= Self.symmetryMinimumTrack else { return }
        // The frame: axis sums on the plane; on a torus the circular cover
        // (the plane bbox over wrapped coordinates is meaningless there).
        let X: Int64, Y: Int64
        let frame: (Int64, Int64, Int64, Int64)
        if torusFrameEnabled {
            if extentDirty { recomputeExtent() }
            X = frameX0 &+ frameX1
            Y = frameY0 &+ frameY1
            frame = (frameX0, frameX1, frameY0, frameY1)
        } else {
            X = Int64(minX) &+ Int64(maxX)
            Y = Int64(minY) &+ Int64(maxY)
            frame = (X, Y, 0, 0)
        }
        let frameChanged = lastFrame != frame
        if frameChanged {
            lastFrame = frame
            witnessMask = 0
        } else if stepChangesOverflow {
            witnessMask = 0
        } else if witnessMask != 0 {
            for i in 0..<5 where witnessMask & (1 << i) != 0 {
                if witnessTouched(i, wroteCell: wroteCell, visitedCell: visitedCell) {
                    witnessMask &= ~(1 << i)
                }
            }
        }
        var maskChanged = false
        if setFilterDirty {
            maskChanged = true
            var mask: UInt8 = 0
            if torusFrameEnabled && frameStraddles {
                // The moment identities are plane identities; a cover
                // across the seam has none that hold in wrapped coordinates.
                // The diagonal kinds' axis-parity preconditions are not
                // identities but what makes their maps involutions: kept.
                mask = 0x1F
                if (X &- Y) & 1 != 0 { mask &= ~(1 << 2) }
                if (X &+ Y) & 1 != 0 { mask &= ~(1 << 3) }
            } else {
                for i in 0..<5 where filterPasses(kind: i, X: X, Y: Y) {
                    mask |= 1 << i
                }
            }
            if torusFrameEnabled {
                // The diagonal kinds swap the axes: wrapped, they are
                // injective only when the cover folds onto the torus.
                let foldable =
                    frameY1 &- frameY0 &+ 1 <= Int64(torusWidth)
                    && frameX1 &- frameX0 &+ 1 <= Int64(torusHeight)
                if !foldable { mask &= ~0b1100 }
            }
            setFilterMask = mask
            setFilterDirty = false
        }
        guard setFilterMask != 0 else { return }
        let canContinueIncrementally = !frameChanged && !stepChangesOverflow
        // Fast exits (F028), both exactly schedule-preserving. A kind that
        // held at the previous step must run its continuation, so neither
        // applies then.
        var heldAtPrevious = false
        for i in 0..<5 where setFilterMask & (1 << i) != 0 && lastHoldStep[i] == step &- 1 {
            heldAtPrevious = true
        }
        if !heldAtPrevious {
            // (b) No scan is due yet: the loop would only re-evaluate the
            // gating for every kind and `continue`.
            if !maskChanged, step < nextScanDue { return }
            // (a) Every candidate kind has a live witness in the per-step
            // regime (track ≤ 4,096 cells, no kind recently held): the loop
            // would only refresh bookkeeping the gap-1 gating never
            // consults (a covered torus lives here).
            if visited <= 4_096, setFilterMask & ~witnessMask == 0 {
                var recent = false
                for i in 0..<5 where setFilterMask & (1 << i) != 0 {
                    if lastHoldStep[i] != .max, step &- lastHoldStep[i] <= 256 { recent = true }
                }
                if !recent { return }
            }
        }
        var earliestDue = UInt64.max
        for i in 0..<5 where setFilterMask & (1 << i) != 0 {
            // Incremental hold-continuation: if the kind held at the
            // previous step and the mirror maps are unchanged (same bbox),
            // symmetry can only have broken at cells changed THIS step —
            // check just their pairs, O(changes) and exact at every step.
            // Worlds that are symmetric by construction (the M5 Langton
            // colonies) live on this path; they previously paid a full
            // O(track) scan per step and stalled (author report).
            if canContinueIncrementally, lastHoldStep[i] == step &- 1 {
                if changesPreservePairs(
                    kind: i, X: X, Y: Y, wroteCell: wroteCell, visitedCell: visitedCell)
                {
                    lastHoldStep[i] = step
                    lastEventHold[i] = step
                } else {
                    // A mismatched pair proves asymmetry now — no scan
                    // needed to know the hold ended.
                    lastScanStep[i] = step
                    lastScanMutation[i] = mutationCounter
                }
                // The kind's schedule is re-evaluated at the next step
                // (continuation or the gating), so nothing may be skipped.
                earliestDue = step
                continue
            }
            // Full-scan path. Gap regimes (§11.4 exactness vs bounded
            // cost): a kind held within the last 256 steps on a sizeable
            // track re-confirms at a bounded amortised cost (its bbox just
            // moved, or continuation lapsed); otherwise scans are per-step
            // exact while the track is small (every §11.4 landmark — RRLL's
            // 16,464 era is 540 cells) and track-sized beyond, which is
            // O(1)/step amortised. Eligibility always waits for the next
            // filter-passing moment, so sparse symmetric clusters are
            // scanned AT symmetric steps, not sampled blindly.
            let recentlyHeld = lastHoldStep[i] != .max && step &- lastHoldStep[i] <= 256
            let gap: UInt64 =
                recentlyHeld && visited > 1_024
                ? UInt64(max(32, visited >> 4))
                : visited <= 4_096 ? 1 : UInt64(visited)
            // Episode coalescing must outlast the scan spacing, or a
            // permanently-holding world would open a new episode per scan.
            let window = max(Self.episodeWindow, gap &* 4)
            guard mutationCounter != lastScanMutation[i],
                step >= lastScanStep[i] + gap || lastScanStep[i] == 0
            else {
                var due = lastScanStep[i] == 0 ? step : lastScanStep[i] &+ gap
                // A recently held kind's gap is the larger of the two
                // small-track gaps; when "recently held" expires the gap
                // can drop back to 1, so the schedule is re-read there.
                if recentlyHeld { due = min(due, lastHoldStep[i] &+ 257) }
                if due < earliestDue { earliestDue = due }
                continue
            }
            lastScanStep[i] = step
            lastScanMutation[i] = mutationCounter
            var due = step &+ gap
            if recentlyHeld { due = min(due, lastHoldStep[i] &+ 257) }
            if due < earliestDue { earliestDue = due }
            // A live witness pair still violates, so this scan would fail:
            // skip it with exactly a failed scan's bookkeeping (F028). The
            // scan SCHEDULE is untouched — the witness only stands in for
            // a scan that is due — so event timing is the same as without
            // witnesses, and independent of which violating cell the scan
            // happened to find first (tile order is per-instance).
            if witnessMask & (1 << i) != 0 { continue }
            if let violation = confirmScan(kind: i, X: X, Y: Y) {
                // The pair keeps proving asymmetry until one of its cells
                // changes or the frame moves (review F028).
                let mirror = mirrorCell(kind: i, x: violation.x, y: violation.y, X: X, Y: Y)
                    ?? violation
                witnessCells[i] = (violation.x, violation.y, mirror.0, mirror.1)
                witnessMask |= 1 << i
            } else {
                let kind = SymmetryKind.allCases[i]
                if lastEventHold[i] == .max || step - lastEventHold[i] > window {
                    simulator.pendingEvents.append(
                        .symmetryDetected(step: step, kind: kind))
                }
                lastEventHold[i] = step
                lastHoldStep[i] = step
            }
        }
        nextScanDue = earliestDue
    }

    /// The mirror image of a cell under `kind` about the bbox centre, or nil
    /// when the image is not representable. Computed in Int64 and narrowed
    /// once: a far-from-origin track made the old Int32 subtraction trap
    /// (review F278). An unrepresentable mirror can never be on the track,
    /// so callers treat nil as a failed pair — sound, and the in-range
    /// results are unchanged (the frozen goldens stand).
    @inline(__always)
    private func mirrorCell(kind: Int, x: Int32, y: Int32, X: Int64, Y: Int64)
        -> (Int32, Int32)?
    {
        var xi = Int64(x)
        var yi = Int64(y)
        if torusFrameEnabled {
            // Unwrap into the cover's frame (every tracked cell lies in it).
            if xi < frameX0 { xi += Int64(torusWidth) }
            if yi < frameY0 { yi += Int64(torusHeight) }
        }
        let mx: Int64
        let my: Int64
        switch kind {
        case 0: (mx, my) = (X - xi, yi)
        case 1: (mx, my) = (xi, Y - yi)
        case 2:
            let d = (X - Y) / 2
            (mx, my) = (d + yi, xi - d)
        case 3:
            let s = (X + Y) / 2
            (mx, my) = (s - yi, s - xi)
        default: (mx, my) = (X - xi, Y - yi)
        }
        if torusFrameEnabled {
            return (
                Int32(mod(Int(mx), Int(torusWidth))),
                Int32(mod(Int(my), Int(torusHeight)))
            )
        }
        guard let mx32 = Int32(exactly: mx), let my32 = Int32(exactly: my) else { return nil }
        return (mx32, my32)
    }

    /// True when every cell changed this step still pairs correctly with
    /// its mirror — the incremental continuation's exact per-step check.
    private func changesPreservePairs(
        kind: Int, X: Int64, Y: Int64,
        wroteCell: (x: Int32, y: Int32)?, visitedCell: (x: Int32, y: Int32)?
    ) -> Bool {
        @inline(__always)
        func pairOK(_ x: Int32, _ y: Int32) -> Bool {
            guard let (mx, my) = mirrorCell(kind: kind, x: x, y: y, X: X, Y: Y) else { return false }
            return simulator.isTracked(mx, my)
                && simulator.readSymbolRaw(x, y) == simulator.readSymbolRaw(mx, my)
        }
        if let c = wroteCell, !pairOK(c.x, c.y) { return false }
        if let c = visitedCell, !pairOK(c.x, c.y) { return false }
        for i in 0..<stepChangesCount {
            let c = stepChangesBuffer[i]
            if !pairOK(c.x, c.y) { return false }
        }
        return true
    }

    /// Necessary moment identities for symmetry of the track *set* under
    /// each transform, evaluated with wrapping arithmetic. Derivations: with
    /// the transform x′ = f(x, y), every moment Σ g(x, y) over the set must
    /// equal Σ g(x′, y′); expanding for g ∈ {x, y, xy, x³, y³, x²y, xy²,
    /// x², y²} gives the identities below. Kind order follows
    /// `SymmetryKind.allCases`.
    @inline(__always)
    private func filterPasses(kind: Int, X: Int64, Y: Int64) -> Bool {
        switch kind {
        case 0:  // mirrorVertical: (x, y) → (X − x, y)
            guard mN &* X == 2 &* mX else { return false }
            guard X &* mY == 2 &* mXY else { return false }
            guard X &* mYY == 2 &* mXYY else { return false }
            let lhs = (mN &* X &* X &* X) &- (3 &* X &* X &* mX) &+ (3 &* X &* mXX)
            return lhs == 2 &* mXXX
        case 1:  // mirrorHorizontal: (x, y) → (x, Y − y)
            guard mN &* Y == 2 &* mY else { return false }
            guard Y &* mX == 2 &* mXY else { return false }
            guard Y &* mXX == 2 &* mXXY else { return false }
            let lhs = (mN &* Y &* Y &* Y) &- (3 &* Y &* Y &* mY) &+ (3 &* Y &* mYY)
            return lhs == 2 &* mYYY
        case 2:  // diagonal: (x, y) → (d + y, x − d), d = (X − Y) / 2
            guard (X &- Y) & 1 == 0 else { return false }
            let d = (X &- Y) / 2
            let dd = d &* d
            guard mX &- mY == mN &* d else { return false }
            guard mN &* dd &+ 2 &* d &* mY &+ mYY == mXX else { return false }
            guard mXX &- 2 &* d &* mX &+ mN &* dd == mYY else { return false }
            let ddd = dd &* d
            guard mN &* ddd &+ 3 &* dd &* mY &+ 3 &* d &* mYY &+ mYYY == mXXX
            else { return false }
            guard mXXX &- 3 &* d &* mXX &+ 3 &* dd &* mX &- mN &* ddd == mYYY
            else { return false }
            let f = dd &* mX &- mN &* ddd &+ 2 &* d &* mXY &- 2 &* dd &* mY
                &+ mXYY &- d &* mYY
            return f == mXXY
        case 3:  // antidiagonal: (x, y) → (s − y, s − x), s = (X + Y) / 2
            guard (X &+ Y) & 1 == 0 else { return false }
            let s = (X &+ Y) / 2
            let ss = s &* s
            guard mX &+ mY == mN &* s else { return false }
            guard mN &* ss &- 2 &* s &* mY &+ mYY == mXX else { return false }
            guard mN &* ss &- 2 &* s &* mX &+ mXX == mYY else { return false }
            let sss = ss &* s
            guard mN &* sss &- 3 &* ss &* mY &+ 3 &* s &* mYY &- mYYY == mXXX
            else { return false }
            guard mN &* sss &- 3 &* ss &* mX &+ 3 &* s &* mXX &- mXXX == mYYY
            else { return false }
            let f = mN &* sss &- ss &* mX &- 2 &* ss &* mY &+ 2 &* s &* mXY
                &+ s &* mYY &- mXYY
            return f == mXXY
        default:  // central: (x, y) → (X − x, Y − y)
            guard mN &* X == 2 &* mX else { return false }
            guard mN &* Y == 2 &* mY else { return false }
            guard mN &* X &* Y &- X &* mY &- Y &* mX == 0 else { return false }
            let cx = (mN &* X &* X &* X) &- (3 &* X &* X &* mX) &+ (3 &* X &* mXX)
            guard cx == 2 &* mXXX else { return false }
            let cy = (mN &* Y &* Y &* Y) &- (3 &* Y &* Y &* mY) &+ (3 &* Y &* mYY)
            guard cy == 2 &* mYYY else { return false }
            let cxy = (mN &* X &* X &* Y) &- (X &* X &* mY) &- (2 &* X &* Y &* mX)
                &+ (2 &* X &* mXY) &+ (Y &* mXX)
            guard cxy == 2 &* mXXY else { return false }
            let cyx = (mN &* X &* Y &* Y) &- (Y &* Y &* mX) &- (2 &* X &* Y &* mY)
                &+ (2 &* Y &* mXY) &+ (X &* mYY)
            return cyx == 2 &* mXYY
        }
    }

    /// Full confirming scan: every track cell's mirror image must be on the
    /// track and hold the same symbol (GPST's track-with-symbols; the same
    /// predicate as the M3 SymmetryScanDiagnostics). Returns nil when the
    /// symmetry holds, else the first violating cell (the witness, F028).
    /// The sparse path is a manual pointer walk with a one-entry
    /// mirror-tile cache — mirrors of consecutive cells land in the same
    /// tile for runs of 64, and the idiomatic per-cell dictionary lookups
    /// made Debug-build scans ~10× slower.
    private func confirmScan(kind: Int, X: Int64, Y: Int64) -> (x: Int32, y: Int32)? {
        switch simulator.storage {
        case .sparse(let grid):
            return confirmScanSparse(grid, kind: kind, X: X, Y: Y)
        case .torus:
            return confirmScanGeneric(kind: kind, X: X, Y: Y)
        }
    }

    private func confirmScanSparse(
        _ grid: SparseGrid, kind: Int, X: Int64, Y: Int64
    ) -> (x: Int32, y: Int32)? {
        var cacheCoord = TileCoord(tx: .max, ty: .max)
        var cacheTile: Tile?
        for (coord, tile) in grid.tiles {
            let baseX = coord.tx << Tile.shift
            let baseY = coord.ty << Tile.shift
            let track = tile.track
            let symbols = tile.symbols
            var byteIndex = 0
            while byteIndex < Tile.trackByteCount {
                var bits = track[byteIndex]
                if bits != 0 {
                    let indexBase = byteIndex << 3
                    while bits != 0 {
                        let bit = bits.trailingZeroBitCount
                        bits &= bits &- 1
                        let index = indexBase | bit
                        let x = baseX + Int32(index & 63)
                        let y = baseY + Int32(index >> Tile.shift)
                        guard let (mx, my) = mirrorCell(kind: kind, x: x, y: y, X: X, Y: Y)
                        else { return (x, y) }
                        let mCoord = TileCoord(tx: mx >> Tile.shift, ty: my >> Tile.shift)
                        if mCoord != cacheCoord {
                            cacheCoord = mCoord
                            cacheTile = grid.tiles[mCoord]
                        }
                        guard let mirrorTile = cacheTile else { return (x, y) }
                        let mirrorIndex = Int((my & 63) << 6 | (mx & 63))
                        let mirrorBit = UInt8(1 << (mirrorIndex & 7))
                        if mirrorTile.track[mirrorIndex >> 3] & mirrorBit == 0 {
                            return (x, y)
                        }
                        if mirrorTile.symbols[mirrorIndex] != symbols[index] {
                            return (x, y)
                        }
                    }
                }
                byteIndex += 1
            }
        }
        return nil
    }

    private func confirmScanGeneric(kind: Int, X: Int64, Y: Int64) -> (x: Int32, y: Int32)? {
        var violation: (x: Int32, y: Int32)?
        simulator.forEachTrackedCell { x, y in
            guard let (mx, my) = self.mirrorCell(kind: kind, x: x, y: y, X: X, Y: Y),
                self.simulator.isTracked(mx, my),
                self.simulator.readSymbolRaw(x, y) == self.simulator.readSymbolRaw(mx, my)
            else {
                violation = (x, y)
                return false
            }
            return true
        }
        return violation
    }
}

extension Int {
    /// Smallest power of two ≥ self (self ≥ 1).
    var nextPowerOfTwo: Int {
        self <= 1 ? 1 : 1 << (Int.bitWidth - (self - 1).leadingZeroBitCount)
    }
}
