import Foundation
import MetalKit
import SwiftUI
import TurmiteCore

/// The Metal canvas pipeline (SPEC.md §5): an rg8Uint index texture window
/// (symbol + track bit) sampled through a palette, re-centred as the camera
/// or the followed head leaves it, plus instanced head sprites.
@MainActor
final class MetalGridRenderer: NSObject, MTKViewDelegate {
    /// Uniform layouts mirrored from ShaderSource.swift (field order and
    /// alignments must match the MSL structs exactly).
    private struct GridUniforms {
        var viewSize: SIMD2<Float>
        var cameraCenter: SIMD2<Float>
        var pixelsPerCell: Float
        var viewMode: UInt32
        var textureOrigin: SIMD2<Int32>
        var windowSide: UInt32
        var coarseOrigin: SIMD2<Int32>
        var coarseScale: UInt32
        var useCoarse: UInt32
        var truchetLeftMask: UInt32
        var truchetParity: UInt32
        var overlayDiagonals: UInt32
        var trailOverlay: UInt32
        var currentAge: UInt32
        var truchetLeftMaskHi: UInt32
        var gridLines: UInt32
        var trackColor: SIMD4<Float>
        var background: SIMD4<Float>
        var inkColor: SIMD4<Float>
        var faintColor: SIMD4<Float>
        var accentColor: SIMD4<Float>
    }
    private struct HeadInstance {
        var position: SIMD2<Float>
        var angle: Float
        var state: UInt32
    }
    private struct HeadUniforms {
        var viewSize: SIMD2<Float>
        var cameraCenter: SIMD2<Float>
        var pixelsPerCell: Float
        var spriteSizePixels: Float
        var fill: SIMD4<Float>
        var outline: SIMD4<Float>
        var tintByState: UInt32
    }

    static let windowSide = 4096
    static let maxRenderedHeads = 100_000

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let gridPipeline: MTLRenderPipelineState
    private let headPipeline: MTLRenderPipelineState
    private let worldTexture: MTLTexture
    private let coarse: CoarseOverview?
    /// Replaced wholesale on a palette change (review F173: the one shared
    /// buffer was rewritten in place while frames were in flight; the
    /// in-flight command buffers retain the buffer they encoded).
    private var paletteBuffer: MTLBuffer
    /// Head instances are written by the CPU every frame while up to two
    /// earlier frames may still be in flight on the GPU — a single shared
    /// buffer let a late frame render NEW head positions against its OLD
    /// camera uniforms (uniforms are copied at encode; the buffer is not),
    /// which at high step rates ping-ponged the sprite by a full pull
    /// stride on alternating frames (video-measured, session 8). Ring of 3
    /// + semaphore, the standard Metal frame-pacing pattern.
    private var headBuffers: [MTLBuffer]
    private var headBufferIndex = 0
    private let headBufferSemaphore = DispatchSemaphore(value: 3)
    /// Persistent staging buffers for the blit queue, a ring of three
    /// gated like the head buffers (review F176: a fresh MTLBuffer of the
    /// whole arena was allocated and copied every frame — ~25 MB per frame
    /// at Max follow). Grown on demand and shrunk again after sustained
    /// overshoot (post-batch review: a window top-up stages up to ~100 MB
    /// in one frame, and a slot kept at that size for the session held
    /// ~450 MB across the six slots, invisible to the §7.8 policy).
    private struct StagingRing {
        var buffers: [MTLBuffer?] = [nil, nil, nil]
        /// Consecutive acquisitions in which the slot held over four times
        /// the need.
        var overshoot = [0, 0, 0]
        var count: Int { buffers.count }
        mutating func release() {
            buffers = [nil, nil, nil]
            overshoot = [0, 0, 0]
        }
    }
    private var stagingRing = StagingRing()
    private var ageStagingRing = StagingRing()
    private var stagingBufferIndex = 0
    private let stagingSemaphore = DispatchSemaphore(value: 3)
    /// Fine-window span limit in cells (with margin); beyond it the coarse
    /// overview level renders instead (the Lab's Difference zoom hint reads
    /// it too).
    static let fineSpanLimit = 3800.0

    /// World cell of texel (0,0), 64-aligned.
    private var windowOrigin = SIMD2<Int32>(-2048, -2048)

    // State pushed from LabSession before each frame.
    //
    // The renderer must NOT store a WorldMirror: the tile dictionary is a
    // copy-on-write value, and a second long-lived reference forces a full
    // dictionary copy (~80k entries on long runs) on the main thread at
    // every world update — the UI wedge the author hit at ~1.3×10⁸ steps.
    // Instead it keeps only the head list and borrows the session's mirror
    // transiently (single owner between borrows → in-place mutation).
    var worldSource: (() -> WorldMirror?)?
    private var latestHeads: [Head] = []
    var camera = Camera()
    /// True while the session's follow drives the camera: draw() then runs
    /// the critically damped tracker over the pull samples for smooth motion.
    var followInterpolation = false
    private var followTrackerSeeded = false
    private var followDisplayCenter = SIMD2<Double>(0, 0)
    private var followDisplayVelocity = SIMD2<Double>(0, 0)
    /// The zoom the tracker seeded at: a zoom write renders raw (the crisp
    /// anchor of pre-tracker builds) and reseeds — review finding.
    private var followDisplayPPC = 0.0
    private var lastFrameTime = ContinuousClock.now
    private var cameraSampleTime = ContinuousClock.now
    private var cameraSampleInterval = 1.0 / 30

    /// Called by the session once per follow-mode PULL (camera moved or
    /// not): measures the pull cadence that sets the tracker's ω. Explicit
    /// on purpose — inferring cadence from camera writes let pan/zoom
    /// gesture streams pollute it, and dead-zone rest (no camera writes)
    /// starved it (review findings). Gaps past 1 s keep the last cadence
    /// (a resume after idle is not a cadence).
    func recordFollowSample() {
        let now = ContinuousClock.now
        let dt = cameraSampleTime.duration(to: now)
        let seconds =
            Double(dt.components.seconds) + Double(dt.components.attoseconds) * 1e-18
        if seconds > 0.004 {
            if seconds < 1.0 { cameraSampleInterval = seconds }
            cameraSampleTime = now
        }
    }
    var palette = Palettes.paper {
        didSet { if palette != oldValue { uploadPalette() } }
    }
    var viewMode: CanvasViewMode = .symbols
    var showHeads = true
    var tintHeadsByState = false
    /// Draw-time safety for follow mode: every rendered frame clamps its own
    /// camera so the followed head stays in view, even when upstream pulls
    /// stall (event-tracking mode starves the session's pipeline).
    /// Truchet parameters (§5.2): (leftMask, parityPhase); nil disables the
    /// mode (the shader gets Symbols instead).
    var truchet: (leftMask: UInt64, parity: UInt32)?
    var truchetDiagonals = false
    /// §6.5 grid lines (review F239).
    var showGridLines = false
    /// The perturbed twin's heads (§6.4 comparison) — drawn translucent.
    var twinHeads: [Head] = []
    /// Difference masks by region origin (bit per cell, §6.4), merged into
    /// the texture's g-channel bit 1 at upload time.
    /// §6.4 difference regions by origin, each with its own extent (a torus
    /// publishes edge-clipped blocks — post-batch review: a fixed 64×64
    /// blank read a clipped mask past its end).
    private var diffMasks: [CellCoord: DifferenceTile] = [:]

    // Diagnostics (headless harness + perf triage; no app UI reads these).
    var debugWorldTexture: MTLTexture { worldTexture }
    var debugWindowOrigin: SIMD2<Int32> { windowOrigin }
    private(set) var debugRecentreCount = 0
    private(set) var debugStagedBytesTotal = 0

    init?(preferredDevice: MTLDevice? = nil) {
        guard let device = preferredDevice ?? MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue()
        else { return nil }
        self.device = device
        self.queue = queue

        do {
            let library = try device.makeLibrary(source: ShaderSource.metal, options: nil)
            let grid = MTLRenderPipelineDescriptor()
            grid.vertexFunction = library.makeFunction(name: "fullscreenVertex")
            grid.fragmentFunction = library.makeFunction(name: "gridFragment")
            grid.colorAttachments[0].pixelFormat = .bgra8Unorm
            gridPipeline = try device.makeRenderPipelineState(descriptor: grid)

            let head = MTLRenderPipelineDescriptor()
            head.vertexFunction = library.makeFunction(name: "headVertex")
            head.fragmentFunction = library.makeFunction(name: "headFragment")
            head.colorAttachments[0].pixelFormat = .bgra8Unorm
            // Alpha blending so the comparison twin's heads read translucent.
            head.colorAttachments[0].isBlendingEnabled = true
            head.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            head.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            head.colorAttachments[0].sourceAlphaBlendFactor = .one
            head.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            headPipeline = try device.makeRenderPipelineState(descriptor: head)
        } catch {
            return nil
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg8Uint, width: Self.windowSide, height: Self.windowSide,
            mipmapped: false)
        // .renderTarget: clears run as render-pass load actions (free on
        // Apple-silicon tile memory) instead of multi-MB zero-buffer blits.
        descriptor.usage = [.shaderRead, .renderTarget]
        // Private storage: every write reaches the texture through the blit
        // queue below, ordered against rendering in the same command buffer
        // — the M2-era single-frame tear (CPU `replace` racing an in-flight
        // frame) is gone.
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor),
            let paletteBuffer = device.makeBuffer(
                length: 256 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
            let headBuffer0 = device.makeBuffer(
                length: Self.maxRenderedHeads * MemoryLayout<HeadInstance>.stride,
                options: .storageModeShared),
            let headBuffer1 = device.makeBuffer(
                length: Self.maxRenderedHeads * MemoryLayout<HeadInstance>.stride,
                options: .storageModeShared),
            let headBuffer2 = device.makeBuffer(
                length: Self.maxRenderedHeads * MemoryLayout<HeadInstance>.stride,
                options: .storageModeShared)
        else { return nil }
        worldTexture = texture
        coarse = CoarseOverview(device: device)
        self.paletteBuffer = paletteBuffer
        self.headBuffers = [headBuffer0, headBuffer1, headBuffer2]
        super.init()
        uploadPalette()
        clearWindow()
    }

    // MARK: World ingestion

    /// False once any mirror region can't feed the overview level (a torus's
    /// whole-grid snapshot): the fine window then serves every zoom, instead
    /// of the coarse branch sampling an empty texture (blank canvas).
    private var coarseSupported = true

    /// Applies one pull's dirty tiles (window-clipped uploads + overview
    /// counts) and the current head list.
    func ingest(dirtyTiles: [TileSnapshot], heads: [Head]) {
        latestHeads = heads
        for tile in dirtyTiles {
            stage(tile)
            stageAges(tile)
            if coarse?.account(tile) == false { coarseSupported = false }
        }
    }

    /// Camera one-shots (fit, centre) while following must land instantly:
    /// unseed the tracker so the next frame snaps to the new camera instead
    /// of gliding across the world.
    func resetFollowSmoothing() {
        followTrackerSeeded = false
    }

    /// Closed-form step of a critically damped spring toward `target`
    /// (x'' = −2ωx' − ω²x): unconditionally stable for any dt, exponential
    /// settle, no overshoot from rest.
    private static func track(
        position: SIMD2<Double>, velocity: SIMD2<Double>,
        target: SIMD2<Double>, omega: Double, dt: Double
    ) -> (position: SIMD2<Double>, velocity: SIMD2<Double>) {
        let x0 = position - target
        let coefficient = velocity + x0 * omega
        let decay = exp(-omega * dt)
        let x = (x0 + coefficient * dt) * decay
        let v = (velocity - coefficient * (omega * dt)) * decay
        return (target + x, v)
    }

    /// Full world reset (new experiment): clear and re-upload everything the
    /// session's mirror currently holds.
    func reload() {
        resetFollowSmoothing()
        clearWindow()
        // The old world's staging arenas go with it; the new one's first
        // drain sizes the slots afresh.
        stagingRing.release()
        ageStagingRing.release()
        coarse?.clear()
        coarseSupported = true
        latestHeads = []
        twinHeads = []
        diffMasks = [:]
        diffOnlyTiles = [:]
        windowFullyStaged = true
        guard let world = worldSource?() else { return }
        latestHeads = world.heads
        currentStep = world.stepCount
        for tile in world.tiles.values {
            stage(tile)
            stageAges(tile)
            if coarse?.account(tile) == false { coarseSupported = false }
        }
    }

    /// Regions that carry a difference mask but no mirror tile — cells the
    /// perturbed twin wrote where the baseline never went (review F168).
    /// They are staged as blank regions of the mask's own extent, and
    /// restaged from this set whenever the window is rebuilt from the
    /// mirror.
    private var diffOnlyTiles: [CellCoord: DifferenceTile] = [:]

    /// A blank region of a difference tile's extent, for diff-only staging.
    private static func blankTile(for diff: DifferenceTile) -> TileSnapshot {
        TileSnapshot(
            origin: diff.origin, width: diff.width, height: diff.height,
            symbols: [UInt8](repeating: 0, count: diff.width * diff.height),
            track: [UInt8](repeating: 0, count: (diff.width * diff.height + 7) / 8), ages: nil)
    }

    /// Replaces the §6.4 difference regions; regions whose mask changed are
    /// restaged so the texture's diff bits follow, even where the world
    /// itself was not dirty (a twin-only write still changes the overlay),
    /// and regions the baseline mirror does not hold are staged blank with
    /// their mask (F168: they were stored and never uploaded, so the canvas
    /// under-reported divergence exactly when the twins' highways parted).
    func applyDifference(tiles: [CellCoord: DifferenceTile]) {
        var changed: Set<CellCoord> = []
        for (origin, tile) in tiles where diffMasks[origin] != tile {
            changed.insert(origin)
        }
        for origin in diffMasks.keys where tiles[origin] == nil {
            changed.insert(origin)
        }
        let previous = diffMasks
        diffMasks = tiles
        guard !changed.isEmpty, let world = worldSource?() else { return }
        for origin in changed {
            if let tile = world.tiles[origin] {
                stage(tile)
                diffOnlyTiles.removeValue(forKey: origin)
            } else if let diff = tiles[origin] {
                // A blank region of the mask's extent carrying the mask.
                stage(Self.blankTile(for: diff))
                diffOnlyTiles[origin] = diff
            } else if let gone = previous[origin] {
                // A removed mask: clear the stale accent bits.
                stage(Self.blankTile(for: gone))
                diffOnlyTiles.removeValue(forKey: origin)
            }
        }
    }

    // MARK: Frame statistics (diagnostics; -TurmitesRenderStats YES)

    private let statsEnabled = UserDefaults.standard.bool(forKey: "TurmitesRenderStats")
    private var statFrames = 0
    private var statEncodeTotal = 0.0
    private var statEncodeMax = 0.0
    private var statRecentres = 0
    private var statAgeClears = 0
    private var statSymBytes = 0
    private var statAgeBytes = 0
    private var statWindowStart = ContinuousClock.now

    private func noteFrame(encodeSeconds: Double) {
        guard statsEnabled else { return }
        statFrames += 1
        statEncodeTotal += encodeSeconds
        statEncodeMax = max(statEncodeMax, encodeSeconds)
        let elapsed = statWindowStart.duration(to: .now)
        if elapsed > .seconds(2) {
            let line = String(
                format: "%d frames, encode avg %.2f ms max %.2f ms, recentres %d, ageClears %d, staged sym %.1f MB age %.1f MB\n",
                statFrames, statEncodeTotal / Double(max(statFrames, 1)) * 1000,
                statEncodeMax * 1000, statRecentres, statAgeClears,
                Double(statSymBytes) / 1_048_576, Double(statAgeBytes) / 1_048_576)
            let url = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Turmites/renderstats.log")
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
            statFrames = 0
            statEncodeTotal = 0
            statEncodeMax = 0
            statRecentres = 0
            statAgeClears = 0
            statSymBytes = 0
            statAgeBytes = 0
            statWindowStart = .now
        }
    }

    // MARK: Trail-age overlay (§5.2)

    /// The session's current step (low bits feed the shader's age maths);
    /// updated on every ingest so the fade tracks simulated time.
    var currentStep: UInt64 = 0

    /// Trail-age overlay: allocates the 4096² r32Uint age texture (64 MB,
    /// only while enabled) and stages age words alongside every dirty tile.
    var trailAges = false {
        didSet {
            guard trailAges != oldValue else { return }
            if trailAges {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .r32Uint, width: Self.windowSide,
                    height: Self.windowSide, mipmapped: false)
                descriptor.usage = [.shaderRead, .renderTarget]
                descriptor.storageMode = .private
                ageTexture = device.makeTexture(descriptor: descriptor)
                pendingAgeClear = true
            } else {
                ageTexture = nil
                ageStagingBytes.removeAll(keepingCapacity: false)
                ageStagingRegions.removeAll(keepingCapacity: false)
                pendingAgeClear = false
            }
        }
    }
    private var ageTexture: MTLTexture?
    private var ageStagingBytes: [UInt8] = []
    private var ageStagingRegions: [(offset: Int, x: Int, y: Int, w: Int, h: Int)] = []
    private var pendingAgeClear = false

    /// The mirror's trail epoch: a change means every plane the texture
    /// holds is cleared (a rewind), so the texture is cleared and only
    /// planes stamped with the new epoch are staged from then on (F016) —
    /// no tile is re-sent for it.
    var trailEpoch: UInt64 = 0 {
        didSet {
            guard trailEpoch != oldValue, trailAges else { return }
            pendingAgeClear = true
            ageStagingBytes.removeAll(keepingCapacity: true)
            ageStagingRegions.removeAll(keepingCapacity: true)
        }
    }

    /// Stages one region's age words, clipped like `stage`. A tile with no
    /// recorded ages stages zeros — after a rewind the engine keeps zeroed
    /// planes, and the texture must follow.
    private func stageAges(_ tile: TileSnapshot) {
        guard trailAges, ageTexture != nil else { return }
        let side = Self.windowSide
        let minX = max(Int(tile.origin.x), Int(windowOrigin.x))
        let minY = max(Int(tile.origin.y), Int(windowOrigin.y))
        let maxX = min(Int(tile.origin.x) + tile.width, Int(windowOrigin.x) + side)
        let maxY = min(Int(tile.origin.y) + tile.height, Int(windowOrigin.y) + side)
        guard minX < maxX, minY < maxY else { return }
        let clipW = maxX - minX
        let clipH = maxY - minY
        let tileX0 = minX - Int(tile.origin.x)
        let tileY0 = minY - Int(tile.origin.y)
        let offset = ageStagingBytes.count
        statAgeBytes += clipW * clipH * 4
        ageStagingBytes.append(contentsOf: [UInt8](repeating: 0, count: clipW * clipH * 4))
        // A plane behind the epoch was cleared by a rewind: stage zeros.
        if let ages = tile.ages, tile.agesEpoch == trailEpoch {
            ageStagingBytes.withUnsafeMutableBufferPointer { out in
                ages.withUnsafeBufferPointer { source in
                    let op = UnsafeMutableRawPointer(out.baseAddress!)
                    let sp = source.baseAddress!
                    var row = 0
                    while row < clipH {
                        op.advanced(by: offset + row * clipW * 4)
                            .copyMemory(
                                from: sp.advanced(by: (tileY0 + row) * tile.width + tileX0),
                                byteCount: clipW * 4)
                        row += 1
                    }
                }
            }
        }
        ageStagingRegions.append(
            (
                offset: offset,
                x: minX - Int(windowOrigin.x), y: minY - Int(windowOrigin.y),
                w: clipW, h: clipH
            ))
        if ageStagingBytes.count > Self.stagingArenaLimit {
            ageStagingBytes.removeAll(keepingCapacity: false)
            ageStagingRegions.removeAll(keepingCapacity: true)
            pendingAgeClear = true
            windowFullyStaged = false
        }
    }

    private func drainAgeUploads(into blit: MTLBlitCommandEncoder, slot: Int) {
        guard ageTexture != nil, !ageStagingRegions.isEmpty else { return }
        let ageTexture = self.ageTexture!
        guard let buffer = stagingBuffer(&ageStagingRing, slot: slot, length: ageStagingBytes.count)
        else { return }
        ageStagingBytes.withUnsafeBytes { bytes in
            buffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        }
        for region in ageStagingRegions {
            blit.copy(
                from: buffer, sourceOffset: region.offset,
                sourceBytesPerRow: region.w * 4,
                sourceBytesPerImage: region.w * region.h * 4,
                sourceSize: MTLSize(width: region.w, height: region.h, depth: 1),
                to: ageTexture, destinationSlice: 0, destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: region.x, y: region.y, z: 0))
        }
        ageStagingBytes.removeAll(keepingCapacity: true)
        ageStagingRegions.removeAll(keepingCapacity: true)
    }

    // MARK: Blit upload queue

    /// CPU-staged texture writes, drained into a blit encoder at the top of
    /// each frame. `stagingBytes` is one contiguous arena; each region
    /// records its byte offset and destination rect.
    private var stagingBytes: [UInt8] = []
    private var stagingRegions: [(offset: Int, x: Int, y: Int, w: Int, h: Int)] = []
    private var pendingClear = false
    /// False after a fast-motion recentre staged only the visible
    /// neighbourhood; the first frame that does not recentre tops the rest
    /// of the window up from the mirror.
    private var windowFullyStaged = true
    /// Arena overflow valve (draws stalled while ingest kept staging): drop
    /// the arena and rebuild the window from the mirror on the next drawn
    /// frame instead of ballooning memory.
    private static let stagingArenaLimit = 96 << 20

    private func clearWindow() {
        pendingClear = true
        // Any staged content was computed against the old window origin.
        stagingBytes.removeAll(keepingCapacity: true)
        stagingRegions.removeAll(keepingCapacity: true)
        if trailAges {
            // The age plane MUST clear with the window: stale texels over
            // blank world have no mirror tile to overwrite them and ghost
            // forever (author's tearing screenshot). Both clears are
            // render-pass load actions now — effectively free — so the
            // recentre cost question is gone.
            pendingAgeClear = true
            ageStagingBytes.removeAll(keepingCapacity: true)
            ageStagingRegions.removeAll(keepingCapacity: true)
        }
    }

    /// Stages one mirror region into the upload arena, clipped to the
    /// texture window, with the track and difference bits packed into the
    /// g channel.
    private func stage(_ tile: TileSnapshot) {
        // Clip in Int: a window within 4096 cells of ±2³¹ overflowed the
        // Int32 sums here and trapped on the first frame (review F163).
        let side = Self.windowSide
        let minX = max(Int(tile.origin.x), Int(windowOrigin.x))
        let minY = max(Int(tile.origin.y), Int(windowOrigin.y))
        let maxX = min(Int(tile.origin.x) + tile.width, Int(windowOrigin.x) + side)
        let maxY = min(Int(tile.origin.y) + tile.height, Int(windowOrigin.y) + side)
        guard minX < maxX, minY < maxY else { return }

        let clipW = maxX - minX
        let clipH = maxY - minY
        let tileX0 = minX - Int(tile.origin.x)
        let tileY0 = minY - Int(tile.origin.y)
        let offset = stagingBytes.count
        debugStagedBytesTotal += clipW * clipH * 2
        statSymBytes += clipW * clipH * 2
        // Array-to-array append stays on the memset/memcpy fast path even in
        // debug builds; `repeatElement` went element-by-element through the
        // generic iterator and dominated the frame profile.
        stagingBytes.append(contentsOf: [UInt8](repeating: 0, count: clipW * clipH * 2))
        // The mask must cover the region it is read against: a torus block's
        // clipped mask is never indexed with a wider stride (post-batch
        // review).
        let diff: [UInt8]? = diffMasks[tile.origin].flatMap { d in
            d.width == tile.width && d.height == tile.height
                && d.mask.count * 8 >= tile.width * tile.height ? d.mask : nil
        }
        let hasDiff = diff != nil
        // Manual pointer walk — this is the canvas's per-dirty-tile hot loop
        // and must stay fast even in debug builds (see CoarseOverview).
        stagingBytes.withUnsafeMutableBufferPointer { out in
            tile.symbols.withUnsafeBufferPointer { symbols in
                tile.track.withUnsafeBufferPointer { track in
                    (diff ?? []).withUnsafeBufferPointer { diffBuffer in
                        let op = out.baseAddress!
                        let sp = symbols.baseAddress!
                        let tp = track.baseAddress!
                        let dp = diffBuffer.baseAddress
                        var row = 0
                        while row < clipH {
                            var index = (tileY0 + row) * tile.width + tileX0
                            var outIndex = offset + row * clipW * 2
                            var column = 0
                            while column < clipW {
                                let bit = UInt8(truncatingIfNeeded: index) & 7
                                var g = (tp[index >> 3] >> bit) & 1
                                if hasDiff {
                                    g |= ((dp![index >> 3] >> bit) & 1) << 1
                                }
                                op[outIndex] = sp[index]
                                op[outIndex + 1] = g
                                index += 1
                                outIndex += 2
                                column += 1
                            }
                            row += 1
                        }
                    }
                }
            }
        }
        stagingRegions.append(
            (
                offset: offset,
                x: minX - Int(windowOrigin.x), y: minY - Int(windowOrigin.y),
                w: clipW, h: clipH
            ))
        if stagingBytes.count > Self.stagingArenaLimit {
            // Draws have stalled while ingest kept staging: drop the arena
            // and rebuild the window from the mirror on the next drawn frame
            // (the mirror holds everything the arena held).
            stagingBytes.removeAll(keepingCapacity: false)
            stagingRegions.removeAll(keepingCapacity: true)
            pendingClear = true
            windowFullyStaged = false
        }
    }

    /// Encodes the pending clear and staged uploads into `commands`, before
    /// the frame's render pass — same-queue ordering is the tear fix.
    /// Zeroes a texture via an empty render pass — the load action clear is
    /// effectively free on Apple-silicon tile memory, unlike the multi-MB
    /// zero-buffer blits it replaces (the recentre-at-Max jitter driver).
    private func encodeClear(_ commands: MTLCommandBuffer, _ texture: MTLTexture) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        commands.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
    }

    /// A ring slot's buffer with at least `length` bytes, grown on demand
    /// (nil when the device refuses — memory pressure), and reallocated
    /// smaller once it has held over four times the need for 60
    /// consecutive acquisitions (~3 s of upload frames), so a one-off
    /// window top-up does not pin its arena for the session. The command
    /// buffers in flight retain the buffer they encoded, so dropping the
    /// slot's reference is safe at any time.
    private func stagingBuffer(_ ring: inout StagingRing, slot: Int, length: Int) -> MTLBuffer? {
        let floor = 1 << 16
        if let existing = ring.buffers[slot], existing.length >= length {
            if existing.length > max(4 * length, floor) {
                ring.overshoot[slot] += 1
                if ring.overshoot[slot] < 60 { return existing }
            } else {
                ring.overshoot[slot] = 0
                return existing
            }
        }
        // Headroom so a growing window does not reallocate every frame.
        let sized = device.makeBuffer(length: max(length * 3 / 2, floor), options: .storageModeShared)
        ring.buffers[slot] = sized
        ring.overshoot[slot] = 0
        return sized
    }

    /// Returns true when a staging ring slot was acquired for this frame
    /// (the caller signals `stagingSemaphore` on completion).
    private func drainUploads(into commands: MTLCommandBuffer) -> Bool {
        var acquired = false
        if pendingClear {
            encodeClear(commands, worldTexture)
            pendingClear = false
        }
        if pendingAgeClear, let ageTexture {
            encodeClear(commands, ageTexture)
            pendingAgeClear = false
            statAgeClears += 1
        }
        let coarseDirty = coarse?.hasPendingUpload ?? false
        guard !stagingRegions.isEmpty || !ageStagingRegions.isEmpty || coarseDirty else { return false }
        guard let blit = commands.makeBlitCommandEncoder() else { return false }
        defer { blit.endEncoding() }
        // One slot per frame for the symbol and age arenas and the overview
        // (review F176); no in-flight frame reads it.
        stagingSemaphore.wait()
        acquired = true
        let slot = stagingBufferIndex
        stagingBufferIndex = (stagingBufferIndex + 1) % stagingRing.count
        drainAgeUploads(into: blit, slot: slot)
        if !stagingRegions.isEmpty {
            guard let buffer = stagingBuffer(&stagingRing, slot: slot, length: stagingBytes.count)
            else {
                // Allocation failed (memory pressure): keep the staged
                // content and retry next frame — never silently drop the
                // world from the canvas.
                NSLog(
                    "Turmites: staging buffer allocation failed (%d bytes); retrying next frame",
                    stagingBytes.count)
                return acquired
            }
            stagingBytes.withUnsafeBytes { bytes in
                buffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
            }
            for region in stagingRegions {
                blit.copy(
                    from: buffer, sourceOffset: region.offset,
                    sourceBytesPerRow: region.w * 2,
                    sourceBytesPerImage: region.w * region.h * 2,
                    sourceSize: MTLSize(width: region.w, height: region.h, depth: 1),
                    to: worldTexture, destinationSlice: 0, destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: region.x, y: region.y, z: 0))
            }
            stagingBytes.removeAll(keepingCapacity: true)
            stagingRegions.removeAll(keepingCapacity: true)
        }
        // The overview's texture takes the same ordered path (review F172:
        // its CPU `replace` raced the frame's fragment reads).
        coarse?.drain(into: blit, device: device)
        return acquired
    }

    /// Re-centres the texture window when the visible rect approaches its
    /// edge. Returns true when a recentre happened this call.
    @discardableResult
    private func ensureWindowCovers(viewSize: CGSize, camera: Camera) -> Bool {
        let bounds = camera.visibleCellBounds(viewSize: viewSize)
        let side = Int(Self.windowSide)
        let margin = 64
        let inWindow =
            bounds.minX >= Int(windowOrigin.x) + margin
            && bounds.minY >= Int(windowOrigin.y) + margin
            && bounds.maxX <= Int(windowOrigin.x) + side - margin
            && bounds.maxY <= Int(windowOrigin.y) + side - margin
        // A viewport wider than the window renders what fits; re-centre only
        // helps while the visible span is smaller than the window.
        let spanFits =
            bounds.maxX - bounds.minX < side - 2 * margin
            && bounds.maxY - bounds.minY < side - 2 * margin
        guard !inWindow else { return false }
        // Near the −x/−y edge the clamped origin cannot move any further:
        // "already at the best representable origin" counts as covered, or
        // the window would re-centre and restage every frame (post-batch
        // review of the clamp).
        let half = Self.windowSide / 2
        let target = SIMD2(
            Self.alignedOrigin(Self.cellIndex(camera.center.x) - half),
            Self.alignedOrigin(Self.cellIndex(camera.center.y) - half))
        guard target != windowOrigin else { return false }
        if !spanFits {
            // A view wider than the window can never be "in" it: without
            // hysteresis a zoomed-out torus (no coarse level) re-centred and
            // restaged 32 MB every frame (review F167). Re-centre only once
            // the window has drifted a quarter of its side from where the
            // camera wants it.
            let drift = max(
                abs(Int(target.x) - Int(windowOrigin.x)), abs(Int(target.y) - Int(windowOrigin.y)))
            guard drift > side / 4 else { return false }
        }
        recentre(to: target, visibleBounds: spanFits ? bounds : nil)
        return true
    }

    /// Moves the window and restages. While the camera is moving fast (a
    /// followed head at Max recentres every frame), staging the whole 4096²
    /// window each time is almost entirely wasted work — only the visible
    /// neighbourhood is staged, and the first frame that does NOT recentre
    /// tops the remainder up (`windowFullyStaged`) so panning at rest still
    /// finds a fully populated window.
    private func recentre(
        to target: SIMD2<Int32>,
        visibleBounds: (minX: Int, minY: Int, maxX: Int, maxY: Int)?
    ) {
        debugRecentreCount += 1
        statRecentres += 1
        // The origin was computed in Int, clamped into Int32 and 64-aligned
        // by the caller: the bare conversion trapped once the camera passed
        // ±2³¹ (F163).
        windowOrigin = target
        clearWindow()
        // Transient borrow: released before the session's next mutation, so
        // the mirror's storage stays uniquely referenced (no CoW copy).
        guard let world = worldSource?() else { return }
        if let bounds = visibleBounds {
            let margin = 256
            stageRegion(
                minX: bounds.minX - margin, minY: bounds.minY - margin,
                maxX: bounds.maxX + margin, maxY: bounds.maxY + margin,
                from: world)
            windowFullyStaged = false
        } else {
            stageRegion(
                minX: Int(windowOrigin.x), minY: Int(windowOrigin.y),
                maxX: Int(windowOrigin.x) + Self.windowSide - 1,
                maxY: Int(windowOrigin.y) + Self.windowSide - 1,
                from: world)
            windowFullyStaged = true
        }
    }

    /// A camera coordinate as a cell index, clamped well inside Int: the
    /// camera is a Double and can be panned anywhere.
    static func cellIndex(_ value: Double) -> Int {
        Int(min(max(value.rounded(), -0x1p40), 0x1p40))
    }

    /// A 64-aligned Int32 window origin, clamped into the representable grid
    /// (the clip arithmetic above handles a window hanging past the edge).
    static func alignedOrigin(_ value: Int) -> Int32 {
        Int32(clamping: value) & ~63
    }

    /// Completes a partially staged window from the mirror (first stable
    /// frame after fast motion, or after the arena overflow valve fired).
    private func topUpWindowIfNeeded() {
        guard !windowFullyStaged else { return }
        windowFullyStaged = true
        guard let world = worldSource?() else { return }
        // Ages ride the top-up too: excluding them left the two planes
        // with different coverage after recentre bursts — the last state
        // in which the overlay could disagree with the symbols (transient
        // offset ghosts at >= 1M st/s, author report). The follow jitter
        // this exclusion once chased was the spring lock, since fixed.
        stageRegion(
            minX: Int(windowOrigin.x), minY: Int(windowOrigin.y),
            maxX: Int(windowOrigin.x) + Self.windowSide - 1,
            maxY: Int(windowOrigin.y) + Self.windowSide - 1,
            from: world, includeAges: true)
    }

    /// Stages every mirror region intersecting the rect. Large sparse
    /// worlds walk 64-aligned origins with direct dictionary lookups —
    /// O(region), never O(world) (a 60k-tile mirror iterated per frame was
    /// the follow-at-Max stall); small mirrors (and the torus's single
    /// whole-grid region, which is not 64-aligned) fall back to iteration.
    private func stageRegion(
        minX: Int, minY: Int, maxX: Int, maxY: Int, from world: WorldMirror,
        includeAges: Bool = true
    ) {
        // Diff-only regions (F168) ride every rebuild from the mirror.
        for diff in diffOnlyTiles.values
        where Int(diff.origin.x) <= maxX && Int(diff.origin.x) + diff.width > minX
            && Int(diff.origin.y) <= maxY && Int(diff.origin.y) + diff.height > minY
        {
            stage(Self.blankTile(for: diff))
        }
        if world.tiles.count <= 1_024 {
            for tile in world.tiles.values {
                if Int(tile.origin.x) <= maxX, Int(tile.origin.x) + tile.width > minX,
                    Int(tile.origin.y) <= maxY, Int(tile.origin.y) + tile.height > minY
                {
                    stage(tile)
                    if includeAges { stageAges(tile) }
                }
            }
            return
        }
        var tileY = minY & ~63
        while tileY <= maxY {
            var tileX = minX & ~63
            while tileX <= maxX {
                // A rect hanging past ±2³¹ has no tiles there.
                if let x = Int32(exactly: tileX), let y = Int32(exactly: tileY),
                    let tile = world.tiles[CellCoord(x: x, y: y)]
                {
                    stage(tile)
                    if includeAges { stageAges(tile) }
                }
                tileX += 64
            }
            tileY += 64
        }
    }

    private func uploadPalette() {
        // A fresh buffer, never an in-place rewrite (F173).
        let fresh = palette.colors.withUnsafeBufferPointer { colors in
            device.makeBuffer(
                bytes: colors.baseAddress!, length: 256 * MemoryLayout<SIMD4<Float>>.stride,
                options: .storageModeShared)
        }
        if let fresh { paletteBuffer = fresh }
    }

    // MARK: MTKViewDelegate

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let frameStart = ContinuousClock.now
        defer {
            if statsEnabled {
                let d = frameStart.duration(to: .now)
                noteFrame(
                    encodeSeconds: Double(d.components.seconds)
                        + Double(d.components.attoseconds) * 1e-18)
            }
        }
        // Settle frames: after a pause flips the MTKView to on-demand
        // drawing, the tracker needs ~300 ms of frames to land on the head.
        // Registered BEFORE the drawable guards so every return path is
        // covered — an early-out (no drawable, no encoder) consumes
        // needsDisplay without presenting, and a settle frozen there would
        // leave the view off-target until some unrelated invalidation
        // (review finding). Snap-land guarantees termination.
        defer {
            if followInterpolation, followTrackerSeeded,
                followDisplayCenter != camera.center, view.enableSetNeedsDisplay
            {
                DispatchQueue.main.async { [weak view] in view?.needsDisplay = true }
            }
        }
        guard let descriptor = view.currentRenderPassDescriptor,
            let drawable = view.currentDrawable,
            let commands = queue.makeCommandBuffer()
        else { return }

        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }

        var frameCamera = camera
        let frameNow = ContinuousClock.now
        let frameDuration = lastFrameTime.duration(to: frameNow)
        let frameDt =
            Double(frameDuration.components.seconds)
            + Double(frameDuration.components.attoseconds) * 1e-18
        lastFrameTime = frameNow
        if followInterpolation {
            // Critically damped tracker over the pull samples: displayed
            // motion is continuous and C¹-smooth regardless of pull cadence
            // (per-sample interpolation animated each stride over a guessed
            // interval, then held — leap-hold stutter — and a double write
            // per pull teleported the unanimated remainder: the ≥ 1M st/s
            // "view jumps", author report). The tracker lags the newest
            // sample by ~the pull interval at speed; head sprites below are
            // shifted by the same error, so the visible frame is
            // self-consistent.
            if followTrackerSeeded, followDisplayPPC != camera.pixelsPerCell {
                // A zoom write mid-follow: render raw this frame and reseed
                // — the anchor then holds in camera space (the pre-tracker
                // crisp-zoom behaviour; mid-glide the cut to the raw camera
                // is the accepted trade for it).
                followTrackerSeeded = false
            }
            if followTrackerSeeded {
                let omega = 1.0 / max(cameraSampleInterval, 1.0 / 120)
                (followDisplayCenter, followDisplayVelocity) = Self.track(
                    position: followDisplayCenter, velocity: followDisplayVelocity,
                    target: camera.center, omega: omega, dt: frameDt)
                let err = camera.center - followDisplayCenter
                let speed = abs(followDisplayVelocity.x) + abs(followDisplayVelocity.y)
                if (abs(err.x) + abs(err.y)) * camera.pixelsPerCell < 0.3,
                    speed * frameDt * camera.pixelsPerCell < 0.3
                {
                    // Landed: snap exactly so a paused canvas rests crisp.
                    followDisplayCenter = camera.center
                    followDisplayVelocity = .zero
                }
            } else {
                followTrackerSeeded = true
                followDisplayCenter = camera.center
                followDisplayVelocity = .zero
                followDisplayPPC = camera.pixelsPerCell
            }
            frameCamera.center = followDisplayCenter
        } else {
            followTrackerSeeded = false
        }
        // Gestures and camera work in view points; shaders in drawable pixels.
        let scale = drawableSize.width / max(view.bounds.width, 1)
        var pixelCamera = frameCamera
        pixelCamera.pixelsPerCell = frameCamera.pixelsPerCell * scale

        // Level choice: the fine window while the visible span fits it (the
        // shader minification-samples sub-pixel cells, so no moiré and no
        // premature switch to the density look); the coarse overview only
        // when the span outgrows the window.
        let span =
            Double(max(view.bounds.width, view.bounds.height)) / frameCamera.pixelsPerCell
        var useCoarse = false
        // The overview has no difference channel: in Difference view the
        // fine window serves every zoom (its 4,096-cell clip is announced by
        // the Lab's hint) rather than silently dropping every accent cell
        // and the dimming past the span limit (review F301).
        if span > Self.fineSpanLimit, coarseSupported, viewMode != .difference, let coarse {
            useCoarse = coarse.ensureCovers(span: span, center: frameCamera.center)
        }
        if !useCoarse {
            let recentred = ensureWindowCovers(viewSize: view.bounds.size, camera: frameCamera)
            if !recentred {
                topUpWindowIfNeeded()
            }
        }
        let usedStagingBuffer = drainUploads(into: commands)

        let background = palette.background
        descriptor.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(background.x), green: Double(background.y),
            blue: Double(background.z), alpha: 1)
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: descriptor) else {
            // The uploads are encoded already: commit them (a blit-only
            // command buffer is valid) instead of discarding a cleared
            // window's restage (review F171).
            if usedStagingBuffer {
                let semaphore = stagingSemaphore
                commands.addCompletedHandler { _ in semaphore.signal() }
            }
            commands.commit()
            return
        }

        // Mode resolution: Truchet needs support and ≥ 4 view-points/cell
        // (§5.2); Difference needs masks. Both fall back to Symbols.
        var shaderMode: UInt32 =
            switch viewMode {
            case .symbols: 0
            case .track: 1
            case .truchet: 2
            case .difference: 3
            }
        if shaderMode == 2, truchet == nil || frameCamera.pixelsPerCell < 4 {
            shaderMode = 0
        }

        // The camera centre goes to the shader RELATIVE to the active level's
        // origin: a Float keeps 24 bits, so an absolute centre past 2²³ cells
        // quantised every texel lookup to whole (then even) cells and the
        // grid rendered wrong far from the origin (review F165). Relative to
        // the window it is exact at any distance; the shader indexes texels
        // straight from it.
        let levelOrigin = useCoarse ? (coarse?.origin ?? SIMD2(0, 0)) : windowOrigin
        let relativeCenter = SIMD2(
            Float(pixelCamera.center.x - Double(levelOrigin.x)),
            Float(pixelCamera.center.y - Double(levelOrigin.y)))
        var gridUniforms = GridUniforms(
            viewSize: SIMD2(Float(drawableSize.width), Float(drawableSize.height)),
            cameraCenter: relativeCenter,
            pixelsPerCell: Float(pixelCamera.pixelsPerCell),
            viewMode: shaderMode,
            textureOrigin: windowOrigin,
            windowSide: UInt32(Self.windowSide),
            coarseOrigin: coarse?.origin ?? SIMD2(0, 0),
            coarseScale: UInt32(coarse?.scale ?? 64),
            useCoarse: useCoarse ? 1 : 0,
            truchetLeftMask: UInt32(truncatingIfNeeded: truchet?.leftMask ?? 0),
            truchetParity: truchet?.parity ?? 0,
            overlayDiagonals: truchetDiagonals ? 1 : 0,
            // Every mode at the fine level (F302); the overview level has
            // no age channel.
            trailOverlay: trailAges && ageTexture != nil && !useCoarse ? 1 : 0,
            currentAge: UInt32(truncatingIfNeeded: currentStep) &+ 1,
            truchetLeftMaskHi: UInt32(truncatingIfNeeded: (truchet?.leftMask ?? 0) >> 32),
            // Gated in view points, the app's zoom unit (help: "at least
            // 8 pixels wide"); the shader's own `pixelsPerCell < 8` test is
            // in drawable pixels and drew the grid from 4 points/cell on
            // Retina (post-batch review).
            gridLines: showGridLines && !useCoarse && frameCamera.pixelsPerCell >= 8 ? 1 : 0,
            trackColor: palette.trackColor,
            background: background,
            inkColor: palette.inkColor,
            faintColor: palette.trackColor,
            accentColor: palette.headFill)
        encoder.setRenderPipelineState(gridPipeline)
        encoder.setFragmentBytes(
            &gridUniforms, length: MemoryLayout<GridUniforms>.stride, index: 0)
        encoder.setFragmentTexture(worldTexture, index: 0)
        encoder.setFragmentTexture(coarse?.texture ?? worldTexture, index: 1)
        encoder.setFragmentTexture(ageTexture ?? worldTexture, index: 2)
        encoder.setFragmentBuffer(paletteBuffer, offset: 0, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        var usedHeadBuffer = false
        if showHeads, !latestHeads.isEmpty || !twinHeads.isEmpty {
            // The twin takes at most half the budget; the rest is the
            // run's (review F170: a 60,000-head sieve with no comparison
            // drew only 50,000).
            let twinCount = min(twinHeads.count, Self.maxRenderedHeads / 2)
            let count = min(latestHeads.count, Self.maxRenderedHeads - twinCount)
            // Acquire a ring slot no in-flight frame is still reading; the
            // completed handler below releases it.
            headBufferSemaphore.wait()
            usedHeadBuffer = true
            let headBuffer = headBuffers[headBufferIndex]
            headBufferIndex = (headBufferIndex + 1) % headBuffers.count
            let instances = headBuffer.contents().bindMemory(
                to: HeadInstance.self, capacity: count + twinCount)
            // Head sprites ride at their raw pull positions SHIFTED by the
            // camera tracker's current error: at rest the shift is zero, so
            // sprites sit exactly on the trail tip; at speed the per-pull
            // jumps in head position and camera.center cancel, leaving the
            // sprite gliding in lockstep with the smoothed camera. No
            // per-head state to go stale (review findings).
            var shift = SIMD2<Double>(0, 0)
            if followInterpolation, followTrackerSeeded {
                shift = followDisplayCenter - camera.center
            }
            // Sprite positions are camera-relative, computed in Double (the
            // same Float precision argument as the grid — F165); the head
            // shader's camera is therefore the origin.
            let cameraCenter = frameCamera.center
            for i in 0..<count {
                let head = latestHeads[i]
                instances[i] = HeadInstance(
                    position: SIMD2(
                        Float(Double(head.position.x) + 0.5 + shift.x - cameraCenter.x),
                        Float(Double(head.position.y) + 0.5 + shift.y - cameraCenter.y)),
                    angle: Float(head.direction.rawValue) * .pi / 2,
                    state: UInt32(head.state))
            }
            for i in 0..<twinCount {
                let head = twinHeads[i]
                instances[count + i] = HeadInstance(
                    position: SIMD2(
                        Float(Double(head.position.x) + 0.5 + shift.x - cameraCenter.x),
                        Float(Double(head.position.y) + 0.5 + shift.y - cameraCenter.y)),
                    angle: Float(head.direction.rawValue) * .pi / 2,
                    state: UInt32(head.state))
            }
            var headUniforms = HeadUniforms(
                viewSize: gridUniforms.viewSize,
                cameraCenter: SIMD2(0, 0),
                pixelsPerCell: gridUniforms.pixelsPerCell,
                spriteSizePixels: Float(max(6 * scale, pixelCamera.pixelsPerCell * 0.9)),
                fill: palette.headFill,
                outline: palette.headOutline,
                tintByState: tintHeadsByState ? 1 : 0)
            encoder.setRenderPipelineState(headPipeline)
            encoder.setVertexBuffer(headBuffer, offset: 0, index: 0)
            if count > 0 {
                encoder.setVertexBytes(
                    &headUniforms, length: MemoryLayout<HeadUniforms>.stride, index: 1)
                encoder.drawPrimitives(
                    type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            }
            if twinCount > 0 {
                // The perturbed twin's heads: translucent accent, no tinting.
                var fill = palette.headFill
                fill.w = 0.4
                var outline = palette.headOutline
                outline.w = 0.5
                var twinUniforms = headUniforms
                twinUniforms.fill = fill
                twinUniforms.outline = outline
                twinUniforms.tintByState = 0
                encoder.setVertexBytes(
                    &twinUniforms, length: MemoryLayout<HeadUniforms>.stride, index: 1)
                encoder.drawPrimitives(
                    type: .triangle, vertexStart: 0, vertexCount: 6,
                    instanceCount: twinCount, baseInstance: count)
            }
        }

        encoder.endEncoding()
        commands.present(drawable)
        if usedHeadBuffer {
            let semaphore = headBufferSemaphore
            commands.addCompletedHandler { _ in semaphore.signal() }
        }
        if usedStagingBuffer {
            let semaphore = stagingSemaphore
            commands.addCompletedHandler { _ in semaphore.signal() }
        }
        commands.commit()
    }
}

/// §5.2 view modes. Truchet is gated to {L,R}-only rule strings at ≥ 4
/// px/cell; Difference appears while a §6.4 comparison runs. (Trail-age is
/// still backlog.)
enum CanvasViewMode: String, CaseIterable, Identifiable {
    case symbols = "Symbols"
    case track = "Track"
    case truchet = "Truchet"
    case difference = "Difference"
    var id: String { rawValue }
    /// The catalogued label; `rawValue` stays the stable id and the Learn
    /// directive token (review F150/F187).
    var title: LocalizedStringKey {
        switch self {
        case .symbols: "Symbols"
        case .track: "Track"
        case .truchet: "Truchet"
        case .difference: "Difference"
        }
    }
}
