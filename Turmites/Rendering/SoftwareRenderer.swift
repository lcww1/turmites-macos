import AppKit
import SwiftUI
import TurmiteCore

/// The CGImage software fallback renderer (SPEC.md §5.3): correct, not fast.
/// Used when Metal is unavailable (or when forced via the
/// `TurmitesForceSoftwareRenderer` default for testing). Draws Symbols and
/// Track (the Lab withholds Truchet and Difference without Metal — review
/// F299/F300), the trail-age overlay, and §5.1's oriented head sprites with
/// the same cap, outline and per-state tint as the Metal path (F303–F306).
final class SoftwareCanvasNSView: NSView {
    weak var session: LabSession?
    weak var gestureTarget: (any CanvasGestureTarget)?

    override var isFlipped: Bool { true }  // top-left origin, matching Camera
    override var acceptsFirstResponder: Bool { true }

    /// The palette's colours as CGColors, made once per palette (review
    /// F177: a CGColor per cell per frame — millions of allocations).
    private var cachedPalette: Palette?
    private var colorCache: [CGColor] = []

    private func paletteColors(_ palette: Palette) -> [CGColor] {
        if cachedPalette == palette, colorCache.count == 256 { return colorCache }
        colorCache = palette.colors.map {
            CGColor(srgbRed: CGFloat($0.x), green: CGFloat($0.y), blue: CGFloat($0.z), alpha: CGFloat($0.w))
        }
        cachedPalette = palette
        return colorCache
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, let session else { return }
        let camera = session.camera
        let palette = session.palette
        let mirror = session.mirror
        let size = bounds.size
        let colors = paletteColors(palette)

        func cg(_ c: SIMD4<Float>) -> CGColor {
            CGColor(
                srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z),
                alpha: CGFloat(c.w))
        }

        context.setFillColor(cg(palette.background))
        context.fill(dirtyRect)

        let visible = camera.visibleCellBounds(viewSize: size)
        let ppc = camera.pixelsPerCell
        let trackMode = session.viewMode == .track

        // Summarise full and clipped tiles in the same way. A track-only
        // tile is visible only in Track, never as ink in Symbols.
        if ppc < 0.75 {
            var ink = palette.inkColor
            ink.w = 0.65
            let inkColor = cg(ink), trackColor = cg(palette.trackColor)
            let occupancy = session.tileOccupancy
            for (origin, tile) in mirror.tiles {
                guard Int(origin.x) <= visible.maxX, Int(origin.y) <= visible.maxY,
                    Int(origin.x) + tile.width > visible.minX,
                    Int(origin.y) + tile.height > visible.minY else { continue }
                let flags = occupancy[origin] ?? LabSession.TileOccupancy(tile)
                guard flags.ink || (trackMode && flags.visited) else { continue }
                context.setFillColor(flags.ink ? inkColor : trackColor)
                let topLeft = camera.viewPoint(
                    ofWorldPoint: SIMD2(Double(origin.x), Double(origin.y) + Double(tile.height)),
                    viewSize: size)
                context.fill(CGRect(x: topLeft.x, y: topLeft.y,
                    width: max(1, Double(tile.width) * ppc), height: max(1, Double(tile.height) * ppc)))
            }
            drawHeads(context: context, camera: camera, palette: palette, mirror: mirror, size: size, cg: cg)
            return
        }

        let currentAge = UInt32(truncatingIfNeeded: mirror.stepCount) &+ 1
        let trackCG = cg(palette.trackColor)
        for (origin, tile) in mirror.tiles {
            let minX = max(Int(origin.x), visible.minX)
            let maxX = min(Int(origin.x) + tile.width - 1, visible.maxX)
            let minY = max(Int(origin.y), visible.minY)
            let maxY = min(Int(origin.y) + tile.height - 1, visible.maxY)
            guard minX <= maxX, minY <= maxY else { continue }
            let ages = session.showTrailAge ? mirror.currentAges(of: tile) : nil
            for cellY in minY...maxY {
                // Horizontal runs of one colour fill as one rect (F177).
                var runStart = minX
                var runColor: CGColor?
                func flush(upTo cellX: Int) {
                    guard let color = runColor else { return }
                    let p = camera.viewPoint(
                        ofWorldPoint: SIMD2(Double(runStart), Double(cellY) + 1), viewSize: size)
                    context.setFillColor(color)
                    context.fill(
                        CGRect(x: p.x, y: p.y, width: Double(cellX - runStart) * ppc, height: ppc))
                }
                for cellX in minX...maxX {
                    let index = (cellY - Int(origin.y)) * tile.width + (cellX - Int(origin.x))
                    let symbol = tile.symbols[index]
                    let tracked =
                        tile.track[index >> 3] & (1 << (UInt8(truncatingIfNeeded: index) & 7)) != 0
                    // §5.2 parity with the Metal shader: the base colour is
                    // the symbol's, the track grey for a visited blank in
                    // Track view, else the background — and the trail tint
                    // applies to all three (review F303: a visited-but-blank
                    // cell in Symbols view was skipped before the tint, so
                    // the fallback's trail had holes where Metal glows).
                    var color: CGColor?
                    if let ages, ages[index] != 0 {
                        let base: SIMD4<Float> =
                            symbol != 0
                            ? palette.colors[Int(symbol)]
                            : (trackMode && tracked ? palette.trackColor : palette.background)
                        color = cg(Self.trailTint(base, stored: ages[index], currentAge: currentAge))
                    } else if symbol != 0 {
                        color = colors[Int(symbol)]
                    } else if trackMode, tracked {
                        color = trackCG
                    }
                    if color !== runColor {
                        flush(upTo: cellX)
                        runStart = cellX
                        runColor = color
                    }
                }
                flush(upTo: maxX + 1)
            }
        }

        // §6.5 grid lines at ≥ 8 px/cell (review F239), as the shader draws
        // them: one DEVICE pixel along each cell's left and bottom edge
        // (post-batch review: a one-point line was two pixels on Retina).
        if session.showGridLines, ppc >= 8 {
            let scale = window?.backingScaleFactor ?? 1
            let hairline = 1 / scale
            func snapped(_ v: Double) -> Double { (v * scale).rounded(.down) / scale }
            context.setFillColor(CGColor(gray: 0.45, alpha: 0.5))
            var x = visible.minX
            while x <= visible.maxX + 1 {
                let p = camera.viewPoint(ofWorldPoint: SIMD2(Double(x), 0), viewSize: size)
                context.fill(CGRect(x: snapped(p.x), y: 0, width: hairline, height: size.height))
                x += 1
            }
            var y = visible.minY
            while y <= visible.maxY + 1 {
                let p = camera.viewPoint(ofWorldPoint: SIMD2(0, Double(y)), viewSize: size)
                context.fill(CGRect(x: 0, y: snapped(p.y), width: size.width, height: hairline))
                y += 1
            }
        }

        if session.showHeads {
            drawHeads(
                context: context, camera: camera, palette: palette, mirror: mirror,
                size: size, cg: cg)
        }
    }

    /// The shader's trail tint (ShaderSource.swift): stored = low-32 visit
    /// step + 1; recent visits glow hot and fade over ~26 doublings.
    private static func trailTint(_ base: SIMD4<Float>, stored: UInt32, currentAge: UInt32)
        -> SIMD4<Float>
    {
        let age = currentAge &- stored
        let t = min(max(log2(Double(age) + 2) / 26, 0), 1)
        let w = Float(0.85 * (1 - t) * (1 - t))
        var tinted = base * (1 - w) + SIMD4<Float>(0.96, 0.10, 0.72, 1) * w
        tinted.w = 1
        return tinted
    }

    /// The shader's per-state hue (ShaderSource `stateTint`): a golden-angle
    /// hue per state, mixed 85% over white.
    static func stateTint(_ state: UInt8) -> SIMD4<Float> {
        func fract(_ x: Float) -> Float { x - x.rounded(.down) }
        let hue = fract(Float(state) * 0.381966)
        let k = SIMD3<Float>(fract(hue), fract(hue + 2.0 / 3.0), fract(hue + 1.0 / 3.0)) * 6 - 3
        var rgb = SIMD3<Float>(abs(k.x), abs(k.y), abs(k.z)) - 1
        rgb = SIMD3(min(max(rgb.x, 0), 1), min(max(rgb.y, 0), 1), min(max(rgb.z, 0), 1))
        let mixed = SIMD3<Float>(repeating: 1) * 0.15 + rgb * 0.85
        return SIMD4(mixed.x, mixed.y, mixed.z, 1)
    }

    /// §5.1 oriented sprites, as the Metal path draws them: the same unit
    /// triangle (ShaderSource `headVertex`), rotated clockwise by the head's
    /// direction, filled once at 1.35× in the palette's outline colour and
    /// once at 1× in the fill (or the state tint) — the fallback drew an
    /// unoriented, unoutlined disc (review F305). The cap is the Metal
    /// renderer's (F304: 10,000 against 100,000 silently dropped heads).
    /// The perturbed twin's heads follow, translucent.
    private func drawHeads(
        context: CGContext, camera: Camera, palette: Palette,
        mirror: TurmiteCore.WorldMirror, size: CGSize, cg: (SIMD4<Float>) -> CGColor
    ) {
        guard let session, session.showHeads else { return }
        let cap = MetalGridRenderer.maxRenderedHeads / 2
        let ppc = camera.pixelsPerCell
        let sizeCells = max(6, ppc * 0.9) / ppc
        let shape: [SIMD2<Double>] = [SIMD2(0, 0.55), SIMD2(-0.42, -0.45), SIMD2(0.42, -0.45)]
        func sprite(_ head: Head, scale: Double) -> CGPath {
            let angle = Double(head.direction.rawValue) * .pi / 2
            let c = cos(angle), s = sin(angle)
            let centre = SIMD2(Double(head.position.x) + 0.5, Double(head.position.y) + 0.5)
            let path = CGMutablePath()
            for (index, v) in shape.enumerated() {
                let scaled = v * scale
                // Unit arrow points +y (North) at angle 0; rotation runs
                // clockwise to match N→E→S→W (the shader's rotation).
                let rotated = SIMD2(scaled.x * c + scaled.y * s, -scaled.x * s + scaled.y * c)
                let world = centre + rotated * sizeCells
                let p = camera.viewPoint(ofWorldPoint: world, viewSize: size)
                if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.closeSubpath()
            return path
        }
        func draw(_ heads: ArraySlice<Head>, fill: SIMD4<Float>, outline: SIMD4<Float>, tint: Bool) {
            for head in heads {
                context.setFillColor(cg(outline))
                context.addPath(sprite(head, scale: 1.35))
                context.fillPath()
                var color = tint ? Self.stateTint(head.state) : fill
                color.w = fill.w
                context.setFillColor(cg(color))
                context.addPath(sprite(head, scale: 1))
                context.fillPath()
            }
        }
        draw(
            mirror.heads.prefix(cap), fill: palette.headFill, outline: palette.headOutline,
            tint: session.tintHeadsByState)
        if !session.twinHeads.isEmpty {
            var fill = palette.headFill
            fill.w = 0.4
            var outline = palette.headOutline
            outline.w = 0.5
            draw(session.twinHeads.prefix(cap), fill: fill, outline: outline, tint: false)
        }
    }

    private func location(of event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)  // already top-left (flipped)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
            let factor = pow(1.0031, Double(event.scrollingDeltaY))
            gestureTarget?.zoom(by: factor, at: location(of: event), viewSize: bounds.size)
        } else {
            gestureTarget?.pan(
                byViewDelta: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
        }
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        gestureTarget?.zoom(
            by: 1 + Double(event.magnification), at: location(of: event), viewSize: bounds.size)
        needsDisplay = true
    }

    private var pencilStroke = false

    override func mouseDown(with event: NSEvent) {
        pencilStroke =
            gestureTarget?.pencilDown(at: location(of: event), viewSize: bounds.size) ?? false
        if !pencilStroke {
            super.mouseDown(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if pencilStroke {
            gestureTarget?.pencilDragged(to: location(of: event), viewSize: bounds.size)
        } else {
            gestureTarget?.pan(byViewDelta: CGSize(width: event.deltaX, height: event.deltaY))
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if pencilStroke {
            gestureTarget?.pencilUp()
            pencilStroke = false
        } else {
            super.mouseUp(with: event)
        }
    }
}

struct SoftwareCanvasHost: NSViewRepresentable {
    let session: LabSession

    func makeCoordinator() -> MetalCanvasView.Coordinator {
        MetalCanvasView.Coordinator(session: session)
    }

    func makeNSView(context: Context) -> SoftwareCanvasNSView {
        let view = SoftwareCanvasNSView()
        view.session = session
        view.gestureTarget = context.coordinator
        session.attachCanvas { [weak view] in
            view?.needsDisplay = true
        }
        return view
    }

    func updateNSView(_ view: SoftwareCanvasNSView, context: Context) {
        view.needsDisplay = true
    }
}
