import SwiftUI
import TurmiteCore

/// §6.2 — the World tab: topology picker, the initial-condition builder for
/// blank / pattern text / seeded random region, and (M5) the head-list
/// editor — multi-head experiments are first-class.
struct WorldTab: View {
    @Bindable var session: LabSession

    typealias TopologyChoice = LabSession.WorldSetupDraft.TopologyChoice
    typealias ICChoice = LabSession.WorldSetupDraft.ICChoice

    /// Feedback for the last Apply attempt (transient, view-local).
    @State private var patternError: String?

    var body: some View {
        Form {
            Section("Topology") {
                Picker("Topology", selection: $session.worldDraft.topology) {
                    ForEach(TopologyChoice.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                if session.worldDraft.topology == .torus {
                    HStack {
                        TextField("Width", text: $session.worldDraft.torusWidth)
                        Text("×")
                        TextField("Height", text: $session.worldDraft.torusHeight)
                    }
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospacedDigit())
                    Text(
                        "A finite grid has finitely many configurations, so every run on a torus is eventually periodic (Poincaré recurrence)."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Section("Initial condition") {
                Picker("Initial condition", selection: $session.worldDraft.ic) {
                    ForEach(ICChoice.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)

                switch session.worldDraft.ic {
                case .blank:
                    Text("All cells blank; one head at (0,0) facing North, state 1.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .pattern:
                    TextEditor(text: $session.worldDraft.patternText)
                        .font(.caption.monospaced())
                        .frame(minHeight: 120)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
                    if let patternError {
                        Text(patternError).font(.caption).foregroundStyle(.red)
                    }
                    Text(
                        "Character-grid pattern text: 'turmite-pattern v1' header, 'anchor x y', optional 'head x y N|E|S|W state' lines, blank line, then rows ('.' or 'a' = blank)."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                case .random:
                    HStack {
                        TextField("Min", text: $session.worldDraft.regionMin)
                        Text("…")
                        TextField("Max", text: $session.worldDraft.regionMax)
                        Text("(square region)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospacedDigit())
                    TextField("Per-symbol weights (blank first)", text: $session.worldDraft.weightsText)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                    HStack {
                        TextField("Seed", text: $session.worldDraft.seedText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 120)
                            .font(.caption.monospaced())
                        Button("Re-roll seed") {
                            session.worldDraft.seedText = String(
                                UInt64.random(in: 0..<UInt64.max))
                        }
                        .controlSize(.small)
                    }
                    // Red while the seed does not parse (review F152: Apply
                    // used to read it as 1).
                    if UInt64(session.worldDraft.seedText.trimmingCharacters(in: .whitespaces)) == nil {
                        Text("Seed must be a whole number 0 … 18,446,744,073,709,551,615.")
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                }
                if !session.initialConditionIsBuilderRepresentable {
                    // An adopted pattern, a scatter, a SIR population: the
                    // builder cannot show it and must not claim Blank is
                    // loaded (review F103).
                    Text(
                        session.initialCondition.components.count > 1
                            ? "The loaded initial condition begins with a placed-cells or random-heads layer the builder cannot show, with \(session.initialCondition.components.count - 1) more layer\(session.initialCondition.components.count == 2 ? "" : "s") on top; Apply replaces them all."
                            : "The loaded initial condition is a placed-cells or random-heads layer the builder cannot show; Apply replaces it."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if session.initialCondition.components.count > 1 {
                    Text(
                        "The loaded initial condition layers \(session.initialCondition.components.count) components (patterns, regions, strokes); the builder shows the first. Apply replaces them all."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Section {
                if session.headDrafts.isEmpty {
                    Text(
                        "No explicit heads: the default head applies — (0,0) facing North, state 1 — unless the initial condition's pattern text or a random head population (the SIR presets) supplies heads. Rows here are added on top."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    // A Grid keeps the columns aligned at any inspector
                    // width; Form-embedded text fields must hide their
                    // labels or the rows wrap into a jumble.
                    Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 6) {
                        GridRow {
                            Text("x")
                            Text("y")
                            Text("dir")
                            Text("state")
                            Text("")
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        ForEach($session.headDrafts) { $draft in
                            GridRow {
                                TextField("x", text: $draft.x)
                                    .labelsHidden()
                                    .frame(width: 56)
                                TextField("y", text: $draft.y)
                                    .labelsHidden()
                                    .frame(width: 56)
                                Picker("Direction", selection: $draft.direction) {
                                    ForEach(Direction.allCases, id: \.self) {
                                        Text($0.compassLabel).tag($0)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 56)
                                TextField("state", text: $draft.state)
                                    .labelsHidden()
                                    .frame(width: 44)
                                Button {
                                    // Read the id BEFORE mutating: evaluating
                                    // `draft.id` inside removeAll's predicate
                                    // reads headDrafts through the ForEach
                                    // binding while removeAll holds exclusive
                                    // write access — Swift's exclusivity
                                    // enforcement traps (author report).
                                    let id = draft.id
                                    session.headDrafts.removeAll { $0.id == id }
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.plain)
                                .help("Remove this head")
                            }
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospacedDigit())
                }
                Button("Add head") {
                    session.headDrafts.append(
                        LabSession.HeadDraft(x: "\(session.headDrafts.count)", y: "0"))
                }
                .controlSize(.small)
                Button("Apply heads (restarts)") {
                    session.applyHeads()
                }
                .buttonStyle(.bordered)
                .help(
                    "Replaces only the head list and restarts. Every other part of the initial condition — patterns, random regions, pencil strokes — is kept."
                )
            } header: {
                Text("Heads")
            } footer: {
                Text(
                    "Multi-head runs step every head at once, resolving write conflicts with Turk's agreement rule; step-back records into the undo ring. Highways are detected per head for up to 16 heads."
                )
            }

            Section {
                Button("Apply world setup (restarts)") {
                    apply()
                }
                .buttonStyle(.borderedProminent)
                Button("Clear drawn cells (restarts)") {
                    session.clearDrawnCells()
                }
                .disabled(session.drawnStrokeComponents == 0)
                .help(
                    session.drawnStrokeComponents == 0
                        ? "No pencil strokes in the initial condition."
                        : "Removes every pencil stroke from the initial condition and restarts; any preset pattern or random region beneath is kept."
                )
            }
        }
        .formStyle(.grouped)
    }

    private func apply() {
        let draft = session.worldDraft
        let topology: Topology
        switch draft.topology {
        case .infinite:
            topology = .infinite
        case .torus:
            guard let w = Int(draft.torusWidth), let h = Int(draft.torusHeight) else {
                session.alertMessage = String(localized: "Torus dimensions must be whole numbers.")
                return
            }
            topology = .torus(width: w, height: h)
        }

        // The head rows (§6.2 M5) join the built IC; parsing lives on the
        // session (shared with "Apply heads").
        guard let heads = session.parsedHeadDrafts() else { return }

        let initial: InitialCondition
        switch draft.ic {
        case .blank:
            initial = heads.isEmpty ? .blank : InitialCondition(heads: heads)
        case .pattern:
            do {
                _ = try PatternCodec.parse(draft.patternText)
                patternError = nil
                initial = InitialCondition(
                    components: [.pattern(draft.patternText)], heads: heads)
            } catch let error as RuleParseError {
                // 1-based, like the rule editor's "Character N" (review F151).
                patternError = String(localized: "Position \(error.offset + 1): \(error.reason)")
                return
            } catch {
                patternError = String(describing: error)
                return
            }
        case .random:
            guard let lo = Int32(draft.regionMin), let hi = Int32(draft.regionMax), lo <= hi
            else {
                session.alertMessage = String(localized: "The random region needs min ≤ max.")
                return
            }
            let side = Int(hi) - Int(lo) + 1
            guard side <= 2_048 else {
                session.alertMessage = String(
                    localized: """
                        The random region spans \(side)×\(side) cells; the builder caps it \
                        at 2,048×2,048 (materialising every cell is expensive).
                        """)
                return
            }
            let weights = draft.weightsText.split(separator: ",").compactMap {
                Double($0.trimmingCharacters(in: .whitespaces))
            }
            // Finite too: Double("inf") used to resolve and then break every
            // save and autosave of the document (review F186).
            guard !weights.isEmpty, weights.allSatisfy({ $0.isFinite && $0 >= 0 }),
                weights.contains(where: { $0 > 0 }),
                weights.count <= session.rule.symbolCount
            else {
                session.alertMessage = String(
                    localized: "Weights must be finite numbers ≥ 0 with a positive sum, at most one per symbol (\(session.rule.symbolCount)).")
                return
            }
            // An unreadable seed is refused, not silently replaced by 1
            // (review F152: the saved document carried a seed the field
            // never showed).
            guard let seed = UInt64(draft.seedText.trimmingCharacters(in: .whitespaces)) else {
                session.alertMessage = String(
                    localized: "Seed must be a whole number 0 … 18,446,744,073,709,551,615.")
                return
            }
            initial = InitialCondition(
                components: [
                    .randomRegion(
                        RandomRegion(
                            rect: CellRect(minX: lo, minY: lo, maxX: hi, maxY: hi),
                            weights: weights,
                            seed: seed))
                ],
                heads: heads)
        }

        session.applyWorldSetup(topology: topology, initial: initial)
    }
}

extension Direction {
    /// Compass letter for the head editor rows.
    var compassLabel: String {
        switch self {
        case .north: "N"
        case .east: "E"
        case .south: "S"
        case .west: "W"
        }
    }
}
