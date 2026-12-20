import SwiftUI
import TurmiteCore

/// Batch rule-space survey (SPEC.md §9.5): scope + budget configuration, a
/// cancellable pooled run with a progress bar and live partial results, and
/// a sortable/filterable results table whose rows open in the Lab at their
/// interesting step.
struct SurveyView: View {
    @Environment(AppState.self) private var appState

    @State private var sortOrder: [KeyPathComparator<SurveyRow>] = [
        KeyPathComparator(\SurveyRow.sortAnt)
    ]
    @State private var selection: SurveyRow.ID?
    @State private var filterText = ""
    @State private var categoryFilter: ClassificationCategory = .all
    /// The filtered, sorted rows — computed once per change of rows, sort
    /// order or filter, never per body (F206/F214: a computed property
    /// filtered and sorted 100k rows two to three times per body, i.e. per
    /// arriving row and per filter keystroke).
    @State private var visibleRows: [SurveyRow] = []

    private var session: SurveySession { appState.survey }

    @State private var sorting: Task<Void, Never>?

    private func recomputeVisibleRows() {
        let previous = sorting
        previous?.cancel()
        let version = session.rowsVersion
        let rows = session.rows, filter = categoryFilter, order = sortOrder
        let needle = filterText.trimmingCharacters(in: .whitespaces).uppercased()
        sorting = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) {
                rows.filter { row in
                    !Task.isCancelled && filter.matches(row.classification)
                        && (needle.isEmpty || row.ruleText.uppercased().contains(needle)
                            || row.mirrorTwin?.uppercased().contains(needle) == true
                            || row.antNumber.map { "\($0)" == needle } == true)
                }.sorted(using: order)
            }
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            visibleRows = result
            sorting = nil
            if version != session.rowsVersion { recomputeVisibleRows() }
        }
    }

    var body: some View {
        @Bindable var session = session
        VStack(spacing: 0) {
            configurationBar
            Divider()
            statusBar
            Divider()
            resultsTable
            Divider()
            footer
        }
        .onAppear {
            session.adoptSettingsDefaults()
            recomputeVisibleRows()
        }
        .onDisappear { sorting?.cancel() }
        .onChange(of: session.rowsVersion) {
            // Coalesce arriving batches while a large table is still sorting.
            if sorting == nil || !session.isRunning || session.rows.isEmpty { recomputeVisibleRows() }
        }
        .onChange(of: sortOrder) { recomputeVisibleRows() }
        .onChange(of: filterText) { recomputeVisibleRows() }
        .onChange(of: categoryFilter) { recomputeVisibleRows() }
        .alert(
            "Survey", isPresented: .init(
                get: { session.alertMessage != nil },
                set: { if !$0 { session.alertMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(session.alertMessage ?? "")
        }
    }

    // MARK: Configuration

    private var configurationBar: some View {
        @Bindable var session = session
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                Picker("Scope", selection: $session.scopeChoice) {
                    ForEach(SurveySession.ScopeChoice.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .fixedSize()
                switch session.scopeChoice {
                case .lr, .lrfb:
                    Stepper(
                        "Lengths \(session.minLength)–\(session.maxLength)",
                        onIncrement: {
                            session.maxLength = min(
                                session.maxLength + 1, session.scopeChoice.maxLength)
                        },
                        onDecrement: {
                            session.maxLength = max(session.maxLength - 1, session.minLength)
                        })
                    Stepper(
                        "from \(session.minLength)",
                        value: $session.minLength, in: 1...session.maxLength)
                case .random:
                    Text("Count")
                    TextField(
                        "Count", value: $session.randomCount, format: .number
                    )
                    .frame(width: 70)
                    Text("Seed")
                    TextField("Seed", value: $session.randomSeed, format: .number)
                        .frame(width: 70)
                    Stepper("States ≤ \(session.randomStates)", value: $session.randomStates, in: 1...16)
                    Stepper(
                        "Symbols ≤ \(session.randomSymbols)", value: $session.randomSymbols,
                        in: 2...16)
                }
                Spacer()
            }
            if session.scopeChoice == .random {
                HStack(spacing: 16) {
                    Toggle("{L,R} only", isOn: $session.randomLettersOnly)
                    Toggle("Reversible only", isOn: $session.randomReversibleOnly)
                    Toggle("Halt", isOn: $session.randomAllowHalt)
                    Toggle("Spawn", isOn: $session.randomAllowSpawn)
                    Spacer()
                }
            }
            HStack(spacing: 12) {
                Picker("Budget", selection: $session.maxStepsExponent) {
                    ForEach(4..<9) { exponent in
                        Text("10\(Text(verbatim: superscript(exponent))) steps")
                            .tag(exponent)
                    }
                }
                .fixedSize()
                Text("Seconds per run")
                TextField(
                    "Wall clock (s)", value: $session.wallClockSeconds, format: .number
                )
                .frame(width: 68)
                Toggle("Multi-IC", isOn: $session.multiIC)
                    .help(
                        "Also run seeded random starts per rule — one rule can behave differently from different starts, so a single blank-grid run is not the whole story."
                    )
                if session.multiIC {
                    Stepper(
                        "m = \(session.extraInitialConditions)",
                        value: $session.extraInitialConditions, in: 1...16)
                    Text("IC seed")
                    TextField("IC seed", value: $session.initialConditionSeed, format: .number)
                        .frame(width: 70)
                }
                Spacer()
            }
        }
        .padding(10)
        .disabled(session.isRunning)
    }

    private func superscript(_ exponent: Int) -> String {
        let digits: [Character] = ["⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹"]
        return String("\(exponent)".compactMap { $0.wholeNumberValue.map { digits[$0] } })
    }

    // MARK: Status

    private var statusBar: some View {
        HStack(spacing: 12) {
            if session.isRunning {
                Button("Cancel") { session.cancel() }
                ProgressView(
                    value: Double(session.progressDone),
                    total: Double(max(session.progressTotal, 1))
                )
                .frame(maxWidth: 260)
                Text("\(session.progressDone) of \(session.progressTotal)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else {
                Button("Run Survey") { session.start() }
                    .keyboardShortcut(.defaultAction)
                if !session.rows.isEmpty {
                    Text(summaryLine)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let elapsed = session.lastElapsedSeconds {
                    Text(String(format: "%.1f s", elapsed))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var summaryLine: String {
        let counts = session.categoryCounts
        let parts = ClassificationCategory.allCases.compactMap { category -> String? in
            guard let count = counts[category] else { return nil }
            return "\(count) \(category.summaryWord)"
        }
        var line =
            session.expectedRows.map { $0 > session.rows.count } == true
            ? String(localized: "\(session.rows.count) of \(session.expectedRows!) results (a partial survey) — ")
            : String(localized: "\(session.rows.count) results — ")
        line += parts.joined(separator: " · ")
        if session.hasMultiICRows {
            line += String(localized: " (each observed from its initial condition)")
        }
        return line
    }

    // MARK: Results

    private var resultsTable: some View {
        Table(visibleRows, selection: $selection, sortOrder: $sortOrder) {
            identityColumns
            metricColumns
            trailingColumns
        }
        .contextMenu(forSelectionType: SurveyRow.ID.self) { ids in
            if let id = ids.first, let row = session.rows.first(where: { $0.id == id }) {
                Button("Open in Lab at step \(row.interestingStep.formatted())") {
                    session.openInLab(row, appState: appState)
                }
            }
        } primaryAction: { ids in
            if let id = ids.first, let row = session.rows.first(where: { $0.id == id }) {
                session.openInLab(row, appState: appState)
            }
        }
        .overlay {
            if session.rows.isEmpty && !session.isRunning {
                ContentUnavailableView(
                    "No results yet",
                    systemImage: "tablecells",
                    description: Text(
                        "Choose a scope and budget, then Run Survey. Rows appear as rules finish; double-click one to open it in the Lab at its interesting step."
                    ))
            }
        }
    }

    // Columns are split into builder properties: one eleven-column closure
    // both exceeds TableColumnBuilder's ten-column arity and times out the
    // type checker.
    @TableColumnBuilder<SurveyRow, KeyPathComparator<SurveyRow>>
    private var identityColumns: some TableColumnContent<SurveyRow, KeyPathComparator<SurveyRow>> {
        TableColumn("Rule", value: \.ruleText) { (row: SurveyRow) in
            Text(row.ruleText).monospaced()
        }
        .width(min: 60, ideal: 110)
        TableColumn("Ant", value: \.sortAnt) { (row: SurveyRow) in
            Text(row.antNumber.map { "\($0)" } ?? "—").monospacedDigit()
        }
        .width(min: 36, ideal: 50)
        TableColumn("IC", value: \.initialConditionIndex) { (row: SurveyRow) in
            Text(row.initialConditionIndex == 0 ? "blank" : "\(row.initialConditionIndex)")
        }
        .width(min: 34, ideal: 44)
        TableColumn("Classification", value: \.sortClassification) { (row: SurveyRow) in
            Text(row.classification.localizedLabel)
                .help(
                    "Observed from this initial condition — a classification belongs to a (rule, start) pair, and another start can behave differently."
                )
        }
        .width(min: 130, ideal: 230)
    }

    @TableColumnBuilder<SurveyRow, KeyPathComparator<SurveyRow>>
    private var metricColumns: some TableColumnContent<SurveyRow, KeyPathComparator<SurveyRow>> {
        TableColumn("Steps", value: \.stepsRun) { (row: SurveyRow) in
            Text("\(row.stepsRun.formatted())").monospacedDigit()
        }
        .width(min: 60, ideal: 90)
        TableColumn("Track", value: \.trackCells) { (row: SurveyRow) in
            Text("\(row.trackCells.formatted())").monospacedDigit()
        }
        .width(min: 60, ideal: 90)
        TableColumn("Growth", value: \.sortGrowth) { (row: SurveyRow) in
            Text(row.growthExponent.map { String(format: "%.2f", $0) } ?? "—")
                .monospacedDigit()
        }
        .width(min: 50, ideal: 60)
        TableColumn("Entropy", value: \.sortEntropy) { (row: SurveyRow) in
            Text(row.cellEntropy.map { String(format: "%.3f", $0) } ?? "—")
                .monospacedDigit()
        }
        .width(min: 50, ideal: 64)
        TableColumn("Box-D", value: \.sortBoxDimension) { (row: SurveyRow) in
            Text(row.boxDimension.map { String(format: "%.2f", $0) } ?? "—")
                .monospacedDigit()
        }
        .width(min: 44, ideal: 56)
    }

    @TableColumnBuilder<SurveyRow, KeyPathComparator<SurveyRow>>
    private var trailingColumns: some TableColumnContent<SurveyRow, KeyPathComparator<SurveyRow>> {
        TableColumn("Reduces to", value: \.sortReducesTo) { (row: SurveyRow) in
            Text(row.reducesTo ?? "—").monospaced()
        }
        .width(min: 60, ideal: 80)
        TableColumn("Outcomes (all ICs)") { (row: SurveyRow) in
            Text(session.outcomesByRule[row.ruleText] ?? "—")
                .help(
                    "The rule's outcome distribution across every surveyed initial condition (blank + seeded starts)."
                )
        }
        .width(min: 80, ideal: 170)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 12) {
            Picker("Show", selection: $categoryFilter) {
                ForEach(ClassificationCategory.allCases) { category in
                    Text(category.title).tag(category)
                }
            }
            .fixedSize()
            TextField("Filter rules…", text: $filterText)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 180)
            if visibleRows.count != session.rows.count {
                Text("\(visibleRows.count) of \(session.rows.count) shown")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            // Open is refused while a run is in progress (before any panel
            // — review F217); Save and Export stay available mid-run per
            // §9.5's "partial results usable immediately", writing a
            // scope-ordered document that says how many rows it holds of
            // the scope's total.
            Button("Open Survey…") { session.openDocument() }
                .disabled(session.isRunning)
            Button("Save Survey…") { session.saveDocument() }
            Button("Export CSV…") { session.exportCSV() }
        }
        .padding(10)
    }
}

extension SurveySession.ScopeChoice {
    /// Catalogued label; `rawValue` stays the stable id (review F222).
    var title: LocalizedStringKey {
        switch self {
        case .lr: "{L,R} exhaustive"
        case .lrfb: "{L,R,F,B} exhaustive"
        case .random: "Random sample"
        }
    }
}

extension SurveyClassification {
    /// The table's and the citation's wording, composed in the app so it is
    /// catalogued (review F065/F063: the engine's `label` — kept for the
    /// CSV's stable English — printed enum identifiers).
    var localizedLabel: String {
        switch self {
        case .halted(let step): String(localized: "halted (\(step.formatted()))")
        case .boundedCycle(let period): String(localized: "bounded cycle (\(period.formatted()))")
        case .highway(let period, let dx, let dy, _):
            String(localized: "highway (\(period.formatted()), drift (\(dx), \(dy)))")
        case .recurrentSymmetry(let kind, let events, _):
            String(localized: "recurrent symmetry (\(kind.localizedName), \(events.formatted()) events)")
        case .unresolved: String(localized: "unresolved")
        }
    }
}

extension SymmetryKind {
    var localizedName: String {
        switch self {
        case .mirrorVertical: String(localized: "mirror symmetry (vertical axis)")
        case .mirrorHorizontal: String(localized: "mirror symmetry (horizontal axis)")
        case .diagonal: String(localized: "mirror symmetry (diagonal)")
        case .antidiagonal: String(localized: "mirror symmetry (antidiagonal)")
        case .central: String(localized: "180° rotational symmetry")
        }
    }
}

// MARK: - Filtering & sorting helpers

/// Filter categories for the results table.
enum ClassificationCategory: String, CaseIterable, Identifiable {
    case all = "All"
    case halted = "Halted"
    case boundedCycle = "Bounded cycles"
    case highway = "Highways"
    case recurrentSymmetry = "Recurrent symmetry"
    case unresolved = "Unresolved"

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .all: "All"
        case .halted: "Halted"
        case .boundedCycle: "Bounded cycles"
        case .highway: "Highways"
        case .recurrentSymmetry: "Recurrent symmetry"
        case .unresolved: "Unresolved"
        }
    }

    /// The summary line's count noun.
    var summaryWord: String {
        switch self {
        case .all: String(localized: "all")
        case .halted: String(localized: "halted")
        case .boundedCycle: String(localized: "bounded cycles")
        case .highway: String(localized: "highways")
        case .recurrentSymmetry: String(localized: "recurrent symmetry")
        case .unresolved: String(localized: "unresolved")
        }
    }

    func matches(_ classification: SurveyClassification) -> Bool {
        switch (self, classification) {
        case (.all, _): true
        case (.halted, .halted): true
        case (.boundedCycle, .boundedCycle): true
        case (.highway, .highway): true
        case (.recurrentSymmetry, .recurrentSymmetry): true
        case (.unresolved, .unresolved): true
        default: false
        }
    }
}

/// Non-optional Comparable sort keys for the table's KeyPathComparators.
extension SurveyRow {
    var sortAnt: Int { antNumber ?? Int.max }
    var sortGrowth: Double { growthExponent ?? -.infinity }
    var sortEntropy: Double { cellEntropy ?? -.infinity }
    var sortBoxDimension: Double { boxDimension ?? -.infinity }
    var sortReducesTo: String { reducesTo ?? "" }
    /// Groups by outcome kind, then by the interesting magnitude within it:
    /// a cheap composite key — kind rank in the top bits, the magnitude
    /// (clamped) below — instead of a formatted String built twice per
    /// comparison (F224: 8.7 s per sort at 100k rows).
    var sortClassification: UInt64 {
        func key(_ rank: UInt64, _ magnitude: UInt64) -> UInt64 {
            rank << 60 | min(magnitude, (1 << 60) - 1)
        }
        return switch classification {
        case .halted(let step): key(1, step)
        case .boundedCycle(let period): key(2, UInt64(max(0, period)))
        case .highway(let period, _, _, _): key(3, UInt64(max(0, period)))
        case .recurrentSymmetry(_, let events, _): key(4, UInt64(max(0, events)))
        case .unresolved: key(5, 0)
        }
    }
}
