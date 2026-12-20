import Foundation
import Testing
import TurmiteCore
@testable import TurmitesLogic

/// Quick Look's render of a `.turmite` document (QUESTIONS.md Q29, v3
/// review): a saved state renders as saved — a drawn arrangement at step 0
/// included — while a blank state at step 0 and a file without a state are
/// developed toward the step cap for a legible icon.
@Suite struct QuickLookRenderTests {
    private func compressed(_ raw: Data) throws -> Data {
        try #require(DocumentState.compress(raw))
    }

    private func render(_ document: ExperimentDocument, budgetSeconds: Double = 5) throws -> ExperimentRender.Output {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ql-\(UUID().uuidString).turmite")
        defer { try? FileManager.default.removeItem(at: url) }
        try document.encoded().write(to: url)
        return try ExperimentRender.render(fileURL: url, maxSide: 64, budgetSeconds: budgetSeconds)
    }

    /// A spawning state the preview develops (an ink-less colony at step 0,
    /// installed under its writer's cap) is bounded by the population, not
    /// only by the wall clock checked between chunks (v3 fix-layer review:
    /// a doubling colony under a crafted 2³² cap reached gigabytes inside
    /// one chunk). The same bound serves a stateless spawning document.
    @Test func aSpawningStateIsDevelopedUnderAPopulationBound() throws {
        let colony = try RuleTableCodec.parse("Fb1[B1] Fa1[B1]")
        let blank = try Simulator(rule: colony, headCap: 1 << 24)
        let installed = ExperimentDocument(
            name: "colony", rule: RuleText.format(colony), step: 0,
            state: try compressed(blank.checkpointData()),
            createdAt: Date(timeIntervalSince1970: 0))
        let start = ContinuousClock.now
        let output = try render(installed, budgetSeconds: 0.25)
        #expect(start.duration(to: .now) < .seconds(5))
        // The population doubles per step from one head and reaches 2¹⁶ at
        // step 16, where the preview stops — exactly, whatever the machine
        // (second-machine round: the stop used to be "past 2¹⁶", which a
        // document clamped to that cap never reaches, so the stateless case
        // ran until the wall clock cut it and the M5 Pro fitted 23 steps
        // where the Air fitted 17).
        #expect(output.stepsRun == 16, "ran \(output.stepsRun)")
        let stateless = ExperimentDocument(
            name: "colony", rule: RuleText.format(colony), headCap: 1 << 24,
            createdAt: Date(timeIntervalSince1970: 0))
        let again = try render(stateless, budgetSeconds: 0.25)
        #expect(again.stepsRun == 16, "ran \(again.stepsRun)")
    }

    private func document(state: Simulator?, step: UInt64) throws -> ExperimentDocument {
        var blob: Data?
        if let state { blob = try compressed(state.checkpointData()) }
        return ExperimentDocument(
            name: "x", rule: "RL", step: step, state: blob, createdAt: Date(timeIntervalSince1970: 0))
    }

    @Test func aDrawnArrangementSavedAtStepZeroRendersAsSaved() throws {
        let rl = try RuleStringCodec.parse("RL")
        let drawn = try Simulator(
            rule: rl, cells: [CellCoord(x: 2, y: 3): 1, CellCoord(x: -4, y: 0): 1],
            heads: [.initial], topology: .infinite)
        #expect(try render(try document(state: drawn, step: 0)).stepsRun == 0)
    }

    @Test func northIsUpForBothSymbolsAndVisits() throws {
        let rule = try RuleStringCodec.parse("RLR")
        for north: UInt8 in [0, 2] {
            var head = Head.initial
            head.position.y = 1
            let sim = try Simulator(rule: rule,
                cells: [CellCoord(x: 0, y: 0): 1, CellCoord(x: 0, y: 1): north], heads: [head])
            let doc = ExperimentDocument(name: "north", rule: "RLR",
                state: try compressed(sim.checkpointData()), createdAt: Date())
            let image = try render(doc).image
            let bytes = try #require(image.dataProvider?.data) as Data
            #expect(bytes[0] == (north == 0 ? 204 : 201))
            #expect(bytes[image.bytesPerRow * (image.height - 1)] == 33)
        }
    }

    @Test func aSavedRunRendersAtItsStep() throws {
        let rl = try RuleStringCodec.parse("RL")
        let run = try Simulator(rule: rl)
        run.step(11_200)
        #expect(try render(try document(state: run, step: 11_200)).stepsRun == 11_200)
        let deep = try Simulator(rule: rl)
        deep.step(20_000)
        #expect(
            try render(try document(state: deep, step: 20_000)).stepsRun == 20_000,
            "a state past the cap is drawn as saved, never stepped")
    }

    /// A saved state past the extensions' install cap (release-readiness
    /// review: the install path had no budget — a 64 MB state is 58M cells
    /// walked three times) is not installed; the document is developed from
    /// its initial condition like a stateless one. A 3000² torus is ~10 MB
    /// raw against the 8 MB cap.
    @Test func aSavedStatePastTheInstallCapFallsBackToTheStart() throws {
        let rl = try RuleStringCodec.parse("RL")
        let torus = Topology.torus(width: 3_000, height: 3_000)
        let big = try Simulator(rule: rl, topology: torus)
        let raw = try big.checkpointData()
        #expect(raw.count > ExperimentRender.installByteCap)
        let document = ExperimentDocument(
            name: "x", rule: "RL", topology: torus, step: 0,
            state: try compressed(raw), createdAt: Date(timeIntervalSince1970: 0))
        #expect(try render(document).stepsRun == ExperimentRender.maxSteps, "developed from the start, not installed")
    }

    @Test func aBlankStateAndAStatelessFileAreDeveloped() throws {
        let rl = try RuleStringCodec.parse("RL")
        let blank = try Simulator(rule: rl)
        #expect(try render(try document(state: blank, step: 0)).stepsRun == ExperimentRender.maxSteps)
        #expect(try render(try document(state: nil, step: 0)).stepsRun == ExperimentRender.maxSteps)
        #expect(try render(try document(state: nil, step: 500)).stepsRun == 500)
        #expect(try render(try document(state: nil, step: 1_000_000)).stepsRun == ExperimentRender.maxSteps)
    }
}
