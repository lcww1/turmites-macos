import SwiftUI
import TurmiteCore

/// §6.1 — the Rule tab: form display, rule-string editor (action chips,
/// symbol-count and `(…)`-prefix steppers), the N×K table editor, the
/// bidirectional Turk-notation text field, badges, ant numbers, and
/// randomise. Edits work on a draft; Apply pauses a running sim and offers
/// "Restart with new rule" / "Apply to current pattern".
/// The working copy lives on the session (`ruleDraft` etc.), not view
/// @State: inspector tab switches destroy view state, and unapplied edits
/// must survive them.
struct RuleTab: View {
    @Bindable var session: LabSession

    @State private var editingCell: EditingCell?
    @State private var showApplyDialog = false

    struct EditingCell: Identifiable, Equatable {
        var state: Int
        var symbol: Int
        var id: String { "\(state):\(symbol)" }
    }

    private var draft: RuleDraft {
        get { session.ruleDraft }
        nonmutating set { session.ruleDraft = newValue }
    }

    private var isDirty: Bool { session.ruleDraft.rule != session.rule }

    var body: some View {
        Form {
            formSection
            if draft.stringForm != nil {
                stringSection
            }
            tableSection
            textSection
            randomiseSection
            applySection
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Apply the edited rule?", isPresented: $showApplyDialog, titleVisibility: .visible
        ) {
            Button("Restart with new rule") {
                let rule = draft.rule
                Task { await session.applyRule(rule, mode: .restart) }
            }
            Button("Apply to current pattern") {
                let rule = draft.rule
                Task { await session.applyRule(rule, mode: .applyToCurrentPattern) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Restart begins a fresh run at step 0. Apply keeps the written cells and heads as the new run's initial condition."
            )
        }
    }

    // MARK: Sections

    private var formSection: some View {
        Section("Form") {
            LabeledContent("Detected form", value: formName)
            if let ant = AntNumber.of(draft.rule), let decimal = ant.decimal {
                LabeledContent("Ant number") {
                    Text("ant \(decimal) (\(ant.binary))\(ant.isMirrorTwin ? " — mirror twin" : "")")
                        .help(
                            "Propp/Gale decimal and Stewart binary name the same numeral (bit 1 = R); complementing the bits gives the mirror twin, so the number names a mirror pair."
                        )
                }
            }
            RuleBadges(rule: draft.rule) { primitive in
                    // §2.6's one-click switch: the draft takes the primitive
                    // and the normal Apply flow follows (review F237).
                    session.ruleDraftText = primitive
                    guard session.commitDraftText(), isDirty else { return }
                    if session.isRunning {
                        Task { await session.controller.pause() }
                    }
                    showApplyDialog = true
                }
        }
    }

    private var formName: String {
        switch draft.rule.form {
        case .ruleString(let s): "Rule String (\(s))"
        case .vant: "Vant"
        case .turmite: "Turmite (\(draft.rule.stateCount) states)"
        }
    }

    private var stringSection: some View {
        Section("Rule string") {
            if let (turns, transient) = draft.stringForm {
                HStack(spacing: 4) {
                    ForEach(Array(turns.enumerated()), id: \.offset) { index, turn in
                        if index == 0 && transient > 0 { bracket("(") }
                        Button(String(turn.letter)) {
                            draft.cycleLetter(at: index)
                            syncText()
                        }
                        .buttonStyle(.bordered)
                        .font(.body.monospaced().weight(.semibold))
                        .help("Tap to cycle L → R → F → B (symbol \(RuleTableCodec.symbolText(UInt8(index))))")
                        if transient > 0 && index == transient - 1 { bracket(")") }
                    }
                }
                Stepper(
                    "Symbols: \(turns.count)",
                    value: Binding(
                        get: { turns.count },
                        set: { draft.setStringSymbolCount($0); syncText() }),
                    in: 1...16)
                Stepper(
                    "Transient prefix (…): \(transient)",
                    value: Binding(
                        get: { transient },
                        set: { draft.setTransientCount($0); syncText() }),
                    in: 0...(max(0, turns.count - 1)))
            }
        }
    }

    private func bracket(_ s: String) -> some View {
        Text(s).font(.title3.monospaced()).foregroundStyle(.secondary)
    }

    private var tableSection: some View {
        Section("Table") {
            ScrollView(.horizontal) {
                Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                    GridRow {
                        Text("").gridColumnAlignment(.trailing)
                        ForEach(0..<draft.rule.symbolCount, id: \.self) { symbol in
                            Text(RuleTableCodec.symbolText(UInt8(symbol)))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(1...draft.rule.stateCount, id: \.self) { state in
                        GridRow {
                            Text("\(state)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            ForEach(0..<draft.rule.symbolCount, id: \.self) { symbol in
                                entryButton(state: state, symbol: symbol)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            HStack {
                Stepper(
                    "States: \(draft.rule.stateCount)",
                    onIncrement: { draft.addState(); syncText() },
                    onDecrement: { draft.removeState(); syncText() })
                // A rule-string draft has ONE Symbols stepper — the Rule
                // string section's, which keeps the cycle's re-entry point.
                // The table editor's '−' clamps the last symbol's write
                // (its documented contract), which a rule string reads as
                // a transient prefix, and its '+' appends entries that
                // demote the draft to a Vant (review F147).
                if draft.stringForm == nil {
                    Stepper(
                        "Symbols: \(draft.rule.symbolCount)",
                        onIncrement: { draft.addSymbol(); syncText() },
                        onDecrement: { draft.removeSymbol(); syncText() })
                }
            }
            .font(.callout)
        }
    }

    @ViewBuilder
    private func entryButton(state: Int, symbol: Int) -> some View {
        // When an edit shrinks the table (e.g. typing "ant 12" over a
        // 2-state draft), SwiftUI re-evaluates STALE ForEach children with
        // the old indices against the new rule for one update pass — guard,
        // or MachineRule.entry indexes out of range (author-hit crash).
        if state <= draft.rule.stateCount, symbol < draft.rule.symbolCount {
            let entry = draft.rule.entry(state: UInt8(state), symbol: UInt8(symbol))
            let cell = EditingCell(state: state, symbol: symbol)
            Button(RuleTableCodec.format(entry: entry)) {
                editingCell = cell
            }
            .font(.caption.monospaced())
            .buttonStyle(.bordered)
            .popover(
                isPresented: Binding(
                    get: { editingCell == cell },
                    set: { if !$0 { editingCell = nil } })
            ) {
                EntryEditor(
                    entry: entry,
                    stateCount: draft.rule.stateCount,
                    symbolCount: draft.rule.symbolCount
                ) { updated in
                    draft.setEntry(state: state, symbol: symbol, entry: updated)
                    syncText()
                }
            }
        } else {
            Color.clear.frame(width: 1, height: 1)
        }
    }

    private var textSection: some View {
        Section("Text (Turk notation, rule strings, ant numbers)") {
            TextField("Rule text", text: $session.ruleDraftText)
                .font(.body.monospaced())
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .onSubmit { session.commitDraftText() }
            if let error = session.ruleDraftError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(RuleText.format(draft.rule), forType: .string)
                }
                Button("Paste") {
                    if let pasted = NSPasteboard.general.string(forType: .string) {
                        session.ruleDraftText = pasted
                        session.commitDraftText()
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    /// Session-owned settings (review F295) and controls that say which
    /// of them the generator will honour (review F148: a {L,R} string is
    /// one state whatever the stepper says, and a reversible table has no
    /// halt entries by construction).
    private var randomiseSection: some View {
        Section {
            DisclosureGroup("Randomise", isExpanded: $session.randomiser.expanded) {
                Stepper("States: \(session.randomiser.states)", value: $session.randomiser.states, in: 1...8)
                    .disabled(session.randomiser.lettersOnly)
                Stepper("Symbols: \(session.randomiser.symbols)", value: $session.randomiser.symbols, in: 2...8)
                Toggle("{L,R} rule string only", isOn: $session.randomiser.lettersOnly)
                Toggle("Reversible only", isOn: $session.randomiser.reversibleOnly)
                Toggle("Allow halt entries", isOn: $session.randomiser.allowHalt)
                    .disabled(session.randomiser.reversibleOnly)
                if session.randomiser.lettersOnly || session.randomiser.reversibleOnly {
                    Text(
                        session.randomiser.lettersOnly
                            ? "A rule string has one state; the States setting does not apply."
                            : "A reversible table has no halt entries by construction."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                HStack {
                    TextField("Seed", text: $session.randomiser.seedText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                        .font(.caption.monospaced())
                    Button("Re-roll seed") {
                        session.randomiser.seedText = String(UInt64.random(in: 0..<UInt64.max))
                    }
                    Button("Randomise") {
                        // An unreadable seed is refused, not read as 1
                        // (review F152).
                        guard let seed = UInt64(session.randomiser.seedText.trimmingCharacters(in: .whitespaces))
                        else {
                            session.alertMessage = String(
                                localized: "Seed must be a whole number 0 … 18,446,744,073,709,551,615.")
                            return
                        }
                        let settings = session.randomiser
                        let constraints = RandomRuleConstraints(
                            stateRange: settings.states...settings.states,
                            symbolRange: settings.symbols...settings.symbols,
                            lettersOnly: settings.lettersOnly,
                            reversibleOnly: settings.reversibleOnly,
                            allowHalt: settings.allowHalt)
                        draft.randomise(constraints: constraints, seed: seed)
                        syncText()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .controlSize(.small)
                if UInt64(session.randomiser.seedText.trimmingCharacters(in: .whitespaces)) == nil {
                    Text("Seed must be a whole number 0 … 18,446,744,073,709,551,615.")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private var applySection: some View {
        Section {
            HStack {
                Button("Apply…") {
                    // Uncommitted text in the field takes precedence: what
                    // the field shows is what gets applied — or nothing, if
                    // it does not parse.
                    if session.ruleDraftText != RuleText.format(draft.rule) {
                        guard session.commitDraftText() else { return }
                    }
                    // Text that canonicalised to the applied rule ("rl",
                    // " RL") needs no restart (review F245).
                    guard isDirty else { return }
                    // §6.1: editing while running pauses first.
                    if session.isRunning {
                        Task { await session.controller.pause() }
                    }
                    showApplyDialog = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isDirty && session.ruleDraftText == RuleText.format(draft.rule))
                Button("Revert") {
                    session.resetDraft()
                }
                // Also live for unparseable text over a clean draft — the
                // one button that restores the canonical text (review F146).
                .disabled(
                    !isDirty && session.ruleDraftText == RuleText.format(draft.rule)
                        && session.ruleDraftError == nil)
                if isDirty {
                    Text("edited")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func syncText() {
        session.syncDraftText()
    }
}

/// Badge row for §2.6's properties; shared with Library cards. With
/// `onSwitchToPrimitive` the reduces-to badge is §2.6's one-click switch
/// (review F237: the Rule tab showed a static badge and the spec'd switch
/// did not exist); the Library leaves it read-only.
struct RuleBadges: View {
    let rule: MachineRule
    var onSwitchToPrimitive: ((String) -> Void)? = nil

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { badges }
            VStack(alignment: .leading, spacing: 4) { badges }
        }
    }

    @ViewBuilder private var badges: some View {
        if let trivial = rule.trivialityClass {
            badge(trivialText(trivial), color: .gray)
        }
        if rule.isProvablyUnbounded {
            badge("unbounded on plane", color: .blue)
                .help("Bunimovich–Troubetzkoy theorem for one ant on the infinite plane.")
        }
        if rule.hasEvenRunLength {
            badge("even runs", color: .purple)
                .help("Recurrent symmetry for one ant from a blank infinite plane.")
        }
        if rule.isReversible {
            badge("reversible", color: .green)
                .help("Algebraic reversal requires a single head.")
        }
        if let primitive = rule.repetitionReduction {
            if let onSwitchToPrimitive {
                Button {
                    onSwitchToPrimitive(primitive)
                } label: {
                    badge("reduces to \(primitive) — switch", color: .orange)
                }
                .buttonStyle(.plain)
                .help("Replace the draft with the primitive rule \(primitive) (colours read modulo its length) and open Apply…")
            } else {
                badge("reduces to \(primitive)", color: .orange)
            }
        }
    }

    private func trivialText(_ c: TrivialityClass) -> String {
        switch c {
        case .fourCycle: "always turns 90°"
        case .straightLine: "always forward"
        case .twoCycle: "always turns back"
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

/// Popover editor for one table entry (§6.1): action incl. H and undefined,
/// write symbol, next state, optional spawn [t s].
struct EntryEditor: View {
    @State private var action: ActionChoice
    @State private var turn: Turn
    @State private var write: Int
    @State private var next: Int
    @State private var spawnEnabled: Bool
    @State private var spawnTurn: Turn
    @State private var spawnState: Int

    let stateCount: Int
    let symbolCount: Int
    let commit: (RuleEntry) -> Void

    enum ActionChoice: String, CaseIterable, Identifiable {
        case turn = "Turn"
        case halt = "Halt (H)"
        case undefined = "Undefined (--)"
        var id: String { rawValue }
    }

    init(entry: RuleEntry, stateCount: Int, symbolCount: Int, commit: @escaping (RuleEntry) -> Void) {
        self.stateCount = stateCount
        self.symbolCount = symbolCount
        self.commit = commit
        switch entry.action {
        case .turn(let t):
            _action = State(initialValue: .turn)
            _turn = State(initialValue: t)
        case .halt:
            _action = State(initialValue: .halt)
            _turn = State(initialValue: .right)
        case .undefined:
            _action = State(initialValue: .undefined)
            _turn = State(initialValue: .right)
        }
        _write = State(initialValue: Int(entry.writeSymbol))
        _next = State(initialValue: Int(entry.nextState))
        _spawnEnabled = State(initialValue: entry.spawn != nil)
        _spawnTurn = State(initialValue: entry.spawn?.turn ?? .left)
        _spawnState = State(initialValue: Int(entry.spawn?.state ?? 1))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Action", selection: $action) {
                ForEach(ActionChoice.allCases) { Text($0.rawValue).tag($0) }
            }
            if action == .turn {
                Picker("Turn", selection: $turn) {
                    ForEach(Turn.allCases, id: \.self) { Text(String($0.letter)).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Write", selection: $write) {
                    ForEach(0..<symbolCount, id: \.self) {
                        Text(RuleTableCodec.symbolText(UInt8($0))).tag($0)
                    }
                }
                Picker("Next state", selection: $next) {
                    ForEach(1...stateCount, id: \.self) { Text("\($0)").tag($0) }
                }
                Toggle("Spawn [t s]", isOn: $spawnEnabled)
                if spawnEnabled {
                    Picker("Spawn turn", selection: $spawnTurn) {
                        ForEach(Turn.allCases, id: \.self) { Text(String($0.letter)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Spawn state", selection: $spawnState) {
                        ForEach(1...stateCount, id: \.self) { Text("\($0)").tag($0) }
                    }
                }
            }
            Button("Set") {
                commit(builtEntry)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .frame(width: 240)
    }

    private var builtEntry: RuleEntry {
        switch action {
        case .halt: .halt
        case .undefined: .undefined
        case .turn:
            .turn(
                turn,
                write: UInt8(write),
                next: UInt8(next),
                spawn: spawnEnabled
                    ? SpawnSpec(turn: spawnTurn, state: UInt8(spawnState)) : nil)
        }
    }
}
