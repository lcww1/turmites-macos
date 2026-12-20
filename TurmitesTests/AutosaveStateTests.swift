import Foundation
import Testing
import TurmiteCore
@testable import TurmitesLogic

/// §7.7's autosave codec (fix phase Batch 4): older snapshots decode with
/// defaults for the fields added since, the state round-trips, and equality
/// is the change key the saver skips unchanged sessions on (F179).
@Suite struct AutosaveStateTests {
    private func sample() -> AutosaveState {
        AutosaveState(
            formatVersion: AutosaveState.currentFormatVersion,
            document: ExperimentDocument(
                name: "RL", rule: "RL", notes: "n",
                log: [LogNote(step: 7, text: "note")],
                createdAt: Date(timeIntervalSince1970: 1_755_000_000)),
            step: 11_200, viewMode: "Symbols", followHead: true, speedExponent: 4,
            maxSpeed: false, showProbeOverlay: false, showTruchetDiagonals: false,
            showHeads: true, showTrailAge: true, tintHeadsByState: true,
            sidebarSection: "Lab", learnChapter: 3,
            log: [LogNote(step: 7, text: "note")])
    }

    @Test func roundTrip() throws {
        let state = sample()
        let data = try JSONEncoder.turmiteAutosave.encode(state)
        let decoded = try JSONDecoder.turmiteAutosave.decode(AutosaveState.self, from: data)
        #expect(decoded == state)
    }

    @Test func customColoursPersistWithoutTakingANewCheckpoint() throws {
        var state = sample()
        let swatch = SymbolColour(index: 1, red: 0, green: 114, blue: 178)
        state.document = ExperimentDocument(name: "RL", rule: "RL", symbolColours: [swatch],
            notes: "n", log: state.log, createdAt: state.document.createdAt)
        var original = state
        original.document = state.document.automaticPaletteCopy()
        let cache = AutosaveState.SavedStateCache(key: original.worldKey, state: Data([1, 2, 3]),
            digest: "0123456789abcdef", capAnnounced: false)
        #expect(original.worldKey == state.worldKey)
        guard case .write(let update) = AutosaveState.plan(
            for: state, lastPersisted: original, idle: true, cache: cache)
        else { Issue.record("A committed colour should reuse the cached checkpoint"); return }
        let data = try JSONEncoder.turmiteAutosave.encode(update)
        let saved = try JSONDecoder.turmiteAutosave.decode(AutosaveState.self, from: data)
        #expect(saved.document.formatVersion == 4 && saved.document.symbolColours == [swatch])
        #expect(saved.document.state == cache.state && saved.document.digest == cache.digest)
        #expect(AutosaveState.plan(for: state, lastPersisted: saved, idle: true, cache: cache) == .skip)
    }

    /// A snapshot from before trail-age, head tinting and notes existed.
    @Test func olderSnapshotDecodesWithDefaults() throws {
        let data = try JSONEncoder.turmiteAutosave.encode(sample())
        var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        for key in ["showTrailAge", "tintHeadsByState", "log", "headCapOverride", "camera"] {
            object.removeValue(forKey: key)
        }
        var document = object["document"] as! [String: Any]
        document.removeValue(forKey: "log")
        document["formatVersion"] = 1
        object["document"] = document
        let older = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder.turmiteAutosave.decode(AutosaveState.self, from: older)
        #expect(!decoded.showTrailAge && !decoded.tintHeadsByState && decoded.log.isEmpty)
        #expect(decoded.headCapOverride == nil)
        #expect(decoded.camera == nil)
        #expect(decoded.document.log.isEmpty && decoded.document.formatVersion == 1)
        #expect(decoded.step == 11_200 && decoded.sidebarSection == "Lab")
    }

    @Test func rewindAndResetInvalidateTheCachedTrack() throws {
        var state = sample()
        state.history = .init(rebuild: 1, generation: 1)
        let cache = AutosaveState.SavedStateCache(key: state.worldKey, state: Data([1]), digest: nil, capAnnounced: nil)
        var sameStep = state
        sameStep.history = .init(rebuild: 1, generation: 3)
        #expect(AutosaveState.plan(for: sameStep, lastPersisted: state, idle: true, cache: cache) == .takeState)
        sameStep.history = .init(rebuild: 2, generation: 1)
        #expect(AutosaveState.plan(for: sameStep, lastPersisted: state, idle: true, cache: cache) == .takeState)
        sameStep.probe = .init(centre: "Custom", radius: 5, x: "-6", y: "426")
        let data = try JSONEncoder.turmiteAutosave.encode(sameStep)
        #expect(try JSONDecoder.turmiteAutosave.decode(AutosaveState.self, from: data) == sameStep)
    }

    @Test func equalityIsTheChangeKey() {
        let state = sample()
        var same = sample()
        #expect(state == same)
        same.step += 1
        #expect(state != same)
        var noted = sample()
        noted.log.append(LogNote(step: 8, text: "another"))
        #expect(state != noted)
    }

    /// The change key strips what the saved-state hop fills in (Q29, v3
    /// review): a snapshot that only re-attaches the blob, its digest or the
    /// cap latch is not a change; a moved step or a changed override is.
    @Test func theChangeKeyIgnoresTheHopFields() {
        var carried = sample()
        carried.document.state = Data([1, 2, 3])
        carried.document.digest = "0123456789abcdef"
        carried.document.capAnnounced = true
        #expect(carried.changeKey == sample().changeKey)
        #expect(carried != sample())
        var stepped = carried
        stepped.step += 1
        #expect(stepped.changeKey != carried.changeKey)
        var overridden = carried
        overridden.headCapOverride = 64
        #expect(overridden.changeKey != carried.changeKey)
    }

    /// The world key is the document's dynamical fields plus the step; the
    /// presentation fields and the metadata are not in it.
    @Test func theWorldKeyIsTheDynamicalFields() {
        let state = sample()
        var presentation = state
        presentation.learnChapter = 9
        presentation.showHeads = false
        presentation.log.append(LogNote(step: 1, text: "x"))
        presentation.document.notes = "edited"
        presentation.document.name = "renamed"
        #expect(presentation.worldKey == state.worldKey)
        var moved = state
        moved.step += 1
        #expect(moved.worldKey != state.worldKey)
        var recapped = state
        recapped.document.headCap = 4_096
        #expect(recapped.worldKey != state.worldKey)
        var rewrapped = state
        rewrapped.document.topology = .torus(width: 64, height: 64)
        #expect(rewrapped.worldKey != state.worldKey)
    }

    /// The saver's tick policy (v3 review): an idle world takes its state
    /// once, whatever the hop yields; presentation changes and the terminate
    /// flush reuse the cached state instead of re-serializing the world or
    /// dropping the blob; an unchanged session is never rewritten, a world
    /// past the valve included.
    @Test func thePlanTakesTheStateOncePerWorld() throws {
        let state = sample()
        // The first idle tick, nothing cached: take the state.
        #expect(AutosaveState.plan(for: state, lastPersisted: nil, idle: true, cache: nil) == .takeState)
        // Not idle (running, a jump, a build, a pencil stroke in progress):
        // never a hop, whatever the cache — a blob-less write at most.
        guard case .write(let unsettled) = AutosaveState.plan(for: state, lastPersisted: nil, idle: false, cache: nil)
        else {
            Issue.record("an unsettled session writes without a hop")
            return
        }
        #expect(unsettled.document.state == nil)
        // The hop yielded a blob and the write carried it.
        let cache = AutosaveState.SavedStateCache(
            key: state.worldKey, state: Data([7]), digest: "00000000000000ff", capAnnounced: nil)
        var persisted = state
        persisted.document.state = Data([7])
        persisted.document.digest = "00000000000000ff"
        // An unchanged idle tick: nothing.
        #expect(AutosaveState.plan(for: state, lastPersisted: persisted, idle: true, cache: cache) == .skip)
        // A presentation change: written with the cached blob, no hop.
        var turned = state
        turned.learnChapter = 7
        let turnedPlan = AutosaveState.plan(for: turned, lastPersisted: persisted, idle: true, cache: cache)
        guard case .write(let out) = turnedPlan else {
            Issue.record("a presentation change writes: \(turnedPlan)")
            return
        }
        #expect(out.document.state == Data([7]) && out.document.digest == "00000000000000ff")
        #expect(out.learnChapter == 7)
        // The terminate flush (no hop possible) carries the blob forward too.
        var flushed = turned
        flushed.showHeads = false
        let flushPlan = AutosaveState.plan(for: flushed, lastPersisted: out, idle: false, cache: cache)
        guard case .write(let flush) = flushPlan else {
            Issue.record("the flush writes: \(flushPlan)")
            return
        }
        #expect(flush.document.state == Data([7]))
        // The world moved while running: a blob-less write, no hop.
        var running = state
        running.step += 100
        let runningPlan = AutosaveState.plan(for: running, lastPersisted: flush, idle: false, cache: cache)
        guard case .write(let plain) = runningPlan else {
            Issue.record("a running session writes: \(runningPlan)")
            return
        }
        #expect(plain.document.state == nil && plain.document.digest == nil)
        // Paused at the new step: a new world, take its state once …
        #expect(AutosaveState.plan(for: running, lastPersisted: plain, idle: true, cache: cache) == .takeState)
        // … and when the hop yields nothing (a world past the valve) the
        // attempt is still recorded: the unchanged session is not rewritten
        // on every tick, and a later change is written without a blob.
        let empty = AutosaveState.SavedStateCache(
            key: running.worldKey, state: nil, digest: nil, capAnnounced: nil)
        #expect(AutosaveState.plan(for: running, lastPersisted: plain, idle: true, cache: empty) == .skip)
        var noted = running
        noted.log.append(LogNote(step: 1, text: "n"))
        let notedPlan = AutosaveState.plan(for: noted, lastPersisted: plain, idle: true, cache: empty)
        guard case .write(let later) = notedPlan else {
            Issue.record("a changed session writes: \(notedPlan)")
            return
        }
        #expect(later.document.state == nil)
    }

    /// The camera travels with the snapshot (author round, 2026-10-08):
    /// plain numbers under their own keys, equal after a round trip, and a
    /// change — a pan or a zoom is written by the saver, with the cached
    /// blob and no hop, because the world did not move.
    @Test func theCameraRoundTripsAndIsAChange() throws {
        var state = sample()
        var camera = Camera()
        camera.center = SIMD2(3.5, -2.5)
        camera.pixelsPerCell = 32
        state.camera = AutosaveState.SavedCamera(camera)
        let data = try JSONEncoder.turmiteAutosave.encode(state)
        let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let saved = try #require(object["camera"] as? [String: Any])
        #expect(saved["centerX"] as? Double == 3.5 && saved["centerY"] as? Double == -2.5)
        #expect(saved["pixelsPerCell"] as? Double == 32)
        let decoded = try JSONDecoder.turmiteAutosave.decode(AutosaveState.self, from: data)
        #expect(decoded == state)
        #expect(decoded.camera?.restored == camera)
        var panned = state
        camera.center.x += 4
        panned.camera = AutosaveState.SavedCamera(camera)
        #expect(panned.changeKey != state.changeKey)
        #expect(panned.worldKey == state.worldKey)
        let cache = AutosaveState.SavedStateCache(
            key: state.worldKey, state: Data([7]), digest: "00000000000000ff", capAnnounced: nil)
        let plan = AutosaveState.plan(for: panned, lastPersisted: state, idle: true, cache: cache)
        guard case .write(let out) = plan else {
            Issue.record("a moved camera writes: \(plan)")
            return
        }
        #expect(out.document.state == Data([7]) && out.camera == panned.camera)
    }

    /// A camera object that does not read — a key missing, a wrong type, a
    /// non-object — loses the view and nothing else: the experiment, the
    /// step and the state stay (capped pass of the camera change).
    @Test func aMalformedCameraLosesOnlyTheView() throws {
        var state = sample()
        state.document.state = Data([1, 2, 3])
        let data = try JSONEncoder.turmiteAutosave.encode(state)
        for broken: Any in [["centerX": 0.0], ["centerX": "a", "centerY": 0.0, "pixelsPerCell": 16.0], 7, [1, 2, 3]] {
            var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            object["camera"] = broken
            let crafted = try JSONSerialization.data(withJSONObject: object)
            let decoded = try JSONDecoder.turmiteAutosave.decode(AutosaveState.self, from: crafted)
            #expect(decoded.camera == nil)
            #expect(decoded.step == 11_200 && decoded.document.state == Data([1, 2, 3]))
            #expect(decoded.document.rule == "RL" && decoded.log.count == 1)
        }
    }

    /// A saved camera is data: rounded to 1/1024 cell when taken (a follow
    /// glide settling toward the head must not make every tick a change),
    /// never taken from a camera no file can carry, and validated on the way
    /// back — a crafted or hand-edited file never reaches the renderer with
    /// a NaN, an infinity, an out-of-range zoom or a centre beyond the grid.
    @Test func aSavedCameraIsRoundedAndValidated() throws {
        var camera = Camera()
        camera.center = SIMD2(100.25, -7.75)
        camera.pixelsPerCell = 2
        let saved = try #require(AutosaveState.SavedCamera(camera))
        #expect(saved.restored == camera)
        var drifted = camera
        drifted.center.x += 1.0 / 4_096
        #expect(AutosaveState.SavedCamera(drifted) == saved)
        drifted.center.x += 1.0 / 1_024
        #expect(AutosaveState.SavedCamera(drifted) != saved)
        var broken = camera
        broken.center.y = .nan
        #expect(AutosaveState.SavedCamera(broken) == nil)
        broken = camera
        broken.pixelsPerCell = .infinity
        #expect(AutosaveState.SavedCamera(broken) == nil)
        typealias Saved = AutosaveState.SavedCamera
        #expect(Saved(centerX: .nan, centerY: 0, pixelsPerCell: 16).restored == nil)
        #expect(Saved(centerX: 0, centerY: -.infinity, pixelsPerCell: 16).restored == nil)
        #expect(Saved(centerX: 0, centerY: 0, pixelsPerCell: .nan).restored == nil)
        #expect(Saved(centerX: 1e300, centerY: 0, pixelsPerCell: 16).restored == nil)
        #expect(Saved(centerX: 0, centerY: Double(Int32.max) + 2, pixelsPerCell: 16).restored == nil)
        #expect(Saved(centerX: 0, centerY: Double(Int32.min), pixelsPerCell: 16).restored != nil)
        #expect(Saved(centerX: 0, centerY: 0, pixelsPerCell: 0).restored?.pixelsPerCell == Camera.minZoom)
        #expect(Saved(centerX: 0, centerY: 0, pixelsPerCell: -5).restored?.pixelsPerCell == Camera.minZoom)
        #expect(Saved(centerX: 0, centerY: 0, pixelsPerCell: 1e9).restored?.pixelsPerCell == Camera.maxZoom)
        #expect(Saved(centerX: 0, centerY: 0, pixelsPerCell: 24).restored?.pixelsPerCell == 24)
    }

    /// Post-batch review: the document carries the notes and the load seeds
    /// them; the top-level log is only a fallback, so a restore never seeds
    /// the same notes twice.
    @Test func fallbackNotesSeedOnlyWhenTheDocumentHasNone() {
        let both = sample()
        #expect(both.document.log == both.log)
        #expect(both.fallbackNotes.isEmpty)
        var documentless = sample()
        documentless.document.log = []
        #expect(documentless.fallbackNotes == documentless.log)
        var neither = sample()
        neither.document.log = []
        neither.log = []
        #expect(neither.fallbackNotes.isEmpty)
    }
}
