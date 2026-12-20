import SwiftUI
import TurmiteCore

/// The instrument (SPEC.md §6): canvas filling the detail area, the floating
/// transport bar, and the right inspector (Rule / World / Measure / View).
struct LabView: View {
    @Environment(AppState.self) private var appState
    // §7.9: the window's UndoManager, handed to the session for the
    // authoring-undo stack (⌘Z on edits, never on simulated time).
    @Environment(\.undoManager) private var undoManager
    /// Tracked view state, refreshed when VoiceOver is switched on or off
    /// (review F159: a bare global read never re-evaluated the body, so the
    /// canvas kept its static label after VoiceOver came on).
    @State private var voiceOver = NSWorkspace.shared.isVoiceOverEnabled
    /// The inspector's width: its design width, or what its tab row needs
    /// at the SDK's own control metrics (InspectorView measures the row —
    /// author report from the Mac mini, 2026-11-01).
    @State private var inspectorWidth = InspectorView.minimumPanelWidth

    var body: some View {
        @Bindable var session = appState.lab
        // The inspector is a MANUAL trailing panel (round 11): the system
        // .inspector presentation rises the full window height and kept
        // overlapping the window-level TopBar. Plain siblings cannot. Its
        // visibility is session state (F120), so "Compare…" and Learn's
        // `inspector:` can open it.
        HStack(spacing: 0) {
            canvasPane(session: session)
            if session.inspectorShown {
                Divider()
                InspectorView(session: session, panelWidth: $inspectorWidth)
                    .frame(width: inspectorWidth)
            }
        }
        .onAppear { session.editingUndoManager = undoManager }
        .onReceive(NSWorkspace.shared.publisher(for: \.isVoiceOverEnabled)) { voiceOver = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            voiceOver = NSWorkspace.shared.isVoiceOverEnabled
        }
        // The session's alert is presented by ContentView's section
        // container (F122) — one presentation, visible from every section.
        .confirmationDialog(
            "Draw on this pattern?",
            isPresented: $session.pendingAdoptPrompt,
            titleVisibility: .visible
        ) {
            Button("Adopt as initial condition & draw") {
                session.adoptCurrentPatternForDrawing()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "The pencil edits initial conditions (step 0). Adopting keeps the current pattern as a new starting point; ⏮ then restarts from it."
            )
        }
    }

    private func canvasPane(session: LabSession) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                CanvasHostView(session: session)
                    .ignoresSafeArea()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Simulation canvas")
                    // Read the live summary only while VoiceOver runs:
                    // reading step/stats here makes THIS body re-evaluate
                    // on every engine tick, which made follow-at-Max glide
                    // jumpy (author report, round-2). VoiceOver users get
                    // the full live summary; nobody else pays for it.
                    .accessibilityValue(
                        voiceOver
                            ? session.canvasAccessibilitySummary
                            : "Simulation canvas")
                ContourOverlay(session: session)
                    .allowsHitTesting(false)
                    .ignoresSafeArea()
                ProbeOverlay(session: session)
                    .allowsHitTesting(false)
                    .ignoresSafeArea()
                // One top-aligned stack: the invitation and a zoom hint
                // used to draw over each other (review F154).
                VStack(spacing: 8) {
                    TourInvitation()
                    TruchetZoomHint(session: session)
                    DifferenceZoomHint(session: session)
                    Spacer()
                }
                .padding(.top, 12)
                TransportBar(session: session)
                    .padding(.bottom, 14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                session.canvasViewSize = geometry.size
            }
            .onChange(of: geometry.size) { _, newSize in
                // Defer the write out of the update transaction: resize and
                // inspector animation deliver several DIFFERENT sizes per
                // frame, and mutating observable state inside the transaction
                // trips SwiftUI's multiple-updates-per-frame warning. The
                // size feeds follow dead-zones and refetch windows, which
                // tolerate a frame of lag.
                Task { @MainActor in
                    if session.canvasViewSize != newSize {
                        session.canvasViewSize = newSize
                    }
                }
            }
        }
    }
}

/// §5.2's Truchet zoom gate, made visible: arcs are sub-cell geometry and
/// draw at ≥ 4 px/cell — below that the shader falls back to Symbols. The
/// silent fallback read as "can't flip to Truchet" (author question, M8).
private struct TruchetZoomHint: View {
    let session: LabSession

    var body: some View {
        if session.viewMode == .truchet, session.truchetAvailable,
            session.camera.pixelsPerCell < 4
        {
            Text("Truchet arcs appear at 4 px/cell or closer — zoom in. The canvas shows Symbols meanwhile.")
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .allowsHitTesting(false)
        }
    }
}

/// §6.4's Difference view has no zoomed-out overview level (it has no
/// difference channel): past the fine window's span only the 4,096-cell
/// window around the camera carries the highlighting. Said out loud rather
/// than silently dropped (review F301).
private struct DifferenceZoomHint: View {
    let session: LabSession

    var body: some View {
        let size = session.canvasViewSize
        let span = Double(max(size.width, size.height)) / session.camera.pixelsPerCell
        if session.viewMode == .difference, span > MetalGridRenderer.fineSpanLimit {
            Text("Zoomed out past the Difference view's 4,096-cell window: only that window around the view's centre is highlighted — zoom in to see the light cone whole.")
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .allowsHitTesting(false)
        }
    }
}

/// §7.7's first-launch invitation: a dismissible banner over the canvas,
/// shown until either button is used.
private struct TourInvitation: View {
    @Environment(AppState.self) private var appState
    @AppStorage("tourInvitationDismissed") private var dismissed = false

    var body: some View {
        if !dismissed {
            HStack(spacing: 12) {
                Text("New here? Start the guided tour.")
                Button("Open Learn") {
                    dismissed = true
                    appState.learnChapter = 1
                    appState.selectedSection = .learn
                }
                .buttonStyle(.borderedProminent)
                Button("Not now") { dismissed = true }
                    .buttonStyle(.bordered)
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
        }
    }
}

/// The Window probe's footprint (§9's 21×21 anomaly probe): the exact
/// (2r+1)² window the last census counted, outlined on the canvas through
/// the camera each frame. Toggled from the Measure tab's probe section or
/// the View tab.
private struct ProbeOverlay: View {
    let session: LabSession

    var body: some View {
        if session.showProbeOverlay, let census = session.windowCensus {
            Canvas { context, size in
                let camera = session.camera
                let r = Double(census.radius)
                // Cell (x, y) spans [x, x+1) × [y, y+1) in world space.
                let lo = SIMD2(Double(census.centre.x) - r, Double(census.centre.y) - r)
                let hi = SIMD2(Double(census.centre.x) + r + 1, Double(census.centre.y) + r + 1)
                let a = camera.viewPoint(ofWorldPoint: lo, viewSize: size)
                let b = camera.viewPoint(ofWorldPoint: hi, viewSize: size)
                var rect = CGRect(
                    x: min(a.x, b.x), y: min(a.y, b.y),
                    width: abs(b.x - a.x), height: abs(b.y - a.y))
                // Stay visible when zoomed far out: never smaller than a
                // 6-pt box around the centre.
                if rect.width < 6 || rect.height < 6 {
                    rect = CGRect(x: rect.midX - 3, y: rect.midY - 3, width: 6, height: 6)
                }
                let line = max(1.5, min(3, camera.pixelsPerCell * 0.1))
                let colour = Color(red: 0.1, green: 0.45, blue: 0.95)
                // A light halo keeps the outline legible over any palette.
                context.stroke(
                    Path(rect), with: .color(.white.opacity(0.8)),
                    style: StrokeStyle(lineWidth: line + 2))
                context.stroke(Path(rect), with: .color(colour), style: StrokeStyle(lineWidth: line))
                // Centre tick.
                let c = CGPoint(x: rect.midX, y: rect.midY)
                var cross = Path()
                cross.move(to: CGPoint(x: c.x - 4, y: c.y)); cross.addLine(to: CGPoint(x: c.x + 4, y: c.y))
                cross.move(to: CGPoint(x: c.x, y: c.y - 4)); cross.addLine(to: CGPoint(x: c.x, y: c.y + 4))
                context.stroke(cross, with: .color(colour), style: StrokeStyle(lineWidth: 1))
            }
        }
    }
}

/// The §5.2 principal-contour overlay: the engine's world-space polyline,
/// built ONCE per contour (`LabSession.contourPath`, a torus's strands as
/// subpaths — F283) and drawn through the camera as one affine transform
/// per frame, clipped to the visible cells, with plain joins — not
/// re-mapped point by point and round-joined on every pan frame (review
/// F160: 65,536 arcs × 6 samples cost 120 ms to 1.3 s per frame). Visible
/// while paused in Truchet view with the overlay enabled, and only at the
/// zoom the arcs themselves draw at (§5.2's 4 px/cell gate).
private struct ContourOverlay: View {
    let session: LabSession

    var body: some View {
        if let path = session.contourPath, session.viewMode == .truchet,
            !session.transportBusy, session.camera.pixelsPerCell >= 4
        {
            Canvas { context, size in
                let camera = session.camera
                let ppc = camera.pixelsPerCell
                // World → view: x' = ppc·x + (W/2 − ppc·cx), y' = −ppc·y + (H/2 + ppc·cy).
                let transform = CGAffineTransform(
                    a: ppc, b: 0, c: 0, d: -ppc,
                    tx: Double(size.width) / 2 - ppc * camera.center.x,
                    ty: Double(size.height) / 2 + ppc * camera.center.y)
                let visible = camera.visibleCellBounds(viewSize: size)
                let margin = 2.0
                context.clip(
                    to: Path(
                        CGRect(
                            x: Double(visible.minX) - margin, y: Double(visible.minY) - margin,
                            width: Double(visible.maxX - visible.minX) + 2 * margin,
                            height: Double(visible.maxY - visible.minY) + 2 * margin)
                    ).applying(transform))
                context.transform = transform
                context.stroke(
                    path,
                    with: .color(Color(red: 0.85, green: 0.25, blue: 0.15).opacity(0.9)),
                    style: StrokeStyle(
                        lineWidth: max(2, ppc * 0.12) / ppc, lineCap: .butt, lineJoin: .bevel))
            }
        }
    }
}
