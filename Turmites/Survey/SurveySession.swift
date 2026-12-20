import Foundation
import SwiftUI
import TurmiteCore
import UniformTypeIdentifiers

extension UTType {
    /// The exported .turmitesurvey type (declared in Info.plist alongside
    /// `.turmite`).
    static let turmiteSurvey = UTType(exportedAs: "com.liamwelsh.turmites.survey")
}

/// The Survey section's state (SPEC.md §9.5): scope and budget
/// configuration, the cancellable headless run with live partial results,
/// and the result set with its document/CSV round-trips. Owned by AppState
/// so a run continues while the user is in another section.
@MainActor @Observable
final class SurveySession {
    enum ScopeChoice: String, CaseIterable, Identifiable {
        case lr = "{L,R} exhaustive"
        case lrfb = "{L,R,F,B} exhaustive"
        case random = "Random sample"
        var id: Self { self }

        /// §9.5 scope caps: {L,R} n ≤ 8; {L,R,F,B} n ≤ 4.
        var maxLength: Int {
            switch self {
            case .lr: 8
            case .lrfb: 4
            case .random: 8
            }
        }
    }

    // MARK: Configuration

    var scopeChoice: ScopeChoice = .lr {
        didSet {
            minLength = min(minLength, scopeChoice.maxLength)
            maxLength = min(maxLength, scopeChoice.maxLength)
        }
    }
    var minLength = 1
    var maxLength = 4
    // Clamped as typed (review F223): the run clamped silently while the
    // field kept showing the typed value. Every clamp goes through
    // `clampAfterSet` — see its note on `@Observable` re-entrancy.
    var randomCount = 100 {
        didSet { clampAfterSet(\.randomCount, 1...100_000) }
    }
    var randomSeed = 1
    var randomStates = 2 {
        didSet { clampAfterSet(\.randomStates, 1...16) }
    }
    var randomSymbols = 4 {
        didSet { clampAfterSet(\.randomSymbols, 2...16) }
    }
    var randomLettersOnly = false
    var randomReversibleOnly = false
    var randomAllowHalt = false
    var randomAllowSpawn = false
    /// §9.5 multi-IC mode: m seeded random starts per rule beyond the blank
    /// grid (default m = 5 when enabled; blank single run stays the default).
    var multiIC = false
    var extraInitialConditions = 5 {
        didSet { clampAfterSet(\.extraInitialConditions, 1...16) }
    }
    var initialConditionSeed = 1
    var maxStepsExponent = AppSettings.surveyStepsExponent {
        didSet { clampAfterSet(\.maxStepsExponent, 4...8) }
    }
    var wallClockSeconds = AppSettings.surveyWallClockSeconds {
        didSet {
            if !wallClockSeconds.isFinite { wallClockSeconds = 10 }
            clampAfterSet(\.wallClockSeconds, 0.1...3_600)
        }
    }
    /// The Settings defaults the two fields last adopted, so a field the
    /// user has typed into is never clobbered by a re-read.
    private var adoptedDefaults = (AppSettings.surveyStepsExponent, AppSettings.surveyWallClockSeconds)

    /// Re-reads Settings' survey defaults while no survey has run and the
    /// fields still hold the defaults they adopted (review F247: read once
    /// at launch, the Settings window had no effect until a relaunch).
    func adoptSettingsDefaults() {
        guard !isRunning, rows.isEmpty else { return }
        let fresh = (AppSettings.surveyStepsExponent, AppSettings.surveyWallClockSeconds)
        // Only a field that is actually adopted advances its baseline: a
        // typed value keeps the baseline it diverged from, so a later
        // Settings change keeps skipping it (post-batch review).
        if maxStepsExponent == adoptedDefaults.0 {
            maxStepsExponent = fresh.0
            adoptedDefaults.0 = fresh.0
        }
        if wallClockSeconds == adoptedDefaults.1 {
            wallClockSeconds = fresh.1
            adoptedDefaults.1 = fresh.1
        }
    }

    /// Clamps a configuration field from its own `didSet`, writing back
    /// ONLY when the value is outside the range. Under `@Observable` the
    /// observer is attached to the macro's backing storage while an
    /// assignment goes through the generated setter, so a `didSet` that
    /// assigns its property unconditionally (or passes it `inout` — the
    /// write-back is unconditional too) re-enters itself forever: Batch 6's
    /// first cut did, and entering the Survey overflowed the stack on the
    /// first adopted default (author report, 2026-10-06). The guarded write
    /// converges in one extra observer call because the clamp is idempotent.
    private func clampAfterSet<T: Comparable>(
        _ field: ReferenceWritableKeyPath<SurveySession, T>, _ range: ClosedRange<T>
    ) {
        let value = self[keyPath: field]
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        if value != clamped { self[keyPath: field] = clamped }
    }

    var scope: SurveyScope {
        let low = max(1, min(minLength, scopeChoice.maxLength))
        let high = max(low, min(maxLength, scopeChoice.maxLength))
        let kind: SurveyScope.Kind =
            switch scopeChoice {
            case .lr: .exhaustiveLR(minLength: low, maxLength: high)
            case .lrfb: .exhaustiveLRFB(minLength: low, maxLength: high)
            case .random:
                .random(
                    count: max(1, min(randomCount, 100_000)),
                    constraints: RandomRuleConstraints(
                        stateRange: 1...max(1, min(randomStates, 16)),
                        symbolRange: 2...max(2, min(randomSymbols, 16)),
                        lettersOnly: randomLettersOnly,
                        reversibleOnly: randomReversibleOnly,
                        allowHalt: randomAllowHalt,
                        allowSpawn: randomAllowSpawn),
                    seed: UInt64(bitPattern: Int64(randomSeed)))
            }
        return SurveyScope(
            kind: kind,
            extraInitialConditions: multiIC ? max(1, min(extraInitialConditions, 16)) : 0,
            initialConditionSeed: UInt64(bitPattern: Int64(initialConditionSeed)))
    }

    var budget: SurveyBudget {
        SurveyBudget(
            maxSteps: UInt64(pow(10.0, Double(max(4, min(maxStepsExponent, 8))))),
            wallClockSeconds: max(0.1, min(wallClockSeconds, 3_600)))
    }

    // MARK: Run state

    private(set) var rows: [SurveyRow] = []
    /// Bumped whenever `rows` changes — the table's cache key (F206: the
    /// view re-filtered and re-sorted every row two to three times per body).
    private(set) var rowsVersion = 0
    private(set) var isRunning = false
    private(set) var progressDone = 0
    private(set) var progressTotal = 0
    private(set) var lastElapsedSeconds: Double?
    /// The scope/budget the current rows came from (run or loaded document);
    /// what Save writes, and what row → Lab uses to rebuild ICs.
    private(set) var resultScope: SurveyScope?
    private(set) var resultBudget: SurveyBudget?
    var alertMessage: String?
    /// §9.5 multi-IC mode: the outcome distribution per rule ("3 highway ·
    /// 2 unresolved"), maintained incrementally as rows arrive (F214: the
    /// view rebuilt the whole histogram per visible cell). Empty until a
    /// seeded-start row exists.
    private(set) var outcomesByRule: [String: String] = [:]
    /// Rows per outcome category, for the status line.
    private(set) var categoryCounts: [ClassificationCategory: Int] = [:]
    private(set) var hasMultiICRows = false
    private var outcomeCounts: [String: [String: Int]] = [:]

    private var runTask: Task<Void, Never>?
    private var activePlan: SurveyRunner.Plan?
    var noteRecent: ((URL) -> Void)?
    /// Guards late progress callbacks from a finished or superseded run.
    private var runGeneration = 0
    /// Rows delivered by the pool and not yet published: the table is
    /// rebuilt at most ~10 times a second, not once per completed item.
    private var pendingRows: [SurveyRow] = []
    private var pendingDone = 0
    private var pendingTotal = 0
    private var flushScheduled = false

    func start() {
        guard !isRunning else { return }
        let scope = scope
        let budget = budget
        rows = []
        rowsVersion += 1
        resetOutcomes()
        pendingRows = []
        flushScheduled = false
        pendingDone = 0
        progressDone = 0
        progressTotal = 0
        isRunning = true
        resultScope = scope
        resultBudget = budget
        expectedRows = nil
        lastElapsedSeconds = nil
        runGeneration += 1
        let generation = runGeneration
        let started = ContinuousClock.now

        let onRow: @Sendable (SurveyRow, Int, Int) -> Void = { [weak self] row, done, total in
            Task { @MainActor in
                self?.recordProgress(row: row, done: done, total: total, generation: generation)
            }
        }
        runTask = Task { [weak self] in
            // The work list is enumerated once, off the main actor (F060: a
            // saturated random scope cost seconds of enumeration on it) and
            // handed to the runner, which no longer enumerates again.
            let preparation = Task.detached { SurveyRunner.Plan(scope: scope) }
            let plan = await withTaskCancellationHandler {
                await preparation.value
            } onCancel: {
                preparation.cancel()
            }
            guard let self, self.runGeneration == generation else { return }
            guard !Task.isCancelled, plan.count > 0 else {
                if !Task.isCancelled {
                    self.alertMessage = String(localized: "The scope is empty — nothing to survey.")
                }
                self.isRunning = false
                return
            }
            self.activePlan = plan
            self.progressTotal = plan.count
            let ordered = await SurveyRunner.run(
                scope: scope, budget: budget, plan: plan, onRow: onRow)
            let elapsed = ContinuousClock.now - started
            self.finish(ordered: ordered, elapsed: elapsed, generation: generation)
        }
    }

    private func recordProgress(row: SurveyRow, done: Int, total: Int, generation: Int) {
        guard runGeneration == generation, isRunning else { return }
        pendingRows.append(row)
        pendingDone = max(pendingDone, done)
        pendingTotal = total
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            self?.flushPending(generation: generation)
        }
    }

    private func flushPending(generation: Int) {
        flushScheduled = false
        guard runGeneration == generation, isRunning, !pendingRows.isEmpty else { return }
        for row in pendingRows { noteOutcome(row) }
        rows.append(contentsOf: pendingRows)
        pendingRows.removeAll(keepingCapacity: true)
        progressDone = pendingDone
        progressTotal = pendingTotal
        rowsVersion += 1
    }

    private func finish(ordered: [SurveyRow], elapsed: Duration, generation: Int) {
        guard runGeneration == generation else { return }
        // Stable scope order (partial after a cancel — §9.5: partial
        // results usable immediately).
        pendingRows = []
        activePlan = nil
        rows = ordered
        rebuildOutcomes()
        rowsVersion += 1
        progressDone = ordered.count
        expectedRows = progressTotal
        isRunning = false
        lastElapsedSeconds =
            Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) * 1e-18
    }

    // MARK: Outcome histograms

    /// One-word outcome name for histograms and summaries.
    static func outcomeWord(_ classification: SurveyClassification) -> String {
        switch classification {
        case .halted: "halted"
        case .boundedCycle: "cycle"
        case .highway: "highway"
        case .recurrentSymmetry: "symmetry"
        case .unresolved: "unresolved"
        }
    }

    private func resetOutcomes() {
        outcomesByRule = [:]
        outcomeCounts = [:]
        categoryCounts = [:]
        hasMultiICRows = false
    }

    private func rebuildOutcomes() {
        resetOutcomes()
        for row in rows { noteOutcome(row) }
    }

    private func noteOutcome(_ row: SurveyRow) {
        for category in ClassificationCategory.allCases
        where category != .all && category.matches(row.classification) {
            categoryCounts[category, default: 0] += 1
        }
        outcomeCounts[row.ruleText, default: [:]][Self.outcomeWord(row.classification), default: 0] += 1
        if row.initialConditionIndex > 0, !hasMultiICRows {
            hasMultiICRows = true
            for rule in outcomeCounts.keys { outcomesByRule[rule] = Self.format(outcomeCounts[rule] ?? [:]) }
        } else if hasMultiICRows {
            outcomesByRule[row.ruleText] = Self.format(outcomeCounts[row.ruleText] ?? [:])
        }
    }

    private static func format(_ kinds: [String: Int]) -> String {
        kinds.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .map { "\($0.value) \($0.key)" }
            .joined(separator: " · ")
    }

    func cancel() {
        runTask?.cancel()
    }

    // MARK: Row → Lab

    /// §9.5: row click opens the rule in the Lab at its interesting step.
    /// The row's seeded start is rebuilt on demand from the result scope
    /// (F060: a loaded document no longer re-enumerates its whole scope).
    func openInLab(_ row: SurveyRow, appState: AppState) {
        guard let scope = resultScope,
            let initial = SurveyRunner.initialCondition(
                for: scope, ruleText: row.ruleText, index: row.initialConditionIndex)
        else {
            alertMessage = String(localized: "This row’s starting condition could not be reconstructed.")
            return
        }
        let cap = resultBudget?.maxHeads
        let preset = Preset(
            id: "survey-\(row.id)",
            name: row.initialConditionIndex == 0
                ? row.ruleText : "\(row.ruleText) (IC \(row.initialConditionIndex))",
            rule: row.ruleText,
            blurb: "",
            citation: String(
                localized: "Survey result — \(row.classification.localizedLabel), observed from this initial condition under a head cap of \((cap ?? 1 << 16).formatted())"),
            conventionNote: nil,
            landmarks: [],
            thumbnailStep: 0,
            topology: nil,
            stateClasses: nil,
            initial: initial,
            // The row was classified under the survey's cap: replay under
            // the same one (review F207).
            headCap: cap)
        appState.lab.load(preset, jumpTo: row.interestingStep > 0 ? row.interestingStep : nil)
        appState.selectedSection = .lab
    }

    // MARK: Documents & CSV (§9.5: savable, reproducible, exportable)

    /// Saving mid-run is §9.5's "partial results usable immediately": the
    /// rows are sorted into scope order and the document records the
    /// scope's full count, so a reader can tell 40 rows of 255 from a
    /// finished survey (review F217).
    func saveDocument() {
        guard let resultScope, let resultBudget, !rows.isEmpty else {
            alertMessage = String(localized: "Run a survey first — there are no results to save.")
            return
        }
        let snapshot = rows, plan = activePlan
        let expected = expectedRows ?? max(progressTotal, snapshot.count)
        // The panel comes first and the encode runs off the main actor
        // (review F226: 100k rows encoded for 0.6 s before the panel could
        // appear, even for a cancelled save).
        Task {
            if let failure = await ExportPanels.save(
                type: .turmiteSurvey, suggestedName: "Survey.turmitesurvey",
                saved: noteRecent,
                produce: {
                    try SurveyDocument(scope: resultScope, budget: resultBudget,
                        rows: plan?.ordered(snapshot) ?? snapshot, createdAt: Date(),
                        expectedRows: expected).encoded()
                })
            {
                alertMessage = String(localized: "The survey could not be saved: \(String(describing: failure))")
            }
        }
    }

    func openDocument() {
        // The refusal precedes the panel (review F217: it used to appear
        // only after the user had picked a file).
        guard !isRunning else {
            alertMessage = String(localized: "Cancel the running survey before opening a saved one.")
            return
        }
        do {
            guard let picked = try ExportPanels.open(types: [.turmiteSurvey, .json]) else { return }
            load(documentData: picked.data, url: picked.url)
        } catch {
            alertMessage = String(localized: "The survey could not be read: \(String(describing: error))")
        }
    }

    /// How many rows the opened or saved document's scope holds in total,
    /// when it said (F217).
    private(set) var expectedRows: Int?

    func load(documentData data: Data, url: URL? = nil) {
        guard !isRunning else {
            alertMessage = String(localized: "Cancel the running survey before opening a saved one.")
            return
        }
        // Decoded off the main actor (review F226: a 100k-row document
        // decoded for half a second on a button click).
        let generation = runGeneration + 1
        runGeneration = generation
        Task { [weak self] in
            let decoded = await Task.detached { Result { try SurveyDocument.decode(from: data) } }.value
            guard let self, self.runGeneration == generation, !self.isRunning else { return }
            switch decoded {
            case .success(let document):
                self.pendingRows = []
                self.rows = document.rows
                self.rebuildOutcomes()
                self.rowsVersion += 1
                self.resultScope = document.scope
                self.resultBudget = document.budget
                self.expectedRows = document.expectedRows
                self.progressDone = document.rows.count
                self.progressTotal = document.expectedRows ?? document.rows.count
                self.lastElapsedSeconds = nil
                self.adoptConfiguration(scope: document.scope, budget: document.budget)
                if let url { self.noteRecent?(url) }
                // Reproducibility (seeds included): a row's exact initial
                // condition is rebuilt from the scope when the row is opened.
            case .failure(let error):
                self.alertMessage = String(localized: "Not a readable survey document: \(String(describing: error))")
            }
        }
    }

    /// Reflects an opened document's scope and budget into the
    /// configuration bar, so the bar describes the rows on screen and
    /// "Run Survey" reproduces them (review F210).
    private func adoptConfiguration(scope: SurveyScope, budget: SurveyBudget) {
        switch scope.kind {
        case .exhaustiveLR(let lo, let hi):
            scopeChoice = .lr
            maxLength = hi
            minLength = lo
        case .exhaustiveLRFB(let lo, let hi):
            scopeChoice = .lrfb
            maxLength = hi
            minLength = lo
        case .random(let count, let constraints, let seed):
            scopeChoice = .random
            randomCount = count
            randomSeed = Int(Int64(bitPattern: seed))
            randomStates = constraints.stateRange.upperBound
            randomSymbols = constraints.symbolRange.upperBound
            randomLettersOnly = constraints.lettersOnly
            randomReversibleOnly = constraints.reversibleOnly
            randomAllowHalt = constraints.allowHalt
            randomAllowSpawn = constraints.allowSpawn
        }
        multiIC = scope.extraInitialConditions > 0
        if scope.extraInitialConditions > 0 { extraInitialConditions = scope.extraInitialConditions }
        initialConditionSeed = Int(Int64(bitPattern: scope.initialConditionSeed))
        maxStepsExponent = Int(log10(Double(max(budget.maxSteps, 1))).rounded())
        wallClockSeconds = budget.wallClockSeconds
        if self.scope != scope || self.budget != budget {
            alertMessage = String(localized: "The saved results and starts are intact. Some settings exceed the controls’ range. A new run will use the displayed settings and the standard head cap.")
        }
    }

    func exportCSV() {
        guard !rows.isEmpty else {
            alertMessage = String(localized: "Run a survey first — there are no results to export.")
            return
        }
        let snapshot = rows, plan = activePlan
        let partialNote = partialHeader
        Task {
            if let failure = await ExportPanels.save(
                type: .commaSeparatedText, suggestedName: "Survey.csv",
                produce: { Data(Self.csv(rows: plan?.ordered(snapshot) ?? snapshot, header: partialNote).utf8) })
            {
                alertMessage = String(localized: "The CSV could not be saved: \(String(describing: failure))")
            }
        }
    }

    private var partialHeader: String? {
        let total = expectedRows ?? progressTotal
        return total > rows.count ? "# partial: \(rows.count) of \(total) rows" : nil
    }

    func csv() -> String { Self.csv(rows: activePlan?.ordered(rows) ?? rows, header: partialHeader) }

    nonisolated private static func csvField(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    nonisolated static func csv(rows: [SurveyRow], header: String?) -> String {
        var lines = [
            "rule,ant,mirrorTwin,reducesTo,ic,classification,period,driftX,driftY,eventStep,events,stepsRun,trackCells,growthExponent,cellEntropy,boxDimension,interestingStep"
        ]
        if let header { lines.insert(header, at: 0) }
        for row in rows {
            var period = "", driftX = "", driftY = "", eventStep = "", events = ""
            switch row.classification {
            case .halted(let step):
                eventStep = "\(step)"
            case .boundedCycle(let p):
                period = "\(p)"
            case .highway(let p, let dx, let dy, let onset):
                period = "\(p)"
                driftX = "\(dx)"
                driftY = "\(dy)"
                eventStep = "\(onset)"
            case .recurrentSymmetry(_, let count, let lastStep):
                events = "\(count)"
                eventStep = "\(lastStep)"
            case .unresolved:
                break
            }
            func number(_ value: Double?) -> String {
                value.map { String(format: "%.4f", $0) } ?? ""
            }
            lines.append(
                [
                    row.ruleText, row.antNumber.map(String.init) ?? "",
                    row.mirrorTwin ?? "", row.reducesTo ?? "",
                    "\(row.initialConditionIndex)",
                    row.classification.label,
                    period, driftX, driftY, eventStep, events,
                    "\(row.stepsRun)", "\(row.trackCells)",
                    number(row.growthExponent), number(row.cellEntropy),
                    number(row.boxDimension), "\(row.interestingStep)",
                ].map(csvField).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
