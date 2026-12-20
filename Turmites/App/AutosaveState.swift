import Foundation
import TurmiteCore

/// §7.7 session restoration (acceptance F: kill mid-run; relaunch; autosave
/// restores). Determinism (§4.3) makes the step count the whole run state,
/// so a snapshot is the experiment document plus the step and the view
/// options — restore is load + jump, or an install of the document's saved
/// state when an idle session carried one (Q29). Kept apart from the saver
/// so the pure codec and the saver's tick policy are unit-tested without
/// the app (fix phase Batch 4).
struct AutosaveState: Codable, Equatable, Sendable {
    static let currentFormatVersion = 1
    var formatVersion: Int
    var document: ExperimentDocument
    var step: UInt64
    var viewMode: String
    var followHead: Bool
    var speedExponent: Double
    var maxSpeed: Bool
    var showProbeOverlay: Bool
    var showTruchetDiagonals: Bool
    var showHeads: Bool
    var showTrailAge: Bool
    /// §5.1 per-state head tinting (review F306); absent in older snapshots.
    var tintHeadsByState: Bool
    /// §6.5 grid lines (review F239); absent in older snapshots.
    var showGridLines: Bool
    var sidebarSection: String
    var learnChapter: Int
    /// The Log tab's notes (review F194/F293); absent in older snapshots.
    var log: [LogNote]
    /// The Lab's own head-cap override — a survey row's budget or an opened
    /// document's cap — nil when Settings governs the experiment's spawn
    /// cap. The embedded document's `headCap` is the cap IN FORCE at the
    /// step, which the replay or install uses; this says whether later
    /// restarts keep it (Q29, v3 review). Absent in older snapshots.
    var headCapOverride: Int?
    /// The canvas camera as it stood — zoom and centre — so a relaunch
    /// reopens the view the session had (author round, 2026-10-08: nothing
    /// persisted the zoom, and a restored step-0 state was fitted to its
    /// home cell at 128 px/cell). Absent in older snapshots, which the
    /// opener frames with a fit once the world lands.
    var camera: SavedCamera?
    var probe: SavedProbe?
    struct SavedProbe: Codable, Equatable, Sendable {
        let centre: String
        let radius: Int
        let x: String
        let y: String
    }
    // Optional for older files. Used only for comparisons within one process.
    var history: HistoryRevision?
    struct HistoryRevision: Codable, Equatable, Sendable {
        let rebuild: Int
        let generation: UInt64
    }

    init(
        formatVersion: Int, document: ExperimentDocument, step: UInt64, viewMode: String,
        followHead: Bool, speedExponent: Double, maxSpeed: Bool, showProbeOverlay: Bool,
        showTruchetDiagonals: Bool, showHeads: Bool, showTrailAge: Bool,
        tintHeadsByState: Bool = false, showGridLines: Bool = false,
        sidebarSection: String, learnChapter: Int,
        log: [LogNote] = [], headCapOverride: Int? = nil, camera: SavedCamera? = nil
    ) {
        self.formatVersion = formatVersion
        self.document = document
        self.step = step
        self.viewMode = viewMode
        self.followHead = followHead
        self.speedExponent = speedExponent
        self.maxSpeed = maxSpeed
        self.showProbeOverlay = showProbeOverlay
        self.showTruchetDiagonals = showTruchetDiagonals
        self.showHeads = showHeads
        self.showTrailAge = showTrailAge
        self.tintHeadsByState = tintHeadsByState
        self.showGridLines = showGridLines
        self.sidebarSection = sidebarSection
        self.learnChapter = learnChapter
        self.log = log
        self.headCapOverride = headCapOverride
        self.camera = camera
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try container.decode(Int.self, forKey: .formatVersion)
        document = try container.decode(ExperimentDocument.self, forKey: .document)
        step = try container.decode(UInt64.self, forKey: .step)
        viewMode = try container.decode(String.self, forKey: .viewMode)
        followHead = try container.decode(Bool.self, forKey: .followHead)
        speedExponent = try container.decode(Double.self, forKey: .speedExponent)
        maxSpeed = try container.decode(Bool.self, forKey: .maxSpeed)
        showProbeOverlay = try container.decode(Bool.self, forKey: .showProbeOverlay)
        showTruchetDiagonals = try container.decode(Bool.self, forKey: .showTruchetDiagonals)
        showHeads = try container.decode(Bool.self, forKey: .showHeads)
        // Absent in snapshots written before the trail-age overlay existed.
        showTrailAge = try container.decodeIfPresent(Bool.self, forKey: .showTrailAge) ?? false
        tintHeadsByState = try container.decodeIfPresent(Bool.self, forKey: .tintHeadsByState) ?? false
        showGridLines = try container.decodeIfPresent(Bool.self, forKey: .showGridLines) ?? false
        sidebarSection = try container.decode(String.self, forKey: .sidebarSection)
        learnChapter = try container.decode(Int.self, forKey: .learnChapter)
        log = try container.decodeIfPresent([LogNote].self, forKey: .log) ?? []
        headCapOverride = try container.decodeIfPresent(Int.self, forKey: .headCapOverride)
        // A camera that does not read (a hand-edited field, a shape a later
        // build changed) loses the view, never the session (capped pass of
        // the camera change).
        probe = try? container.decode(SavedProbe.self, forKey: .probe)
        history = try? container.decode(HistoryRevision.self, forKey: .history)
        camera = (try? container.decodeIfPresent(SavedCamera.self, forKey: .camera)) ?? nil
    }

    /// The camera as persisted: plain numbers under their own keys,
    /// validated on the way back in — a hand-edited or crafted file must
    /// never reach the renderer with a NaN, an infinity, a zoom outside the
    /// canvas's range or a centre beyond the grid.
    struct SavedCamera: Codable, Equatable, Sendable {
        var centerX: Double
        var centerY: Double
        var pixelsPerCell: Double

        /// The camera to show, or nil when the fields are not one this app
        /// can show: the zoom is clamped into the canvas's range; the centre
        /// must lie inside the Int32 grid (a point past its edge names no
        /// cell).
        var restored: Camera? {
            let edge = Double(Int32.max) + 1
            guard centerX.isFinite, centerY.isFinite, pixelsPerCell.isFinite,
                abs(centerX) <= edge, abs(centerY) <= edge
            else { return nil }
            var camera = Camera()
            camera.center = SIMD2(centerX, centerY)
            camera.pixelsPerCell = min(max(pixelsPerCell, Camera.minZoom), Camera.maxZoom)
            return camera
        }
    }
}

extension AutosaveState.SavedCamera {
    /// The live camera, or nil when it holds a value no file can carry (a
    /// non-finite number — the encoder refuses it, and a session that
    /// cannot be persisted is worse than one restored without its view).
    /// The centre is rounded to 1/1024 cell — an eighth of a pixel at the
    /// closest zoom — so a follow glide settling toward the head does not
    /// make every tick's snapshot a change.
    init?(_ camera: Camera) {
        guard camera.center.x.isFinite, camera.center.y.isFinite, camera.pixelsPerCell.isFinite
        else { return nil }
        centerX = (camera.center.x * 1_024).rounded() / 1_024
        centerY = (camera.center.y * 1_024).rounded() / 1_024
        pixelsPerCell = camera.pixelsPerCell
    }
}

extension AutosaveState {
    /// The saver's change key (Q29): the snapshot without the fields the
    /// saved-state hop fills in — the blob, its digest and the cap latch —
    /// so a tick that only re-attaches them is not a change. The camera IS
    /// in it: a pan or a zoom is written (with the cached blob, no hop).
    var changeKey: AutosaveState {
        var copy = self
        copy.document.state = nil
        copy.document.digest = nil
        copy.document.capAnnounced = nil
        return copy
    }

    /// What determines the world at the snapshot's step: the document's
    /// dynamical fields plus the step and the live history revision. An
    /// algebraic rewind keeps visits even when the digest repeats. Capture
    /// again only when the world moved (v3 review: every presentation
    /// change — a Learn chapter, an overlay — re-serialized and
    /// re-compressed the whole world).
    struct WorldKey: Equatable, Sendable {
        let rule: String
        let initial: InitialCondition
        let topology: Topology
        let headCap: Int?
        let step: UInt64
        let history: HistoryRevision?
    }

    var worldKey: WorldKey {
        WorldKey(
            rule: document.rule, initial: document.initial, topology: document.topology,
            headCap: document.headCap, step: step, history: history)
    }

    /// The saved state last taken — or attempted — for a world. Nil fields
    /// mean the hop yielded none (a world past the valve, a step race);
    /// recorded all the same, so the same world is not attempted again on
    /// every tick (v3 review: a paused world past the valve rewrote the
    /// file every 5 s for the rest of the session).
    struct SavedStateCache: Equatable, Sendable {
        let key: WorldKey
        let state: Data?
        let digest: String?
        let capAnnounced: Bool?
    }

    enum SnapshotPlan: Equatable {
        /// Nothing changed, and the world's state is settled.
        case skip
        /// Write this snapshot — the cached state attached when its world
        /// is the snapshot's.
        case write(AutosaveState)
        /// Take the world's state in one actor hop, then write with it.
        case takeState
    }

    /// The saver's decision for one tick (pure, so the hostless tests drive
    /// it across ticks): an idle session whose world is not the cached one
    /// takes its state once, whatever the outcome; a changed snapshot is
    /// written with the cached state when the world still matches — so a
    /// presentation-only change never re-serializes the world, and the
    /// terminate flush carries the blob forward instead of replacing the
    /// blob-carrying file with a blob-less one (v3 review).
    static func plan(
        for state: AutosaveState, lastPersisted: AutosaveState?, idle: Bool,
        cache: SavedStateCache?
    ) -> SnapshotPlan {
        if idle, cache?.key != state.worldKey { return .takeState }
        guard state.changeKey != lastPersisted?.changeKey else { return .skip }
        var out = state
        if let cache, cache.key == state.worldKey {
            out.document.state = cache.state
            out.document.digest = cache.digest
            out.document.capAnnounced = cache.capAnnounced
        }
        return .write(out)
    }

    /// The notes to seed AFTER the document's own were seeded by the load:
    /// the document is the carrier, and the top-level `log` stands in only
    /// for a snapshot whose document carried none (post-batch review of
    /// Batch 4: seeding both doubled the notes at every launch).
    var fallbackNotes: [LogNote] { document.log.isEmpty ? log : [] }
}

extension JSONEncoder {
    static var turmiteAutosave: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var turmiteAutosave: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
