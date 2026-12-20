import CoreGraphics
import Testing
import TurmiteCore
@testable import TurmitesLogic

/// Pure rendering state (fix phase Batch 5): the palettes feed a fixed-size
/// GPU buffer, and the camera's zoom anchor and fit are plain arithmetic.
@Suite struct RenderingLogicTests {
    /// The renderer copies exactly 256 colours per palette into its buffer.
    @Test func everyPaletteHas256Colours() {
        #expect(!Palettes.all.isEmpty)
        for palette in Palettes.all {
            #expect(palette.colors.count == 256, "\(palette.name)")
        }
        #expect(Set(Palettes.all.map(\.name)).count == Palettes.all.count, "palette names are unique")
        #expect(Palettes.all.contains { $0.name == Palettes.paper.name })
    }

    /// Zooming at an anchor keeps the world point under the anchor fixed.
    @Test func zoomKeepsTheAnchorFixed() {
        var camera = Camera()
        camera.center = SIMD2(1_000.25, -40.5)
        let size = CGSize(width: 800, height: 600)
        let anchor = CGPoint(x: 123, y: 456)
        let before = camera.worldPoint(atViewPoint: anchor, viewSize: size)
        camera.zoom(by: 2.5, anchor: anchor, viewSize: size)
        let after = camera.worldPoint(atViewPoint: anchor, viewSize: size)
        #expect(abs(before.x - after.x) < 1e-9 && abs(before.y - after.y) < 1e-9)
        camera.zoom(by: 1e9, anchor: anchor, viewSize: size)
        #expect(camera.pixelsPerCell == Camera.maxZoom)
        camera.zoom(by: 1e-12, anchor: nil, viewSize: size)
        #expect(camera.pixelsPerCell == Camera.minZoom)
    }

    /// A fit frames the box inside the view with its margin, centred.
    @Test func fitFramesTheBox() {
        var camera = Camera()
        let size = CGSize(width: 800, height: 600)
        let box = CellRect(minX: -10, minY: 20, maxX: 29, maxY: 39)  // 40 × 20
        camera.fit(box, viewSize: size)
        #expect(abs(camera.center.x - 10) < 1e-9 && abs(camera.center.y - 30) < 1e-9)
        let topLeft = camera.viewPoint(ofWorldPoint: SIMD2(-10, 40), viewSize: size)
        let bottomRight = camera.viewPoint(ofWorldPoint: SIMD2(30, 20), viewSize: size)
        #expect(topLeft.x >= 0 && topLeft.y >= 0)
        #expect(bottomRight.x <= 800 && bottomRight.y <= 600)
        #expect(abs((bottomRight.x - topLeft.x) - 800 * 0.85) < 1e-6)
        // Panning by a view delta moves the centre by the same cells.
        let ppc = camera.pixelsPerCell
        camera.pan(byViewDelta: CGSize(width: ppc * 3, height: -ppc * 2))
        #expect(abs(camera.center.x - (10 - 3)) < 1e-9 && abs(camera.center.y - (30 - 2)) < 1e-9)
    }

    /// A fit of one cell is the range's maximum — the degenerate case a
    /// fresh world's home-cell track presents (author round, 2026-10-08:
    /// a restored step-0 state was framed this way, 128 px/cell).
    @Test func fittingOneCellIsTheMaxZoom() {
        var camera = Camera()
        camera.fit(CellRect(cell: CellCoord(x: 3, y: -4)), viewSize: CGSize(width: 800, height: 600))
        #expect(camera.pixelsPerCell == Camera.maxZoom)
        #expect(abs(camera.center.x - 3.5) < 1e-9 && abs(camera.center.y - (-3.5)) < 1e-9)
    }

    /// A zoom ceiling caps how far a fit zooms IN without stopping it zooming
    /// out: the one-cell track lands on the ceiling, a large track still
    /// fits; a ceiling outside the range or not a number reads as the
    /// nearest end. The camera's built-in default is 16 px/cell.
    @Test func aZoomCeilingCapsAFitWithoutPreventingZoomOut() {
        let size = CGSize(width: 800, height: 600)
        let cell = CellRect(cell: CellCoord(x: 0, y: 0))
        var camera = Camera()
        camera.fit(cell, viewSize: size, zoomCeiling: 16)
        #expect(camera.pixelsPerCell == 16)
        #expect(abs(camera.center.x - 0.5) < 1e-9 && abs(camera.center.y - 0.5) < 1e-9)
        camera.fit(CellRect(minX: 0, minY: 0, maxX: 9_999, maxY: 9_999), viewSize: size, zoomCeiling: 16)
        #expect(abs(camera.pixelsPerCell - 600 * 0.85 / 10_000) < 1e-12)
        camera.fit(cell, viewSize: size, zoomCeiling: 1e9)
        #expect(camera.pixelsPerCell == Camera.maxZoom)
        camera.fit(cell, viewSize: size, zoomCeiling: 0)
        #expect(camera.pixelsPerCell == Camera.minZoom)
        camera.fit(cell, viewSize: size, zoomCeiling: .nan)
        #expect(camera.pixelsPerCell == Camera.maxZoom)
        camera.fit(cell, viewSize: size, zoomCeiling: -.infinity)
        #expect(camera.pixelsPerCell == Camera.maxZoom)
        #expect(Camera().pixelsPerCell == Camera.defaultZoom && Camera.defaultZoom == 16)
    }
}
