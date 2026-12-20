import Foundation
import SwiftUI
import TurmiteCore

/// The Lab's state hub: owns the `SimulationController`, accumulates the
/// `WorldMirror` through the pull contract, and drives the transport
/// (SPEC.md §6.3) and the canvas.
@MainActor @Observable
final class LabSession {
    // MARK: World & rule

    private(set) var rule: MachineRule
    private(set) var ruleText: String
    private(set) var topology: Topology
    private(set) var initialCondition: InitialCondition = .blank
    private(set) var experimentName = "Langton's vant"
    /// §3 document fields carried across a Save/Open round trip; reset when
    /// a non-document load replaces the experiment (M7 review — re-saving
    /// an opened .turmite must not wipe its notes or reset its date).
    var documentNotes = ""
    var documentCreatedAt: Date?
    /// Composite state classes from the loaded preset (SIR's S/I/R); empty
    /// means the chart shows raw states. Cleared when the rule is edited.
    private(set) var headStateClasses: [PresetStateClass] = []
    /// The head cap this experiment was loaded with, when it is part of the
    /// experiment rather than a Settings choice — a Survey row's budget
    /// (review F207: the Lab replayed the row under 2²⁰ heads, a different
    /// world from the one the row classified). Survives every rebuild of
    /// the same experiment; cleared where the experiment is replaced.
    private(set) var headCapOverride: Int?
    /// The engine's head cap in force, mirrored from the ticks (the
    /// writer's in a restored world, else `max(spawn cap, initial heads)`):
    /// what the autosave's document records for a spawning rule, so it and
    /// Save name the same cap (v3 review: the autosave wrote the override,
    /// nil for every Library experiment, and a relaunch after a Settings
    /// change replayed a different world). Reset to the build's spawn cap
    /// at every rebuild; the first tick brings the engine's own.
    private(set) var effectiveHeadCap: Int = AppSettings.spawnCap
    /// The §6.1 editors' working copy — session-owned so unapplied edits
    /// survive inspector tab switches. Reset whenever the applied rule
    /// changes (adopt/load).
    var ruleDraft: RuleDraft {
        didSet { registerRuleDraftUndo(oldDraft: oldValue) }
    }
    var ruleDraftText: String
    var ruleDraftError: String?
    private(set) var controller: SimulationController
    private(set) var mirror = WorldMirror()

    // MARK: Event log (§6.4)

    /// One display row of the event log: engine/detector events, twin
    /// events, and user notes, in arrival order (see `EventLogBook`).
    typealias LogEntry = EventLogBook.Entry

    /// The log itself: key-set dedup and a bounded ring, O(N) per pull
    /// (review F290).
    private(set) var logBook = EventLogBook()
    var logEntries: [LogEntry] { logBook.entries }
    /// Entries the 4,096-ring actually dropped this run (the export's
    /// honesty line; ids are session-global, so `first.id` is NOT a trim
    /// count — round-2 review).
    var trimmedLogEntries: Int { logBook.trimmed }
    /// The user's notes as they travel in the document (F194/F293).
    var logNotes: [LogNote] { logBook.notes }
    var noteDraft = ""

    // MARK: Detectors, measures, comparison (§4.5, §6.4)

    /// Detectors on by default (§6.3's run-to-event depends on them); the
    /// Measure tab's toggle trades events for a faster Max.
    var detectorsEnabled = true {
        didSet {
            guard detectorsEnabled != oldValue else { return }
            let observed = controller
            Task { await observed.setDetectors(self.detectorsEnabled ? .standard : nil) }
            // A search needs detectors unless a comparison supplies twin
            // events: switched off mid-search, it would run on to the 2³⁰
            // budget with nothing able to fire (review F105/F158).
            if !detectorsEnabled, !comparisonActive, runToEventInProgress {
                cancelRunToEvent()
                alertMessage = String(localized: "Run to event stopped: detectors were turned off.")
            }
        }
    }
    private(set) var growthSeries: [GrowthSample] = []
    private(set) var detectorReadout: DetectorReadout?
    private(set) var entropy: BlockEntropyReadout?
    private(set) var boxDimension: BoxDimensionReadout?
    /// §9's window probe (Propp's 21×21 anomaly): the symbol census of a
    /// window around a chosen centre, refreshed with the live data pull so
    /// it can be watched while running. Settings are session-owned so the
    /// Measure tab can be left and revisited.
    private(set) var windowCensus: WindowCensus?
    enum ProbeCentre: String, CaseIterable, Identifiable {
        case origin = "Origin"
        case head = "Head"
        case custom = "Custom"
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .origin: "Origin"
            case .head: "Head"
            case .custom: "Custom"
            }
        }
    }
    // The probe controls refresh the census alone, debounced and
    // coalesced: each held-stepper tick used to launch the whole four-hop
    // data bundle — including an O(allocated cells) difference scan during
    // a comparison — with nothing cancelling its predecessor (review F292).
    var probeCentre: ProbeCentre = .origin {
        didSet { if probeCentre != oldValue { scheduleProbeRefresh() } }
    }
    var probeRadius = 10 {
        didSet { if probeRadius != oldValue { scheduleProbeRefresh() } }
    }
    var probeCustomX = "0" {
        didSet { if probeCustomX != oldValue { scheduleProbeRefresh() } }
    }
    var probeCustomY = "0" {
        didSet { if probeCustomY != oldValue { scheduleProbeRefresh() } }
    }
    /// Draws the measured window's outline on the canvas (author request:
    /// see what is being measured). Off by default — a square at the
    /// origin on every canvas would be noise for anyone not probing.
    var showProbeOverlay = false
    /// Trail-age overlay (§5.2): recent visits glow and fade with age.
    /// Engine plane + renderer texture exist only while this is on.
    var showTrailAge = false {
        didSet {
            guard showTrailAge != oldValue else { return }
            renderer?.trailAges = showTrailAge
            let observed = controller
            let enabled = showTrailAge
            Task { await observed.setTrailAges(enabled: enabled) }
            canvasNeedsDisplay?()
        }
    }
    /// A custom coordinate field parsed as the engine will use it (nil =
    /// not a whole number in Int32 range; the probe then uses 0 on that
    /// axis and the Measure tab says so).
    static func parseProbeCoordinate(_ text: String) -> Int32? {
        Int32(text.trimmingCharacters(in: .whitespaces))
    }
    var probeCustomFieldsValid: Bool {
        Self.parseProbeCoordinate(probeCustomX) != nil
            && Self.parseProbeCoordinate(probeCustomY) != nil
    }
    /// The probe centre as the engine sees it: nil = first live head.
    private var probeCentreCell: CellCoord? {
        switch probeCentre {
        case .origin: CellCoord(x: 0, y: 0)
        case .head: nil
        case .custom:
            CellCoord(
                x: Self.parseProbeCoordinate(probeCustomX) ?? 0,
                y: Self.parseProbeCoordinate(probeCustomY) ?? 0)
        }
    }
    /// Canonical digest at the last paused refresh (acceptance E's readout).
    private(set) var digestText: String?
    /// Selected inspector tab — session-owned so "Compare…" can land the
    /// user in Measure and data refresh can respect visibility.
    var inspectorTab: InspectorTab = .rule
    /// Whether the inspector panel is open — session-owned like the tab, so
    /// "Compare…" and a chapter's `inspector:` directive can actually show
    /// the tab they select (review F120: with the panel closed, every one
    /// of those was a silent no-op). Closed on a clean first launch (§7.7)
    /// and not persisted.
    var inspectorShown = false
    enum InspectorTab: String, CaseIterable, Identifiable {
        case rule = "Rule"
        case world = "World"
        case measure = "Measure"
        case log = "Log"
        case view = "View"
        var id: String { rawValue }
        /// Catalogued label; `rawValue` is the id and the Learn directive
        /// token (review F150).
        var title: LocalizedStringKey {
            switch self {
            case .rule: "Rule"
            case .world: "World"
            case .measure: "Measure"
            case .log: "Log"
            case .view: "View"
            }
        }
    }

    /// Non-nil while a §6.4 perturbation comparison is configured; the
    /// rebuilt controller then runs the twin pair in lockstep.
    private enum Perturbation: Sendable {
        case cycle(CellCoord)
        case assign([PlacedCell])
    }
    private var perturbation: Perturbation?
    var comparisonActive: Bool { perturbation != nil }
    private(set) var hammingSeries: [HammingSample] = []
    private(set) var currentHammingDistance = 0
    /// The perturbed twin's heads at the last pull — both renderers draw
    /// them translucent (the software fallback too, for §5.1 parity).
    private(set) var twinHeads: [Head] = []
    private(set) var twinIsDead = false
    /// The step at which a twin died and the comparison ended (F057): H and
    /// the difference view are frozen at the last lockstep sample.
    private(set) var comparisonEndedAtStep: UInt64?

    private var lastDataRefresh = ContinuousClock.now
    private var measureRefreshTask: Task<Void, Never>?
    private var dataRefreshTask: Task<Void, Never>?
    private var probeRefreshTask: Task<Void, Never>?

    // MARK: Pencil draw (§6.2, Q15)

    var pencilActive = false {
        didSet {
            // Arming the pencil quietens the world: a run pauses, a jump or
            // search in flight is cancelled (post-batch review: a click
            // during a landmark jump was silently swallowed).
            guard pencilActive else { return }
            if isRunning { playPause() }
            if headlessInProgress { cancelHeadless() }
        }
    }
    /// Set when a stroke begins mid-run: the LabView confirmation offers to
    /// adopt the current pattern as a fresh initial condition first.
    var pendingAdoptPrompt = false
    private var strokeSymbol: UInt8 = 1
    private var strokeCells: [CellCoord: UInt8] = [:]
    private var lastStrokeCell: CellCoord?
    private var pendingPaint: Task<Void, Never>?
    private var strokeRevision: UInt64 = 0
    private var collectingSavePoint = false
    var canSave: Bool { !editingColours && !headlessInProgress && !strokeInProgress && !collectingSavePoint }
    /// How many trailing `.cells` components of `initialCondition` came from
    /// pencil strokes (they append one each) — what "Clear drawn cells"
    /// removes without touching a preset's pattern or random region.
    private(set) var drawnStrokeComponents = 0

    // MARK: Head editor drafts (§6.2 M5)

    /// One editable head row. Session-owned, like the rule draft, so
    /// unapplied rows survive inspector tab switches (the M3 precedent —
    /// the inspector's `switch` destroys tab-local @State on every switch).
    struct HeadDraft: Identifiable, Equatable {
        let id = UUID()
        var x = "0"
        var y = "0"
        var direction: Direction = .north
        var state = "1"
    }

    var headDrafts: [HeadDraft] = [] {
        didSet { registerHeadDraftsUndo(oldValue) }
    }
    private var headDraftsSyncedFrom: [Head]?

    /// §6.2's topology/IC builder draft — session-owned like the head rows
    /// (view @State dies on inspector tab switches, the M5 lesson), and
    /// synced from the loaded experiment (the parked pre-M5 gap, M8).
    struct WorldSetupDraft: Equatable {
        enum TopologyChoice: String, CaseIterable, Identifiable {
            case infinite = "Infinite"
            case torus = "Torus"
            var id: String { rawValue }
            var title: LocalizedStringKey {
                switch self {
                case .infinite: "Infinite"
                case .torus: "Torus"
                }
            }
        }
        enum ICChoice: String, CaseIterable, Identifiable {
            case blank = "Blank"
            case pattern = "Pattern"
            case random = "Random region"
            var id: String { rawValue }
            var title: LocalizedStringKey {
                switch self {
                case .blank: "Blank"
                case .pattern: "Pattern"
                case .random: "Random region"
                }
            }
        }
        var topology: TopologyChoice = .infinite
        var torusWidth = "256"
        var torusHeight = "256"
        var ic: ICChoice = .blank
        var patternText = ""
        var regionMin = "-32"
        var regionMax = "32"
        var weightsText = "0.7, 0.3"
        var seedText = "1"
    }

    var worldDraft = WorldSetupDraft() {
        didSet { registerWorldDraftUndo(oldValue) }
    }

    /// The Rule tab's randomiser settings — session-owned like the drafts
    /// (review F295: `@State` was torn down by every inspector tab switch,
    /// so the next Randomise drew from constraints the user had not set).
    struct RandomiserDraft: Equatable {
        var expanded = false
        var states = 2
        var symbols = 3
        var lettersOnly = false
        var reversibleOnly = false
        var allowHalt = false
        var seedText = "1"
    }
    var randomiser = RandomiserDraft()
    /// The Measure tab's log–log toggle, for the same reason (F295).
    var measureLogLog = false
    private var hasSyncedWorldDraft = false
    private var worldDraftSyncedFromTopology: Topology?
    private var worldDraftSyncedFromComponent: InitialComponent?

    private func resetExperimentDrafts() {
        installColours(SymbolPalette(baseName: symbolPalette.baseName))
        hasSyncedWorldDraft = false
        headDraftsSyncedFrom = nil
        isSyncingDrafts = true
        worldDraft = WorldSetupDraft()
        isSyncingDrafts = false
        noteDraft = ""
    }

    /// Reflects the loaded experiment's topology and initial condition into
    /// the builder (called from rebuild, like the head rows); a no-op while
    /// the parts the builder actually mirrors — topology and the FIRST
    /// component — are unchanged, so unapplied edits survive tab switches
    /// AND head-only or stroke-only applies (M8 review: comparing the whole
    /// IC meant "Apply heads" erased a typed, unapplied pattern).
    private func syncWorldDraftFromExperiment() {
        guard !hasSyncedWorldDraft
            || worldDraftSyncedFromTopology != topology
            || worldDraftSyncedFromComponent != initialCondition.components.first
        else { return }
        isSyncingDrafts = true
        defer { isSyncingDrafts = false }
        hasSyncedWorldDraft = true
        worldDraftSyncedFromTopology = topology
        worldDraftSyncedFromComponent = initialCondition.components.first
        var draft = worldDraft
        switch topology {
        case .infinite:
            draft.topology = .infinite
        case .torus(let width, let height):
            draft.topology = .torus
            draft.torusWidth = "\(width)"
            draft.torusHeight = "\(height)"
        }
        // The builder mirrors what it can build: blank, one pattern, or one
        // random region. Further components (pencil strokes, colony layers)
        // stay applied — WorldTab captions them; Apply replaces them all.
        switch initialCondition.components.first {
        case nil:
            draft.ic = .blank
            draft.patternText = ""
        case .pattern(let text):
            draft.ic = .pattern
            draft.patternText = text
        case .randomRegion(let region):
            draft.ic = .random
            draft.regionMin = "\(region.rect.minX)"
            draft.regionMax = "\(region.rect.maxX)"
            draft.weightsText = region.weights.map { "\($0)" }.joined(separator: ", ")
            draft.seedText = "\(region.seed)"
        case .cells, .randomHeads:
            // Not builder-representable (an adopted pattern, a scatter, a
            // SIR population): the builder must not go on asserting the
            // PREVIOUS experiment's pattern (review F103) — it shows Blank
            // and the World tab captions what is really loaded.
            draft.ic = .blank
            draft.patternText = ""
        }
        worldDraft = draft
    }

    /// False when the loaded condition's first layer is one the §6.2
    /// builder cannot show (placed cells, a random head population); the
    /// World tab then says so instead of showing "Blank" as a second,
    /// quieter lie (F103).
    var initialConditionIsBuilderRepresentable: Bool {
        switch initialCondition.components.first {
        case nil, .pattern, .randomRegion: true
        case .cells, .randomHeads: false
        }
    }

    /// Reflects the loaded experiment's explicit heads into the editor rows
    /// whenever they change (called from rebuild, so opening the 8-vant
    /// preset shows its eight heads ready to edit). No-op while the applied
    /// heads are unchanged, so unapplied edits are never clobbered.
    private func syncHeadDraftsFromExperiment() {
        let current = initialCondition.heads
        guard headDraftsSyncedFrom != current else { return }
        headDraftsSyncedFrom = current
        isSyncingDrafts = true
        defer { isSyncingDrafts = false }
        headDrafts = current.map { head in
            HeadDraft(
                x: "\(head.position.x)", y: "\(head.position.y)",
                direction: head.direction, state: "\(head.state)")
        }
    }

    /// True while a rebuild reflects the applied experiment into the
    /// drafts: those writes are not edits and register no undo (review
    /// F112: the re-sync's fresh row ids registered a "Head Edit" inside
    /// the applied action's group and relabelled it in the Edit menu).
    private var isSyncingDrafts = false

    /// Parses the head rows; nil (with an alert) when a row is invalid. An
    /// empty list means the resolver's default head applies.
    func parsedHeadDrafts() -> [Head]? {
        var heads: [Head] = []
        for (index, draft) in headDrafts.enumerated() {
            guard let x = Int32(draft.x.trimmingCharacters(in: .whitespaces)),
                let y = Int32(draft.y.trimmingCharacters(in: .whitespaces))
            else {
                alertMessage = String(localized: "Head \(index + 1): position must be whole numbers.")
                return nil
            }
            guard let state = UInt8(draft.state.trimmingCharacters(in: .whitespaces)),
                state >= 1, Int(state) <= rule.stateCount
            else {
                alertMessage = String(
                    localized: """
                        Head \(index + 1): state must be 1…\(rule.stateCount) \
                        (the rule's state count).
                        """)
                return nil
            }
            heads.append(
                Head(
                    id: UInt32(index), position: CellCoord(x: x, y: y),
                    direction: draft.direction, state: state))
        }
        return heads
    }

    /// Commits ONLY the head list (restarts). Every initial-condition
    /// component — preset patterns, random regions, pencil strokes — is
    /// kept: editing heads must never silently discard drawn cells
    /// (review finding, session 4).
    func applyHeads() {
        guard let heads = parsedHeadDrafts() else { return }
        var candidate = initialCondition
        candidate.heads = heads
        guard validateBeforeApply(candidate) else { return }
        registerAppliedUndo("Apply Heads")
        initialCondition = candidate
        perturbation = nil
        rebuild()
    }

    /// Validates a condition against the applied rule BEFORE anything is
    /// committed (review F121): a pattern letter beyond the rule's symbols
    /// used to surface inside rebuild, after the undo snapshot and the IC
    /// replacement — the experiment blanked and the draft sync wiped the
    /// typed text the user needed to fix. Nothing is materialised here.
    private func validateBeforeApply(_ candidate: InitialCondition) -> Bool {
        do {
            try candidate.validate(
                symbolCount: rule.symbolCount, stateCount: rule.stateCount,
                headLimit: max(AppSettings.spawnCap, 1 << 20))
            return true
        } catch {
            alertMessage = String(
                localized: "The initial condition does not fit the rule: \(Self.describe(error)). Nothing was changed.")
            return false
        }
    }

    // MARK: Editing undo (§7.9 — authoring actions, distinct from §4.4)

    /// The window's UndoManager (LabView injects it from the environment).
    /// Only *authoring* actions register: rule/head draft edits (through the
    /// property observers — a restore re-registers through the same
    /// observers, which is what makes redo work), and applied changes (rule,
    /// world setup, heads, strokes) as whole-state snapshots whose restore
    /// restarts the run. Simulation stepping never touches this stack.
    @ObservationIgnored weak var editingUndoManager: UndoManager? {
        didSet {
            // Bounded: every applied action retains a whole initial
            // condition (a 4M-cell adoption ≈ 48 MB per level) and the
            // default is unlimited (review F113/F143).
            editingUndoManager?.levelsOfUndo = 100
        }
    }

    private func registerEditingUndo(
        _ name: String, restore: @escaping @MainActor (LabSession) -> Void
    ) {
        guard let manager = editingUndoManager else { return }
        manager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { restore(target) }
        }
        manager.setActionName(name)
    }

    private func registerRuleDraftUndo(oldDraft: RuleDraft) {
        guard oldDraft != ruleDraft else { return }
        // The restored text is the old draft's own canonical form — the
        // field's live contents at registration time may already hold the
        // user's typed (post-edit) text, which would leave the field and
        // the draft inconsistent after ⌘Z of a text commit.
        registerEditingUndo("Rule Edit") { session in
            session.ruleDraft = oldDraft
            session.ruleDraftText = RuleText.format(oldDraft.rule)
            session.ruleDraftError = nil
        }
    }

    private func registerHeadDraftsUndo(_ old: [HeadDraft]) {
        guard !isSyncingDrafts, old != headDrafts else { return }
        registerEditingUndo("Head Edit") { session in
            session.headDrafts = old
        }
    }

    private func registerWorldDraftUndo(_ old: WorldSetupDraft) {
        guard !isSyncingDrafts, old != worldDraft else { return }
        // Typing in the pattern editor is the text view's own undo: one
        // registration per keystroke retained a full draft copy each — a
        // pasted 4 MB export times every character (review F143). The
        // other fields (topology, IC choice, seed) register as before.
        var textOnly = old
        textOnly.patternText = worldDraft.patternText
        if textOnly == worldDraft { return }
        registerEditingUndo("World Edit") { session in
            session.worldDraft = old
        }
    }

    private struct AppliedSnapshot {
        var rule: MachineRule
        var ruleText: String
        var ruleDraft: RuleDraft
        var ruleDraftText: String
        var topology: Topology
        var initialCondition: InitialCondition
        var drawnStrokeComponents: Int
        var colours: SymbolPalette
        var experimentName: String
        var headStateClasses: [PresetStateClass]
        var headCapOverride: Int?
        /// The comparison running at the time, so that undoing a command
        /// restores it and redoing Compare restores the comparison it names
        /// (post-batch review).
        var perturbation: Perturbation?
        /// The user's notes, so ⌘Z/⌘⇧Z round-trip them with the applied
        /// state (post-batch review of Batch 4).
        var logNotes: [LogNote]
    }

    private func appliedSnapshot() -> AppliedSnapshot {
        AppliedSnapshot(
            rule: rule, ruleText: ruleText, ruleDraft: ruleDraft,
            ruleDraftText: ruleDraftText, topology: topology,
            initialCondition: initialCondition,
            drawnStrokeComponents: drawnStrokeComponents, colours: symbolPalette,
            experimentName: experimentName, headStateClasses: headStateClasses,
            headCapOverride: headCapOverride,
            perturbation: perturbation, logNotes: logBook.notes)
    }

    /// Call at the top of any command that changes the *applied* experiment.
    /// Undo restores the whole applied state and restarts the run — the
    /// honest meaning of undoing a change that itself restarted the run.
    private func registerAppliedUndo(_ name: String) {
        registerAppliedUndo(name, restoring: appliedSnapshot())
    }

    /// The same registration for a snapshot taken earlier — a command that
    /// may fail registers only once it has succeeded.
    private func registerAppliedUndo(_ name: String, restoring old: AppliedSnapshot) {
        registerEditingUndo(name) { session in
            session.registerAppliedUndo(name)  // the redo counterpart
            session.restoreApplied(old)
        }
    }

    private func restoreApplied(_ snapshot: AppliedSnapshot) {
        rule = snapshot.rule
        ruleText = snapshot.ruleText
        ruleDraft = snapshot.ruleDraft
        ruleDraftText = snapshot.ruleDraftText
        ruleDraftError = nil
        topology = snapshot.topology
        initialCondition = snapshot.initialCondition
        drawnStrokeComponents = snapshot.drawnStrokeComponents
        installColours(snapshot.colours)
        experimentName = snapshot.experimentName
        headStateClasses = snapshot.headStateClasses
        headCapOverride = snapshot.headCapOverride
        perturbation = snapshot.perturbation
        logBook.removeAll()
        logBook.seed(notes: snapshot.logNotes)
        rebuild()
    }

    // MARK: Truchet (§5.2)

    private(set) var truchetAvailable = false
    var showTruchetDiagonals = false {
        didSet {
            renderer?.truchetDiagonals = showTruchetDiagonals
            canvasNeedsDisplay?()
        }
    }
    var showTruchetContour = false {
        didSet { refreshContour() }
    }
    /// The principal contour as world-space points (drawn by the overlay
    /// while paused in Truchet view); on a torus `contourBreaks` marks
    /// where a new strand starts (the seam crossings, review F283).
    private(set) var contourPoints: [SIMD2<Double>]?
    private(set) var contourBreaks: [Int] = []
    /// The same contour as a world-space path, built once (review F160):
    /// a subpath per strand.
    private(set) var contourPath: Path?
    private(set) var contourNote: String?
    private var contourTask: Task<Void, Never>?

    // MARK: Transport state (mirrors SimTick)

    private(set) var stepCount: UInt64 = 0
    /// The engine's transport mode, mirrored from ticks — the one source of
    /// truth for what is stepping the world (review §1.4).
    private(set) var transportMode: TransportMode = .idle
    var isRunning: Bool { transportMode == .running }
    private(set) var isDead = false
    private(set) var stepBackAvailable = 0
    private(set) var usesAlgebraicReversal = true
    private(set) var stats = SimulationStats()
    /// Cheap gate for the multi-head charts (review F162: the chart section
    /// read the whole stats struct ten times a second).
    var isMultiHeadRun: Bool {
        stats.spawnedHeadCount > 0 || stats.liveHeadCount > 1 || stats.haltedHeadCount > 0
    }

    /// Headless work this session has started and not yet seen finish — set
    /// synchronously at the call site, so a second press is refused before
    /// the engine's first progress tick reports the mode, and cleared only
    /// by the newest owner (the `jumpToken` convention). Combined with the
    /// mirrored mode below, the old pair of stored flags that every owner
    /// had to keep consistent by hand (F099, F130) no longer exists.
    private enum HeadlessIntent { case jump, search }
    private var headlessIntent: HeadlessIntent?
    /// A jump — or a multi-chunk manual step — is in flight.
    var jumpInProgress: Bool { headlessIntent == .jump || transportMode == .jumping }
    /// A run-to-event search is in flight.
    var runToEventInProgress: Bool { headlessIntent == .search || transportMode == .searching }
    /// Any headless operation is in flight: Cancel/Stop are the affordance.
    var headlessInProgress: Bool { jumpInProgress || runToEventInProgress }
    /// Something is stepping the world — a run or any headless operation —
    /// or a world build is in flight (the controls wait for the swap).
    var transportBusy: Bool {
        transportMode != .idle || headlessIntent != nil || rebuildInProgress || strokeInProgress || pendingPaint != nil || collectingSavePoint
    }

    // §6.3 enable predicates, shared by the transport bar and the Simulation
    // menu so they can never disagree again (F144).
    var canPlayPause: Bool { isRunning || (!isDead && !transportBusy) }
    var canStepForward: Bool { !isDead && !transportBusy }
    var canStepBack: Bool { stepBackAvailable > 0 && !transportBusy }
    /// The flag works from idle or running (the engine pauses first), never
    /// over a jump or a search already in flight.
    var canRunToEvent: Bool {
        !isDead && !headlessInProgress && !strokeInProgress && pendingPaint == nil && !collectingSavePoint && (detectorsEnabled || comparisonActive)
    }

    /// Step multiplier for ⏪/⏩ (§6.3's ×10ᵏ).
    var stepMultiplier = 1
    /// Log-scale speed slider position, 10⁰…10⁸ steps/s (§4.3).
    var speedExponent: Double = AppSettings.defaultSpeedExponent ?? 6 {
        didSet { pushSpeed() }
    }
    /// Max = unthrottled. The launch default is a Settings choice
    /// (author request): Max unless a decade detent is stored.
    var maxSpeed = AppSettings.defaultSpeedExponent == nil {
        didSet { pushSpeed() }
    }
    var jumpTargetText = ""

    // MARK: View options (§6.5's M2 subset)

    // View state pushes to the renderer synchronously in these didSets: the
    // canvas draws continuously while running, and a draw between a world
    // ingest and a later SwiftUI update pass must never see mismatched
    // camera/world state (it briefly painted the followed head off-screen).
    var camera = Camera() {
        didSet {
            renderer?.camera = camera
            canvasNeedsDisplay?()
            scheduleRefetchAfterCameraSettles()
        }
    }
    var viewMode: CanvasViewMode = .symbols {
        didSet {
            guard availableViewModes.contains(viewMode) else {
                viewMode = .symbols
                return
            }
            renderer?.viewMode = viewMode
            canvasNeedsDisplay?()
            refreshContour()
            if viewMode == .difference { scheduleDataRefresh(force: true) }
        }
    }
    /// The modes the canvas can actually draw — ONE source for the View
    /// tab, the top bar and the View menu. The software fallback draws
    /// Symbols and Track only (§5.3): offering Truchet or Difference there
    /// rendered a plain Symbols canvas under a caption promising arcs or
    /// a light cone (review F299/F300), so both are withheld without the
    /// Metal renderer, and `viewMode` refuses a mode not listed here.
    var availableViewModes: [CanvasViewMode] {
        var modes: [CanvasViewMode] = [.symbols, .track]
        if renderer != nil {
            if truchetAvailable { modes.append(.truchet) }
            if comparisonActive { modes.append(.difference) }
        }
        return modes
    }
    /// The committed appearance is what Save and autosave see. A sheet
    /// preview changes the lookup table only, never the engine or history.
    private(set) var symbolPalette = SymbolPalette()
    var editingColours = false {
        didSet {
            if !editingColours { palette = symbolPalette.resolved }
        }
    }

    var basePaletteName: String {
        get { symbolPalette.baseName }
        set {
            var next = symbolPalette
            next.baseName = Palettes.named(newValue).name
            commitColours(next)
        }
    }

    func previewColours(_ draft: SymbolPalette) {
        guard editingColours else { return }
        palette = draft.limited(to: rule.symbolCount).resolved
    }

    func commitColours(_ draft: SymbolPalette) {
        let next = draft.limited(to: rule.symbolCount)
        if symbolPalette != next {
            let previous = symbolPalette
            registerEditingUndo("Symbol Colours") { $0.commitColours(previous) }
        }
        installColours(next)
    }

    func installColours(_ settings: SymbolPalette) {
        symbolPalette = settings.limited(to: rule.symbolCount)
        if editingColours { editingColours = false }
        else { palette = symbolPalette.resolved }
    }

    private(set) var palette = Palettes.paper {
        didSet {
            renderer?.palette = palette
            canvasNeedsDisplay?()
        }
    }
    /// §6.5's grid lines (review F239): cell borders at ≥ 8 px/cell, in
    /// both renderers.
    var showGridLines = false {
        didSet {
            renderer?.showGridLines = showGridLines
            canvasNeedsDisplay?()
        }
    }
    var showHeads = true {
        didSet {
            renderer?.showHeads = showHeads
            canvasNeedsDisplay?()
        }
    }
    /// §5.1's per-state head tinting (review F306: the shader branch
    /// existed, nothing could switch it on). A golden-angle hue per state
    /// over the fill colour; the outline stays the palette's.
    var tintHeadsByState = false {
        didSet {
            renderer?.tintHeadsByState = tintHeadsByState
            canvasNeedsDisplay?()
        }
    }
    var followHead = false {
        didSet {
            followGliding = false
            followVelocity = .zero
            headVelocityEstimate = .zero
            renderer?.followInterpolation = followHead
        }
    }
    /// Canvas size in view points (LabView keeps it fresh); shapes the
    /// follow-mode dead zone and the mirror refetch window.
    var canvasViewSize: CGSize = .zero {
        didSet {
            // A fit requested before the first window layout (the §7.7
            // restore jump can finish first) runs when the size arrives.
            if pendingFitOnCanvasSize, canvasViewSize.width > 4, canvasViewSize.height > 4 {
                pendingFitOnCanvasSize = false
                fitCurrentPattern()
            }
        }
    }
    private var pendingFitOnCanvasSize = false
    /// Message for the LabView alert (§7.8 memory policy, editor refusals).
    var alertMessage: String?

    private var followGliding = false
    private var followVelocity = SIMD2<Double>(0, 0)
    /// EMA of the head's per-pull stride: sustained motion routes follow
    /// into the pinned-centre regime (the spring can only hold a moving
    /// head by riding its backstop ~0.35·half toward the motion direction
    /// — the author's "10k corner"), while a chaos zigzag cancels to ~0
    /// and keeps the approved rest-and-glide feel.
    private var headVelocityEstimate = SIMD2<Double>(0, 0)
    private var lastFollowTarget = SIMD2<Double>(0, 0)
    private var refetchTask: Task<Void, Never>?
    /// Cached at rebuild so centre-on-start never re-resolves a large IC.
    private var resolvedStartCenter = SIMD2<Double>(0.5, 0.5)
    /// Set while the Lab shows the blank fallback of a rebuild that could
    /// not apply the initial condition: the autosave must not persist that
    /// transient over the user's last good session (post-batch review).
    private(set) var lastRebuildFailed = false
    /// True when a document's saved state could not be installed and the
    /// world was built from the initial condition instead (Q29): the
    /// opener then re-runs to the saved step.
    private(set) var lastSnapshotFailed = false
    /// Monotone token: only the newest jump may clear `jumpInProgress`
    /// (a cancelled jump's continuation must not break its successor).
    private var jumpToken = 0
    /// The world build in flight, off the main actor (review F289: every
    /// Reset, Apply, undo, preset load and autosave restore used to block
    /// the UI for the full cost of materialising the world — 45 s in Debug
    /// for a 16384² torus comparison). Headless owners and the async
    /// commands wait for it through `settleRebuild()`; the transport counts
    /// as busy meanwhile. Only the newest build (by token) may land.
    private var rebuildTask: Task<Void, Never>?
    /// The detached build itself, so a superseding rebuild can cancel it
    /// (post-batch review: five ⏮ presses used to run five uncancellable
    /// 16M-cell materialisations side by side).
    private var buildHandle: Task<Result<SimulationController, Error>, Never>?
    private var rebuildToken = 0
    private(set) var rebuildInProgress = false
    /// The engine's own first head and head count for the applied initial
    /// condition (component heads first, explicit heads after — the order
    /// `resolve` uses), from a heads-only resolution that never
    /// materialises a cell: the start centre, the Truchet home cell and the
    /// default comparison flip all read these (review F106: the shader's
    /// parity phase was computed for the default head while the engine's
    /// contour used a pattern's header head).
    private var resolvedHomeHead: Head = .initial
    private var resolvedHeadCount = 1
    /// Mirror payload budget in bytes — §7.8: the UI's world copy must not
    /// double the engine's footprint on long runs. Counted in bytes, not
    /// regions: a region with an age plane weighs ~21 KB against ~4.7 KB
    /// without one, and the old 65,536-region count retained ~1.4 GB with
    /// the trail-age overlay on (review F134).
    private static let mirrorByteBudget = 300 << 20
    /// Valves past which the paused Measure refresh skips an O(world)
    /// measure (the tab says which) rather than holding the controller
    /// actor for seconds (review F066); Survey rows still compute them
    /// under their own budgets. The plane's entropy is sized by allocated
    /// regions, a torus's entropy and box dimension by cells (its measures
    /// cost the grid's area whatever the track — post-batch review), the
    /// digest by non-blank cells.
    private static let measureTileValve = 1 << 16
    private static let measureCellValve = 1 << 22
    static let digestCellValve = 1 << 23
    /// The (step, mirror generation, controller) the current measures were
    /// computed for — a tab revisit, a probe keystroke or a speed-slider
    /// tick no longer recomputes them for an unchanged world (review F161).
    private var measuresComputedAt: (step: UInt64, generation: UInt64, controller: ObjectIdentifier)?
    /// Which on-demand measures the last refresh skipped at their valves
    /// (post-batch review: one combined flag captioned the entropy as
    /// skipped while it was shown).
    private(set) var entropySkipped = false
    private(set) var digestSkipped = false
    private(set) var boxDimensionSkipped = false
    var measuresTooLarge: Bool { entropySkipped || digestSkipped || boxDimensionSkipped }

    let renderer: MetalGridRenderer?
    private var canvasNeedsDisplay: (() -> Void)?
    private var observationTask: Task<Void, Never>?
    private var jumpTask: Task<Void, Never>?

    // MARK: Lifecycle

    /// First launch (§7.7): the Lab opens with Langton's vant loaded,
    /// paused at step 0.
    init(softwareOnly: Bool = false) {
        let langton = try! RuleStringCodec.parse("RL")
        rule = langton
        ruleText = "RL"
        ruleDraft = RuleDraft(rule: langton)
        ruleDraftText = "RL"
        topology = .infinite
        // Settings reach the first-launch world too (review F118: the
        // package defaults ran until the first rebuild).
        controller = try! SimulationController(
            rule: langton, cells: [:], heads: [.initial], topology: .infinite,
            headCap: AppSettings.spawnCap, detectors: .standard,
            memorySoftLimit: AppSettings.memorySoftLimit,
            memoryHardLimit: AppSettings.memoryHardLimit)
        let forceSoftware = softwareOnly || UserDefaults.standard.bool(forKey: "TurmitesForceSoftwareRenderer")
        renderer = forceSoftware ? nil : MetalGridRenderer()
        if renderer == nil {
            NSLog(
                forceSoftware
                    ? "Turmites: software renderer forced by TurmitesForceSoftwareRenderer"
                    : "Turmites: Metal unavailable or shader compilation failed — using the software fallback renderer")
        }
        // Transient world access for re-centres — never a stored copy (a
        // second reference would force per-update CoW of the tile dict).
        renderer?.worldSource = { [weak self] in self?.mirror }
        // The launch camera's zoom is Settings' default too (capped pass of
        // the camera change: every other fresh camera read it, the first
        // launch did not). Observers do not fire inside an initializer, so
        // the renderer is handed the camera explicitly.
        camera.pixelsPerCell = AppSettings.defaultZoom
        renderer?.camera = camera
        updateTruchetSupport()
        startObservation()
        pushSpeed()  // the launch-speed setting, not the controller's Max (F118)
    }

    /// §7's canvas accessibility summary (M8) — spoken description of what
    /// the canvas shows, head count included.
    var canvasAccessibilitySummary: String {
        let heads = stats.liveHeadCount
        let ruleName = ruleLabel
        var parts = [
            String(localized: "\(experimentName), rule \(ruleName)"),
            String(localized: "step \(stepCount.formatted())"),
            heads == 1
                ? String(localized: "1 live head")
                : String(localized: "\(heads.formatted()) live heads"),
            // Q2's wording: a high-water count (review F119).
            String(localized: "\(stats.distinctCellsVisited.formatted()) cells ever visited"),
        ]
        if isDead { parts.append(String(localized: "halted")) }
        switch transportMode {
        case .idle: break
        case .running: parts.append(String(localized: "running"))
        case .jumping: parts.append(String(localized: "jumping"))
        case .searching: parts.append(String(localized: "searching for the next event"))
        }
        return parts.joined(separator: ", ")
    }

    func attachCanvas(_ invalidate: @escaping () -> Void) {
        canvasNeedsDisplay = invalidate
        invalidate()
    }

    private func startObservation() {
        observationTask?.cancel()
        // Capture the controller this task observes: reset() swaps the
        // controller, and a pull already in flight across that swap must not
        // land its stale snapshot in the fresh mirror (it would poison the
        // generation watermark and freeze the canvas on the old world).
        let observed = controller
        observationTask = Task { [weak self] in
            let stream = await observed.ticks()
            for await tick in stream {
                guard let self, !Task.isCancelled, self.controller === observed else { return }
                self.apply(tick: tick)
                // A drain in progress elsewhere (a landmark jump's) reaches
                // currency on its own: two pullers read the same watermark
                // and ingested every slice twice (review F135).
                guard !self.pullInProgress else { continue }
                self.pullInProgress = true
                defer { self.pullInProgress = false }
                // Bounded pulls, drained incrementally: after a UI stall
                // (slider drags run the run loop in event-tracking mode and
                // starve this task), the backlog arrives in slices with
                // yields between them, so the app stays responsive instead
                // of beachballing through one giant snapshot.
                while true {
                    let snapshot = await observed.pullSnapshot(
                        since: self.mirror.generation, maxTiles: 2_048)
                    guard !Task.isCancelled, self.controller === observed else { return }
                    self.applyWorld(snapshot)
                    if !snapshot.isPartial { break }
                    await Task.yield()
                    guard !Task.isCancelled, self.controller === observed else { return }
                }
            }
        }
    }

    /// True while one of the two pull loops is draining the engine (F135).
    private var pullInProgress = false

    private var lastTickPublish = ContinuousClock.now - .seconds(1)
    /// The transport's rate readout: averaged across publish windows.
    private(set) var displayedStepsPerSecond = 0.0

    @ObservationIgnored private var worldGeneration: UInt64 = 0
    var historyRevision: AutosaveState.HistoryRevision {
        .init(rebuild: rebuildToken, generation: worldGeneration)
    }

    private func apply(tick: SimTick) {
        worldGeneration = tick.generation
        // Every observable write here re-renders the transport bar, and at
        // Max the ticks arrive per run-loop batch (100+/s) — the SwiftUI
        // re-render was 54% of the main thread in a sampled profile (the
        // follow jitter, author report). While the transport is busy in a
        // steady mode, publish the display values at 10 Hz; any mode
        // transition or idle tick publishes immediately, so single steps
        // and the final step of a run stay exact.
        let transition = tick.mode != transportMode || tick.isDead != isDead
        let now = ContinuousClock.now
        if tick.mode != .idle, !transition, now - lastTickPublish < .milliseconds(100) {
            scheduleDataRefresh(force: false)
            return
        }
        // Display rate = average over the publish window, not the last
        // batch's instantaneous rate (batch+sleep pacing makes single
        // batches overshoot the slider target — the readout showed 1.3M
        // at a 1.0M target; author report). A backward jump's falling step
        // count takes the engine's own measured rate instead.
        if tick.mode != .idle, tick.stepCount >= stepCount, now - lastTickPublish < .seconds(2) {
            let dt = now - lastTickPublish
            let seconds =
                Double(dt.components.seconds) + Double(dt.components.attoseconds) * 1e-18
            if seconds > 0.01 {
                displayedStepsPerSecond = Double(tick.stepCount - stepCount) / seconds
            }
        } else {
            displayedStepsPerSecond = tick.actualStepsPerSecond
        }
        lastTickPublish = now
        // The settling edge: whatever was stepping — a run, a jump, a
        // search — has stopped.
        let settled = tick.mode == .idle && transportMode != .idle
        // A paused-world step change (⏩/⏪, a typed jump, a search's end):
        // idle ticks arrive only for those, so this is never a storm, while
        // a headless operation's progress ticks carry its own mode.
        let steppedWhileIdle = tick.mode == .idle && tick.stepCount != stepCount
        stepCount = tick.stepCount
        stats = tick.stats
        effectiveHeadCap = tick.headCap
        transportMode = tick.mode
        isDead = tick.isDead
        stepBackAvailable = tick.stepBackAvailable
        usesAlgebraicReversal = tick.usesAlgebraicReversal
        // An idle tick (a step, a step-back, the end of a run or of a
        // headless operation) always changes the step, and the last of a
        // burst used to be swallowed by the 700 ms throttle — leaving the
        // window probe, growth and detector readouts describing a step
        // 10⁷ behind the one displayed (adversarial review). They are rare
        // and the pull is cheap, so every one forces a refresh. A headless
        // operation's progress ticks are throttled like a run's: forcing
        // on each of them restarted the O(world) measure task at 10 Hz for
        // the whole search (review §1.3's refresh storm).
        scheduleDataRefresh(force: tick.mode == .idle)
        // The contour follows every paused step change, not only the
        // running→paused edge and landmark jumps (review F123: ⏩ ×100,000
        // left the overlay drawing the contour of a step 100,000 earlier).
        if settled || steppedWhileIdle { refreshContour() }
    }

    /// Per-region "holds any ink or track" flags for the software fallback
    /// (review F177: it scanned every visible region's 4 KB per frame when
    /// zoomed out); maintained from the dirty tiles it ingests, cleared
    /// with the mirror.
    struct TileOccupancy {
        let ink: Bool
        let visited: Bool
        init(_ tile: TileSnapshot) {
            ink = tile.symbols.contains { $0 != 0 }
            visited = tile.track.contains { $0 != 0 }
        }
    }
    private(set) var tileOccupancy: [CellCoord: TileOccupancy] = [:]

    private func applyWorld(_ snapshot: SimSnapshot) {
        mirror.apply(snapshot)
        if renderer == nil {
            for tile in snapshot.dirtyTiles {
                tileOccupancy[tile.origin] = TileOccupancy(tile)
            }
        }
        appendLog(events: snapshot.events, fromTwin: false)
        for event in snapshot.events {
            handleLimitEvent(event)
        }
        updateFollowCamera()
        renderer?.currentStep = mirror.stepCount
        // The trail epoch first: a rewind clears every age plane by epoch,
        // and the renderer must clear its texture before the rewound
        // tiles' fresh planes land (F016).
        renderer?.trailEpoch = mirror.trailEpoch
        renderer?.ingest(dirtyTiles: snapshot.dirtyTiles, heads: mirror.heads)

        // §7.8: bound the mirror's payload memory. Evicted regions stay in
        // the engine and re-materialise on demand when panned back into.
        if mirror.payloadBytes > Self.mirrorByteBudget + Self.mirrorByteBudget / 4 {
            let centre = CellCoord(
                x: CellCoord.clampedAxis(camera.center.x.rounded()),
                y: CellCoord.clampedAxis(camera.center.y.rounded()))
            mirror.evictPayloads(
                keepingNearest: centre, maximumBytes: Self.mirrorByteBudget)
        }
        canvasNeedsDisplay?()
    }

    /// Dead-zone follow: the camera rests while the head roams the central
    /// half of the viewport; when the head exits, the camera glides until
    /// the head is near the centre, then rests again. A per-axis backstop
    /// keeps the head on screen even when it outruns the glide.
    ///
    /// The glide is a critically damped spring (author backlog, session 3):
    /// the old fixed-gain glide could overshoot when a large head jump
    /// landed mid-glide; critical damping approaches without overshoot and
    /// carries velocity smoothly through target changes.
    private func updateFollowCamera() {
        guard followHead, let follow = followTarget() else { return }
        let target = follow.center
        // §5.1 fits-all when many: when the heads' spread outgrows the
        // view, gently zoom out (never in — zoom stays the user's) until
        // they fit again. The 8-vant colony's departing arms ride this.
        if canvasViewSize.width > 0, follow.span.x + follow.span.y > 0 {
            let viewW = Double(canvasViewSize.width) / camera.pixelsPerCell
            let viewH = Double(canvasViewSize.height) / camera.pixelsPerCell
            if follow.span.x + 8 > viewW * 0.85 || follow.span.y + 8 > viewH * 0.85 {
                camera.pixelsPerCell = max(Camera.minZoom, camera.pixelsPerCell * 0.97)
            }
        }
        let halfW =
            canvasViewSize.width > 0
            ? Double(canvasViewSize.width) / 2 / camera.pixelsPerCell : 240
        let halfH =
            canvasViewSize.height > 0
            ? Double(canvasViewSize.height) / 2 / camera.pixelsPerCell : 240
        let delta = target - camera.center

        if !isRunning {
            // Ticks stop with the run: land the head in view once, then
            // rest. This snap can be arbitrarily large (a transport jump,
            // a big step-back), so it cuts — a seeded tracker would glide
            // it across the world (review finding).
            if abs(delta.x) > halfW * 0.5 || abs(delta.y) > halfH * 0.5 {
                camera.center = target
                renderer?.resetFollowSmoothing()
            }
            followGliding = false
            followVelocity = .zero
            headVelocityEstimate = .zero
            lastFollowTarget = target
            return
        }
        // Every running pull is a cadence sample for the renderer's
        // tracker — including dead-zone rest, where the camera itself
        // writes nothing (review finding).
        renderer?.recordFollowSample()
        // When the head outruns the spring's band in a single pull,
        // prediction is futile: pin the head dead-centre and let the
        // renderer's tracker do ALL the smoothing. Under an irregular pull
        // cadence the spring's carried velocity lands the head anywhere in
        // the clamp band, so consecutive pulls' head-vs-camera offsets
        // differed by up to the band diameter — the ~300 px lurch measured
        // frame-by-frame in the author's video (session 8).
        let stride = target - lastFollowTarget
        headVelocityEstimate = headVelocityEstimate * 0.8 + stride * 0.2
        if abs(stride.x) > halfW * 0.30 || abs(stride.y) > halfH * 0.30
            || abs(headVelocityEstimate.x) + abs(headVelocityEstimate.y) > 0.5
        {
            // Decay the sprite's current screen offset rather than zeroing
            // it in one pull — crossing this threshold otherwise relocates
            // the sprite once by up to the band (~450 px in the
            // verification video). Clamped in case lastFollowTarget is
            // stale (fresh load); converges inside half a second.
            var offset = (lastFollowTarget - camera.center) * 0.7
            offset.x = min(max(offset.x, -halfW * 0.35), halfW * 0.35)
            offset.y = min(max(offset.y, -halfH * 0.35), halfH * 0.35)
            if abs(offset.x) + abs(offset.y) < 1 { offset = .zero }
            // Per-axis: only an axis with sustained drift (or a band-sized
            // stride) tracks the head — the other axis HOLDS, so a
            // highway's cyclic wobble off its drift axis no longer shakes
            // the camera (the Convoluted highway's up/down jitter, author
            // round 5). A held axis keeps the 0.35 backstop.
            var pinned = camera.center
            if abs(stride.x) > halfW * 0.30 || abs(headVelocityEstimate.x) > 0.25 {
                pinned.x = target.x - offset.x
            } else {
                pinned.x = min(max(pinned.x, target.x - halfW * 0.35), target.x + halfW * 0.35)
            }
            if abs(stride.y) > halfH * 0.30 || abs(headVelocityEstimate.y) > 0.25 {
                pinned.y = target.y - offset.y
            } else {
                pinned.y = min(max(pinned.y, target.y - halfH * 0.35), target.y + halfH * 0.35)
            }
            camera.center = pinned
            // No cross-pull smoothing here: the world texture always shows
            // the NEWEST pull's cells, so a lagged display camera renders
            // the fresh trail tip far ahead of the centred sprite — the
            // "trail disconnected from the head" the author saw at Max.
            // There is no intermediate world state to smooth across; the
            // coherent presentation is a per-pull cut with the head
            // centred ON its own tip (at Release Max the pulls outpace the
            // display anyway).
            renderer?.resetFollowSmoothing()
            followGliding = false
            followVelocity = .zero
            lastFollowTarget = target
            return
        }

        // Continuous critically damped spring (the author-approved feel):
        // it engages below the backstop so it owns all smoothing, filters
        // the ant's construction zigzag, and the backstop rides with the
        // head's own velocity when it bites — the head stays in view at
        // every speed, which is the point of following. (A page-turn
        // variant that held the view still at high rates lost the head
        // entirely and darted at low ones — the head is the subject.)
        if !followGliding {
            guard abs(delta.x) > halfW * 0.30 || abs(delta.y) > halfH * 0.30 else {
                lastFollowTarget = target
                return
            }
            followGliding = true
            followVelocity = .zero
        }
        let stiffness = 0.05
        let damping = 2 * stiffness.squareRoot()
        followVelocity += delta * stiffness - followVelocity * damping
        var center = camera.center + followVelocity
        let after = target - center
        if abs(after.x) <= halfW * 0.1, abs(after.y) <= halfH * 0.1,
            abs(followVelocity.x) + abs(followVelocity.y) < 0.5
        {
            followGliding = false
            followVelocity = .zero
        }
        // Backstop: when the head outruns the glide, ride at the clamp
        // with the head's per-pull velocity — steady, well inside the
        // central zone, never losing the head.
        let clampedX = min(max(after.x, -halfW * 0.35), halfW * 0.35)
        let clampedY = min(max(after.y, -halfH * 0.35), halfH * 0.35)
        if clampedX != after.x || clampedY != after.y {
            center = target - SIMD2(clampedX, clampedY)
            followVelocity = target - lastFollowTarget
        }
        // ONE camera write per pull. Camera writes carry no cadence meaning
        // (the renderer's only cadence signal is recordFollowSample(), called
        // once per running pull above — review F136); the single final write
        // exists because a second write per pull (the old spring-then-clamp
        // pair) hid the spring's portion of the stride from animation, so it
        // teleported every pull (the ≥ 1M st/s "view jumps", author report).
        camera.center = center
        lastFollowTarget = target
    }

    /// The engine's auto-pauses explained: the §7.8 memory limits, and a head
    /// reaching the edge of the representable grid (the Int32 boundary —
    /// the run pauses so the halt is noticed rather than silently wrapped).
    /// The §7.8 / Q25 / §7 auto-pause alert last shown, held as the
    /// message itself: the rebuild that replaces the world clears it only
    /// while it is still the one on screen (review F129 wanted no English
    /// prefix test; a flag outlived its dismissal and swallowed the next
    /// rebuild's own warning — post-batch review).
    private var autoPauseAlertText: String?

    private func handleLimitEvent(_ event: SimulationEvent, fromTwin: Bool = false) {
        defer {
            switch event {
            case .headHalted(_, _, .coordinateLimit), .headCapReached, .headIDsExhausted,
                .memorySoftLimit, .memoryHardLimit:
                autoPauseAlertText = alertMessage
            default:
                break
            }
        }
        switch event {
        case .headHalted(let id, let step, .coordinateLimit):
            alertMessage =
                fromTwin
                ? String(
                    localized: """
                        Auto-paused at step \(step.formatted()): the perturbed copy's head \
                        \(id) reached the edge of the representable grid (±2,147,483,647 \
                        cells on each axis) and halted there. Both worlds are intact; the \
                        comparison can be resumed.
                        """)
                : String(
                    localized: """
                        Auto-paused at step \(step.formatted()): head \(id) reached the edge of \
                        the representable grid (±2,147,483,647 cells on each axis) and halted \
                        there. The world is intact; any other heads can be resumed.
                        """)
        case .headCapReached(let step, let cap):
            alertMessage =
                fromTwin
                ? String(
                    localized: """
                        Auto-paused at step \(step.formatted()): the perturbed copy reached \
                        the spawn cap (\(cap.formatted()) heads). New heads are suppressed \
                        until a head halts or the cap is raised in Settings; a resume \
                        continues with spawns suppressed, and pauses again only at the \
                        next new cap episode.
                        """)
                : String(
                    localized: """
                        Auto-paused at step \(step.formatted()): the spawn cap \
                        (\(cap.formatted()) heads) is reached. New heads are suppressed \
                        until a head halts or the cap is raised in Settings; a resume \
                        continues with spawns suppressed, and pauses again only at the \
                        next new cap episode.
                        """)
        case .headIDsExhausted(let step):
            alertMessage = String(
                localized: """
                    Auto-paused at step \(step.formatted()): \(fromTwin ? "the perturbed copy" : "this run") \
                    has spawned 4,294,967,295 heads — every id the engine can issue — so \
                    no further heads can be created. The world is intact; a resume \
                    continues with spawns suppressed.
                    """)
        case .memorySoftLimit(let step, let bytes, _):
            alertMessage = String(
                localized: """
                    Auto-paused at step \(step.formatted()): the run reached \
                    \((bytes / 1_048_576).formatted()) MB (world, undo history and detectors), the \
                    soft memory threshold. Beyond this point there is little to \
                    usefully watch. The experiment is intact — you can resume once \
                    and run on to the hard cap, or Reset (⏮) to start fresh.
                    """)
        case .memoryHardLimit(let step, let bytes, _):
            alertMessage = String(
                localized: """
                    Auto-paused at step \(step.formatted()): the run reached \
                    \((bytes / 1_048_576).formatted()) MB (world, undo history and detectors), the \
                    hard memory cap. The experiment is intact, but the cap re-pauses \
                    any resume. Reset (⏮) starts fresh.
                    """)
        default:
            break
        }
    }

    // MARK: Event log

    private func appendLog(events: [SimulationEvent], fromTwin: Bool) {
        guard !events.isEmpty else { return }
        // Time-reversal round trips legitimately re-fire detector events (a
        // backward jump rewinds detector state, so running forward
        // re-detects — the engine stays honest for run-to-event), but the
        // log keeps one row per distinct (step, event): revisiting step
        // 11,292 must not stack identical highway rows (author report).
        // The book's key set makes that O(1) per event (review F290).
        logBook.append(
            events.map { event in
                let (icon, step, text) = Self.describe(event)
                return EventLogBook.Described(step: step, icon: icon, text: text)
            }, fromTwin: fromTwin)
    }

    /// §6.4: user notes join the event log at the current step.
    func addNote() {
        let text = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard logBook.canAddNote else {
            alertMessage = String(localized: "This experiment has reached the 4,096-note limit. Export the log before starting a new experiment.")
            return
        }
        logBook.addNote(step: stepCount, text: text)
        noteDraft = ""
    }

    /// Re-seeds the notes a document or an autosave carried (after the load's
    /// rebuild cleared the book) — §6.4's "saved into the experiment".
    func seedNotes(_ notes: [LogNote]) {
        logBook.seed(notes: notes)
    }

    /// UI wording per §4.5: "a highway", never "the highway".
    private static func describe(_ event: SimulationEvent) -> (String, UInt64, String) {
        switch event {
        // Every row is a catalogued string (§7.10, review F119).
        case .headHalted(let id, let step, let cause):
            let why =
                switch cause {
                case .haltAction: String(localized: "an H entry")
                case .undefinedEntry: String(localized: "an undefined entry")
                case .coordinateLimit: String(localized: "the edge of the representable grid")
                }
            return ("stop.circle", step, String(localized: "Head \(id) halted (\(why))"))
        case .simulationDied(let step):
            return ("moon.zzz", step, String(localized: "No live heads — the simulation has halted"))
        case .headCapReached(let step, let cap):
            return (
                "person.3.fill", step,
                String(localized: "Spawn cap (\(cap.formatted()) heads) reached: spawns suppressed from here — auto-paused")
            )
        case .headIDsExhausted(let step):
            return (
                "person.3.fill", step,
                String(localized: "Head ids exhausted (4,294,967,295 spawned this run): spawns suppressed from here — auto-paused")
            )
        case .memorySoftLimit(let step, let bytes, _):
            return (
                "memorychip", step,
                String(localized: "Memory threshold: run at \((bytes / 1_048_576).formatted()) MB — auto-paused"))
        case .memoryHardLimit(let step, let bytes, _):
            return (
                "memorychip.fill", step,
                String(localized: "Hard memory cap: run at \((bytes / 1_048_576).formatted()) MB — paused"))
        case .highwayDetected(let step, let period, let drift, let head):
            return (
                "road.lanes", step,
                String(localized: "\(Self.headPrefix(head))A highway detected: period \(period.formatted()), drift (\(drift.x), \(drift.y)) per cycle")
            )
        case .highwayBroken(let step, let period, let head):
            return (
                "road.lanes.curved.right", step,
                String(localized: "\(Self.headPrefix(head))The period-\(period.formatted()) highway broke off"))
        case .boundedCycleDetected(let step, let period, let head):
            return (
                "arrow.triangle.2.circlepath", step,
                String(localized: "\(Self.headPrefix(head))Bounded cycle detected: pose repeats every \(period.formatted()) steps")
            )
        case .boundedCycleBroken(let step, let period, let head):
            return (
                "arrow.triangle.2.circlepath", step,
                String(localized: "\(Self.headPrefix(head))The period-\(period.formatted()) cycle broke"))
        case .symmetryDetected(let step, let kind):
            let name =
                switch kind {
                case .mirrorVertical: String(localized: "mirror symmetry (vertical axis)")
                case .mirrorHorizontal: String(localized: "mirror symmetry (horizontal axis)")
                case .diagonal: String(localized: "mirror symmetry (diagonal)")
                case .antidiagonal: String(localized: "mirror symmetry (antidiagonal)")
                case .central: String(localized: "180° rotational symmetry")
                }
            return ("rhombus", step, String(localized: "Track \(name) at step \(step.formatted())"))
        }
    }

    /// "Head N: " for per-head detector events (Q19); empty for events
    /// announced in a single-head world.
    private static func headPrefix(_ head: UInt32?) -> String {
        head.map { String(localized: "Head \($0): ") } ?? ""
    }

    // MARK: Detector & measure data refresh

    /// Pulls growth series, detector state, and comparison data — throttled
    /// while running, immediate on pause and on demand. One refresh in
    /// flight at a time: a forced refresh cancels its predecessor before the
    /// expensive legs (the comparison pull is O(allocated cells) with the
    /// Difference view up), so a burst of forces never queues a storm of
    /// engine round trips (review F292).
    private func scheduleDataRefresh(force: Bool = false) {
        let now = ContinuousClock.now
        if !force, now - lastDataRefresh < .milliseconds(700) { return }
        lastDataRefresh = now
        dataRefreshTask?.cancel()
        let observed = controller
        // Without the Metal renderer there is no Difference view to feed
        // (review F299) — and the mode is withheld — so the O(cells) scan
        // is never paid there.
        let wantDiff = comparisonActive && viewMode == .difference && renderer != nil
        let probeCentre = probeCentreCell, probeRadius = probeRadius
        dataRefreshTask = Task { [weak self] in
            let series = await observed.growthSeries()
            let readout = await observed.detectorReadout()
            let census = await observed.windowCensus(centre: probeCentre, radius: probeRadius)
            guard !Task.isCancelled else { return }
            let comparison = await observed.pullComparison(includeDifferenceTiles: wantDiff)
            // A comparison pull consumes events. A replacement refresh may
            // supersede the readouts, but cannot deliver those events again.
            guard let self, self.controller === observed else { return }
            if let comparison {
                self.appendLog(events: comparison.twinEvents, fromTwin: true)
                for event in comparison.twinEvents { self.handleLimitEvent(event, fromTwin: true) }
            }
            guard !Task.isCancelled else { return }
            self.growthSeries = series
            self.detectorReadout = readout
            self.windowCensus = census
            if let comparison {
                self.hammingSeries = comparison.hammingSeries
                self.currentHammingDistance = comparison.currentDistance
                self.twinIsDead = comparison.twinIsDead
                self.comparisonEndedAtStep = comparison.endedAtStep
                self.twinHeads = comparison.twinHeads
                self.renderer?.twinHeads = comparison.twinHeads
                if wantDiff {
                    var tiles: [CellCoord: DifferenceTile] = [:]
                    for tile in comparison.differenceTiles {
                        tiles[tile.origin] = tile
                    }
                    self.renderer?.applyDifference(tiles: tiles)
                }
                self.canvasNeedsDisplay?()
            }
            self.scheduleMeasureRefresh()
        }
    }

    /// The window probe alone (its centre, radius or custom coordinates
    /// changed): the census is cheap, so it is debounced briefly and
    /// coalesced — a held radius stepper or a keystroke in a coordinate
    /// field used to launch the whole data bundle per event (review F292).
    private func scheduleProbeRefresh() {
        probeRefreshTask?.cancel()
        let observed = controller
        let centre = probeCentreCell, radius = probeRadius
        probeRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let census = await observed.windowCensus(centre: centre, radius: radius)
            guard let self, !Task.isCancelled, self.controller === observed else { return }
            self.windowCensus = census
        }
    }

    /// Entropy / box dimension / digest are O(world) — computed only while
    /// paused with the Measure tab visible, debounced, once per (step,
    /// world generation) (F161), and skipped past the valves (F066).
    private func scheduleMeasureRefresh() {
        // ...and the panel actually showing it (review F127: a hidden
        // inspector left on Measure ran three O(world) passes per step).
        guard transportMode == .idle, !rebuildInProgress, inspectorTab == .measure, inspectorShown
        else { return }
        let key = (step: stepCount, generation: mirror.generation, controller: ObjectIdentifier(controller))
        if let done = measuresComputedAt, done == key { return }
        measureRefreshTask?.cancel()
        let observed = controller
        let digestValve = Self.digestCellValve
        let tileValve = Self.measureTileValve
        let cellValve = Self.measureCellValve
        // A torus's measures are sized by its area (one region, any size).
        let torusCells: Int? =
            if case .torus(let w, let h) = topology { w * h } else { nil }
        measureRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, self.controller === observed else { return }
            let tiles = await observed.worldTileCount
            let cells = await observed.currentStats.nonBlankCellCount
            let area = await observed.currentStats.trackBoundingBox?.checkedArea ?? Int.max
            let entropyTooLarge = torusCells != nil ? area > cellValve : tiles > tileValve
            let dimensionTooLarge = (torusCells ?? 0) > cellValve
            let digestTooLarge = cells > digestValve
            let entropy =
                entropyTooLarge
                ? nil : await observed.blockEntropy(maxTiles: tileValve, maxCells: cellValve)
            let dimension =
                dimensionTooLarge ? nil : await observed.boxCountingDimension(maxCells: cellValve)
            let digest: UInt64? = digestTooLarge ? nil : await observed.digest()
            guard self.controller === observed, !Task.isCancelled else { return }
            self.entropy = entropy
            self.boxDimension = dimension
            self.digestText = digest.map { String(format: "%016llx", $0) }
            self.entropySkipped = entropyTooLarge
            self.boxDimensionSkipped = dimensionTooLarge
            self.digestSkipped = digestTooLarge
            self.measuresComputedAt = key
        }
    }

    /// The Measure tab appeared or the user asked: refresh everything now.
    func refreshMeasuresNow() {
        scheduleDataRefresh(force: true)
    }

    // MARK: Run to next event (§6.3)

    func runToNextEvent() {
        guard canRunToEvent else { return }
        startHeadless(.search, run: { observed in await observed.runToNextEvent() }) { outcome in
            await self.drainWorld()
            // A §7.8 stop is explained by the memory event the drain just
            // delivered, and a halt by its log entry; only a genuine budget
            // expiry gets this message (F102).
            if outcome == .budgetExhausted {
                self.alertMessage = String(
                    localized: """
                        No detector event within the search budget (2³⁰ steps). \
                        The run is paused where the search stopped.
                        """)
            }
        }
    }

    func cancelRunToEvent() {
        cancelHeadless()
    }

    // MARK: Perturbation comparison (§6.4)

    /// Starts a comparison: the same experiment plus `flips` in the copy's
    /// initial condition, both restarted from step 0 in lockstep.
    func startComparison(flips: [PlacedCell]) {
        guard !flips.isEmpty else { return }
        // Validate before anything changes: a flip the rule cannot hold used
        // to surface as "the initial condition could not be applied" after
        // rebuild had already blanked the user's world (review F104).
        if let bad = flips.first(where: { Int($0.symbol) >= rule.symbolCount }) {
            alertMessage = String(
                localized: """
                    Flip symbol \(bad.symbol) is not one of this rule's \(rule.symbolCount) \
                    symbols.
                    """)
            return
        }
        startComparison(.assign(flips))
    }

    private func startComparison(_ change: Perturbation) {
        // Registered only once the comparison actually runs: a rebuild that
        // falls back to the unperturbed world must leave no "Compare" entry
        // whose undo would merely restart the run (post-batch review).
        let before = appliedSnapshot()
        perturbation = change
        inspectorTab = .measure
        // … and the panel itself (review F120: with the inspector closed the
        // Hamming chart it promises was never shown).
        inspectorShown = true
        // The twins are not an editing surface (Q16): disarm rather than
        // leave a disabled toggle latched on, swallowing every canvas
        // click (post-batch review).
        pencilActive = false
        rebuild {
            // The build may have dropped the perturbation (F104's fallback).
            if self.comparisonActive {
                self.registerAppliedUndo("Compare", restoring: before)
            }
        }
    }

    func endComparison() {
        guard comparisonActive else { return }
        perturbation = nil
        if viewMode == .difference { viewMode = .symbols }
        rebuild()
    }

    /// Resolve the neighbour's symbol in the initial world, off the main
    /// actor during rebuild. A running mirror can show a different symbol.
    func startDefaultComparison() {
        guard rule.symbolCount > 1 else { return }
        let home = topology.wrap(resolvedHomeHead.position)
        let x = home.x == .max ? home.x - 1 : home.x + 1
        startComparison(.cycle(topology.wrap(CellCoord(x: x, y: home.y))))
    }

    // MARK: Pencil draw (§6.2, Q15)

    /// Whether the stroke in progress changed any cell (an erasing stroke
    /// over ink does; a blank stroke over blank cells does not).
    private var strokeChanged = false

    /// Begins a stroke at a canvas point. Returns false when drawing needs
    /// the adopt-current-pattern confirmation first (stepCount > 0).
    func pencilBegin(atViewPoint p: CGPoint, viewSize: CGSize) -> Bool {
        guard !transportBusy else { return false }
        // The lockstep twins are not an editing surface (Q16: editing the
        // world ends a comparison): a stroke reached only the baseline and
        // then counted as "where the twins disagree" (review F098).
        guard !comparisonActive else {
            alertMessage = String(
                localized: "End the comparison before drawing — a stroke would reach only one of the two worlds.")
            return false
        }
        guard stepCount == 0 else {
            pendingAdoptPrompt = true
            return false
        }
        // A one-symbol rule has nothing to draw: each stroke used to fold a
        // layer of symbol-0 cells into the document (review F107).
        guard rule.symbolCount > 1 else {
            alertMessage = String(localized: "This rule has only one symbol; there is nothing to draw.")
            return false
        }
        guard manualStepsInFlight == 0, let cell = cellAt(viewPoint: p, viewSize: viewSize) else { return false }
        registerAppliedUndo("Draw Stroke")
        strokeRevision &+= 1
        let current = mirror.symbol(at: topology.wrap(cell))
        strokeSymbol = rule.symbolCount > 1
            ? UInt8((Int(current) + 1) % rule.symbolCount) : 0
        strokeCells.removeAll(keepingCapacity: true)
        lastStrokeCell = nil
        strokeChanged = false
        paint(cell)
        return true
    }

    func pencilExtend(toViewPoint p: CGPoint, viewSize: CGSize) {
        guard lastStrokeCell != nil else { return }
        guard let cell = cellAt(viewPoint: p, viewSize: viewSize) else {
            pencilEnd()
            return
        }
        paintLine(to: cell)
    }

    /// Ends the stroke, folding the drawn cells into the experiment's
    /// initial condition so ⏮ and saves reproduce them (§4.6 "drawn cells").
    func pencilEnd() {
        guard !strokeCells.isEmpty else { return }
        let placed = strokeCells.map { PlacedCell(x: $0.key.x, y: $0.key.y, symbol: $0.value) }
        // A stroke that changed a cell folds — an ERASING stroke included:
        // it used to reach the world but not the initial condition, so ⏮
        // and a saved document disagreed with the canvas (Q29 risk review).
        // Today every stroke that begins changes its first cell (the stroke
        // symbol is derived to differ from the cell under the cursor), so
        // the flag is set by `paint` and kept honest by `paintLine` for the
        // day the symbol is chosen (v3 fix-layer review); the F107 case —
        // a blank stroke over blank cells — is refused by `pencilBegin`'s
        // symbol-count guard.
        if strokeChanged {
            initialCondition.components.append(.cells(placed))
            drawnStrokeComponents += 1
        }
        strokeCells.removeAll(keepingCapacity: true)
        lastStrokeCell = nil
        let revision = strokeRevision
        let writes = pendingPaint
        pendingPaint = Task { [weak self] in
            await writes?.value
            guard let self, self.strokeRevision == revision else { return }
            await self.drainWorld()
            guard self.strokeRevision == revision else { return }
            self.pendingPaint = nil
            self.refreshContour()
        }
    }

    /// Removes every pencil stroke from the initial condition and restarts —
    /// the "clear the scatter" control (author request, session 4). Preset
    /// patterns and random regions beneath the strokes are kept.
    func clearDrawnCells() {
        guard drawnStrokeComponents > 0 else { return }
        registerAppliedUndo("Clear Drawn Cells")
        initialCondition.components.removeLast(
            min(drawnStrokeComponents, initialCondition.components.count))
        drawnStrokeComponents = 0
        rebuild()
    }

    /// Adopts the current pattern as a fresh initial condition at step 0 so
    /// drawing can continue on it (the mid-run stroke confirmation).
    func adoptCurrentPatternForDrawing() {
        pendingAdoptPrompt = false
        Task { await applyRule(rule, mode: .applyToCurrentPattern, name: experimentName) }
    }

    private func cellAt(viewPoint p: CGPoint, viewSize: CGSize) -> CellCoord? {
        let world = camera.worldPoint(atViewPoint: p, viewSize: viewSize)
        guard let x = Int32(exactly: world.x.rounded(.down)),
            let y = Int32(exactly: world.y.rounded(.down)) else { return nil }
        return CellCoord(x: x, y: y)
    }

    /// Keep interpolation in unwrapped coordinates. Only the cells stored
    /// in the document and sent to the controller are canonicalised.
    private func paint(_ cell: CellCoord) {
        lastStrokeCell = cell
        let target = topology.wrap(cell)
        strokeChanged = mirror.symbol(at: target) != strokeSymbol
        strokeCells[target] = strokeSymbol
        queuePaint([PlacedCell(x: target.x, y: target.y, symbol: strokeSymbol)])
    }

    private func queuePaint(_ edits: [PlacedCell]) {
        let previous = pendingPaint
        let observed = controller
        pendingPaint = Task {
            await previous?.value
            try? await observed.editCells(edits)
        }
    }

    private func paintLine(to cell: CellCoord) {
        guard let from = lastStrokeCell else { return }
        guard cell != from else { return }
        // Bresenham between mouse events so fast drags leave no gaps.
        var x = Int(from.x), y = Int(from.y)
        let endX = Int(cell.x), endY = Int(cell.y)
        let dx = abs(endX - x), sx = x < endX ? 1 : -1
        let dy = -abs(endY - y), sy = y < endY ? 1 : -1
        // A pan during a stroke can put the next point billions of cells away.
        guard max(dx, -dy) <= 1 << 20 else { pencilEnd(); return }
        var err = dx + dy
        var painted: [PlacedCell] = []
        while x != endX || y != endY {
            let e2 = 2 * err
            if e2 >= dy { err += dy; x += sx }
            if e2 <= dx { err += dx; y += sy }
            let target = topology.wrap(CellCoord(x: Int32(x), y: Int32(y)))
            if strokeCells[target] == strokeSymbol { continue }
            if !strokeChanged, mirror.symbol(at: target) != strokeSymbol { strokeChanged = true }
            strokeCells[target] = strokeSymbol
            painted.append(PlacedCell(x: target.x, y: target.y, symbol: strokeSymbol))
        }
        lastStrokeCell = cell
        if !painted.isEmpty { queuePaint(painted) }
    }

    /// Recomputes the principal contour when it is visible (paused, Truchet
    /// view, overlay on); clears it otherwise.
    func refreshContour() {
        contourTask?.cancel()
        guard showTruchetContour, viewMode == .truchet, truchetAvailable, transportMode == .idle
        else {
            if contourPoints != nil {
                contourPoints = nil
                contourBreaks = []
                contourPath = nil
                contourNote = nil
            }
            return
        }
        let observed = controller
        contourTask = Task { [weak self] in
            let contour = await observed.truchetContour()
            guard let self, !Task.isCancelled, self.controller === observed else { return }
            self.contourPoints = contour?.points
            self.contourBreaks = contour?.seamBreaks ?? []
            self.contourPath = contour.flatMap { Self.contourPath(points: $0.points, breaks: $0.seamBreaks) }
            if let contour {
                if contour.truncated {
                    self.contourNote = String(localized: "Contour truncated at \(contour.arcCount.formatted()) arcs")
                } else if contour.seamBreaks.isEmpty {
                    self.contourNote = String(localized: "\(contour.arcCount.formatted()) arcs, closed")
                } else {
                    self.contourNote = String(
                        localized: "\(contour.arcCount.formatted()) arcs, closed on the torus (crosses the seam \(contour.seamBreaks.count.formatted()) times)")
                }
            } else {
                self.contourNote = nil
            }
        }
    }

    /// The contour as a world-space Path: a new subpath at every seam
    /// crossing, never a stroke across the world (F283).
    private static func contourPath(points: [SIMD2<Double>], breaks: [Int]) -> Path? {
        guard points.count > 1 else { return nil }
        let breakSet = Set(breaks)
        var path = Path()
        for (index, point) in points.enumerated() {
            let p = CGPoint(x: point.x, y: point.y)
            if index == 0 || breakSet.contains(index) {
                path.move(to: p)
            } else {
                path.addLine(to: p)
            }
        }
        return path
    }

    /// Rebuilds the run from step 0 (⏮).
    func reset() {
        guard !strokeInProgress, !collectingSavePoint else { return }
        rebuild()
    }

    /// Tears down the current run and starts the stored experiment (rule +
    /// initial condition + topology) from step 0 — as a lockstep twin pair
    /// when a comparison is configured — optionally jumping to a landmark
    /// and fitting the view, and running `completion` once the new world
    /// is in place.
    ///
    /// The mirrored transport and world state reset SYNCHRONOUSLY (a Learn
    /// script checks `isRunning` right after rebuild, before any tick —
    /// adversarial review, M7; the step count too, so an autosave can never
    /// pair the new experiment with the old step). The world itself is
    /// materialised off the main actor and swapped in by token (review
    /// F289): until then a blank placeholder stands in — the outgoing
    /// world is paused at once and released before the new grid is
    /// allocated (review F291: both worlds used to stay resident, the old
    /// one stepping unthrottled, for the whole construction).
    private func rebuild(
        jumpTo: UInt64? = nil, restoring: DocumentRestore? = nil,
        then completion: (@MainActor () -> Void)? = nil
    ) {
        // Defuse any headless owner: cancel it AND bump the token, so a
        // continuation that is already past its await cannot fire against
        // the new controller (F130's stale-continuation half).
        jumpTask?.cancel()
        jumpToken += 1
        headlessIntent = nil
        refetchTask?.cancel()
        measureRefreshTask?.cancel()
        dataRefreshTask?.cancel()
        probeRefreshTask?.cancel()
        contourTask?.cancel()
        observationTask?.cancel()
        // The superseded build stops allocating at its next cancellation
        // check, and this one waits for its wrapper to wind down before it
        // allocates — at most one world is ever being built.
        buildHandle?.cancel()
        let superseded = rebuildTask
        rebuildToken += 1
        worldGeneration = 0
        let token = rebuildToken
        let previous = controller
        // Detached: a main-actor Task would queue behind this whole method.
        Task.detached { await previous.pause() }
        let options: DetectorOptions? = detectorsEnabled ? .standard : nil
        // A blank placeholder on the plane (a blank torus would allocate its
        // whole grid): nothing meaningful can run on it, and every in-flight
        // task's `controller === observed` guard fails against it.
        controller = try! SimulationController(rule: rule, topology: .infinite, detectors: nil)
        rebuildInProgress = true
        lastRebuildFailed = false
        lastSnapshotFailed = false

        mirror = WorldMirror()
        tileOccupancy = [:]
        transportMode = .idle
        stepCount = 0
        stats = SimulationStats()
        effectiveHeadCap = headCapOverride ?? AppSettings.spawnCap
        isDead = false
        stepBackAvailable = 0
        displayedStepsPerSecond = 0
        // The user's notes are document data now (Q27): they survive a
        // rebuild of the SAME experiment — ⏮, an apply, undo — and are
        // cleared only where the experiment is replaced (loadScripted, a
        // Library load), which then seed a document's own (post-batch
        // review: every Reset wiped them and the autosave persisted the
        // loss within 5 s).
        let keptNotes = logBook.notes
        logBook.removeAll()
        logBook.seed(notes: keptNotes)
        growthSeries = []
        detectorReadout = nil
        entropy = nil
        boxDimension = nil
        windowCensus = nil
        digestText = nil
        hammingSeries = []
        currentHammingDistance = 0
        twinHeads = []
        twinIsDead = false
        comparisonEndedAtStep = nil
        measuresComputedAt = nil
        entropySkipped = false
        digestSkipped = false
        boxDimensionSkipped = false
        if comparisonActive { pencilActive = false }  // incl. a restored Compare snapshot
        contourPoints = nil
        contourBreaks = []
        contourPath = nil
        contourNote = nil
        pendingAdoptPrompt = false
        strokeRevision &+= 1
        pendingPaint = nil
        strokeCells.removeAll()
        lastStrokeCell = nil
        // The auto-pause alert describes a world that no longer exists;
        // tracked by the message, not by the English prefix of a localised
        // string (review F129), and dropped only while it is still showing.
        if let text = autoPauseAlertText {
            if alertMessage == text { alertMessage = nil }
            autoPauseAlertText = nil
        }
        followGliding = false
        followVelocity = .zero
        // A fit requested for the world being replaced must not fire at the
        // next layout against this one.
        pendingFitOnCanvasSize = false
        // The engine's first head and head count, without materialising a
        // cell (F106) — for the camera, Truchet and the comparison flip.
        resolveHeadSummary()
        // A fresh run gets a fresh camera: keeping the previous zoom after
        // ⏮ left a blank world at extreme zoom-out (author observation). Its
        // zoom is Settings' default (author round, 2026-10-08).
        var freshCamera = Camera()
        freshCamera.center = resolvedStartCenter
        freshCamera.pixelsPerCell = AppSettings.defaultZoom
        camera = freshCamera
        updateTruchetSupport()
        sanitizeViewMode()
        renderer?.reload()
        canvasNeedsDisplay?()
        syncHeadDraftsFromExperiment()
        syncWorldDraftFromExperiment()

        let rule = rule, topology = topology, initialCondition = initialCondition
        let perturbation = perturbation
        // A survey row replays under the cap it was classified with (review
        // F207); everything else under Settings'.
        let spawnCap = headCapOverride ?? AppSettings.spawnCap
        let softLimit = AppSettings.memorySoftLimit, hardLimit = AppSettings.memoryHardLimit
        rebuildTask = Task { [weak self] in
            // Serialise behind the superseded wrapper (its build was
            // cancelled above and bails at its next check).
            await superseded?.value
            guard let self, self.rebuildToken == token else { return }
            let build = Task.detached(priority: .userInitiated) {
                Result {
                    try Self.buildController(
                        rule: rule, initialCondition: initialCondition, perturbation: perturbation,
                        topology: topology, detectors: options, spawnCap: spawnCap,
                        memorySoftLimit: softLimit, memoryHardLimit: hardLimit,
                        restoring: restoring)
                }
            }
            self.buildHandle = build
            var built = await build.value
            // Superseded (and cancelled) builds end here, silently.
            guard self.rebuildToken == token else { return }
            var alert: String?
            if case .failure(let failure) = built, restoring != nil, failure is SnapshotError {
                // The saved state could not be installed (unreadable, or it
                // disagrees with the document): the initial condition builds
                // the world and the opener re-runs to the saved step (Q29).
                self.lastSnapshotFailed = true
                built = await Task.detached(priority: .userInitiated) {
                    Result {
                        try Self.buildController(
                            rule: rule, initialCondition: initialCondition, perturbation: perturbation,
                            topology: topology, detectors: options, spawnCap: spawnCap,
                            memorySoftLimit: softLimit, memoryHardLimit: hardLimit, restoring: nil)
                    }
                }.value
                guard self.rebuildToken == token else { return }
            }
            if case .failure(let failure) = built, perturbation != nil {
                // A failing comparison drops only its perturbation — the
                // experiment was fine without it (review F104).
                built = await Task.detached(priority: .userInitiated) {
                    Result {
                        try Self.buildController(
                            rule: rule, initialCondition: initialCondition, perturbation: nil,
                            topology: topology, detectors: options, spawnCap: spawnCap,
                            memorySoftLimit: softLimit, memoryHardLimit: hardLimit, restoring: nil)
                    }
                }.value
                guard self.rebuildToken == token else { return }
                self.perturbation = nil
                if case .success = built {
                    alert = String(
                        localized: """
                            The comparison could not be started \
                            (\(Self.describe(failure))); the experiment continues without it.
                            """)
                }
            }
            let fresh: SimulationController
            switch built {
            case .success(let controller):
                fresh = controller
            case .failure(let failure):
                // A broken initial condition must not wedge the Lab: fall
                // back to a blank world and say so.
                self.lastRebuildFailed = true
                self.initialCondition = .blank
                self.perturbation = nil
                self.drawnStrokeComponents = 0
                fresh = try! SimulationController(rule: rule, topology: topology, detectors: options)
                self.resolveHeadSummary()
                // A whole fresh camera, like any fresh run's: the blank
                // fallback must not inherit an opener's restored zoom
                // (capped pass of the camera change).
                var fresh = Camera()
                fresh.center = self.resolvedStartCenter
                fresh.pixelsPerCell = AppSettings.defaultZoom
                self.camera = fresh
                self.renderer?.resetFollowSmoothing()
                self.updateTruchetSupport()
                self.syncHeadDraftsFromExperiment()
                self.syncWorldDraftFromExperiment()
                alert = String(
                    localized: "The initial condition could not be applied (\(Self.describe(failure))); starting blank.")
            }
            self.controller = fresh
            self.buildHandle = nil
            self.rebuildTask = nil
            self.rebuildInProgress = false
            if let alert { self.alertMessage = alert }
            if self.comparisonActive { self.pencilActive = false }
            self.sanitizeViewMode()
            if self.showTrailAge {
                // A fresh controller starts with no age plane; re-enable it.
                Task { await fresh.setTrailAges(enabled: true) }
            }
            if self.detectorsEnabled != (options != nil) {
                // Toggled during the build: the new controller was built
                // with the old choice.
                let enabled = self.detectorsEnabled
                Task { await fresh.setDetectors(enabled ? .standard : nil) }
            }
            self.startObservation()
            self.pushSpeed()
            self.canvasNeedsDisplay?()
            self.scheduleDataRefresh(force: true)
            // A saved state is framed by its opener (`finishOpening`): the
            // session's own camera, or a fit once the first pull is in. The
            // build never frames (author round, 2026-10-08: its own fit
            // framed a step-0 state to its home cell, 128 px/cell).
            completion?()
            if let step = jumpTo {
                self.jumpAndFit(step)
            }
        }
    }

    /// A document's saved state with the step it claims and, for a spawning
    /// rule, the writer's cap-episode latch (Q29).
    struct DocumentRestore: Sendable {
        let state: Data
        let step: UInt64
        let capAnnounced: Bool?
    }

    enum SnapshotError: Error {
        /// The blob does not decompress or is not a checkpoint this build reads.
        case unreadable
        /// The checkpoint is not the document's own: another rule or
        /// topology, a different step, or a cap outside the accepted range.
        case inconsistent
    }

    /// The world, materialised: resolve the initial condition ONCE (a big
    /// random region is expensive — review F275) and build the controller,
    /// as a lockstep twin pair when a perturbation is given. Runs off the
    /// main actor (an actor's initialiser runs on its caller).
    private nonisolated static func buildController(
        rule: MachineRule, initialCondition: InitialCondition, perturbation: Perturbation?,
        topology: Topology, detectors: DetectorOptions?, spawnCap: Int,
        memorySoftLimit: Int, memoryHardLimit: Int, restoring: DocumentRestore? = nil
    ) throws -> SimulationController {
        // A superseded build stops before the expensive steps (resolve
        // checks cancellation between rows as well).
        try Task.checkCancellation()
        if let restore = restoring {
            // A document's saved state (Q29): installed only when it is the
            // document's own — same rule and topology, the saved step, a cap
            // inside the accepted range — else the caller falls back to the
            // initial condition and re-runs to the step.
            guard let bytes = DocumentState.decompress(restore.state) else {
                throw SnapshotError.unreadable
            }
            let simulator: Simulator
            do {
                simulator = try Simulator.restoreCheckpoint(
                    from: bytes, capAnnounced: restore.capAnnounced)
            } catch {
                throw SnapshotError.unreadable
            }
            guard simulator.rule == rule, simulator.topology == topology,
                simulator.stepCount == restore.step, simulator.headCap <= 1 << 24
            else { throw SnapshotError.inconsistent }
            try Task.checkCancellation()
            return SimulationController(
                adopting: simulator, detectors: detectors,
                memorySoftLimit: memorySoftLimit, memoryHardLimit: memoryHardLimit)
        }
        // The Settings spawn cap bounds SPAWNS: an experiment that starts
        // with more heads than the cap keeps them, and the cap then bounds
        // spawning above that count (a cap lowered under the SIR presets
        // used to blank the experiment — post-batch review). The resolve
        // limit still refuses a runaway population from a crafted document.
        let resolved = try initialCondition.resolve(
            symbolCount: rule.symbolCount, headLimit: max(spawnCap, 1 << 20), topology: topology)
        try Task.checkCancellation()
        let headCap = max(spawnCap, resolved.heads.count)
        if let perturbation {
            let flips: [PlacedCell]
            switch perturbation {
            case .cycle(let cell):
                let old = resolved.cells[cell] ?? 0
                let next = UInt8((Int(old) + 1) % rule.symbolCount)
                flips = [PlacedCell(x: cell.x, y: cell.y, symbol: next)]
            case .assign(let edits):
                flips = edits
            }
            return try SimulationController(
                rule: rule, initialCondition: initialCondition, perturbedCells: flips,
                topology: topology, headCap: headCap, detectors: detectors,
                memorySoftLimit: memorySoftLimit, memoryHardLimit: memoryHardLimit)
        }
        return try SimulationController(
            rule: rule, cells: resolved.cells, heads: resolved.heads,
            topology: topology, headCap: headCap, detectors: detectors,
            memorySoftLimit: memorySoftLimit, memoryHardLimit: memoryHardLimit)
    }

    /// Waits for a world build in flight, so an operation never acts on the
    /// placeholder (every async command and headless owner calls this
    /// before it captures `controller`).
    func settleRebuild() async {
        while let pending = rebuildTask {
            await pending.value
        }
    }

    /// The engine's first head and head count for the applied condition —
    /// a heads-only resolution, never the cells (F106).
    private func resolveHeadSummary() {
        let heads = (try? initialCondition.resolveHeads(headLimit: max(AppSettings.spawnCap, 1 << 20)))
            ?? [.initial]
        resolvedHomeHead = heads.first ?? .initial
        resolvedHomeHead.position = topology.wrap(resolvedHomeHead.position)
        resolvedHeadCount = heads.count
        resolvedStartCenter = SIMD2(
            Double(resolvedHomeHead.position.x) + 0.5, Double(resolvedHomeHead.position.y) + 0.5)
    }

    /// Drops a view mode the canvas can no longer draw (a comparison ended,
    /// Truchet support lost, no Metal renderer).
    private func sanitizeViewMode() {
        if !availableViewModes.contains(viewMode) { viewMode = .symbols }
    }

    /// A resolver failure in words the World tab's user can act on (the
    /// raw `String(describing:)` named enum cases — review F121).
    static func describe(_ error: Error) -> String {
        guard let failure = error as? InitialConditionError else { return String(describing: error) }
        switch failure {
        case .symbolOutOfRange(let symbol, let symbolCount):
            return String(
                localized: "symbol \(RuleTableCodec.symbolText(symbol)) is not one of the rule's \(symbolCount) symbols")
        case .badWeights(let what):
            return String(localized: "\(what)")
        case .patternParseFailed(let parse):
            return String(localized: "pattern text position \(parse.offset): \(parse.reason)")
        case .invalidRect:
            return String(localized: "a region's min exceeds its max")
        case .regionTooLarge(let cells, let limit):
            return String(localized: "a region of \(cells.formatted()) cells exceeds the \(limit.formatted())-cell limit")
        case .tooManyHeads(let count, let limit):
            return String(localized: "\(count.formatted()) heads exceed the \(limit.formatted())-head limit")
        case .headStateOutOfRange(let state, let stateCount):
            return String(localized: "a head's state \(state) exceeds the rule's \(stateCount)")
        }
    }

    /// Recomputes §5.2 Truchet availability and pushes the shader
    /// parameters ({L,R}-only rule strings, single initial head, a plane or
    /// an even-sided torus — review F282; the home cell is classified by
    /// its wrapped position, as the contour walk classifies it). The home
    /// is the ENGINE's first head — a pattern's header head included — so
    /// the shader's parity phase and the engine's contour agree (F106).
    private func updateTruchetSupport() {
        if resolvedHeadCount <= 1,
            let support = TruchetSupport(rule: rule, initialHead: resolvedHomeHead, topology: topology)
        {
            truchetAvailable = true
            // The full 64-bit mask (review F166: truncated to 32 bits,
            // symbols 32…63 drew symbol (k − 32)'s arcs).
            renderer?.truchet = (leftMask: support.leftMask, parity: UInt32(support.parityPhase))
        } else {
            truchetAvailable = false
            renderer?.truchet = nil
        }
        renderer?.truchetDiagonals = showTruchetDiagonals
    }

    /// Loads a Library preset (SPEC.md §9): configures the Lab and
    /// optionally jumps to a landmark chip's step, then fits.
    func load(_ preset: Preset, jumpTo: UInt64? = nil) {
        guard let newRule = try? preset.machineRule() else { return }
        rule = newRule
        ruleText = RuleText.format(newRule)
        experimentName = preset.name
        headStateClasses = preset.stateClasses ?? []
        topology = preset.topology ?? .infinite
        initialCondition = preset.initial ?? .blank
        perturbation = nil
        drawnStrokeComponents = 0
        // A Library (or survey) load replaces the opened document: its
        // notes and creation date go with it (review F101: Save wrote the
        // previous file's notes into the preset's).
        documentNotes = ""
        documentCreatedAt = nil
        headCapOverride = preset.headCap.map { min(max($0, 1), 1 << 24) }
        resetDraft()
        resetExperimentDrafts()
        logBook.removeAll()  // a new experiment: its notes start empty
        rebuild(jumpTo: jumpTo)
        editingUndoManager?.removeAllActions()
    }

    /// A Learn chapter's "Try it" script loads an experiment exactly as a
    /// Library preset does (SPEC.md §8) — same fields, same restart.
    func loadScripted(
        rule newRule: MachineRule, name: String, topology newTopology: Topology,
        initial: InitialCondition, stateClasses: [PresetStateClass] = [],
        headCap: Int? = nil, restoring: DocumentRestore? = nil
    ) {
        rule = newRule
        ruleText = RuleText.format(newRule)
        experimentName = name
        documentNotes = ""
        documentCreatedAt = nil
        // A document's own cap (a spawning rule's — Q29) or a survey row's
        // budget; nil otherwise, so Settings' cap applies.
        headCapOverride = headCap
        headStateClasses = stateClasses
        topology = newTopology
        initialCondition = initial
        perturbation = nil
        drawnStrokeComponents = 0
        resetDraft()
        resetExperimentDrafts()
        logBook.removeAll()  // a new experiment; a document load seeds its own after
        rebuild(restoring: restoring)
        editingUndoManager?.removeAllActions()
    }

    /// Scripted step-back on its own (Learn's `stepBack:` without `step:`):
    /// a headless owner like a jump. A fence carrying BOTH directives goes
    /// through `jumpThenStepBackAndFit` as ONE owner — two owners issued in
    /// the same pass supersede each other, and the post-batch review caught
    /// ch04's 472 → 184 round trip landing at step 0 that way.
    func stepBackScripted(_ count: Int) {
        startHeadless(.jump, run: { observed in _ = await observed.stepBack(count) }) { _ in
            await self.drainWorld()
        }
    }

    /// Learn's `step:` + `stepBack:` pair as a single cancellable headless
    /// operation: jump, then rewind, then fit (M7's round-trip chapter).
    func jumpThenStepBackAndFit(_ step: UInt64, back: Int) {
        let origin = stepCount
        startHeadless(
            .jump,
            run: { observed in
                let reached = await observed.jump(toStep: step)
                if reached { _ = await observed.stepBack(back) }
                return reached
            }
        ) { reached in
            await self.drainWorld()
            self.fitCurrentPattern()
            if self.showTruchetContour { self.refreshContour() }
            self.explainFailedBackwardJump(reached: reached, target: step, from: origin)
        }
    }

    /// Learn's `run:` — starts the run once any scripted jump or step-back
    /// has landed (F209: issued in the same pass, play() used to start a
    /// second loop under the jump; now the engine would refuse it and the
    /// directive would silently do nothing). The speed is pushed in the
    /// same hop so it can never land after the play.
    func playScripted() {
        let pending = jumpTask
        let speed: Double? = maxSpeed ? nil : pow(10, speedExponent)
        Task { [weak self] in
            await pending?.value
            guard let self else { return }
            await self.settleRebuild()
            let observed = self.controller
            await observed.setSpeed(stepsPerSecond: speed)
            guard self.controller === observed else { return }
            await observed.play()
        }
    }

    /// §6.1: commits a rule edit. `.restart` begins a fresh run (keeping the
    /// experiment's initial condition when it still fits the new rule);
    /// `.applyToCurrentPattern` carries the written grid and heads over as
    /// the new run's initial condition.
    enum RuleApplyMode {
        case restart
        case applyToCurrentPattern
    }

    func applyRule(_ newRule: MachineRule, mode: RuleApplyMode, name: String? = nil) async {
        // A landmark jump still stepping would make the exported "current
        // pattern" a moving target: stop it first, then pause.
        cancelJump()
        await settleRebuild()
        let observed = controller
        await observed.pause()
        guard controller === observed else { return }
        switch mode {
        case .restart:
            // Undo registers only once the apply actually proceeds — a
            // registration ahead of a failed guard would leave a phantom
            // action whose invocation restarts the run (M8 review).
            registerAppliedUndo("Apply Rule")
            // The keep-the-IC check must cover HEAD STATES as well as cell
            // symbols: resolve() validates only symbols, and letting an
            // incompatible IC through would throw inside rebuild() and
            // blank it with a raw error (review finding, session 4).
            let resolved = try? initialCondition.resolve(symbolCount: newRule.symbolCount)
            let headsFit =
                resolved?.heads.allSatisfy {
                    $0.state >= 1 && Int($0.state) <= newRule.stateCount
                } ?? false
            if resolved == nil || !headsFit {
                initialCondition = .blank
                drawnStrokeComponents = 0
                alertMessage = String(
                    localized: """
                        The stored initial condition does not fit the new rule \
                        (\(resolved == nil
                            ? "it does not resolve with \(newRule.symbolCount) symbols"
                            : "a head's state exceeds the rule's \(newRule.stateCount)")); \
                        starting from a blank world.
                        """)
            }
            adopt(rule: newRule, name: name)
            rebuild()

        case .applyToCurrentPattern:
            // Size-check via cheap stats BEFORE the expensive full export.
            let stats = await observed.currentStats
            guard controller === observed else { return }
            guard stats.nonBlankCellCount <= 4_000_000 else {
                // The pencil's adoption of the current pattern takes this
                // path under the same rule: its remedy is a Reset, not a
                // rule restart (review F126).
                alertMessage =
                    newRule == rule
                    ? String(
                        localized: """
                            The world holds \(stats.nonBlankCellCount.formatted()) written cells — too \
                            large to adopt as an initial condition. Reset (⏮) to draw at step 0.
                            """)
                    : String(
                        localized: """
                            The world holds \(stats.nonBlankCellCount.formatted()) written cells — too \
                            large to carry into a new rule. Use “Restart with new rule”.
                            """)
                return
            }
            let world = await observed.exportWorld()
            guard controller === observed else { return }
            guard !world.cells.contains(where: { Int($0.symbol) >= newRule.symbolCount }) else {
                alertMessage = String(
                    localized: """
                        The current pattern uses symbols the new rule does not have \
                        (\(newRule.symbolCount) symbols). Use “Restart with new rule”.
                        """)
                return
            }
            guard !world.heads.contains(where: { Int($0.state) > newRule.stateCount }) else {
                alertMessage = String(
                    localized: """
                        A live head is in a state the new rule does not have \
                        (\(newRule.stateCount) states). Use “Restart with new rule”.
                        """)
                return
            }
            // A halted world has no head to carry over, and the format has
            // no head-less condition: the run would silently restart with
            // the default head at the origin inside the adopted pattern
            // (review F097). Say so instead.
            guard !world.heads.isEmpty else {
                alertMessage = String(
                    localized: """
                        Every head has halted, so there is no head to carry into a new \
                        initial condition — the run would restart with the default head at \
                        the origin. Place a head in the World tab's head editor, or Reset (⏮).
                        """)
                return
            }
            registerAppliedUndo("Apply Rule to Pattern")
            initialCondition = InitialCondition(
                components: [
                    .cells(
                        world.cells.map {
                            PlacedCell(x: $0.cell.x, y: $0.cell.y, symbol: $0.symbol)
                        })
                ],
                heads: world.heads)
            // Strokes are baked into the exported cells; the separate
            // stroke components no longer exist.
            drawnStrokeComponents = 0
            adopt(rule: newRule, name: name)
            rebuild()
        }
    }

    private func adopt(rule newRule: MachineRule, name: String?) {
        // A different rule invalidates the loaded preset's state classes
        // (the Measure chart then shows raw states again) and the editors'
        // draft; adopting the current pattern under the SAME rule keeps an
        // unapplied edit in the Rule tab (review F108).
        let ruleChanged = newRule != rule
        if ruleChanged { headStateClasses = [] }
        rule = newRule
        ruleText = RuleText.format(newRule)
        experimentName = name ?? String(localized: "Custom rule")
        // A survey row's own head cap (F207) belongs to that row's
        // experiment: a rule the user builds from it runs under the
        // Settings cap again (post-batch review — the 2¹⁶ budget cap had
        // silently followed every later "Custom rule"; ⌘Z restores it
        // with the applied snapshot).
        if name == nil { headCapOverride = nil }
        // A comparison compares one experiment against its perturbed copy;
        // changing the experiment ends it. (The drawn-stroke count is NOT
        // reset here: a rule restart that keeps the IC keeps its strokes,
        // and "Clear drawn cells" must keep working on them.)
        perturbation = nil
        if ruleChanged {
            installColours(symbolPalette)
            resetDraft()
        }
    }

    /// Re-seeds the §6.1 editors' working copy from the applied rule.
    func resetDraft() {
        ruleDraft = RuleDraft(rule: rule)
        ruleDraftText = RuleText.format(rule)
        ruleDraftError = nil
    }

    /// Re-canonicalises the draft's text after a structural edit.
    func syncDraftText() {
        ruleDraftText = RuleText.format(ruleDraft.rule)
        ruleDraftError = nil
    }

    /// Parses the text field into the draft; false (with `ruleDraftError`
    /// set) when the text does not parse.
    @discardableResult
    func commitDraftText() -> Bool {
        var draft = ruleDraft
        if let error = draft.setText(ruleDraftText) {
            ruleDraftError = error
            return false
        }
        ruleDraft = draft
        syncDraftText()
        return true
    }

    /// §6.2: commits a topology / initial-condition change (restarts).
    func applyWorldSetup(topology newTopology: Topology, initial: InitialCondition) {
        guard newTopology.isValid else {
            alertMessage = String(localized: "Torus dimensions must be at least 1×1 (and at most 2²⁸ cells).")
            return
        }
        guard validateBeforeApply(initial) else { return }
        registerAppliedUndo("Apply World Setup")
        topology = newTopology
        initialCondition = initial
        perturbation = nil
        drawnStrokeComponents = 0
        // A new world setup is a new experiment: the survey row's cap goes
        // with the old one (post-batch review; the snapshot above restores it).
        headCapOverride = nil
        rebuild()
    }

    /// §7.7 restore: `jumpAndFit` with a wall-clock budget. Restoring is
    /// re-running (§4.3 determinism), and an O(n²) spawn rule — the prime
    /// sieve — can make an unbounded restore jump take hours; because the
    /// autosave persists, every subsequent launch would repeat it (author
    /// report: sieve autosave beachballed each opening). On timeout the
    /// session keeps the steps it reached and says so.
    /// Who asked for a replay: the §7.7 autosave at launch, or a document
    /// being opened (Q29) — the truncation wording differs.
    enum ReplaySource: Sendable {
        case autosave, document
    }

    func restoreJumpAndFit(
        _ step: UInt64, budgetSeconds: Double, source: ReplaySource = .autosave,
        expectedDigest: UInt64? = nil, camera: Camera? = nil
    ) {
        // The experiment this replay belongs to: a load that lands while
        // the build settles (a file double-clicked during the launch
        // restore) must not be jumped to THIS step (Q29 risk review).
        let experiment = rebuildToken
        Task { [weak self] in
            // The world lands first: a document whose initial condition no
            // longer resolves falls back to a blank world with its own
            // alert, and re-running THAT to the saved step would restore a
            // session that never existed (review F189).
            guard let self else { return }
            await self.settleRebuild()
            guard self.rebuildToken == experiment, !self.lastRebuildFailed else { return }
            self.jumpAndFit(step, replay: ReplayExpectation(digest: expectedDigest, camera: camera))
            let token = self.jumpToken
            // The position this replay is restoring (review F201): the
            // terminate flush saves it, not the transient step, while this
            // jump is the live owner.
            self.restoreReplay = (step: step, token: token)
            try? await Task.sleep(for: .seconds(budgetSeconds))
            guard self.jumpToken == token, self.jumpInProgress else { return }
            // Defuse the jump's own continuation explicitly (the file's
            // convention: every jump-owner bumps the token).
            self.jumpToken += 1
            self.jumpTask?.cancel()
            self.headlessIntent = nil
            await self.drainWorld()
            self.fitCurrentPattern()
            // The drained world's step, not the last tick's (review F111:
            // the tick could trail the drain by a chunk).
            let reached = self.mirror.stepCount
            // The jump may have completed right at the budget boundary —
            // its continuation just hadn't run yet. No truncation then.
            guard reached < step else { return }
            // One Jump press continues to the saved step.
            self.jumpTargetText = String(step)
            switch source {
            case .autosave:
                self.alertMessage = String(
                    localized: """
                        Restoring \(self.experimentName) meant re-running it to step \
                        \(step.formatted()), and that was still under way after \
                        \(Int(budgetSeconds)) seconds — the session resumes from step \
                        \(reached.formatted()) instead. Press play to continue, \
                        or jump to the step when you have time to let it run.
                        """)
            case .document:
                self.alertMessage = String(
                    localized: """
                        Opening \(self.experimentName) meant re-running it to step \
                        \(step.formatted()), and that was still under way after \
                        \(Int(budgetSeconds)) seconds — the experiment stands at step \
                        \(reached.formatted()) instead. Press play to continue, or press \
                        Jump (the saved step is filled in) when you have time to let it run.
                        """)
            }
        }
    }

    /// The position a launch restore or a document open is bringing the
    /// session to (review F201, armed with the load — v3 fix-layer
    /// review): the saved step, the rebuild generation it belongs to, and
    /// where it came from.
    private var restorePosition: (step: UInt64, token: Int, source: ReplaySource)?
    /// The restore's replay, once its jump has started: the step it is
    /// re-running toward and the headless token it owns.
    private var restoreReplay: (step: UInt64, token: Int)?

    /// The step the session is still being restored to, while that restore
    /// is in flight — the world's build (a state install, or the initial
    /// condition before a replay), the moment before the replay's jump
    /// starts, and the replay itself while it is the live headless owner
    /// (review F201). The session's position is the one being restored,
    /// not step 0 of a world still building nor wherever a replay has got,
    /// so the terminate flush saves this instead of the transient step —
    /// ⌘Q six seconds into a 5×10⁹ replay used to ratchet the saved session
    /// down to ~2×10⁸ silently, and a quit inside a state install wrote
    /// step 0 (v3 fix-layer review). Nil once the mirrored step has reached
    /// the position (the install landed; the replay completed), once a
    /// replay is truncated by its budget (the reached step is then
    /// deliberately the resume point — a position the budget cannot reach
    /// would otherwise burn every launch), is cancelled, or is superseded
    /// by a load, a jump or a reset: each of those moves a token.
    var restoreReplayTarget: UInt64? {
        guard let position = restorePosition, position.token == rebuildToken,
            stepCount < position.step
        else { return nil }
        if let replay = restoreReplay {
            return replay.token == jumpToken && jumpInProgress ? position.step : nil
        }
        return position.step
    }

    /// The launch restore has not landed: the autosave on disk IS this
    /// session, and nothing has happened since that is worth persisting
    /// over it (the terminate flush leaves it alone — v3 fix-layer review).
    var launchRestoreInFlight: Bool {
        restoreReplayTarget != nil && restorePosition?.source == .autosave
    }

    /// A pencil stroke is between its first and last cell: the world has
    /// the drawn cells, the initial condition not yet (`pencilEnd` folds
    /// them), so the session is not settled (v3 fix-layer review: an idle
    /// tick mid-stroke saved a state the document's initial condition did
    /// not describe).
    var strokeInProgress: Bool { lastStrokeCell != nil }

    /// What a document replay is checked against once it lands (Q29), and
    /// the view to show there: a restored session's own camera (nil for a
    /// document open, which fits).
    struct ReplayExpectation: Sendable {
        let digest: UInt64?
        let camera: Camera?

        init(digest: UInt64?, camera: Camera? = nil) {
            self.digest = digest
            self.camera = camera
        }
    }

    /// After `load(document:)`: install nothing more when the saved state
    /// went in (verify it against the saved digest instead); otherwise —
    /// no state, or one that could not be installed — re-run to the step
    /// under a budget (Q29). The autosave and the document opener share it.
    /// The opener frames the view, never the build (author round,
    /// 2026-10-08): the session's saved `camera` comes back at once —
    /// replacing the fresh camera the load set — and again when a replay
    /// lands; without one (a document open, an older snapshot) the landed
    /// world is fitted, and a fit of nothing is the default zoom.
    func finishOpening(
        step: UInt64, hasState: Bool, expectedDigest: UInt64?, budgetSeconds: Double,
        source: ReplaySource, camera: Camera? = nil
    ) {
        let experiment = rebuildToken
        // The position is armed NOW, with the load — not when the replay's
        // jump starts: the whole build is a window in which the terminate
        // flush would otherwise record step 0 (v3 fix-layer review).
        restorePosition = (step: step, token: experiment, source: source)
        restoreReplay = nil
        if let camera {
            self.camera = camera
            renderer?.resetFollowSmoothing()
        }
        Task { [weak self] in
            guard let self else { return }
            await self.settleRebuild()
            guard self.rebuildToken == experiment, !self.lastRebuildFailed else { return }
            if hasState, !self.lastSnapshotFailed {
                if camera == nil {
                    // The saved state landed whole: frame it once its first
                    // pull is in.
                    await self.drainWorld()
                    guard self.rebuildToken == experiment else { return }
                    self.fitCurrentPattern()
                }
                if let expected = expectedDigest {
                    await self.verifyWorld(step: step, expected: expected)
                }
                return
            }
            if hasState {
                self.alertMessage = String(
                    localized: """
                        The saved state of \(self.experimentName) could not be read; \
                        re-running it to step \(step.formatted()) instead.
                        """)
            }
            if step == 0 {
                // Nothing to replay: a document with no saved position (a
                // pre-v3 file; a world past the state valve saved at step
                // 0) is framed like a landed state — fitted unless the
                // session's own camera is showing it (capped pass of the
                // camera change: this path framed nothing, so a pattern
                // far from the head opened off screen).
                if camera == nil {
                    await self.drainWorld()
                    guard self.rebuildToken == experiment else { return }
                    self.fitCurrentPattern()
                }
                return
            }
            self.restoreJumpAndFit(
                step, budgetSeconds: budgetSeconds, source: source, expectedDigest: expectedDigest,
                camera: camera)
        }
    }

    /// The saved digest against the world shown — after a complete replay
    /// or a state install (Q29). Silent past the digest valve, or when the
    /// world moved on meanwhile (the step is read in the same hop).
    func verifyWorld(step: UInt64, expected: UInt64) async {
        await settleRebuild()
        let observed = controller
        guard
            let point = try? await observed.savePoint(
                digestCellValve: Self.digestCellValve, checkpointByteValve: 0)
        else { return }
        guard controller === observed, point.step == step, let actual = point.digest,
            actual != expected
        else { return }
        alertMessage = String(
            localized: """
                \(experimentName) stands at step \(step.formatted()), but the world differs \
                from the one its document was saved with (digest \
                \(ExperimentDocument.digestString(actual)) against \
                \(ExperimentDocument.digestString(expected))). The file may have been edited \
                or saved under a different spawn cap, or the engine has changed since it \
                was written. The run continues from the world shown.
                """)
    }

    /// A document replay that stopped short of its step for a cause — a
    /// cap episode, the grid's edge, the memory threshold, a run that ended:
    /// the cause's own alert (if one was raised) stays, with the way on.
    private func explainStoppedShortReplay(target: UInt64) {
        let reached = mirror.stepCount
        jumpTargetText = String(target)
        var text = String(
            localized: """
                Re-running \(experimentName) stopped at step \(reached.formatted()) of \
                \(target.formatted()). Press Jump (the saved step is filled in) to continue \
                from here.
                """)
        if let cause = autoPauseAlertText, alertMessage == cause {
            text += "\n\n" + cause
            autoPauseAlertText = text
        }
        alertMessage = text
    }

    /// The document to write — the experiment with its saved position
    /// (Q29). A running experiment is paused first, so the file holds
    /// exactly what the canvas shows. Nil (with an alert) during a jump or
    /// search, or when the world was replaced meanwhile.
    func documentForSaving() async -> ExperimentDocument? {
        guard !strokeInProgress, !collectingSavePoint else { return nil }
        collectingSavePoint = true
        defer { collectingSavePoint = false }
        let revision = strokeRevision
        await pendingPaint?.value
        guard strokeRevision == revision else { return replacedWhileSaving() }
        guard !headlessInProgress else {
            alertMessage = String(
                localized: """
                    Save is unavailable while a jump or a search is in progress — cancel \
                    it (⌘.) or let it finish, then save.
                    """)
            return nil
        }
        await settleRebuild()
        let observed = controller
        await observed.pause()
        guard controller === observed else { return replacedWhileSaving() }
        // Pending events reach the log before the checkpoint is taken (an
        // undrained queue is not part of it).
        await drainWorld()
        guard controller === observed else { return replacedWhileSaving() }
        let point: SimulationController.SavePoint
        do {
            point = try await observed.savePoint(
                digestCellValve: Self.digestCellValve,
                checkpointByteValve: DocumentState.rawByteValve)
        } catch {
            alertMessage = String(
                localized: """
                    The experiment's state could not be read (\(String(describing: error))); \
                    nothing was written.
                    """)
            return nil
        }
        guard controller === observed else { return replacedWhileSaving() }
        var document = makeDocument()
        document.step = point.step
        document.digest = point.digest.map(ExperimentDocument.digestString)
        document.headCap = rule.canSpawn ? point.headCap : nil
        document.capAnnounced = rule.canSpawn ? point.capAnnounced : nil
        // Raw here; the writer compresses it off the main actor.
        document.state = point.checkpoint
        document.savedWith = Self.appVersion
        return document
    }

    /// Reset, a Library card or an apply landed while the save point was
    /// being taken: the world the user asked to save is gone, and ⌘S must
    /// say so rather than end silently (v3 review; the F186 lesson).
    private func replacedWhileSaving() -> ExperimentDocument? {
        alertMessage = String(
            localized: "The experiment was replaced while it was being saved; nothing was written.")
        return nil
    }

    /// The autosave restore's second half (Q29, v3 review): the embedded
    /// document's cap in force rebuilt the world; this sets whether later
    /// restarts keep it (a survey row's or an opened document's own cap) or
    /// follow Settings again (nil — a Library experiment). Call right after
    /// `load(document:)`: the rebuild has already captured its cap.
    func restoreHeadCapOverride(_ cap: Int?) {
        headCapOverride = cap.map { min(max($0, 1), 1 << 24) }
    }

    /// "0.8.0 (8)" — what a document records as its writer.
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// The rule as the title bar names it: the text when short, else the
    /// compact description (shared with the accessibility summary and the
    /// default file name).
    var ruleLabel: String {
        ruleText.count <= 32 ? ruleText : rule.compactDescription
    }

    /// Landmark chips (§9) and log-entry clicks (§6.4): headless jump in
    /// either direction, then fit the pattern as it stands at that step.
    func jumpAndFit(_ step: UInt64, replay: ReplayExpectation? = nil) {
        let origin = stepCount
        startHeadless(.jump, run: { observed in await observed.jump(toStep: step) }) { reached in
            await self.drainWorld()
            if reached, let camera = replay?.camera {
                // The restored session's own view — back where a replay
                // under follow may have carried the camera meanwhile.
                self.camera = camera
                self.renderer?.resetFollowSmoothing()
            } else {
                self.fitCurrentPattern()
            }
            // A contour computed before (or during) the jump describes the
            // wrong step; recompute at the destination (M7 review).
            if self.showTruchetContour { self.refreshContour() }
            self.explainFailedBackwardJump(reached: reached, target: step, from: origin)
            guard let replay else { return }
            if reached {
                if let expected = replay.digest {
                    await self.verifyWorld(step: step, expected: expected)
                }
            } else if self.mirror.stepCount < step {
                self.explainStoppedShortReplay(target: step)
            }
        }
    }

    /// The one owner of every headless operation — jumps, searches, big
    /// manual steps, scripted step-backs (review §1.4). Cancels the previous
    /// owner and lets it wind down before `run` touches the controller
    /// (the engine loops poll cancellation per chunk and refuse a second
    /// headless operation while one is in flight — F130), marks the intent
    /// synchronously so the controls react at once, and runs `completion`
    /// only if this owner is still the newest and the controller unchanged.
    private func startHeadless<Result: Sendable>(
        _ intent: HeadlessIntent,
        run: @escaping @MainActor (SimulationController) async -> Result,
        then completion: @escaping @MainActor (Result) async -> Void = { _ in }
    ) {
        guard !strokeInProgress, pendingPaint == nil, !collectingSavePoint else { return }
        let previous = jumpTask
        previous?.cancel()
        jumpToken += 1
        let token = jumpToken
        headlessIntent = intent
        jumpTask = Task { [weak self] in
            await previous?.value
            guard let self, self.jumpToken == token else { return }
            // A world build in flight lands first (F289): the operation
            // must act on the new world, never on the placeholder.
            await self.settleRebuild()
            guard self.jumpToken == token else { return }
            let observed = self.controller
            let result = await run(observed)
            // Superseded or cancelled: the newer owner (or the cancel) owns
            // the intent now, and this result must not be acted on.
            guard self.jumpToken == token else { return }
            self.headlessIntent = nil
            guard self.controller === observed, !Task.isCancelled else { return }
            await completion(result)
        }
    }

    /// Why a backward jump stopped short (§4.4's polite refusals).
    private func explainFailedBackwardJump(reached: Bool, target: UInt64, from: UInt64) {
        guard !reached, target < from else { return }
        if comparisonActive {
            alertMessage = String(
                localized: """
                    Backward jumps are unavailable during a comparison — the \
                    lockstep twins cannot step back. End the \
                    comparison to travel back to step \(target.formatted()).
                    """)
        } else {
            alertMessage = String(
                localized: """
                    Step \(target.formatted()) is beyond this run's undo history \
                    (a non-reversible rule keeps only a bounded ring of recent steps); the \
                    run rewound as far as the history held. Reset (⏮) and jump \
                    forward to reach an exact earlier step.
                    """)
        }
    }

    /// Fits the pattern as it currently stands: the extent of regions that
    /// actually hold ink, at tile granularity. After a backward jump the
    /// track bounding box is a high-water mark over the whole run (Q2), so
    /// fitting it would frame the rewound pattern far too small. With no
    /// ink anywhere the track is fitted instead, never closer than the
    /// default zoom — a fresh world's track is its home cell.
    func fitCurrentPattern() {
        // The inked extent is computed by the mirror in Int (the Lab's own
        // copy of this scan trapped on the last tile column — post-batch
        // review of Q25, review F132).
        let box = mirror.inkedBounds
        guard canvasViewSize.width > 4, canvasViewSize.height > 4 else {
            // No window layout yet (a §7.7 restore jump finishing before
            // the first onAppear): the fit runs when the size arrives.
            pendingFitOnCanvasSize = true
            return
        }
        if let box {
            camera.fit(box, viewSize: canvasViewSize)
            renderer?.resetFollowSmoothing()
        } else {
            fitTrack(viewSize: canvasViewSize, nothingToFitYet: true)
        }
    }

    /// Pulls until the mirror is current (bounded slices, yielding).
    private func drainWorld() async {
        await settleRebuild()
        // Wait for the observation loop's slice in flight rather than
        // pulling the same slices alongside it (F135).
        while pullInProgress { await Task.yield() }
        pullInProgress = true
        defer { pullInProgress = false }
        let observed = controller
        while true {
            let snapshot = await observed.pullSnapshot(
                since: mirror.generation, maxTiles: 2_048)
            guard controller === observed, !Task.isCancelled else { return }
            applyWorld(snapshot)
            if !snapshot.isPartial { break }
            await Task.yield()
        }
    }

    // MARK: Transport actions (§6.3)

    private func pushSpeed() {
        let speed: Double? = maxSpeed ? nil : pow(10, speedExponent)
        Task { await controller.setSpeed(stepsPerSecond: speed) }
    }

    func playPause() {
        guard canPlayPause else { return }
        let observed = controller
        let pausing = isRunning
        Task {
            if pausing {
                await observed.pause()
            } else {
                await observed.play()
            }
        }
    }

    /// Presses at or above the engine's first chunk run through the
    /// cancellable headless owner (Cancel appears, ⏩/⏪ wait — F079);
    /// smaller presses complete inside one engine chunk with no suspension
    /// point, so they stay fire-and-forget and a held button repeats
    /// without the controls flickering.
    private static let cancellableStepThreshold = SimulationController.headlessChunkStart

    /// Fire-and-forget presses outstanding on the actor. A held button
    /// coalesces instead of queueing: on an expensive rule a ×1,000 press is
    /// a bounded second of actor time, but forty of them queued by AppKit's
    /// repeat were an uncancellable minute (post-batch review). Kept out of
    /// the `can*` predicates on purpose — disabling a button mid-press would
    /// end its repeat tracking — so a press while one is outstanding is
    /// simply dropped.
    private var manualStepsInFlight = 0

    func stepForward() {
        guard canStepForward else { return }
        let n = stepMultiplier
        if n >= Self.cancellableStepThreshold {
            startHeadless(.jump, run: { observed in _ = await observed.step(n) })
        } else {
            guard manualStepsInFlight == 0 else { return }
            manualStepsInFlight += 1
            let observed = controller
            Task {
                defer { manualStepsInFlight -= 1 }
                await observed.step(n)
            }
        }
    }

    func stepBackward() {
        guard canStepBack else { return }
        let n = stepMultiplier
        if n >= Self.cancellableStepThreshold {
            startHeadless(.jump, run: { observed in _ = await observed.stepBack(n) })
        } else {
            guard manualStepsInFlight == 0 else { return }
            manualStepsInFlight += 1
            let observed = controller
            Task {
                defer { manualStepsInFlight -= 1 }
                await observed.stepBack(n)
            }
        }
    }

    /// §4.4 tooltips: why step-back is (un)available.
    var stepBackHelp: String {
        // Q16 first: in a comparison the controller reports no history,
        // which read as "the undo ring is empty" (review F125).
        if comparisonActive {
            return String(localized: "Step-back is unavailable during a comparison — end it to travel back.")
        }
        if usesAlgebraicReversal {
            return "Reversible rule: steps back algebraically, all the way to step 0."
        }
        if stepBackAvailable > 0 {
            return "Steps back through the undo ring (\(stepBackAvailable.formatted()) steps held)."
        }
        return stepCount == 0
            ? "Already at step 0."
            : "No history available: the undo ring is empty."
    }

    /// Jump to the typed step. A jump replaces a search in flight (the
    /// owner cancels it first); during a jump the button is Cancel.
    /// The Step… field's target, with grouping separators and spaces
    /// removed — ONE reading for the Jump button's enable state and the
    /// jump itself (review F128: a space-grouped number greyed the button
    /// while Return jumped).
    var parsedJumpTarget: UInt64? {
        let cleaned = jumpTargetText.replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: " ", with: "")
        return UInt64(cleaned)
    }

    func jump() {
        guard let target = parsedJumpTarget, !jumpInProgress, !strokeInProgress else { return }
        let origin = stepCount
        startHeadless(.jump, run: { observed in await observed.jump(toStep: target) }) { reached in
            self.explainFailedBackwardJump(reached: reached, target: target, from: origin)
        }
    }

    /// Stops whatever headless operation is in flight — a jump, a search, a
    /// big manual step: the engine loop exits at its next chunk boundary.
    func cancelHeadless() {
        jumpTask?.cancel()
        jumpToken += 1
        headlessIntent = nil
    }

    func cancelJump() {
        cancelHeadless()
    }

    // MARK: View actions

    /// Fits the track's bounding box — every visited cell, inked or not —
    /// filling the window with it (the View tab's "Fit track"). When there
    /// is nothing to fit yet — no ink anywhere, or no step taken, so the
    /// track is the heads' home cells — the fit zooms out as far as the
    /// track needs but never in past Settings' default zoom: fitting a
    /// fresh world's one home cell filled the window with one cell at
    /// 128 px/cell (author round, 2026-10-08). The explicit command is
    /// otherwise uncapped (capped pass of the camera change: a framing
    /// command must not be made inert by a preference).
    func fit(viewSize: CGSize) {
        fitTrack(viewSize: viewSize, nothingToFitYet: mirror.stepCount == 0 || mirror.inkedBounds == nil)
    }

    /// The track fit, capped at the default zoom when there is nothing to
    /// fit yet; with no track at all, the default zoom where the camera
    /// stands.
    private func fitTrack(viewSize: CGSize, nothingToFitYet: Bool) {
        let ceiling = nothingToFitYet ? AppSettings.defaultZoom : Camera.maxZoom
        if let bbox = mirror.stats.trackBoundingBox {
            camera.fit(bbox, viewSize: viewSize, zoomCeiling: ceiling)
        } else {
            camera.pixelsPerCell = AppSettings.defaultZoom
        }
        renderer?.resetFollowSmoothing()
    }

    /// Called after a user zoom gesture: if the zoom carried the view away
    /// from the followed head (the head is outside the follow dead zone),
    /// the user is inspecting somewhere else — release follow, exactly as a
    /// pan does. Without this, zooming in toward a distant region shrinks
    /// the viewport until the head crosses the dead-zone threshold and the
    /// follow logic snaps the camera to the head — the "track jumps out of
    /// view" the author hit while zooming with follow left on.
    func userZoomed(viewSize: CGSize) {
        guard followHead, let follow = followTarget() else { return }
        guard viewSize.width > 0, viewSize.height > 0 else { return }
        let halfW = Double(viewSize.width) / 2 / camera.pixelsPerCell
        let halfH = Double(viewSize.height) / 2 / camera.pixelsPerCell
        let delta = follow.center - camera.center
        if abs(delta.x) > halfW * 0.5 || abs(delta.y) > halfH * 0.5 {
            followHead = false
        }
    }

    /// One-shot: centre the view on the vant's start location (backlog item).
    /// Uses the centre cached at rebuild — never re-resolves a large IC.
    func centreOnStart() {
        followHead = false
        camera.center = resolvedStartCenter
    }

    /// One-shot: centre the view on the current head — or, in a multi-head
    /// world, on the centre of all live heads (§5.1's spirit).
    func centreOnHead() {
        if let follow = followTarget() {
            camera.center = follow.center
            renderer?.resetFollowSmoothing()
        }
    }

    /// The follow/centre target: the single head, or the centre and spread
    /// of every live head's bounding box (computed over at most the first
    /// 4,096 heads — spawn-heavy worlds beyond that follow the swarm's
    /// oldest cohort).
    private func followTarget() -> (center: SIMD2<Double>, span: SIMD2<Double>)? {
        let heads = mirror.heads
        guard let first = heads.first else { return nil }
        if heads.count == 1 {
            let position = SIMD2(
                Double(first.position.x) + 0.5, Double(first.position.y) + 0.5)
            return (position, SIMD2(0, 0))
        }
        var minX = first.position.x
        var maxX = first.position.x
        var minY = first.position.y
        var maxY = first.position.y
        for head in heads.prefix(4_096) {
            minX = min(minX, head.position.x)
            maxX = max(maxX, head.position.x)
            minY = min(minY, head.position.y)
            maxY = max(maxY, head.position.y)
        }
        let center = SIMD2(
            (Double(minX) + Double(maxX)) / 2 + 0.5,
            (Double(minY) + Double(maxY)) / 2 + 0.5)
        // Widened before subtracting: two heads more than 2³¹ apart trapped
        // the Int32 difference (review F131).
        return (center, SIMD2(Double(maxX) - Double(minX), Double(maxY) - Double(minY)))
    }

    // MARK: Mirror refetch (§7.8 eviction's other half)

    /// After the camera settles, re-materialise any evicted regions inside
    /// the fine-zoom window. The coarse overview never needs payloads, so
    /// zoomed-out panning skips this entirely.
    private func scheduleRefetchAfterCameraSettles() {
        guard !mirror.evictedOrigins.isEmpty else { return }
        refetchTask?.cancel()
        refetchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled else { return }
            await self.refetchVisibleEvictedTiles()
        }
    }

    private func refetchVisibleEvictedTiles() async {
        guard canvasViewSize.width > 0 else { return }
        let span =
            Double(max(canvasViewSize.width, canvasViewSize.height)) / camera.pixelsPerCell
        guard span <= 4_200 else { return }  // coarse overview handles zoom-out
        // The window in Int, clamped into the grid: a camera parked on an
        // edge cell overflowed `cx + 2400` (review F133).
        let cx = camera.center.x.rounded(), cy = camera.center.y.rounded()
        let half = 2_400.0
        let window = CellRect(
            minX: CellCoord.clampedAxis(cx - half), minY: CellCoord.clampedAxis(cy - half),
            maxX: CellCoord.clampedAxis(cx + half), maxY: CellCoord.clampedAxis(cy + half))
        guard mirror.hasEvictedTiles(in: window) else { return }

        await settleRebuild()
        let observed = controller
        let region = await observed.pullRegion(window)
        guard !Task.isCancelled, controller === observed else { return }
        mirror.reinsert(region)
        renderer?.currentStep = mirror.stepCount
        renderer?.ingest(dirtyTiles: region, heads: mirror.heads)
        canvasNeedsDisplay?()
    }
}
