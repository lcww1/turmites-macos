import SwiftUI

/// §6.5 — view mode (Symbols / Track / Truchet / Difference), Truchet
/// overlays (diagonals, principal contour), palettes, heads, follow, and
/// the camera one-shots.
struct ViewTab: View {
    @Bindable var session: LabSession

    @State private var zoomDraft = ""
    @State private var zoomDraftEdited = false
    @FocusState private var zoomFocused: Bool

    /// ONE source for the modes the canvas can draw (F299/F300).
    private var availableModes: [CanvasViewMode] { session.availableViewModes }

    var body: some View {
        Form {
            Section("View mode") {
                Picker("Mode", selection: $session.viewMode) {
                    ForEach(availableModes) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(modeCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if session.viewMode == .symbols || session.viewMode == .track {
                    let size = session.canvasViewSize
                    let zoom = session.camera.pixelsPerCell
                    let span = Double(max(size.width, size.height)) / zoom
                    if session.renderer == nil ? zoom < 0.75 : span > MetalGridRenderer.fineSpanLimit {
                        Text("Overview scale. Zoom in to distinguish individual symbol colours.")
                            .font(.caption)
                    }
                }
            }

            Section("Overlays") {
                Toggle("Trail age", isOn: $session.showTrailAge)
                    .help(
                        "Tints each visited cell by how recently a head was there — fresh visits glow magenta and fade as they age. Shows in every view mode at fine zoom; the zoomed-out overview level does not carry it. Allocates a per-cell age plane while on (freed when off); ages record from the moment you enable it, and stepping back restarts them."
                    )
                Toggle("Window probe outline", isOn: $session.showProbeOverlay)
                    .help(
                        "Outlines the window the Measure tab's probe is counting (centre and radius are set there)."
                    )
                Toggle("Grid lines", isOn: $session.showGridLines)
                    .help("Draws cell borders once a cell is at least 8 pixels wide — for counting cells before a pencil edit.")
            }

            if session.viewMode == .truchet {
                Section("Truchet overlays (GPST 1995)") {
                    Toggle("Hot/cold diagonals", isOn: $session.showTruchetDiagonals)
                        .help(
                            "Hot cells (even 1-based state) draw their free diagonal — the diagonals graph whose all-even degrees drive the proof (GPST §4)."
                        )
                    Toggle("Principal contour", isOn: $session.showTruchetContour)
                        .help(
                            "The closed Truchet curve through the home cell, computed while paused (GPST Fig. 9)."
                        )
                    if session.showTruchetContour {
                        if session.transportBusy {
                            Text("The contour draws while paused.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if let note = session.contourNote {
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Palette") {
                Picker("Palette", selection: $session.basePaletteName) {
                    ForEach(Palettes.all) { Text($0.name).tag($0.name) }
                }
                HStack {
                    Button("Symbol colours…") { session.editingColours = true }
                        .accessibilityIdentifier("editSymbolColours")
                    Spacer()
                    let count = session.symbolPalette.overrides.count
                    Text(count == 0 ? "All automatic" : "\(count) custom")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("Heads") {
                Toggle(
                    session.stats.liveHeadCount > 1 ? "Show heads" : "Show head",
                    isOn: $session.showHeads)
                Toggle("Tint heads by state", isOn: $session.tintHeadsByState)
                    .disabled(session.rule.stateCount <= 1)
                    .help(
                        session.rule.stateCount > 1
                            ? "Colours each head sprite by its state — one hue per state over the usual fill — so a multi-state rule's heads can be told apart (the outline stays the palette's)."
                            : "A one-state rule has nothing to tell apart; the option applies to multi-state rules.")
                Toggle(
                    session.stats.liveHeadCount > 1 ? "Follow the heads" : "Follow the head",
                    isOn: $session.followHead)
                .help(
                    "Single head: dead-zone follow. Multiple heads: follows the centre of all live heads and gently zooms out when they spread beyond the view — never in."
                )
            }
            Section("Camera") {
                HStack {
                    Button("Centre on start") { session.centreOnStart() }
                    Button(
                        session.stats.liveHeadCount > 1 ? "Centre on heads" : "Centre on head"
                    ) { session.centreOnHead() }
                    Button("Fit track") { session.fit(viewSize: session.canvasViewSize) }
                }
                .buttonStyle(.bordered)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                LabeledContent("Zoom") {
                    HStack(spacing: 4) {
                        TextField("px/cell", text: $zoomDraft)
                            .labelsHidden()
                            .focused($zoomFocused)
                            .frame(width: 70)
                            .multilineTextAlignment(.trailing)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(applyZoomDraft)
                        Text("px/cell")
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                .onAppear(perform: syncZoomDraft)
                .onChange(of: zoomDraft) {
                    // "Edited" = differs from the live zoom's own format;
                    // comparing content avoids onChange ordering hazards.
                    zoomDraftEdited =
                        zoomDraft != String(format: "%.3g", session.camera.pixelsPerCell)
                }
                .onChange(of: session.camera.pixelsPerCell) {
                    // A focused-but-untouched field follows trackpad zooms
                    // (author round 6); typing pauses syncing until
                    // submit or blur.
                    if !zoomFocused || !zoomDraftEdited { syncZoomDraft() }
                }
                .onChange(of: zoomFocused) { _, focused in
                    // Leaving the field commits like Return (review F296:
                    // a typed value was discarded on blur).
                    if !focused { applyZoomDraft() }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $session.editingColours) {
            SymbolColourEditor(session: session)
        }
    }

    private func syncZoomDraft() {
        zoomDraft = String(format: "%.3g", session.camera.pixelsPerCell)
    }

    /// Direct zoom entry (author request): clamped to the camera's own
    /// limits; anything unparseable just restores the current value.
    private func applyZoomDraft() {
        guard let value = Double(zoomDraft.replacingOccurrences(of: ",", with: ".")),
            value.isFinite, value > 0
        else {
            syncZoomDraft()
            return
        }
        session.camera.pixelsPerCell = min(max(value, Camera.minZoom), Camera.maxZoom)
        // The gesture path's follow-release rule (review F157: a typed zoom
        // that carried the followed head off-screen snapped back to it on
        // the next pull).
        session.userZoomed(viewSize: session.canvasViewSize)
        syncZoomDraft()
        // Enter commits AND deselects, so the field tracks from here on.
        zoomFocused = false
    }

    private var modeCaption: String {
        switch session.viewMode {
        case .symbols:
            var caption = "One palette colour per symbol."
            if session.renderer == nil {
                caption += " The software fallback renderer draws Symbols and Track only; Truchet and Difference need the Metal renderer."
            } else if !session.truchetAvailable {
                caption += " Truchet view needs an {L,R}-only rule string and an infinite or even-sided world."
            }
            return caption
        case .track:
            return
                "Everything Symbols shows, plus visited-but-blank cells in the palette's track grey (Turk's figure convention)."
        case .truchet:
            var caption =
                "Each cell draws its Truchet arc pair — the picture behind the 1995 symmetry proof. Arcs appear at zoom ≥ 4 px/cell; visited cells draw in ink, unvisited in grey — so pencil-drawn cells stroke faintly until a head visits them."
            if session.camera.pixelsPerCell < 4 {
                caption += String(
                    format: " Current zoom is %.2f px/cell, so the canvas shows Symbols — zoom in to see the arcs.",
                    session.camera.pixelsPerCell)
            }
            return caption
        case .difference:
            return
                "Cells where the perturbed twin disagrees with the baseline, highlighted over a dimmed world — the perturbation's light cone."
        }
    }
}
