import CoreGraphics
import TurmiteCore

/// The canvas camera: world position (in cell units; the centre of cell
/// (0,0) is world (0.5, 0.5)) and zoom. World +y is North and renders
/// upward on screen (§2.5's rendering rule: flip the texture coordinate,
/// not the maths).
struct Camera: Equatable {
    var center = SIMD2<Double>(0.5, 0.5)
    var pixelsPerCell: Double = Self.defaultZoom

    /// The zoom a fresh camera starts at, and the closest a fit of nothing
    /// comes (a fresh world's track is its home cell; fitting that filled
    /// the window with one cell at the range's maximum — author round,
    /// 2026-10-08). Settings may override it (`AppSettings.defaultZoom`).
    static let defaultZoom = 16.0

    /// Zoom range: far enough out that multi-million-step highways fit on
    /// screen (the renderer switches to its coarse overview level when the
    /// visible span outgrows the fine texture window).
    static let minZoom = 1.0 / 1024
    static let maxZoom = 128.0

    /// Pans by a screen-point delta (AppKit view points, +y down).
    mutating func pan(byViewDelta delta: CGSize) {
        center.x -= Double(delta.width) / pixelsPerCell
        center.y += Double(delta.height) / pixelsPerCell
    }

    /// Zooms by `factor`, keeping the world point under `anchor` (view
    /// points, origin top-left) fixed on screen.
    mutating func zoom(by factor: Double, anchor: CGPoint?, viewSize: CGSize) {
        let clamped = min(max(pixelsPerCell * factor, Self.minZoom), Self.maxZoom)
        guard clamped != pixelsPerCell else { return }
        if let anchor, viewSize.width > 0, viewSize.height > 0 {
            let world = worldPoint(atViewPoint: anchor, viewSize: viewSize)
            pixelsPerCell = clamped
            let after = viewPoint(ofWorldPoint: world, viewSize: viewSize)
            center.x += (Double(after.x) - Double(anchor.x)) / pixelsPerCell
            center.y -= (Double(after.y) - Double(anchor.y)) / pixelsPerCell
        } else {
            pixelsPerCell = clamped
        }
    }

    func worldPoint(atViewPoint p: CGPoint, viewSize: CGSize) -> SIMD2<Double> {
        SIMD2(
            center.x + (Double(p.x) - Double(viewSize.width) / 2) / pixelsPerCell,
            center.y + (Double(viewSize.height) / 2 - Double(p.y)) / pixelsPerCell)
    }

    func viewPoint(ofWorldPoint w: SIMD2<Double>, viewSize: CGSize) -> CGPoint {
        CGPoint(
            x: (w.x - center.x) * pixelsPerCell + Double(viewSize.width) / 2,
            y: Double(viewSize.height) / 2 - (w.y - center.y) * pixelsPerCell)
    }

    /// The world-cell rectangle currently visible (used for texture-window
    /// management and the software renderer).
    func visibleCellBounds(viewSize: CGSize) -> (minX: Int, minY: Int, maxX: Int, maxY: Int) {
        let halfW = Double(viewSize.width) / 2 / pixelsPerCell
        let halfH = Double(viewSize.height) / 2 / pixelsPerCell
        return (
            Int((center.x - halfW).rounded(.down)) - 1,
            Int((center.y - halfH).rounded(.down)) - 1,
            Int((center.x + halfW).rounded(.up)) + 1,
            Int((center.y + halfH).rounded(.up)) + 1
        )
    }

    /// Fits a bounding box with a margin, zooming in no closer than
    /// `zoomCeiling` (the range's own maximum by default; a finite ceiling
    /// outside the range is clamped to the nearer end, and a non-finite one
    /// imposes no cap). A fit zooms out as far as the box needs whatever
    /// the ceiling.
    mutating func fit(_ bbox: CellRect, viewSize: CGSize, zoomCeiling: Double = Camera.maxZoom) {
        guard viewSize.width > 4, viewSize.height > 4 else { return }
        center = SIMD2(
            Double(bbox.minX) + Double(bbox.width) / 2,
            Double(bbox.minY) + Double(bbox.height) / 2)
        let ppcX = Double(viewSize.width) * 0.85 / Double(max(bbox.width, 1))
        let ppcY = Double(viewSize.height) * 0.85 / Double(max(bbox.height, 1))
        let ceiling = zoomCeiling.isFinite ? min(max(zoomCeiling, Self.minZoom), Self.maxZoom) : Self.maxZoom
        pixelsPerCell = min(max(min(ppcX, ppcY), Self.minZoom), ceiling)
    }
}
