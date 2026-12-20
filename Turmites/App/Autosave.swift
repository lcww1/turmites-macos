import AppKit
import Foundation
import TurmiteCore

/// Writes `AutosaveState` snapshots atomically every few seconds while the
/// app runs (a SIGKILL mid-run loses at most that interval) and once more
/// on normal termination; `restore` applies the last one at launch.
///
/// The main actor only assembles the state value and compares it with the
/// last one PERSISTED (ExperimentDocument is Equatable): an unchanged
/// session costs nothing, and a changed one is encoded and written in a
/// detached task, one in flight at a time (review F179: the full JSON
/// encode of a million-cell adopted pattern — 1.3 s — ran on the main actor
/// every 5 s, paused or running, in every section, for the rest of the
/// session). A failed write leaves the state unpersisted so the next tick
/// retries, and writes carry a sequence under a lock so the synchronous
/// terminate flush is never overwritten by an older write still in flight
/// (post-batch review). An idle session's snapshot carries the world's
/// saved state (Q29): taken once per world through `AutosaveState.plan`
/// and cached, so presentation changes and the terminate flush reuse it
/// (v3 review). The snapshot carries the canvas camera too, so the view
/// comes back as it was (author round, 2026-10-08).
@MainActor
final class Autosaver {
    private weak var appState: AppState?
    /// Stable stand-in for an unsaved experiment's creation date, so idle
    /// snapshots compare equal and skip the write.
    private let sessionStart = Date()
    /// The last state known to be on disk.
    private var lastPersisted: AutosaveState?
    /// The saved state last taken (or attempted) and the world it describes.
    private var stateCache: AutosaveState.SavedStateCache?
    /// The state a detached write is carrying right now.
    private var inFlight: AutosaveState?
    private var writeTask: Task<Void, Never>?
    private var pendingState: AutosaveState?
    private var nextSequence = 0
    private var loop: Task<Void, Never>?
    private var terminationObserver: NSObjectProtocol?
    /// Writes are ordered by sequence: an older write that a newer one has
    /// already overtaken is skipped, never renamed over it.
    private nonisolated static let writeLock = NSLock()
    private nonisolated(unsafe) static var lastWrittenSequence = 0

    nonisolated static var fileURL: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Turmites", isDirectory: true)
            .appendingPathComponent("autosave.json")
    }

    static func readState() -> AutosaveState? {
        guard let data = try? Data(contentsOf: fileURL),
            let state = try? JSONDecoder.turmiteAutosave.decode(AutosaveState.self, from: data),
            state.formatVersion <= AutosaveState.currentFormatVersion
        else { return nil }
        return state
    }

    init(appState: AppState) {
        self.appState = appState
    }

    func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                self?.snapshot()
            }
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            // The final flush must not inherit the mid-jump skip: a stale
            // file from before the jump could be a different experiment
            // (round-2 review). A mid-jump step is a valid, deterministic
            // resume point.
            MainActor.assumeIsolated { [weak self] in self?.snapshot(force: true) }
        }
    }

    /// The session as it stands, or nil while it is in a state that must
    /// not be persisted.
    private func currentState(force: Bool) -> AutosaveState? {
        guard let appState else { return nil }
        let lab = appState.lab
        // Mid-jump states are transient (a restore or landmark jump in
        // flight): snapshotting one would ratchet the saved session to
        // wherever the jump happened to be — including a *lower* step
        // during the restore itself. Keep the last settled state, except
        // on the terminate flush, where the current document at its
        // mid-jump step beats a stale pre-load file. A world build in
        // flight is transient the same way (the step is already 0, the
        // world not yet there).
        guard force || !(lab.jumpInProgress || lab.rebuildInProgress) else { return nil }
        // The blank fallback of a failed rebuild is transient too: persisting
        // it would overwrite the last good session (post-batch review).
        guard !lab.lastRebuildFailed, !lab.strokeInProgress else { return nil }
        // The launch restore has not landed and nothing has been persisted
        // since: the file on disk IS this session — its state blob included
        // — and the flush must not replace it with a step-0 snapshot of a
        // world still being built (v3 fix-layer review; F201's build-window
        // half). A later open's restore is substituted below instead.
        if force, lab.launchRestoreInFlight, lastPersisted == nil { return nil }
        // The document carries the step and, for a spawning rule, the cap
        // in force (Q29 — the engine's own, mirrored, so the autosave and
        // Save agree); the state blob, digest and cap latch of an idle
        // session are attached by the write.
        var document = lab.makeDocument(createdAtFallback: sessionStart)
        var step = lab.stepCount
        // The one mid-jump step the flush must NOT save as it stands: a
        // launch restore or a document open still re-running toward its
        // saved step. The session's position is that step (review F201 —
        // quitting six seconds into a deep replay silently ratcheted the
        // saved session down to wherever the replay had got).
        if force, let target = lab.restoreReplayTarget, step < target {
            step = target
            document.step = target
        }
        var snapshot = AutosaveState(
            formatVersion: AutosaveState.currentFormatVersion,
            document: document,
            step: step,
            viewMode: lab.viewMode.rawValue,
            followHead: lab.followHead,
            speedExponent: lab.speedExponent,
            maxSpeed: lab.maxSpeed,
            showProbeOverlay: lab.showProbeOverlay,
            showTruchetDiagonals: lab.showTruchetDiagonals,
            showHeads: lab.showHeads,
            showTrailAge: lab.showTrailAge,
            tintHeadsByState: lab.tintHeadsByState,
            showGridLines: lab.showGridLines,
            sidebarSection: (appState.selectedSection ?? .lab).rawValue,
            learnChapter: appState.learnChapter,
            log: lab.logNotes,
            headCapOverride: lab.headCapOverride,
            camera: AutosaveState.SavedCamera(lab.camera))
        snapshot.history = lab.historyRevision
        snapshot.probe = .init(centre: lab.probeCentre.rawValue, radius: lab.probeRadius,
            x: lab.probeCustomX, y: lab.probeCustomY)
        return snapshot
    }

    func snapshot(force: Bool = false) {
        guard let state = currentState(force: force) else { return }
        if force {
            // The terminate flush cannot wait for a task: one encode, now,
            // carrying the cached state when the world is still the cached
            // one (Q29: the flush never replaces a blob-carrying file with
            // a blob-less one). Its sequence is the newest, so a queued
            // older write becomes a no-op, and the lock orders it after one
            // already writing.
            let plan = AutosaveState.plan(
                for: state, lastPersisted: lastPersisted, idle: false, cache: stateCache)
            guard case .write(let out) = plan else { return }
            pendingState = nil
            nextSequence += 1
            if Self.write(out, sequence: nextSequence) { lastPersisted = out }
            return
        }
        guard inFlight == nil else {
            // One write in flight: the newest state follows it, planned
            // afresh against what that write persisted.
            pendingState = state
            return
        }
        execute(
            AutosaveState.plan(
                for: state, lastPersisted: lastPersisted, idle: sessionIsIdle, cache: stateCache),
            for: state)
    }

    private func execute(_ plan: AutosaveState.SnapshotPlan, for state: AutosaveState) {
        switch plan {
        case .skip:
            break
        case .write(let out):
            launchWrite(out)
        case .takeState:
            launchWriteWithState(state)
        }
    }

    /// Paused, no jump or search, no build in flight, a world that built,
    /// no pencil stroke between its first and last cell: the moment a state
    /// blob describes a settled session (Q29; v3 fix-layer review for the
    /// stroke — the world has the drawn cells before the initial condition
    /// does, and a blob taken then paired with the undrawn condition).
    private var sessionIsIdle: Bool {
        guard let lab = appState?.lab else { return false }
        return lab.transportMode == .idle && !lab.headlessInProgress && !lab.rebuildInProgress
            && !lab.lastRebuildFailed && !lab.transportBusy
    }

    /// The idle session's snapshot with its saved state: one actor hop for
    /// the checkpoint, the digest and the cap latch (dropped unless they
    /// describe exactly the snapshot's step), the checkpoint compressed off
    /// the main actor, the result cached for this world whatever it is,
    /// then the ordered write.
    private func launchWriteWithState(_ state: AutosaveState) {
        guard let lab = appState?.lab else { return }
        let observed = lab.controller
        nextSequence += 1
        let sequence = nextSequence
        inFlight = state
        writeTask = Task { [weak self] in
            var cache = AutosaveState.SavedStateCache(
                key: state.worldKey, state: nil, digest: nil, capAnnounced: nil)
            if let point = try? await observed.savePoint(
                digestCellValve: LabSession.digestCellValve,
                checkpointByteValve: DocumentState.rawByteValve),
                point.step == state.step
            {
                let blob = await Task.detached(priority: .utility) {
                    point.checkpoint.flatMap(DocumentState.compress)
                }.value
                cache = AutosaveState.SavedStateCache(
                    key: state.worldKey, state: blob,
                    digest: point.digest.map(ExperimentDocument.digestString),
                    // The latch travels with a spawning rule's cap (Q29).
                    capAnnounced: state.document.headCap == nil ? nil : point.capAnnounced)
            }
            guard let self else { return }
            self.stateCache = cache
            var carried = state
            carried.document.state = cache.state
            carried.document.digest = cache.digest
            carried.document.capAnnounced = cache.capAnnounced
            let final = carried
            let persisted = await Task.detached(priority: .utility) {
                Self.write(final, sequence: sequence)
            }.value
            // Main-actor isolated like the saver: no hop to finish.
            self.writeFinished(final, persisted: persisted)
        }
    }

    private func launchWrite(_ state: AutosaveState) {
        nextSequence += 1
        let sequence = nextSequence
        inFlight = state
        writeTask = Task.detached(priority: .utility) { [weak self] in
            let persisted = Self.write(state, sequence: sequence)
            await self?.writeFinished(state, persisted: persisted)
        }
    }

    private func writeFinished(_ state: AutosaveState, persisted: Bool) {
        inFlight = nil
        writeTask = nil
        if persisted { lastPersisted = state }
        if let next = pendingState {
            pendingState = nil
            execute(
                AutosaveState.plan(
                    for: next, lastPersisted: lastPersisted, idle: sessionIsIdle, cache: stateCache),
                for: next)
        }
    }

    /// Encodes and writes atomically (any thread), in sequence order. A
    /// write a newer sequence has already overtaken is skipped — nothing is
    /// lost, the newer state is on disk, but THIS state was not persisted,
    /// so it reports false (v3 review: an overtaken write was recorded as
    /// the file's content). A failure is logged — an encode that throws
    /// used to stop session restoration silently for the rest of the
    /// session (review F186) — and reported as false so the state stays
    /// unpersisted and the next tick retries.
    private nonisolated static func write(_ state: AutosaveState, sequence: Int) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard sequence > lastWrittenSequence else { return false }
        do {
            let data = try JSONEncoder.turmiteAutosave.encode(state)
            let url = fileURL
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            lastWrittenSequence = sequence
            return true
        } catch {
            NSLog("Turmites: autosave failed: \(error)")
            return false
        }
    }

    /// Applies a saved session at launch: experiment, step (an install of
    /// its saved state, or a jump — §4.3 determinism), view options, the
    /// camera, sidebar. Called once from AppState.init, before the periodic
    /// loop starts.
    static func restore(into appState: AppState) {
        guard let state = readState() else { return }
        let lab = appState.lab
        // A refused document (a hand-edited file, a future format) keeps
        // the default first-launch world rather than half a restore; a
        // document whose initial condition fails inside the rebuild falls
        // back to a blank world with its alert kept, and the jump below is
        // skipped by restoreJumpAndFit (review F189).
        guard lab.load(document: state.document) else {
            lab.alertMessage = nil
            return
        }
        // The document's cap in force rebuilt the world above; whether later
        // restarts keep it is the session's own override — nil puts a
        // Library experiment back under Settings, as it was (v3 review).
        lab.restoreHeadCapOverride(state.headCapOverride)
        // The document carried the notes and load() seeded them; the
        // top-level log only stands in for a snapshot whose document had
        // none (post-batch review: seeding both doubled the notes at every
        // launch).
        lab.seedNotes(state.fallbackNotes)
        if let mode = CanvasViewMode(rawValue: state.viewMode) { lab.viewMode = mode }
        // Settings' "Speed at launch" is a deliberate, persistent choice and
        // wins over the incidental last-session rate (review F181: the
        // picker only ever took effect when no autosave existed). An
        // untouched picker restores the last session's rate as before.
        if UserDefaults.standard.object(forKey: AppSettings.defaultSpeedKey) == nil {
            lab.speedExponent = min(max(state.speedExponent, 0), 8)
            lab.maxSpeed = state.maxSpeed
        }
        lab.followHead = state.followHead
        if let probe = state.probe, (0...Simulator.windowCensusMaxRadius).contains(probe.radius),
            let centre = LabSession.ProbeCentre(rawValue: probe.centre) {
            lab.probeCentre = centre
            lab.probeRadius = probe.radius
            lab.probeCustomX = probe.x
            lab.probeCustomY = probe.y
        }
        lab.showProbeOverlay = state.showProbeOverlay
        lab.showTruchetDiagonals = state.showTruchetDiagonals
        lab.showHeads = state.showHeads
        lab.showTrailAge = state.showTrailAge
        lab.tintHeadsByState = state.tintHeadsByState
        lab.showGridLines = state.showGridLines
        if let section = SidebarSection(rawValue: state.sidebarSection) {
            appState.selectedSection = section
        }
        appState.learnChapter = max(1, state.learnChapter)
        // The state's own step is the restore step (the embedded document's
        // `step` is equal by construction and `load` never jumps); a
        // snapshot that carries the state blob installed it in `load`, and
        // its digest (taken in the same hop) verifies the install or the
        // fallback replay like a document's (v3 review).
        // The view the session had comes back with it; an older snapshot
        // without a camera is framed by a fit once the world lands.
        lab.finishOpening(
            step: state.step, hasState: state.document.state != nil,
            expectedDigest: state.document.digestValue, budgetSeconds: 15, source: .autosave,
            camera: state.camera?.restored)
    }
}
