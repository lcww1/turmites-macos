/// Why a head halted.
public enum HaltCause: String, Hashable, Codable, Sendable {
    /// The looked-up entry's action was `H`.
    case haltAction
    /// The looked-up entry was blank — "a signal, not a crash" (SPEC.md §2.1).
    case undefinedEntry
    /// The head's move would have left the representable grid (±2³¹ on
    /// either axis — QUESTIONS.md Q25): it halted in place before writing,
    /// exactly as an `H` entry would. The plane never wraps.
    case coordinateLimit
}

/// A symmetry of the track-with-symbols about the track bounding-box centre
/// (SPEC.md §4.5, GPST's definition of track).
public enum SymmetryKind: String, CaseIterable, Hashable, Codable, Sendable {
    /// Mirror about the vertical axis x = (minX + maxX) / 2.
    case mirrorVertical
    /// Mirror about the horizontal axis y = (minY + maxY) / 2.
    case mirrorHorizontal
    /// Mirror about the main diagonal (slope +1) through the bbox centre.
    case diagonal
    /// Mirror about the antidiagonal (slope −1) through the bbox centre.
    case antidiagonal
    /// 180° rotational symmetry about the bbox centre.
    case central

    /// Prose for the kind (the Lab's log wording). `rawValue` stays the
    /// stable document/CSV identifier (review F063: the Survey table
    /// printed `mirrorHorizontal`).
    public var displayName: String {
        switch self {
        case .mirrorVertical: "mirror symmetry (vertical axis)"
        case .mirrorHorizontal: "mirror symmetry (horizontal axis)"
        case .diagonal: "mirror symmetry (diagonal)"
        case .antidiagonal: "mirror symmetry (antidiagonal)"
        case .central: "180° rotational symmetry"
        }
    }

    /// True for the four reflection kinds (the "bilateral" symmetries of the
    /// sources; RRLL's step 16,464 is one of these).
    public var isBilateral: Bool { self != .central }
}

/// Engine and detector events (SPEC.md §2.1, §4.3, §4.5). Detector events
/// are "detected", never "proved" (§4.5); retractions are emitted when a
/// detected pattern breaks. UI wording rule: "a highway", never "the
/// highway" (§4.5).
public enum SimulationEvent: Hashable, Codable, Sendable {
    case headHalted(id: UInt32, step: UInt64, cause: HaltCause)
    /// All heads are gone; the simulation has halted (§2.1).
    case simulationDied(step: UInt64)
    /// A spawn was suppressed because the head cap was reached (SPEC.md §7:
    /// spawn cap, halt-on-cap). Emitted once per step at most.
    case headCapReached(step: UInt64, cap: Int)
    /// Every head id the engine can issue (2³² − 1 spawns this run) has
    /// been used: further spawns are suppressed and the controller pauses
    /// once, as for the head cap — never a trap (review F311). Ids rewind
    /// with the spawns, so an undo re-arms the announcement.
    case headIDsExhausted(step: UInt64)
    /// Grid storage passed the soft memory threshold (SPEC.md §7.8 as
    /// revised in QUESTIONS.md Q12): the controller auto-pauses once per
    /// run; a deliberate resume runs on to the hard cap, which re-pauses
    /// every resume.
    case memorySoftLimit(step: UInt64, bytes: Int, limit: Int)
    /// Grid storage passed the hard memory cap (SPEC.md §7.8): the
    /// controller auto-pauses — never crash, never silently discard state.
    case memoryHardLimit(step: UInt64, bytes: Int, limit: Int)
    /// §4.5 highway detector: the pose has repeated with period `period` and
    /// constant nonzero offset `drift` per period, sustained over
    /// max(2·period, 64) further steps — §4.5's 3p window hardened with a
    /// 64-step evidence floor, because chaotic phases satisfy the raw 3p
    /// criterion for tiny periods (RL and RLL both do). The event fires at
    /// the first aligned scan step after the evidence accumulates
    /// (`HeadRing.alignedScan`: every 32 steps below step 4,096, every 1,024
    /// beyond), not at the first step the criterion holds — the trivial rule
    /// `R` (pose period 4) announces at step 96, RRL's period 18 at 128
    /// (review F281). `head` is nil when announced in a single-head world
    /// (the classic wording); otherwise the detecting head's id (per-head
    /// detection for small colonies, QUESTIONS.md Q19).
    case highwayDetected(step: UInt64, period: Int, drift: CellCoord, head: UInt32?)
    /// A previously detected highway stopped repeating (`head` matches the
    /// value the detection was announced with).
    case highwayBroken(step: UInt64, period: Int, head: UInt32?)
    /// §4.5: pose repetition with zero drift — the head is in a bounded
    /// cycle (guaranteed eventually on a torus; trivial rules everywhere).
    /// The same evidence window and scan cadence as `highwayDetected`.
    case boundedCycleDetected(step: UInt64, period: Int, head: UInt32?)
    /// A previously detected bounded cycle stopped repeating.
    case boundedCycleBroken(step: UInt64, period: Int, head: UInt32?)
    /// §4.5 symmetry detector: the track-with-symbols is symmetric at
    /// exactly `step`. Emitted at the start of each symmetry episode; the
    /// episode is extended silently while the kind re-confirms within
    /// max(64, 4 × the confirm-scan gap) steps. The gap has three regimes
    /// (`DetectorSuite.maybeScanSymmetry`): 1 on a track of at most 4,096
    /// cells with no hold in the last 256 steps; max(32, visited / 16) for
    /// a kind that held within the last 256 steps on a track above 1,024
    /// cells; and `visited` beyond 4,096 cells — so the window is 64 only
    /// in the first case and grows with the track in the others, and one
    /// event can cover holds hundreds of steps apart. The per-step holding
    /// state remains queryable via `Simulator.detectorReadout`.
    case symmetryDetected(step: UInt64, kind: SymmetryKind)
}
