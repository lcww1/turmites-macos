import AppKit
import Testing
import TurmiteCore
@testable import TurmitesLogic

@Suite @MainActor struct SessionRegressionTests {
    private let view = CGSize(width: 512, height: 512)
    private let mid = CGPoint(x: 256, y: 256)

    /// Parse the shipped material with the same reader as the two windows.
    /// Exercise the setup behind each button without starting a long run.
    @Test func learnAndHelpExamplesLoadInTheLab() async throws {
        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Turmites/Resources")
        let library = try Data(contentsOf: resources.appendingPathComponent("Presets.json"))
        let presets = try JSONDecoder().decode([Preset].self, from: library)
        for (folder, prefix) in [("Learn", "ch"), ("Help", "help")] {
            for number in 1...11 {
                let file = String(format: "%@/%@%02d.md", folder, prefix, number)
                let text = try String(contentsOf: resources.appendingPathComponent(file), encoding: .utf8)
                let chapter = try LearnParser.parse(text)
                #expect(chapter.number == number, "\(file)")
                var count = 0
                for block in chapter.blocks {
                    guard case .tryIt(var action) = block else { continue }
                    count += 1
                    action.step = nil
                    action.stepBack = nil
                    action.run = false
                    let lab = LabSession(softwareOnly: true)
                    let error = lab.runLearnScript(action, presets: presets)
                    #expect(error == nil, "\(file) \(action.label) — \(error ?? "")")
                    await lab.settleRebuild()
                }
                #expect(count == text.components(separatedBy: "```try").count - 1, "\(file)")
            }
        }
    }

    @Test func comparisonUsesTheInitialNeighbourEvenWhenInked() async throws {
        let lab = LabSession(softwareOnly: true)
        for topology in [Topology.infinite, .torus(width: 1, height: 1)] {
            let rule = try RuleStringCodec.parse("RL")
            lab.loadScripted(rule: rule, name: "Neighbour", topology: topology,
                initial: InitialCondition(components: [.cells([PlacedCell(x: 1, y: 0, symbol: 1)])]))
            await lab.settleRebuild()
            _ = await lab.controller.step(30)
            lab.startDefaultComparison()
            await lab.settleRebuild()
            let comparison = await lab.controller.pullComparison(includeDifferenceTiles: true)
            #expect(comparison?.currentDistance == 1)
            #expect(comparison?.hammingSeries.first?.step == 0)
        }
    }

    @Test func checkedPencilEdgesAndSaveBoundary() async throws {
        let lab = LabSession(softwareOnly: true)
        for edge in [SIMD2(Double(Int32.max) + 1, 0), SIMD2(Double(Int32.min) - 1, 0),
                     SIMD2(0, Double(Int32.max) + 1), SIMD2(0, Double(Int32.min) - 1)] {
            lab.camera.center = edge
            #expect(!lab.pencilBegin(atViewPoint: mid, viewSize: view))
        }
        lab.camera = Camera()
        #expect(lab.pencilBegin(atViewPoint: mid, viewSize: view))
        #expect(!lab.canSave && !lab.canStepForward)
        let early = await lab.documentForSaving()
        #expect(early == nil)
        lab.camera.center.x = Double(Int32.max) + 1
        lab.pencilExtend(toViewPoint: mid, viewSize: view)
        lab.pencilEnd()
        let saved = await lab.documentForSaving()
        let doc = try #require(saved)
        let bytes = try #require(doc.state)
        let current = try Simulator.restoreCheckpoint(from: bytes)
        let replay = try Simulator(rule: lab.rule, initialCondition: doc.initial)
        #expect(current.stats.nonBlankCellCount == 1)
        #expect(current.digest() == replay.digest())
    }

    @Test func torusPencilEraseResetAndClear() async throws {
        let lab = LabSession(softwareOnly: true)
        lab.loadScripted(rule: try RuleStringCodec.parse("RL"), name: "Torus",
            topology: .torus(width: 4, height: 4),
            initial: InitialCondition(components: [.pattern("turmite-pattern v1\nanchor -1 0\n\nb\n")]))
        await lab.settleRebuild()
        for _ in 0..<100 where lab.mirror.tiles.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        lab.camera.center = SIMD2(-0.5, 0.5)
        #expect(lab.pencilBegin(atViewPoint: mid, viewSize: view))
        lab.pencilEnd()
        _ = await lab.documentForSaving()
        #expect(await lab.controller.currentStats.nonBlankCellCount == 0)
        lab.reset()
        await lab.settleRebuild()
        #expect(await lab.controller.currentStats.nonBlankCellCount == 0)
        lab.clearDrawnCells()
        await lab.settleRebuild()
        #expect(await lab.controller.currentStats.nonBlankCellCount == 1)
    }

    @Test func newExperimentClearsUnappliedDraftsAndUnknownPaletteIsStable() async {
        let lab = LabSession(softwareOnly: true)
        lab.newExperiment()
        await lab.settleRebuild()
        lab.headDrafts = [.init(x: "17")]
        lab.worldDraft.ic = .pattern
        lab.worldDraft.patternText = "draft"
        lab.noteDraft = "private draft"
        lab.basePaletteName = Palettes.terminal.name
        lab.newExperiment()
        await lab.settleRebuild()
        #expect(lab.headDrafts.isEmpty && lab.worldDraft.patternText.isEmpty && lab.noteDraft.isEmpty)
        var doc = lab.makeDocument()
        doc.palette = "missing"
        lab.load(document: doc)
        await lab.settleRebuild()
        #expect(lab.palette == Palettes.paper)
    }

    enum CheckError: Error { case noImage, missingTile }

    @Test func softwareOverviewSeparatesHistoryFromInk() async throws {
        let lab = LabSession(softwareOnly: true)
        lab.showHeads = false
        let view = SoftwareCanvasNSView(frame: NSRect(x: 0, y: 0, width: 80, height: 80))
        view.session = lab
        func raster(_ mode: CanvasViewMode) throws -> [UInt8] {
            lab.viewMode = mode
            guard
                let buf = CGContext(
                    data: nil, width: 80, height: 80, bitsPerComponent: 8, bytesPerRow: 320,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = buf.data
            else { throw CheckError.noImage }
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: buf, flipped: true)
            view.draw(view.bounds)
            return Array(
                UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 80 * 80 * 4))
        }
        for top in [Topology.infinite, Topology.torus(width: 4, height: 4)] {
            lab.loadScripted(
                rule: try RuleStringCodec.parse("R"), name: "Blank", topology: top, initial: .blank)
            await lab.settleRebuild()
            for _ in 0..<200 where lab.mirror.tiles.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            guard !lab.mirror.tiles.isEmpty else { throw CheckError.missingTile }
            lab.camera = Camera(center: SIMD2(32, 32), pixelsPerCell: 0.5)
            let symbols = try raster(.symbols)
            let track = try raster(.track)
            func changedPixels(_ bytes: [UInt8]) -> Int {
                stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0] != bytes[0] }.count
            }
            #expect(changedPixels(symbols) == 0)
            #expect(changedPixels(track) > 0)
        }
    }

    @Test func lessonOverridesAnEarlierProbe() throws {
        let lab = LabSession(softwareOnly: true)
        lab.probeCentre = .head
        lab.probeRadius = 3
        let action = try TryItDirective.parse("label: Test\nprobe: true\noriginProbeRadius: 10")
        #expect(lab.runLearnScript(action, presets: []) == nil)
        #expect(lab.probeRadius == 10 && lab.probeCentre == .origin && lab.showProbeOverlay)
    }

    @Test func partialSurveyKeepsSignedSeedsAndCSVStatus() async throws {
        let s = SurveySession()
        s.scopeChoice = .random
        s.randomCount = 3
        s.multiIC = true
        s.extraInitialConditions = 1
        s.randomSeed = -1
        s.initialConditionSeed = -2
        s.maxStepsExponent = 4
        let items = SurveyRunner.items(for: s.scope)
        let row = try #require(SurveyRunner.runItem(items[0], budget: s.budget))
        let survey = SurveyDocument(scope: s.scope, budget: s.budget, rows: [row], createdAt: Date(),
            expectedRows: items.count)
        let data = try survey.encoded()
        #expect(AppState.isSurvey(data, extension: "json"))
        let loaded = SurveySession()
        loaded.load(documentData: data)
        for _ in 0..<100 where loaded.rows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(loaded.scope == s.scope)
        #expect(SurveyRunner.items(for: loaded.scope) == items)
        #expect(loaded.csv().hasPrefix("# partial: 1 of 6 rows\n"))
    }
}
