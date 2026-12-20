import CoreGraphics
import Foundation
import TurmiteCore

/// Shared by the Quick Look thumbnail and preview extensions: decode a
/// .turmite document, run it under a strict budget (the Survey's lesson —
/// step cap + wall clock + head cap, so a spawn-heavy document costs a
/// quarter second, not a pinned core), and render the document’s
/// palette. Any failure throws; Quick Look then falls back to the generic
/// document icon.
enum ExperimentRender {
    struct Output {
        let image: CGImage
        let title: String
        let stepsRun: UInt64
        let background: SIMD4<Float>
    }

    enum RenderError: Error {
        case invalidDocument
        case emptyWorld
        case contextUnavailable
    }

    /// Author-tuned step cap: enough for structure, not so deep that a
    /// highway becomes a featureless diagonal at thumbnail scale (RL at
    /// 10⁶ steps was exactly that).
    static let maxSteps: UInt64 = 15_000

    /// The largest saved state the extensions install, in raw checkpoint
    /// bytes — about 1,800 tiles, walked for the frame and the pixels well
    /// inside the thumbnail's budget. A larger state (the app's valve is
    /// 64 MB: ~58M cells, three walks and every tile copied) is rendered
    /// from its initial condition instead, like a stateless document;
    /// the install path had no budget at all (release-readiness review).
    /// The decompressor refuses a stream past the cap without allocating it.
    static let installByteCap = 8 << 20

    static func render(fileURL: URL, maxSide: Int, budgetSeconds: Double) throws -> Output {
        let data = try Data(contentsOf: fileURL)
        let document: ExperimentDocument
        do {
            document = try ExperimentDocument.decode(from: data)
        } catch ExperimentDocumentError.unsupportedFormatVersion {
            // A file from a newer app than this extension (author report:
            // the installed September build's extension met a v3 file and
            // Finder showed the generic icon). A preview is harmless, so
            // render what this build understands — the fields it knows,
            // the state only if its checkpoint still reads — rather than
            // nothing (QUESTIONS.md Q29).
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            document = try decoder.decode(ExperimentDocument.self, from: data)
        }
        guard document.topology.isValid else { throw RenderError.invalidDocument }
        let rule = try document.machineRule()
        let palette = Palettes.named(document.palette).applying(document.symbolColours ?? [])
        let simulator: Simulator
        let installed: Bool
        if let blob = document.state,
            let bytes = DocumentState.decompress(blob, capacity: Self.installByteCap),
            let restored = try? Simulator.restoreCheckpoint(from: bytes, undoCapacity: 0),
            restored.rule == rule, restored.topology == document.topology, restored.stepCount == document.step
        {
            // The saved state, as saved (Q29): nothing to run.
            simulator = restored
            installed = true
        } else {
            simulator = try Simulator(
                rule: rule, initialCondition: document.initial,
                topology: document.topology,
                headCap: min(max(document.headCap ?? 1 << 16, 1), 1 << 16))
            installed = false
        }
        // An installed state renders as saved — except one with no ink at
        // all (a blank experiment saved at step 0), whose development is the
        // legible icon, as for a file without a state. A file without a
        // state aims at its saved step within the cap (Q29). (v3 review:
        // `step == 0` also described a drawn arrangement saved at step 0,
        // which was stepped 15,000 times — a run the file does not describe.)
        let target: UInt64
        if installed, simulator.stepCount > 0 || simulator.stats.nonBlankCellCount > 0 {
            target = simulator.stepCount
        } else {
            target = document.step > 0 ? min(document.step, Self.maxSteps) : Self.maxSteps
        }

        // Budgeted run: enough steps for a pattern worth looking at, cut by
        // wall clock so expensive rules stay cheap. Chunks adapt like the
        // Survey's (counts stay deterministic; only the cut point varies).
        let start = ContinuousClock.now
        // One step first (review F208): a fixed 256-step opening chunk ran a
        // spawn-heavy document ~30× past the budget before any adaptation;
        // the ×2-under-10 ms rule still reaches the cap in a dozen chunks.
        var chunk = 1
        // A rule that can spawn steps ONE at a time, and stops once the
        // population REACHES the extension's own cap: a population that
        // doubles per step outgrows any wall-clock check made between
        // chunks, and an installed state keeps its writer's cap (v3
        // fix-layer review — a doubling colony under a crafted 2³² cap
        // reached gigabytes inside one chunk). A preview never needs more
        // heads than that. Reaching, not passing: a stateless document is
        // clamped to that cap, saturates AT it and could never pass it, so
        // it ran 65,536-head steps until the wall clock cut it — a stop
        // that depended on the machine (the M5 Pro fitted 23 steps where
        // the Air fitted 17; second-machine round, 2026-11-01). Now both
        // cases stop at step 16 of a doubling colony, deterministically.
        let spawns = rule.canSpawn
        while simulator.stepCount < target, !simulator.isDead {
            if spawns, simulator.heads.count >= 1 << 16 { break }
            let chunkStart = ContinuousClock.now
            // Clamp to the cap (never overshoot 15k) and adapt both ways so
            // a spawn-heavy document cannot pin the extension past its
            // wall-clock budget (round-2 review; the Survey's discipline).
            simulator.step(min(spawns ? 1 : chunk, Int(target - simulator.stepCount)))
            let elapsed = chunkStart.duration(to: .now)
            if elapsed < .milliseconds(10) {
                chunk = min(chunk * 2, 1 << 14)
            } else if elapsed > .milliseconds(100) {
                chunk = max(chunk / 4, 1)
            }
            if start.duration(to: .now) > .seconds(budgetSeconds) { break }
        }

        // Frame the track (visited cells, drawn in track grey as the
        // Library's cards do — the trivial R preset is pure track, review
        // F287) together with every written cell. A machine with neither is
        // the genuinely empty case. One pass for the extent, no cell list
        // (review F225: a 3M-cell document materialised every cell and
        // issued a fill per cell, ~4× the thumbnail budget).
        var bbox = simulator.stats.trackBoundingBox
        simulator.forEachNonBlankCellFast { x, y, _ in
            let cell = CellCoord(x: x, y: y)
            if bbox == nil { bbox = CellRect(cell: cell) } else { bbox!.formUnion(cell) }
        }
        guard let box = bbox else { throw RenderError.emptyWorld }
        let minX = box.minX
        // Widened arithmetic (CellRect.width/height are Int): an Int32 span
        // subtraction can overflow for a document whose cells sit near
        // opposite ends of the coordinate space; fail closed instead of
        // trapping (round-2 review).
        let w = box.width, h = box.height
        guard w <= 100_000_000, h <= 100_000_000 else {
            throw RenderError.invalidDocument
        }

        // Integer scale up for small patterns, integer stride down for
        // huge ones — nearest-neighbour either way, like the canvas.
        let stride = max(1, (max(w, h) + maxSide - 1) / maxSide)
        let scale = stride > 1 ? 1 : max(1, min(maxSide / max(w, h), 12))
        let cols = max(1, (w + stride - 1) / stride)
        let rows = max(1, (h + stride - 1) / stride)
        let pw = cols * scale
        let ph = rows * scale

        // A class per downsampled pixel: 0 paper, 1 track, 2 + symbol
        // (block-max: ink beats track beats paper), then one image.
        var classes = [UInt16](repeating: 0, count: cols * rows)
        for tile in simulator.snapshot(dirtySince: 0).dirtyTiles {
            for index in 0..<(tile.width * tile.height)
            where tile.symbols[index] == 0
                && tile.track[index >> 3] & (1 << (UInt8(truncatingIfNeeded: index) & 7)) != 0
            {
                let x = Int(tile.origin.x) + index % tile.width
                let y = Int(tile.origin.y) + index / tile.width
                let px = (x - Int(minX)) / stride, py = (Int(box.maxY) - y) / stride
                guard px >= 0, px < cols, py >= 0, py < rows else { continue }
                if classes[py * cols + px] < 1 { classes[py * cols + px] = 1 }
            }
        }
        simulator.forEachNonBlankCellFast { x, y, s in
            let px = (Int(x) - Int(minX)) / stride, py = (Int(box.maxY) - Int(y)) / stride
            guard px >= 0, px < cols, py >= 0, py < rows else { return }
            let value = UInt16(s) + 2
            if classes[py * cols + px] < value { classes[py * cols + px] = value }
        }
        var rgba = [UInt8](repeating: 255, count: pw * ph * 4)
        func components(_ c: SIMD4<Float>) -> (UInt8, UInt8, UInt8) {
            (UInt8(c.x * 255), UInt8(c.y * 255), UInt8(c.z * 255))
        }
        let colours = palette.colors.map(components)
        let paperRGB = colours[0]
        let trackRGB = components(palette.trackColor)
        rgba.withUnsafeMutableBufferPointer { out in
            for py in 0..<rows {
                for px in 0..<cols {
                    let value = classes[py * cols + px]
                    let rgb: (UInt8, UInt8, UInt8) =
                        value == 0 ? paperRGB
                        : value == 1 ? trackRGB
                        : colours[Int(value) - 2]
                    for sy in 0..<scale {
                        var offset = ((py * scale + sy) * pw + px * scale) * 4
                        for _ in 0..<scale {
                            out[offset] = rgb.0
                            out[offset + 1] = rgb.1
                            out[offset + 2] = rgb.2
                            out[offset + 3] = 255
                            offset += 4
                        }
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
            let image = CGImage(
                width: pw, height: ph, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: pw * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw RenderError.contextUnavailable }
        let title = "\(document.name) — \(document.rule.count <= 40 ? document.rule : String(document.rule.prefix(40)) + "…")"
        return Output(image: image, title: title, stepsRun: simulator.stepCount, background: palette.background)
    }
}
