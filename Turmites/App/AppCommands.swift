import AppKit
import ImageIO
import SwiftUI
import TurmiteCore
import UniformTypeIdentifiers

// §7 App-level behaviours: the menu bar (every transport action as a
// command), New/Open/Save for .turmite experiments, and the export set —
// PNG (view / full pattern at 1 px/cell), pattern text (§4.6), rule text,
// growth-series CSV. All file access is user-initiated panels (§7.6).

extension UTType {
    /// The exported .turmite type (declared in Info.plist, M8) — files
    /// double-click open and match properly in panels. History note: before
    /// the declaration this was a *dynamic* type, and a dynamic type must
    /// not claim `conformingTo: .json` — the identifier encodes the
    /// conformance and stops matching what LaunchServices infers on disk
    /// (author report: saved files greyed out in the Open dialog).
    static let turmite = UTType(exportedAs: "com.liamwelsh.turmites.turmite")
}

/// Settings (§7): spawn cap and the §7.8 memory thresholds. Stored in
/// UserDefaults; a change applies when a run restarts (rebuild reads them).
enum AppSettings {
    static let spawnCapKey = "spawnCap"
    static let softLimitKey = "memorySoftGB"
    static let hardLimitKey = "memoryHardGB"

    static var spawnCap: Int {
        let value = UserDefaults.standard.integer(forKey: spawnCapKey)
        return value >= 1 ? min(value, 1 << 24) : 1 << 20
    }
    /// §7.8 defaults: soft 2 GB, hard 4 GB. Values are clamped to sane
    /// bounds — an unchecked Double→Int of a huge typed value traps, and a
    /// zero would wedge every rebuild (adversarial review, M7).
    static var memorySoftLimit: Int {
        let gigabytes = UserDefaults.standard.double(forKey: softLimitKey)
        let clamped = gigabytes >= 0.25 ? min(gigabytes, 1_024) : 2
        return Int(clamped * Double(1 << 30))
    }
    static var memoryHardLimit: Int {
        let gigabytes = UserDefaults.standard.double(forKey: hardLimitKey)
        let clamped = gigabytes >= 0.5 ? min(gigabytes, 2_048) : 4
        return max(Int(clamped * Double(1 << 30)), memorySoftLimit)
    }

    /// The transport's speed at launch (author request): Max, or one of
    /// the slider's decade detents 10^0…10^8. Stored as the exponent;
    /// −1 (the default) means Max.
    static let defaultSpeedKey = "defaultSpeedExponent"
    static var defaultSpeedExponent: Double? {
        guard UserDefaults.standard.object(forKey: defaultSpeedKey) != nil else { return nil }
        let value = UserDefaults.standard.double(forKey: defaultSpeedKey)
        return (0...8).contains(value) ? value.rounded() : nil
    }

    /// The canvas zoom a freshly loaded or reset experiment starts at, and
    /// the closest a fit of nothing comes — a fresh world's track is its one
    /// home cell (author round, 2026-10-08: a restored step-0 state was
    /// fitted to that cell, 128 px/cell on every relaunch). Absent,
    /// non-finite or not positive → the camera's own default; otherwise
    /// clamped to the camera's range, exactly what the View tab's Zoom
    /// field accepts.
    static let defaultZoomKey = "defaultZoomPixelsPerCell"
    static var defaultZoom: Double {
        let value = UserDefaults.standard.double(forKey: defaultZoomKey)
        guard value.isFinite, value > 0 else { return Camera.defaultZoom }
        return min(max(value, Camera.minZoom), Camera.maxZoom)
    }

    /// Survey defaults (§9.5, §7): the budget a new survey starts with.
    /// Stored as the step exponent (10⁴…10⁸, default 10⁶) and the per-rule
    /// wall-clock valve in seconds (default 10).
    static let surveyStepsKey = "surveyMaxStepsExponent"
    static let surveyWallClockKey = "surveyWallClockSeconds"

    static var surveyStepsExponent: Int {
        guard UserDefaults.standard.object(forKey: surveyStepsKey) != nil else { return 6 }
        return max(4, min(UserDefaults.standard.integer(forKey: surveyStepsKey), 8))
    }
    static var surveyWallClockSeconds: Double {
        let value = UserDefaults.standard.double(forKey: surveyWallClockKey)
        return value >= 0.1 ? min(value, 3_600) : 10
    }
}

// MARK: - Documents & exports on the session

extension LabSession {
    /// The experiment as a document, at the mirrored step (Q29): the
    /// autosave's shape — for a spawning rule the cap in force (the engine's
    /// own, mirrored from the ticks, so this and Save name the same cap —
    /// v3 review), no digest, latch or state (`documentForSaving` adds
    /// those from its one-hop save point).
    func makeDocument(createdAtFallback: Date = Date()) -> ExperimentDocument {
        ExperimentDocument(
            name: experimentName, rule: ruleText, initial: initialCondition,
            topology: topology, palette: symbolPalette.baseName,
            symbolColours: Array(symbolPalette.overrides.values), notes: documentNotes,
            log: logNotes, step: stepCount, headCap: rule.canSpawn ? effectiveHeadCap : nil,
            createdAt: documentCreatedAt ?? createdAtFallback)
    }

    /// False when the document was refused and the world left untouched
    /// (review F189: the restore path needs to tell "not loaded" from
    /// "loaded"; the initial-condition fallback inside the async rebuild
    /// reports through `lastRebuildFailed`). The load never frames the
    /// view: the opener's `finishOpening` applies the session's saved
    /// camera or fits the world once it lands.
    @discardableResult
    func load(document: ExperimentDocument) -> Bool {
        do {
            let rule = try document.machineRule()
            guard document.topology.isValid else {
                alertMessage = String(localized: "The experiment's topology is invalid (a hand-edited file?).")
                return false
            }
            // A crafted or hand-edited cap is clamped to Settings' own range
            // (0 or a negative value used to blank the experiment through the
            // rebuild fallback — Q29 risk review).
            var headCap = document.headCap
            if let cap = headCap, !(1...(1 << 24)).contains(cap) {
                let clamped = min(max(cap, 1), 1 << 24)
                headCap = clamped
                alertMessage = String(
                    localized: """
                        The experiment's head cap (\(cap.formatted())) is outside the \
                        accepted range; it was clamped to \(clamped.formatted()).
                        """)
            }
            // The saved state installs as the world when it is the document's
            // own; the opener re-runs to the step otherwise (Q29).
            let restore = document.state.map {
                DocumentRestore(state: $0, step: document.step, capAnnounced: document.capAnnounced)
            }
            loadScripted(
                rule: rule, name: document.name, topology: document.topology,
                initial: document.initial, headCap: headCap, restoring: restore)
            installColours(SymbolPalette(baseName: document.palette, colours: document.symbolColours ?? []))
            if symbolPalette.baseName != document.palette || document.ignoredInvalidColours {
                let notice = String(localized: "Some colours could not be read. Automatic colours were used where needed.")
                alertMessage = [alertMessage, notice].compactMap { $0 }.joined(separator: "\n")
            }
            // §3's document fields survive a round trip (loadScripted
            // resets them for non-document loads).
            documentNotes = document.notes
            documentCreatedAt = document.createdAt
            // The Log tab's notes, after the rebuild cleared the book
            // (§6.4's "saved into the experiment" — review F194/F293).
            seedNotes(document.log)
            return true
        } catch {
            alertMessage = String(localized: "The experiment could not be opened: \(String(describing: error))")
            return false
        }
    }

    /// File → New: the first-launch world (§7.7 — Langton, paused at 0).
    func newExperiment() {
        guard let rule = try? RuleStringCodec.parse("RL") else { return }
        loadScripted(rule: rule, name: "Langton's vant", topology: .infinite, initial: .blank)
    }

    /// The growth series as CSV (§7 Exports).
    func growthCSV() -> String {
        var lines = ["step,cellsVisited,bboxArea,liveHeads,distanceFromOrigin,headsByState"]
        for sample in growthSeries {
            let states = sample.headsByState.map(String.init).joined(separator: ";")
            lines.append(
                "\(sample.step),\(sample.cellsVisited),\(sample.trackBoundingBoxArea),\(sample.liveHeads),\(sample.distanceFromOrigin),\(states)"
            )
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The event log as plain text (§7 Exports; author request, M8 —
    /// "export the Log text" during the deep ant-4 run). Chronological,
    /// wording identical to the Log tab's rows; honest about the 4,096-entry
    /// ring having trimmed older events.
    func eventLogText() -> String {
        var lines = [
            "\(experimentName) — rule \(ruleText)",
            "Event log exported at step \(stepCount.formatted()) on \(Date().formatted(date: .abbreviated, time: .standard))",
            "",
        ]
        if trimmedLogEntries > 0 {
            lines.append(
                "(\(trimmedLogEntries.formatted()) earlier entries trimmed — the log keeps the most recent 4,096 events and all notes)")
            lines.append("")
        }
        for entry in logEntries {
            var text = entry.fromTwin ? "\(entry.text) (perturbed twin)" : entry.text
            if entry.isNote { text = "[note] " + text }
            lines.append("\(entry.step.formatted())\t\(text)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// PNG export (§7): the full pattern at 1 px/cell, or the current view's
    /// visible cell rect, as encoded PNG bytes. Reads tiles off the actor;
    /// nil when there is nothing to draw or the region is over the cap (the
    /// caller alerts). The extent is the union of the visit-only track box
    /// with the non-blank box, so a pattern's unvisited cells, a random
    /// region and pencil-drawn cells are in the picture (review F180: the
    /// RL simulator at step 0 exported as one pixel).
    func exportImage(fullPattern: Bool) async -> Data? {
        await settleRebuild()
        let observed = controller
        var visible: CellRect?
        if !fullPattern {
            let size = canvasViewSize
            guard size.width > 1, size.height > 1 else { return nil }
            let halfW = Double(size.width) / (2 * camera.pixelsPerCell)
            let halfH = Double(size.height) / (2 * camera.pixelsPerCell)
            // Clamped into the grid: a camera parked on an edge cell put
            // `center + halfW` past Int32 and the bare conversion trapped
            // (post-batch review of Q25).
            visible = CellRect(
                minX: CellCoord.clampedAxis((camera.center.x - halfW).rounded(.down)),
                minY: CellCoord.clampedAxis((camera.center.y - halfH).rounded(.down)),
                maxX: CellCoord.clampedAxis((camera.center.x + halfW).rounded(.up)),
                maxY: CellCoord.clampedAxis((camera.center.y + halfH).rounded(.up)))
        }
        guard let (region, tiles) = await observed.imageRegion(visible: visible, pixelLimit: 64 << 20),
            controller === observed else { return nil }
        // Compose AND encode off the main actor — a full-pattern export can
        // touch 64M pixels (adversarial review, M7), and the PNG deflate of
        // 256 MB of RGBA was the more expensive half, run on the main actor
        // before the save panel could appear (review F193).
        let colors = palette.colors
        return await Task.detached(priority: .userInitiated) {
            guard let image = Self.composeImage(rect: region, tiles: tiles, colors: colors)
            else { return nil }
            let bytes = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                bytes, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination) ? bytes as Data : nil
        }.value
    }

    nonisolated static func composeImage(
        rect: CellRect, tiles: [TileSnapshot], colors: [SIMD4<Float>]
    ) -> CGImage? {
        let width = Int(rect.width), height = Int(rect.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        // Background: blank (symbol 0) everywhere first.
        let blank = colors[0]
        for i in 0..<(width * height) {
            pixels[i * 4] = UInt8(blank.x * 255)
            pixels[i * 4 + 1] = UInt8(blank.y * 255)
            pixels[i * 4 + 2] = UInt8(blank.z * 255)
            pixels[i * 4 + 3] = 255
        }
        for tile in tiles {
            for row in 0..<tile.height {
                let worldY = Int(tile.origin.y) + row
                guard worldY >= Int(rect.minY), worldY <= Int(rect.maxY) else { continue }
                // PNG rows run top-down; +y is north (up).
                let pixelRow = Int(rect.maxY) - worldY
                for column in 0..<tile.width {
                    let worldX = Int(tile.origin.x) + column
                    guard worldX >= Int(rect.minX), worldX <= Int(rect.maxX) else { continue }
                    let symbol = tile.symbols[row * tile.width + column]
                    guard symbol != 0 else { continue }
                    let color = colors[Int(symbol)]
                    let offset = (pixelRow * width + (worldX - Int(rect.minX))) * 4
                    pixels[offset] = UInt8(color.x * 255)
                    pixels[offset + 1] = UInt8(color.y * 255)
                    pixels[offset + 2] = UInt8(color.z * 255)
                    pixels[offset + 3] = 255
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

// MARK: - Panels

@MainActor
enum ExportPanels {
    /// The chosen destination, or nil when the user cancelled.
    static func chooseSaveURL(type: UTType, suggestedName: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url
    }

    /// Atomic (review F188: a write that failed midway destroyed the file
    /// it was replacing). Returns the written URL, nil on cancel; a failure
    /// is shown.
    @discardableResult
    static func save(data: Data, type: UTType, suggestedName: String) -> URL? {
        guard let url = chooseSaveURL(type: type, suggestedName: suggestedName) else { return nil }
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            NSAlert(error: error).runModal()
            return nil
        }
    }

    /// Panel first, THEN the bytes — produced off the main actor (review
    /// F226: a 100k-row survey was encoded for 0.6 s before its panel could
    /// appear, cancelled or not). Returns the error, nil on success or
    /// cancel.
    static func save(
        type: UTType, suggestedName: String, saved: ((URL) -> Void)? = nil,
        produce: @escaping @Sendable () throws -> Data
    ) async -> (any Error)? {
        guard let url = chooseSaveURL(type: type, suggestedName: suggestedName) else { return nil }
        let produced = await Task.detached(priority: .userInitiated) { Result { try produce() } }.value
        do {
            try produced.get().write(to: url, options: .atomic)
            saved?(url)
            return nil
        } catch {
            return error
        }
    }

    static func openTurmite() throws -> (data: Data, url: URL)? {
        // .json too: a renamed or re-exported experiment stays openable
        // (decoding validates the content either way) — which also admits a
        // .turmitesurvey, routed to the Survey section by its extension.
        try open(types: [.turmite, .json])
    }

    /// nil when cancelled; throws when the chosen file cannot be read
    /// (review F195: a read failure closed the panel in silence).
    static func open(types: [UTType]) throws -> (data: Data, url: URL)? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return (try Data(contentsOf: url), url)
    }
}

// MARK: - The menu bar

struct TurmitesCommands: Commands {
    let appState: AppState
    @Environment(\.openWindow) private var openWindow

    private var lab: LabSession { appState.lab }

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Turmites Help") {
                openWindow(id: "help")
            }
            .keyboardShortcut("?")
        }
        CommandGroup(replacing: .newItem) {
            Button("New Experiment") {
                lab.newExperiment()
                appState.selectedSection = .lab
            }
            .keyboardShortcut("n")
            Button("Open…") {
                let picked: (data: Data, url: URL)?
                do {
                    picked = try ExportPanels.openTurmite()
                } catch {
                    // The chosen file could not be read (review F195).
                    lab.alertMessage = String(localized: "The file could not be read: \(String(describing: error))")
                    return
                }
                guard let picked else { return }
                appState.openData(picked.data, url: picked.url)
            }
            .keyboardShortcut("o")
            // §7's Recents (review F196): the system's recent-document list,
            // fed by Open…, Save… and double-clicked files.
            Menu("Open Recent") {
                ForEach(appState.recentDocuments, id: \.self) { url in
                    Button(url.deletingPathExtension().lastPathComponent) {
                        appState.openFile(url)
                    }
                }
                if !appState.recentDocuments.isEmpty {
                    Divider()
                    Button("Clear Menu") { appState.clearRecentDocuments() }
                }
            }
            .disabled(appState.recentDocuments.isEmpty)
            Button("Save…") { saveExperiment(automaticCopy: false) }
            .disabled(!lab.canSave)
            .keyboardShortcut("s")
            if !lab.symbolPalette.overrides.isEmpty {
                Button("Save v3 Copy with Automatic Colours…") { saveExperiment(automaticCopy: true) }
                    .disabled(!lab.canSave)
            }
            Divider()
            Menu("Export") {
                Button("PNG of Visible Cells…") { exportImage(fullPattern: false) }
                Button("PNG of Full Pattern (1 px/cell)…") { exportImage(fullPattern: true) }
                Divider()
                Button("Pattern Text…") { exportPattern() }
                Button("Rule Text…") {
                    ExportPanels.save(
                        data: Data(lab.ruleText.utf8), type: .plainText,
                        suggestedName: "\(lab.experimentName)-rule.txt")
                }
                Button("Growth Series CSV…") {
                    ExportPanels.save(
                        data: Data(lab.growthCSV().utf8), type: .commaSeparatedText,
                        suggestedName: "\(lab.experimentName)-growth.csv")
                }
                Button("Event Log Text…") {
                    ExportPanels.save(
                        data: Data(lab.eventLogText().utf8), type: .plainText,
                        suggestedName: "\(lab.experimentName)-events.txt")
                }
                .disabled(lab.logEntries.isEmpty)
            }
        }

        // Lab-only commands are greyed outside the Lab, the policy the
        // TopBar's pills already follow: an active ⌘R in Learn silently
        // reset a deep run with nothing on screen changing (review F197).
        // File and Export stay section-independent.
        let inLab = appState.selectedSection == .lab
        CommandMenu("Simulation") {
            // The same predicates as the transport bar (F144): a menu item
            // must never drive the engine in a state the bar greys out.
            Button(lab.isRunning ? "Pause" : "Play") { lab.playPause() }
                .keyboardShortcut("p")
                .disabled(!inLab || !lab.canPlayPause)
            Button("Step Forward") { lab.stepForward() }
                .keyboardShortcut("]")
                .disabled(!inLab || !lab.canStepForward)
            Button("Step Back") { lab.stepBackward() }
                .keyboardShortcut("[")
                .disabled(!inLab || !lab.canStepBack)
            Button("Run to Next Event") { lab.runToNextEvent() }
                .keyboardShortcut("e")
                .disabled(!inLab || !lab.canRunToEvent)
            Button(lab.runToEventInProgress ? "Stop Run to Event" : "Cancel Jump") {
                lab.cancelHeadless()
            }
            .keyboardShortcut(".")
            .disabled(!inLab || !lab.headlessInProgress)
            Divider()
            Button("Reset to Step 0") { lab.reset() }
                .keyboardShortcut("r")
                .disabled(!inLab || lab.rebuildInProgress || lab.strokeInProgress)
            Toggle("Max Speed", isOn: Bindable(lab).maxSpeed)
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(!inLab)
        }

        CommandGroup(after: .toolbar) {
            Divider()
            Button("Fit Pattern") { lab.fitCurrentPattern() }
                .keyboardShortcut("0")
                .disabled(!inLab)
            Button("Centre on Start") { lab.centreOnStart() }
                .disabled(!inLab)
            Button("Centre on Head") { lab.centreOnHead() }
                .disabled(!inLab)
            Toggle("Follow Head", isOn: Bindable(lab).followHead)
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!inLab)
            Divider()
            // ONE source for the modes the canvas can draw (F299/F300).
            Picker("View Mode", selection: Bindable(lab).viewMode) {
                ForEach(lab.availableViewModes) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .disabled(!inLab)
        }
    }

    private func saveExperiment(automaticCopy: Bool) {
        Task { @MainActor in
            // The experiment with its saved position and state (Q29):
            // a running experiment is paused first.
            guard let current = await lab.documentForSaving() else { return }
            let document = automaticCopy ? current.automaticPaletteCopy() : current
            let name = DocumentNaming.suggestedFileName(
                name: automaticCopy ? lab.experimentName + " (v3)" : lab.experimentName, rule: lab.ruleLabel, step: document.step)
            guard let url = ExportPanels.chooseSaveURL(type: .turmite, suggestedName: name)
            else { return }
            // The state is compressed and the JSON encoded off the main
            // actor, after the panel (F226); the write is atomic (F188).
            let produced = await Task.detached(priority: .userInitiated) {
                Result {
                    var out = document
                    out.state = out.state.flatMap(DocumentState.compress)
                    return try out.encoded()
                }
            }.value
            // An encode or write failure must be reported, never
            // swallowed (review F186: ⌘S silently did nothing).
            do {
                try produced.get().write(to: url, options: .atomic)
                appState.noteRecentDocument(url)
            } catch {
                lab.alertMessage = String(
                    localized: "The experiment could not be saved: \(String(describing: error))")
            }
        }
    }

    private func exportImage(fullPattern: Bool) {
        let session = lab
        Task { @MainActor in
            if let data = await session.exportImage(fullPattern: fullPattern) {
                ExportPanels.save(
                    data: data, type: .png,
                    suggestedName:
                        "\(session.experimentName)-\(session.stepCount)\(fullPattern ? "" : "-view").png"
                )
            } else {
                session.alertMessage = String(
                    localized:
                        "Nothing to export: the pattern is empty, no cells are visible, or the region exceeds the 64-megapixel cap. Exports draw symbol colours at 1 px/cell regardless of the view mode."
                )
            }
        }
    }

    private func exportPattern() {
        let session = lab
        Task { @MainActor in
            do {
                let text = try await session.controllerExportPatternText()
                ExportPanels.save(
                    data: Data(text.utf8), type: .plainText,
                    suggestedName: "\(session.experimentName)-\(session.stepCount).pattern.txt")
            } catch {
                session.alertMessage = String(localized: "Pattern export failed: \(String(describing: error))")
            }
        }
    }
}

extension LabSession {
    /// The world as §4.6 pattern text — after any build in flight has landed
    /// (post-batch review: an export during a build read the placeholder
    /// and saved a head marker alone).
    func controllerExportPatternText() async throws -> String {
        await settleRebuild()
        return try await controller.exportPatternText()
    }
}

// MARK: - Settings scene

struct SettingsView: View {
    @AppStorage(AppSettings.spawnCapKey) private var spawnCap = 1 << 20
    @AppStorage(AppSettings.softLimitKey) private var softGB = 2.0
    @AppStorage(AppSettings.hardLimitKey) private var hardGB = 4.0
    @AppStorage(AppSettings.defaultSpeedKey) private var defaultSpeed = -1.0
    @AppStorage(AppSettings.defaultZoomKey) private var defaultZoom = Camera.defaultZoom
    @AppStorage(AppSettings.surveyStepsKey) private var surveySteps = 6
    @AppStorage(AppSettings.surveyWallClockKey) private var surveyWallClock = 10.0

    // Committed values are normalised to what the accessors use (review
    // F248/F191: the pane showed 0 while the run used 1,048,576; the
    // read-side clamps stay as the backstop for `defaults write`).
    private func normalise() {
        if spawnCap < 1 {
            spawnCap = 1 << 20
        } else if spawnCap > 1 << 24 {
            spawnCap = 1 << 24
        }
        if !softGB.isFinite || softGB < 0.25 {
            softGB = 2
        } else if softGB > 1_024 {
            softGB = 1_024
        }
        if !hardGB.isFinite || hardGB < 0.5 {
            hardGB = 4
        } else if hardGB > 2_048 {
            hardGB = 2_048
        }
        if hardGB < softGB { hardGB = softGB }
        if !defaultZoom.isFinite || defaultZoom <= 0 {
            defaultZoom = Camera.defaultZoom
        } else if defaultZoom < Camera.minZoom {
            defaultZoom = Camera.minZoom
        } else if defaultZoom > Camera.maxZoom {
            defaultZoom = Camera.maxZoom
        }
        if !surveyWallClock.isFinite || surveyWallClock < 0.1 {
            surveyWallClock = 10
        } else if surveyWallClock > 3_600 {
            surveyWallClock = 3_600
        }
    }

    private static func rateLabel(_ exponent: Int) -> String {
        let value = pow(10.0, Double(exponent))
        return value.formatted(.number.notation(.compactName)) + " steps/s"
    }

    var body: some View {
        Form {
            Section("Simulation") {
                TextField(
                    "Spawn cap (heads)", value: $spawnCap, format: .number.grouping(.automatic)
                )
                .onSubmit(normalise)
                Text(
                    "Spawning rules stop creating heads at the cap: the run pauses when a cap episode begins (a resume continues with spawns suppressed, and pauses again only at the next new episode); an experiment that starts with more heads than the cap keeps them, and the cap then bounds spawning above that count. A document saved by a spawning rule, or a survey row, keeps the cap it was saved under. Accepted 1 … 16,777,216; default 1,048,576."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Section("Transport") {
                Picker("Speed at launch", selection: $defaultSpeed) {
                    Text("Max (unthrottled)").tag(-1.0)
                    ForEach(0..<9) { exponent in
                        Text(Self.rateLabel(exponent)).tag(Double(exponent))
                    }
                }
                Text(
                    "The step rate the Lab starts with. Once chosen here it applies at every launch — over a restored session's rate too; the slider and Max checkbox still change it any time."
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Canvas") {
                TextField(
                    "Default zoom (px/cell)", value: $defaultZoom,
                    format: .number.precision(.fractionLength(0...6))
                )
                .onSubmit(normalise)
                Text(
                    "The zoom a freshly loaded or reset experiment starts at, and the closest Fit comes when nothing is inked yet (a fresh world's track is its one start cell). The canvas zooms from 1/1024 to 128 pixels per cell, and this accepts the same range; default 16."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Section("Survey") {
                Picker("Default budget", selection: $surveySteps) {
                    Text("10⁴ steps").tag(4)
                    Text("10⁵ steps").tag(5)
                    Text("10⁶ steps").tag(6)
                    Text("10⁷ steps").tag(7)
                    Text("10⁸ steps").tag(8)
                }
                TextField("Wall-clock valve (s per rule)", value: $surveyWallClock, format: .number)
                    .onSubmit(normalise)
                Text("What a new survey starts with; the Survey section can change both per run. Valve 0.1 … 3,600 s.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Memory") {
                TextField("Soft threshold (GB)", value: $softGB, format: .number)
                    .onSubmit(normalise)
                TextField("Hard cap (GB)", value: $hardGB, format: .number)
                    .onSubmit(normalise)
                Text(
                    "At the soft threshold the run auto-pauses once and explains why; a deliberate resume runs on to the hard cap, which re-pauses every resume — never crashes. Soft 0.25 … 1,024 GB, hard at least the soft value and at most 2,048 GB; defaults 2 GB and 4 GB."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Text("The spawn cap, memory limits, default zoom and survey defaults apply when a run or survey restarts; the launch speed at the next launch.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .padding()
        .onAppear(perform: normalise)
        .onDisappear(perform: normalise)
    }
}
