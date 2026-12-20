import Charts
import SwiftUI
import TurmiteCore

/// §6.4 — the Measure tab: live stats, symbol histogram, growth charts with
/// a log-log toggle, entropy and box-dimension readouts ("estimate"
/// framing), the state digest (acceptance E's round-trip check), the
/// perturbation comparison, and the event log with user notes.
/// The sections are separate child views, so Observation scopes each body
/// to what it reads: the 10 Hz live statistics no longer rebuild the
/// growth charts, which re-evaluate only when their series change (review
/// F162), and every long series is downsampled to 160 points.
struct MeasureTab: View {
    @Bindable var session: LabSession
    @State private var comparisonSheet = false

    var body: some View {
        Form {
            LiveStatsSection(session: session)
            DetectorsSection(session: session)
            HistogramSection(session: session)
            WindowProbeSection(session: session)
            GrowthChartsSection(session: session)
            MeasuresSection(session: session)
            ComparisonSection(session: session, comparisonSheet: $comparisonSheet)
        }
        .formStyle(.grouped)
        .onAppear { session.refreshMeasuresNow() }
        .sheet(isPresented: $comparisonSheet) {
            ComparisonSheet(session: session)
        }
    }
}

private struct LiveStatsSection: View {
    let session: LabSession

    // MARK: Live stats

    var body: some View {
        Section("Live statistics") {
            LabeledContent("Step", value: session.stepCount.formatted())
            LabeledContent("Heads") {
                Text(
                    "\(session.stats.liveHeadCount.formatted()) live · \(session.stats.haltedHeadCount.formatted()) halted · \(session.stats.spawnedHeadCount.formatted()) spawned"
                )
            }
            LabeledContent(
                "Cells ever visited", value: session.stats.distinctCellsVisited.formatted())
            if let bbox = session.stats.trackBoundingBox {
                LabeledContent("Track bounding box") {
                    Text("\(bbox.width.formatted()) × \(bbox.height.formatted())")
                }
            }
            LabeledContent(
                "Non-blank cells", value: session.stats.nonBlankCellCount.formatted())
        }
    }

}

private struct DetectorsSection: View {
    @Bindable var session: LabSession

    var body: some View {
        Section("Detectors") {
            Toggle("Record detectors & growth", isOn: $session.detectorsEnabled)
                .help(
                    "Highway/cycle detection, symmetry events, and the growth series. Turning them off buys a faster Max speed."
                )
            if session.detectorsEnabled {
                LabeledContent("Highway") {
                    Text(highwayStatus)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                if let holds = session.detectorReadout?.symmetryLastHold, !holds.isEmpty {
                    LabeledContent("Symmetry last confirmed") {
                        Text(symmetrySummary(holds))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    .help(
                        "The step at which each symmetry of the track was last confirmed. Exact at every step while the track has at most 4,096 cells and while a symmetry carries on from one step to the next; on larger tracks confirmations are spaced out, so a symmetry may have begun earlier than the step shown."
                    )
                }
            }
        }
    }

    private var highwayStatus: String {
        guard let readout = session.detectorReadout else { return "off" }
        if !readout.highways.isEmpty {
            // One line per detecting head (Q19); the classic single-head
            // wording when the detection carries no head id.
            return readout.highways.map { entry in
                let prefix = entry.head.map { "head \($0): " } ?? ""
                if entry.readout.isBoundedCycle {
                    return "\(prefix)a bounded cycle, period \(entry.readout.period.formatted())"
                }
                return
                    "\(prefix)a highway, period \(entry.readout.period.formatted()), drift (\(entry.readout.drift.x), \(entry.readout.drift.y))"
            }.joined(separator: "\n")
        }
        return readout.highwayActive
            ? "watching — none detected"
            : "suspended (more than \(readout.options.highwayMaxHeads) heads)"
    }

    private func symmetrySummary(_ holds: [SymmetryKind: UInt64]) -> String {
        let names: [SymmetryKind: String] = [
            .mirrorVertical: "mirror-V", .mirrorHorizontal: "mirror-H",
            .diagonal: "diagonal", .antidiagonal: "antidiagonal", .central: "central",
        ]
        return holds.sorted { $0.value > $1.value }
            .prefix(3)
            .map { "\(names[$0.key] ?? "?") @ \($0.value.formatted())" }
            .joined(separator: ", ")
    }

}

private struct HistogramSection: View {
    let session: LabSession

    var body: some View {
        Section("Symbol histogram") {
            if session.stats.nonBlankCellCount == 0 {
                Text("All cells blank.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let counts = session.stats.nonBlankCellCounts.enumerated().filter { $0.element > 0 }
                Chart {
                    ForEach(counts, id: \.offset) { symbol, count in
                        BarMark(
                            x: .value("Symbol", symbolName(symbol)),
                            y: .value("Cells", count))
                        .foregroundStyle(paletteColor(session.palette, symbol))
                        .annotation(position: .overlay) {
                            Rectangle().stroke(Color.primary.opacity(0.65), lineWidth: 1)
                        }
                        .accessibilityValue(count.formatted())
                    }
                }
                .chartYAxis { AxisMarks(position: .trailing) }
                .frame(height: 100)
                if counts.count <= 6 {
                    Text(counts.map { "\(symbolName($0.offset))  \($0.element.formatted())" }
                        .joined(separator: "  ·  "))
                        .font(.caption.monospacedDigit())
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

}

/// One naming for symbols on every surface — the Rule tab's a…z, A…Z, #hh
/// (review F246: the histogram and probe said "#26" where the table said
/// "A").
private func symbolName(_ symbol: Int) -> String {
    RuleTableCodec.symbolText(UInt8(min(symbol, 255)))
}

private func paletteColor(_ palette: Palette, _ symbol: Int) -> Color {
    let c = palette.colors[min(symbol, 255)]
    return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
}

private struct WindowProbeSection: View {
    @Bindable var session: LabSession

    var body: some View {
        Section {
            Picker("Centre", selection: $session.probeCentre) {
                ForEach(LabSession.ProbeCentre.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            if session.probeCentre == .custom {
                HStack {
                    TextField("x", text: $session.probeCustomX)
                        .frame(width: 72)
                    TextField("y", text: $session.probeCustomY)
                        .frame(width: 72)
                    Text("cell")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .textFieldStyle(.roundedBorder)
                .font(.body.monospacedDigit())
                if !session.probeCustomFieldsValid {
                    Text("Whole numbers within ±2,147,483,647; an unreadable field counts as 0.")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
            Toggle("Show window on canvas", isOn: $session.showProbeOverlay)
                .help("Outlines the measured window on the CA view (also in the View tab).")
            Stepper(value: $session.probeRadius, in: 0...Simulator.windowCensusMaxRadius) {
                LabeledContent("Radius \(session.probeRadius)") {
                    Text("\(2 * session.probeRadius + 1) × \(2 * session.probeRadius + 1) cells")
                        .monospacedDigit()
                }
            }
            if let census = session.windowCensus {
                let expected = 1.0 / Double(max(census.counts.count, 1))
                Chart {
                    ForEach(Array(census.shares.enumerated()), id: \.offset) { symbol, share in
                        BarMark(
                            x: .value("Share", share),
                            y: .value("Window", "composition"))
                        // Every symbol in its canvas colour — blank
                        // included (author request); the plot border
                        // keeps a white blank segment visible.
                        .foregroundStyle(paletteColor(session.palette, symbol))
                    }
                    RuleMark(x: .value("Even split", expected))
                        .foregroundStyle(.secondary)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
                .chartXScale(domain: 0...1)
                .chartXAxis {
                    AxisMarks(values: [0.0, 0.25, 0.5, 0.75, 1.0]) { value in
                        AxisValueLabel {
                            if let v = value.as(Double.self) {
                                Text(v.formatted(.percent.precision(.fractionLength(0))))
                            }
                        }
                    }
                }
                .chartYAxis(.hidden)
                .chartPlotStyle { plot in
                    plot.border(Color.secondary.opacity(0.5), width: 1)
                }
                .frame(height: 44)
                ForEach(Array(census.counts.enumerated()), id: \.offset) { symbol, count in
                    LabeledContent {
                        Text(
                            "\(count.formatted()) · \(census.shares[symbol].formatted(.percent.precision(.fractionLength(1))))"
                        )
                        .monospacedDigit()
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(paletteColor(session.palette, symbol))
                                .overlay(Circle().strokeBorder(Color.secondary.opacity(0.5)))
                                .frame(width: 8, height: 8)
                            Text(symbol == 0 ? "blank (a)" : symbolName(symbol))
                        }
                    }
                }
                Text(
                    "Centre (\(census.centre.x), \(census.centre.y)); an even split is \(expected.formatted(.percent.precision(.fractionLength(1)))) per symbol (dashed). Refreshes while running."
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        } header: {
            Text("Window probe")
        } footer: {
            Text(
                "Propp's anomaly (Gale 1998 p. 94): ant 5's central 21×21 at 150 million steps held 79 blanks, 190 ones and 172 twos — \"What is the cause of this fluctuation?\" Load Ant 5, jump to its 150M chip, and watch the window as the run continues."
            )
        }
    }

}

private struct GrowthChartsSection: View {
    @Bindable var session: LabSession
    private var logLog: Bool { session.measureLogLog }

    var body: some View {
        Section {
            if session.growthSeries.count < 2 {
                Text(
                    session.detectorsEnabled
                        ? "The growth series appears once the run starts."
                        : "Enable detectors to record the growth series.")
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                let series = MeasureTab.downsampled(session.growthSeries, to: 160)
                Chart {
                    ForEach(series, id: \.step) { sample in
                        LineMark(
                            x: .value("Step", chartX(sample.step)),
                            y: .value("Cells", chartY(sample.cellsVisited)),
                            series: .value("Series", "Cells visited"))
                        .foregroundStyle(.blue)
                    }
                    ForEach(series, id: \.step) { sample in
                        LineMark(
                            x: .value("Step", chartX(sample.step)),
                            y: .value("Cells", chartY(sample.trackBoundingBoxArea)),
                            series: .value("Series", "Bbox area"))
                        .foregroundStyle(.orange)
                    }
                }
                .chartForegroundStyleScale([
                    "Cells visited": Color.blue, "Bbox area": Color.orange,
                ])
                .chartLegend(position: .bottom)
                .frame(height: 140)

                if session.isMultiHeadRun {
                    Chart(series, id: \.step) { sample in
                        LineMark(
                            x: .value("Step", chartX(sample.step)),
                            y: .value("Heads", chartY(sample.liveHeads)))
                        .foregroundStyle(.green)
                    }
                    .frame(height: 80)
                    chartCaption("Live heads vs step", color: .green)

                    // M6 (acceptance H): heads by state. A preset may group
                    // states into composite classes (Turk's SIR charts S / I /
                    // R, Fig. 15b — not eight raw states); otherwise raw states
                    // are charted up to a cap, and the series is downsampled so
                    // the chart never rebuilds thousands of marks per refresh.
                    if session.rule.stateCount > 1,
                        let latest = session.growthSeries.last, !latest.headsByState.isEmpty
                    {
                        let classes = session.headStateClasses
                        if !classes.isEmpty || session.rule.stateCount <= MeasureTab.rawStateChartCap {
                            let series = MeasureTab.headSeries(
                                session.growthSeries, classes: classes, stateCount: session.rule.stateCount)
                            Chart {
                                ForEach(series, id: \.name) { line in
                                    ForEach(line.values, id: \.step) { point in
                                        LineMark(
                                            x: .value("Step", chartX(point.step)),
                                            y: .value("Heads", chartY(point.count)),
                                            series: .value("Class", line.name))
                                        .foregroundStyle(by: .value("Class", line.name))
                                    }
                                }
                            }
                            .chartForegroundStyleScale(
                                domain: series.map(\.name),
                                range: MeasureTab.classColors(count: series.count, raw: classes.isEmpty))
                            .chartLegend(position: .bottom)
                            .frame(height: 140)
                            Text(
                                classes.isEmpty
                                    ? "Live heads by state vs step."
                                    : "Live heads by class vs step — " + classes.map {
                                        "\($0.name): state\($0.states.count == 1 ? "" : "s") \($0.states.map(String.init).joined(separator: ", "))"
                                    }.joined(separator: "; ") + "."
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        } else {
                            Text("\(session.rule.stateCount) states — too many to chart individually; presets can define state classes.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Chart(series, id: \.step) { sample in
                    LineMark(
                        x: .value("Step", chartX(sample.step)),
                        y: .value("Distance", chartY(sample.distanceFromOrigin)))
                    .foregroundStyle(.purple)
                }
                .frame(height: 80)
                chartCaption("Head distance from origin (cells) vs step", color: .purple)

                Toggle("Log–log axes", isOn: $session.measureLogLog)
            }
        } header: {
            Text("Growth")
        }
    }

    /// A per-chart legend line, directly beneath its chart (author request:
    /// the shared footer text read as detached from the charts).
    private func chartCaption(_ text: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func chartX(_ step: UInt64) -> Double {
        logLog ? Foundation.log10(Double(max(step, 1))) : Double(step)
    }

    private func chartY(_ value: Int) -> Double {
        logLog ? Foundation.log10(Double(max(value, 1))) : Double(value)
    }

    /// The distance chart's axis goes through the same toggle (review
    /// F139: it clamped for a log10 that was never applied, so the one
    /// chart labelled log–log was semi-log).
    private func chartY(_ value: Double) -> Double {
        logLog ? Foundation.log10(Swift.max(value, 1)) : value
    }
}

extension MeasureTab {
    /// Raw states are charted individually only up to this many series.
    static let rawStateChartCap = 8

    struct HeadSeries {
        var name: String
        var values: [(step: UInt64, count: Int)]
    }

    /// Per-class (or per-state) head counts over a downsampled series —
    /// at most 160 points per line: 20 series × 380 samples rebuilt on
    /// every ~700 ms refresh stalled the main thread (author report).
    static func headSeries(_ series: [GrowthSample], classes: [PresetStateClass], stateCount: Int) -> [HeadSeries] {
        let samples = downsampled(series, to: 160)
        if !classes.isEmpty {
            return classes.map { cls in
                HeadSeries(
                    name: cls.name,
                    values: samples.map { sample in
                        (sample.step, cls.states.reduce(0) { total, state in
                            let index = state - 1
                            return total + (index >= 0 && index < sample.headsByState.count ? sample.headsByState[index] : 0)
                        })
                    })
            }
        }
        return (0..<stateCount).map { index in
            HeadSeries(
                name: "state \(index + 1)",
                values: samples.map { sample in
                    (sample.step, index < sample.headsByState.count ? sample.headsByState[index] : 0)
                })
        }
    }

    static func downsampled(_ series: [GrowthSample], to limit: Int) -> [GrowthSample] {
        guard series.count > limit, limit > 1 else { return series }
        let stride = Double(series.count - 1) / Double(limit - 1)
        return (0..<limit).map { series[Int((Double($0) * stride).rounded())] }
    }

    static func downsampledHamming(_ series: [HammingSample], to limit: Int) -> [HammingSample] {
        guard series.count > limit, limit > 1 else { return series }
        let stride = Double(series.count - 1) / Double(limit - 1)
        return (0..<limit).map { series[Int((Double($0) * stride).rounded())] }
    }

    /// Composite classes follow Turk's Fig. 15b (S blue, I red, R green,
    /// then grey); raw states cycle a distinct palette.
    static func classColors(count: Int, raw: Bool) -> [Color] {
        let composite: [Color] = [.blue, .red, .green, .gray, .orange, .purple, .teal, .brown]
        let rawPalette: [Color] = [.blue, .orange, .green, .red, .purple, .brown, .pink, .teal]
        let palette = raw ? rawPalette : composite
        return (0..<count).map { palette[$0 % palette.count] }
    }

}

private struct MeasuresSection: View {
    let session: LabSession

    var body: some View {
        Section {
            if let entropy = session.entropy {
                LabeledContent("Block entropy S₁") {
                    Text(String(format: "%.4f bits/cell", entropy.cellEntropy))
                }
                LabeledContent("Block entropy S₂ₓ₂") {
                    Text(String(format: "%.4f bits/cell", entropy.patchEntropy))
                }
            }
            if let dimension = session.boxDimension {
                LabeledContent("Box dimension D") {
                    Text(String(format: "%.3f", dimension.dimension))
                }
                // Composed here, not from the engine's English `fitRange`
                // (review F065).
                Text("Fit: dyadic boxes 1–64 (\(dimension.counts.count) sizes, grid-aligned). D ≈ 1 reads as a line (a highway), D ≈ 2 as plane-filling growth (Wolfram 1983).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let digest = session.digestText {
                LabeledContent("State digest") {
                    Text(digest)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                .help(
                    "FNV-1a of step + heads + cells. Step back and forward again: an identical digest confirms an exact reversibility round-trip."
                )
            }
            if session.transportBusy {
                Text("Entropy, dimension, and digest refresh while paused.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if session.measuresTooLarge {
                Text(skippedMeasuresCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if session.entropy == nil && session.boxDimension == nil {
                Button("Compute measures") { session.refreshMeasuresNow() }
            }
        } header: {
            Text("Measures (estimates on the finite pattern)")
        }
    }

    /// Names exactly the measures the last refresh skipped at their
    /// valves (post-batch review: one combined caption said the entropy was
    /// skipped while its values were shown above it).
    private var skippedMeasuresCaption: String {
        var skipped: [String] = []
        if session.entropySkipped {
            skipped.append(
                String(localized: "the block entropies (past 65,536 regions on the plane, or a 4,194,304-cell track box on a torus)"))
        }
        if session.boxDimensionSkipped {
            skipped.append(String(localized: "the box dimension (a torus past 4,194,304 cells)"))
        }
        if session.digestSkipped {
            skipped.append(String(localized: "the state digest (past 8,388,608 non-blank cells)"))
        }
        let list = skipped.joined(separator: "; ")
        return String(
            localized: "The world is too large for the on-demand \(list) — computing it would hold the engine for seconds. Survey rows compute every measure under their own budgets.")
    }

}

private struct ComparisonSection: View {
    let session: LabSession
    @Binding var comparisonSheet: Bool
    private var logLog: Bool { session.measureLogLog }

    private func chartX(_ step: UInt64) -> Double {
        logLog ? Foundation.log10(Double(max(step, 1))) : Double(step)
    }

    private func chartY(_ value: Int) -> Double {
        logLog ? Foundation.log10(Double(max(value, 1))) : Double(value)
    }

    var body: some View {
        Section("Perturbation comparison") {
            if session.comparisonActive {
                LabeledContent("Hamming distance H") {
                    Text(session.currentHammingDistance.formatted())
                        .font(.body.monospacedDigit())
                }
                if let first = session.hammingSeries.first, first.step == 0 {
                    Text(first.distance == 0
                        ? "No initial cells changed. The worlds are identical."
                        : "Initial differences: \(first.distance.formatted())")
                        .font(.caption)
                        .foregroundStyle(first.distance == 0 ? Color.orange : Color.secondary)
                }
                if session.hammingSeries.count >= 2 {
                    Chart(MeasureTab.downsampledHamming(session.hammingSeries, to: 160), id: \.step) { sample in
                        LineMark(
                            x: .value("Step", chartX(sample.step)),
                            y: .value("H", chartY(sample.distance)))
                        .foregroundStyle(.red)
                    }
                    .frame(height: 100)
                }
                if let ended = session.comparisonEndedAtStep {
                    Text(
                        "The comparison ended at step \(ended.formatted()): a twin halted there. H and the Difference view are frozen at the last lockstep sample; the surviving world may stand up to one batch further on."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if session.twinIsDead {
                    Text("The perturbed twin has halted; the comparison is frozen.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(
                    "Both worlds run in lockstep; the canvas's Difference view highlights cells where they disagree. Step-back is unavailable during a comparison."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Button("End comparison", role: .destructive) {
                    session.endComparison()
                }
            } else {
                Button("Compare with perturbed copy…") {
                    comparisonSheet = true
                }
                .help(
                    "Duplicates the experiment, flips chosen cells in the copy's initial condition, and runs both in lockstep — the perturbation's light cone made visible (Wolfram 1983 §IV)."
                )
            }
        }
    }

}

/// The §6.4 comparison sheet: choose the copy's flipped cells, or take a
/// one-click canonical experiment (RL + one flip; the 8-head Langton colony
/// + one flip — Langton's sensitivity observation, Plates 11a/b).
private struct ComparisonSheet: View {
    @Bindable var session: LabSession
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var flips: [PlacedCell] = []
    @State private var newX = ""
    @State private var newY = ""
    @State private var newSymbol = "1"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Compare with a perturbed copy")
                .font(.headline)
            Text(
                "The experiment restarts twice in lockstep: as it is, and with these cells changed in the copy's initial condition."
            )
            .font(.callout)
            .foregroundStyle(.secondary)

            Button("One-click: flip one cell next to the start") {
                session.startDefaultComparison()
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .disabled(session.rule.symbolCount < 2)

            Button("One-click: load the 8-head Langton colony and flip one cell") {
                if let preset = appState.presets.presets.first(where: {
                    $0.id == "langton-8vant"
                }) {
                    session.load(preset)
                    session.startDefaultComparison()
                }
                dismiss()
            }
            .help(
                "Replaces the loaded experiment with the fourfold-symmetric 8-vant colony (a Library load: unapplied edits, drawn cells and the undo history go with it), then flips one cell in the copy — Langton's sensitivity observation (Plates 11a/b), quantified by the Hamming chart."
            )
            Text("The colony replaces the loaded experiment, as a Library card would.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Divider()

            if !flips.isEmpty {
                ForEach(Array(flips.enumerated()), id: \.offset) { index, flip in
                    HStack {
                        Text("(\(flip.x), \(flip.y)) → symbol \(flip.symbol)")
                            .font(.callout.monospacedDigit())
                        Spacer()
                        Button {
                            flips.remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            // The button's state and the action's guard share one reading
            // of the fields (review F140: an out-of-range symbol left the
            // button enabled and the click a silent no-op).
            let parsedSymbol = UInt8(newSymbol)
            let symbolInRange = parsedSymbol.map { Int($0) < session.rule.symbolCount } ?? false
            HStack {
                TextField("x", text: $newX).frame(width: 60)
                TextField("y", text: $newY).frame(width: 60)
                TextField("symbol", text: $newSymbol).frame(width: 60)
                Button("Add flip") {
                    guard let x = Int32(newX), let y = Int32(newY),
                        let s = parsedSymbol, Int(s) < session.rule.symbolCount
                    else { return }
                    flips.append(PlacedCell(x: x, y: y, symbol: s))
                }
                .disabled(Int32(newX) == nil || Int32(newY) == nil || !symbolInRange)
            }
            .textFieldStyle(.roundedBorder)
            .font(.callout.monospacedDigit())
            if let parsedSymbol, Int(parsedSymbol) >= session.rule.symbolCount {
                Text("The symbol must be 0…\(session.rule.symbolCount - 1) for this rule.")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Start comparison") {
                    session.startComparison(flips: flips)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(flips.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
