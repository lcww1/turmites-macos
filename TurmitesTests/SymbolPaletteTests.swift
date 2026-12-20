import AppKit
import ImageIO
import Testing
import TurmiteCore
@testable import TurmitesLogic

@Suite @MainActor struct SymbolPaletteTests {
    let blue = SymbolColour(index: 1, red: 0, green: 114, blue: 178)

    @Test func automaticDefaultsAndHex() throws {
        for base in Palettes.all {
            var scheme = SymbolPalette(baseName: base.name)
            #expect(scheme.resolved == base)
            scheme.overrides[1] = blue
            let result = scheme.resolved
            #expect(result.colors[1] == blue.rgba)
            #expect(result.inkColor == base.colors[1])
            #expect(result.colors[2...] == base.colors[2...])
            #expect(result.background == base.background && result.trackColor == base.trackColor)
        }
        #expect(SymbolColour(index: 1, hex: " 0072b2 ") == blue)
        #expect(blue.hex == "#0072B2")
        for invalid in ["+12345", "#zzzzzz", "ab", "##abcdef", "12 345", "00112233"] {
            #expect(SymbolColour(index: 1, hex: invalid) == nil)
        }
        for i in 0..<256 {
            let value = SymbolColour(index: 0, red: UInt8(i), green: 0, blue: 255)
            #expect(SymbolColour(index: 0, rgba: value.rgba) == value)
        }
    }

    @Test func duplicateColoursRemainSelectableWithAWarning() {
        let blank = SymbolColour(index: 0, red: blue.red, green: blue.green, blue: blue.blue)
        let settings = SymbolPalette(colours: [blue, blank])
        #expect(settings.warning(symbolCount: 2) == "a and b share a colour.")
        #expect(settings.resolved.colors[1] == settings.resolved.background)
        #expect(settings.limited(to: 1).overrides == [0: blank])
    }

    @Test func previewAndUndoArePresentationOnly() async throws {
        let lab = LabSession(softwareOnly: true)
        let controller = lab.controller
        _ = await controller.step(100)
        let before = try await controller.savePoint(digestCellValve: 10000, checkpointByteValve: 1 << 20)
        let undo = UndoManager()
        undo.groupsByEvent = false
        lab.editingUndoManager = undo
        let settings = SymbolPalette(baseName: "Terminal", colours: [blue])
        lab.editingColours = true
        lab.previewColours(settings)
        #expect(lab.palette.colors[1] == blue.rgba)
        #expect(lab.makeDocument().symbolColours == nil && lab.makeDocument().palette == "Paper")
        lab.editingColours = false
        #expect(lab.palette == Palettes.paper && !undo.canUndo)
        undo.beginUndoGrouping()
        lab.commitColours(settings)
        undo.endUndoGrouping()
        #expect(lab.makeDocument().symbolColours == [blue])
        undo.undo()
        #expect(lab.palette == Palettes.paper)
        undo.redo()
        #expect(lab.symbolPalette == settings)
        let after = try await controller.savePoint(digestCellValve: 10000, checkpointByteValve: 1 << 20)
        #expect(controller === lab.controller)
        #expect(before.checkpoint != nil && before.checkpoint == after.checkpoint)
        #expect(before.step == after.step && before.digest == after.digest)
    }

    @Test func comparisonStaysInLockstepAcrossColourChanges() async throws {
        let lab = LabSession(softwareOnly: true)
        var head = Head.initial
        head.position = CellCoord(x: 8, y: -5)
        let start = InitialCondition(
            components: [.cells([PlacedCell(x: 9, y: -5, symbol: 1)])], heads: [head])
        lab.loadScripted(rule: try RuleStringCodec.parse("RLR"), name: "Offset",
            topology: .infinite, initial: start)
        await lab.settleRebuild()
        lab.startDefaultComparison()
        await lab.settleRebuild()
        let controller = lab.controller
        let steps = await controller.step(200)
        #expect(steps == 200)
        let before = await controller.pullComparison(includeDifferenceTiles: true)
        #expect(before?.hammingSeries.first?.distance == 1)
        lab.commitColours(SymbolPalette(baseName: "Turk", colours: [blue]))
        let after = await lab.controller.pullComparison(includeDifferenceTiles: true)
        #expect(lab.comparisonActive && controller === lab.controller)
        #expect(after?.inLockstep == true && after?.hammingSeries.last?.step == 200)
        #expect(after?.hammingSeries == before?.hammingSeries)
        #expect(after?.twinHeads == before?.twinHeads)
        #expect(after?.differenceTiles == before?.differenceTiles)
        let more = await lab.controller.step(1)
        #expect(more == 1)
    }

    @Test func rrllExampleSurvivesSaveAndReopenWithHistory() async throws {
        let lab = LabSession(softwareOnly: true)
        lab.loadScripted(rule: try RuleStringCodec.parse("RRLL"), name: "Four",
            topology: .infinite, initial: .blank)
        await lab.settleRebuild()
        let steps = await lab.controller.step(16_464)
        #expect(steps == 16_464)
        // The controller finishes before the UI consumes its final idle tick.
        // Exercise the same Save availability as the File menu.
        for _ in 0..<200 {
            if lab.stepCount == 16_464 && lab.canSave { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(lab.stepCount == 16_464 && lab.canSave)
        let green = try #require(SymbolColour(index: 3, hex: "#00865A"))
        lab.commitColours(SymbolPalette(colours: [green]))
        let point = await lab.documentForSaving()
        var document = try #require(point)
        let raw = try #require(document.state)
        let compressed = try #require(DocumentState.compress(raw))
        document.state = compressed
        let stored = try ExperimentDocument.decode(from: document.encoded())
        let v3 = try ExperimentDocument.decode(from: document.automaticPaletteCopy().encoded())
        #expect(v3.formatVersion == 3 && v3.symbolColours == nil)
        for doc in [v3, stored] {
            let reopened = LabSession(softwareOnly: true)
            #expect(reopened.load(document: doc))
            await reopened.settleRebuild()
            let stats = await reopened.controller.currentStats
            #expect(stats.nonBlankCellCounts[3] == 12 && stats.nonBlankCellCount == 360)
            #expect(stats.distinctCellsVisited == 540)
            #expect(reopened.palette.colors[3] == (doc.formatVersion == 3 ? Palettes.paper.colors[3] : green.rgba))
            let resaved = await reopened.documentForSaving()
            #expect(resaved?.digest == document.digest && resaved?.step == 16_464)
        }
    }

    @Test func documentResetRuleChangesAndReplacement() async throws {
        let lab = LabSession(softwareOnly: true)
        let fourth = SymbolColour(index: 3, red: 245, green: 214, blue: 42)
        lab.loadScripted(rule: try RuleStringCodec.parse("RRLL"), name: "Four",
            topology: .infinite, initial: .blank)
        await lab.settleRebuild()
        lab.commitColours(SymbolPalette(colours: [blue, fourth]))
        lab.basePaletteName = "Turk"
        lab.reset()
        await lab.settleRebuild()
        let doc = try ExperimentDocument.decode(from: lab.makeDocument().encoded())
        #expect(doc.symbolColours == [blue, fourth] && doc.palette == "Turk")
        let undo = UndoManager()
        undo.groupsByEvent = false
        lab.editingUndoManager = undo
        undo.beginUndoGrouping()
        await lab.applyRule(try RuleStringCodec.parse("RL"), mode: .restart)
        await lab.settleRebuild()
        undo.endUndoGrouping()
        #expect(lab.makeDocument().symbolColours == [blue])
        undo.undo()
        await lab.settleRebuild()
        #expect(lab.makeDocument().symbolColours == [blue, fourth])
        lab.editingUndoManager = nil  // End the manually grouped test undo session.
        lab.newExperiment()
        await lab.settleRebuild()
        #expect(lab.symbolPalette.overrides.isEmpty)
        lab.load(document: doc)
        await lab.settleRebuild()
        #expect(lab.palette.colors[3] == fourth.rgba && lab.basePaletteName == "Turk")
    }

    @Test func pngAndQuickLookRespectHighSymbolsAndBackground() async throws {
        let lab = LabSession(softwareOnly: true)
        let word = String(repeating: "R", count: 256)
        let high = SymbolColour(index: 255, red: 0, green: 114, blue: 178)
        let blank = SymbolColour(index: 0, red: 4, green: 46, blue: 107)
        let cells = [PlacedCell(x: 0, y: 0, symbol: 255), PlacedCell(x: 2, y: 0, symbol: 1)]
        lab.loadScripted(rule: try RuleStringCodec.parse(word), name: "High", topology: .infinite,
            initial: InitialCondition(components: [.cells(cells)]))
        await lab.settleRebuild()
        lab.commitColours(SymbolPalette(colours: [blank, high]))
        let png = await lab.exportImage(fullPattern: true)
        let data = try #require(png)
        // Decode into an explicit sRGB context. NSBitmapImageRep.colorAt
        // returns device colours whose conversion depends on the display.
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.colorSpace?.name == CGColorSpace.sRGB)
        let buffer = try #require(CGContext(data: nil, width: 3, height: 1, bitsPerComponent: 8,
            bytesPerRow: 12, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        buffer.draw(image, in: CGRect(x: 0, y: 0, width: 3, height: 1))
        let pixels = try #require(buffer.data).assumingMemoryBound(to: UInt8.self)
        #expect(Array(UnsafeBufferPointer(start: pixels, count: 8)) == [0, 114, 178, 255, 4, 46, 107, 255])
        var doc = lab.makeDocument()
        let saved = await lab.documentForSaving()
        doc.state = saved?.state.flatMap(DocumentState.compress)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".turmite")
        defer { try? FileManager.default.removeItem(at: url) }
        try doc.encoded().write(to: url)
        let result = try ExperimentRender.render(fileURL: url, maxSide: 128, budgetSeconds: 0.2)
        let bytes = try #require(result.image.dataProvider?.data) as Data
        #expect(Array(bytes.prefix(3)) == [0, 114, 178])
        #expect(result.background == blank.rgba)
    }

    @Test func softwareCanvasRepaintsWithinOneBasePalette() async throws {
        let lab = LabSession(softwareOnly: true)
        lab.showHeads = false
        lab.loadScripted(rule: try RuleStringCodec.parse("RL"), name: "Ink", topology: .infinite,
            initial: InitialCondition(components: [.cells([PlacedCell(x: 0, y: 0, symbol: 1)])]))
        await lab.settleRebuild()
        for _ in 0..<200 where lab.mirror.tiles.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let view = SoftwareCanvasNSView(frame: NSRect(x: 0, y: 0, width: 8, height: 8))
        view.session = lab
        let buffer = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: buffer, flipped: true)
        let bytes = try #require(buffer.data).assumingMemoryBound(to: UInt8.self)
        view.draw(view.bounds)
        let original = bytes[2]
        lab.commitColours(SymbolPalette(colours: [blue]))
        view.draw(view.bounds)
        #expect(bytes[2] == 178)
        #expect(original != bytes[2])
        lab.commitColours(SymbolPalette())
        view.draw(view.bounds)
        #expect(original == bytes[2])
    }
}
