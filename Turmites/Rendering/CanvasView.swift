import MetalKit
import SwiftUI
import TurmiteCore

/// Pan/zoom/pencil gesture plumbing shared by the Metal and software
/// canvases: two-finger scroll pans, pinch (or ⌥/⌘-scroll) zooms at the
/// cursor, click-drag pans — or paints, while pencil mode is active (§6.2).
@MainActor
protocol CanvasGestureTarget: AnyObject {
    func pan(byViewDelta: CGSize)
    func zoom(by factor: Double, at viewPoint: CGPoint, viewSize: CGSize)
    /// True when pencil mode consumed the press (a stroke began or the
    /// adopt-pattern prompt was raised).
    func pencilDown(at viewPoint: CGPoint, viewSize: CGSize) -> Bool
    func pencilDragged(to viewPoint: CGPoint, viewSize: CGSize)
    func pencilUp()
}

/// The Metal canvas — an MTKView with gesture handling (SPEC.md §5).
final class CanvasMTKView: MTKView {
    weak var gestureTarget: (any CanvasGestureTarget)?
    private var pencilStroke = false

    override var acceptsFirstResponder: Bool { true }

    private func location(of event: NSEvent) -> CGPoint {
        // AppKit view coords are bottom-left; camera maths uses top-left.
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
            let factor = pow(1.0031, Double(event.scrollingDeltaY))
            gestureTarget?.zoom(by: factor, at: location(of: event), viewSize: bounds.size)
        } else {
            gestureTarget?.pan(
                byViewDelta: CGSize(
                    width: event.scrollingDeltaX, height: event.scrollingDeltaY))
        }
    }

    override func magnify(with event: NSEvent) {
        gestureTarget?.zoom(
            by: 1 + Double(event.magnification), at: location(of: event), viewSize: bounds.size)
    }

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

/// SwiftUI host for the Metal canvas.
struct MetalCanvasView: NSViewRepresentable {
    let session: LabSession

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    func makeNSView(context: Context) -> CanvasMTKView {
        let renderer = session.renderer!
        let view = CanvasMTKView(frame: .zero, device: renderer.device)
        view.colorPixelFormat = .bgra8Unorm
        view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        view.preferredFramesPerSecond = 60
        view.delegate = renderer
        view.gestureTarget = context.coordinator
        session.attachCanvas { [weak view] in
            view?.needsDisplay = true
        }
        return view
    }

    func updateNSView(_ view: CanvasMTKView, context: Context) {
        // View state (camera, palette, mode, heads) reaches the renderer
        // synchronously through LabSession's didSets — never here, where
        // SwiftUI's update latency would let a frame draw with a camera
        // older than the world it shows.
        let running = session.transportBusy
        view.isPaused = !running
        view.enableSetNeedsDisplay = !running
        if !running { view.needsDisplay = true }
    }

    @MainActor
    final class Coordinator: CanvasGestureTarget {
        let session: LabSession

        init(session: LabSession) {
            self.session = session
        }

        func pan(byViewDelta delta: CGSize) {
            session.followHead = false
            session.camera.pan(byViewDelta: delta)
        }

        func zoom(by factor: Double, at viewPoint: CGPoint, viewSize: CGSize) {
            session.camera.zoom(by: factor, anchor: viewPoint, viewSize: viewSize)
            session.userZoomed(viewSize: viewSize)
        }

        func pencilDown(at viewPoint: CGPoint, viewSize: CGSize) -> Bool {
            // Not consumed while anything steps the world — arming the
            // pencil already quietened it; this is the race-free backstop.
            // Nor during a comparison: the click falls through to pan
            // (starting one disarms the pencil; this covers any other path).
            guard session.pencilActive, !session.transportBusy, !session.comparisonActive
            else { return false }
            _ = session.pencilBegin(atViewPoint: viewPoint, viewSize: viewSize)
            // Consumed either way: a stroke began, or the adopt prompt is up.
            return true
        }

        func pencilDragged(to viewPoint: CGPoint, viewSize: CGSize) {
            session.pencilExtend(toViewPoint: viewPoint, viewSize: viewSize)
        }

        func pencilUp() {
            session.pencilEnd()
        }
    }
}

/// Chooses the Metal canvas or the CGImage software fallback (§5.3).
struct CanvasHostView: View {
    let session: LabSession

    var body: some View {
        if session.renderer != nil {
            MetalCanvasView(session: session)
        } else {
            SoftwareCanvasHost(session: session)
        }
    }
}
