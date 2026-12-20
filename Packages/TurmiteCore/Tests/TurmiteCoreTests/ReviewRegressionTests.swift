import Foundation
import Testing
import TurmiteCore

@Suite struct ReviewRegressionTests {
    let torus = Topology.torus(width: 4, height: 4)

    @Test func torusEditsOverrideImportedCellsInBothDirections() throws {
        let rule = try RuleStringCodec.parse("RLR")
        for (source, edit) in [(Int32(-1), Int32(3)), (3, -1)] {
            let pattern = InitialComponent.pattern("turmite-pattern v1\nanchor \(source) 0\n\nb\n")
            let random = InitialComponent.randomRegion(RandomRegion(
                rect: CellRect(cell: CellCoord(x: source, y: 0)), weights: [0, 1], seed: 5))
            for layer in [pattern, random] {
                var initial = InitialCondition(components: [layer])
                let erased = PlacedCell(x: edit, y: 0, symbol: 0)
                let twins = try TwinRun(rule: rule, initialCondition: initial, flips: [erased], topology: torus)
                #expect(twins.hammingDistance() == 1)
                initial.components.append(.cells([erased]))
                let doc = ExperimentDocument(name: "torus", rule: "RLR", initial: initial,
                    topology: torus, createdAt: Date())
                let loaded = try ExperimentDocument.decode(from: doc.encoded())
                let reset = try Simulator(rule: rule, initialCondition: loaded.initial, topology: loaded.topology)
                #expect(reset.nonBlankCellsSorted().isEmpty)
                initial.components.append(.cells([PlacedCell(x: source, y: 0, symbol: 2)]))
                let replaced = try Simulator(rule: rule, initialCondition: initial, topology: torus)
                #expect(replaced.symbol(at: CellCoord(x: edit, y: 0)) == 2)
            }
        }
    }

    @Test func headLayerAfterAnErasePreservesTheWrappedEdit() throws {
        let initial = InitialCondition(components: [
            .pattern("turmite-pattern v1\nanchor -1 0\n\nb\n"),
            .cells([PlacedCell(x: 3, y: 0, symbol: 0)]),
            .randomHeads(RandomHeads(rect: CellRect(cell: CellCoord(x: 1, y: 1)),
                density: 1, stateWeights: [1], seed: 6)),
        ])
        let resolved = try initial.resolve(symbolCount: 2, topology: torus)
        #expect(resolved.cells.isEmpty)
        #expect(resolved.heads.count == 1)
    }

    @Test func surveyPlanMatchesMaterialisedOrderAndSeeds() throws {
        let scope = SurveyScope(kind: .random(count: 21, constraints: .init(), seed: .max),
            extraInitialConditions: 4, initialConditionSeed: .max - 1)
        let plan = SurveyRunner.Plan(scope: scope)
        let items = SurveyRunner.items(for: scope)
        #expect(items == (0..<plan.count).map { plan[$0] })
        let budget = SurveyBudget(maxSteps: 32)
        let rows = items.prefix(10).compactMap { SurveyRunner.runItem($0, budget: budget) }
        #expect(plan.ordered(rows.reversed()) == rows)
    }

    @Test func invalidSurveysFailBeforeReconstruction() throws {
        let scope = SurveyScope(kind: .exhaustiveLR(minLength: 2, maxLength: 2), extraInitialConditions: 1)
        let budget = SurveyBudget(maxSteps: 10)
        let row = try #require(SurveyRunner.runItem(SurveyRunner.items(for: scope)[0], budget: budget))
        var doc = SurveyDocument(scope: scope, budget: budget, rows: [row], createdAt: Date(), expectedRows: 4)
        func rejected(_ doc: SurveyDocument) throws {
            let data = try doc.encoded()
            #expect(throws: SurveyDocumentError.self) { _ = try SurveyDocument.decode(from: data) }
        }
        #expect(try SurveyDocument.decode(from: doc.encoded()).isPartial)
        doc.rows.append(row)
        try rejected(doc)
        doc.rows = [row]
        for index in [-1, 2] {
            doc.rows[0].initialConditionIndex = index
            try rejected(doc)
            #expect(SurveyRunner.initialCondition(for: scope, ruleText: row.ruleText, index: index) == nil)
        }
        doc.rows = [row]
        doc.rows[0].ruleText = "?"
        try rejected(doc)
        doc.rows = [row]
        doc.expectedRows = 0
        try rejected(doc)
        doc.expectedRows = 4
        doc.budget.maxHeads = 0
        try rejected(doc)
    }

    @Test func imageRegionCropsAndLimitsWithoutLosingInk() async throws {
        let rule = try RuleStringCodec.parse("RL")
        let cell = CellCoord(x: 42, y: -7)
        let controller = try SimulationController(rule: rule, cells: [cell: 1])
        let oversized = await controller.imageRegion(visible: nil, pixelLimit: 1)
        #expect(oversized == nil)
        let cropped = await controller.imageRegion(visible: CellRect(cell: cell), pixelLimit: 1)
        #expect(cropped?.0 == CellRect(cell: cell))
        #expect(cropped?.1.contains(where: { $0.symbols.contains(1) }) == true)
    }
}
