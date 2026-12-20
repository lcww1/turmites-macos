import CoreGraphics
import Foundation
import TurmiteCore

/// Headless preset thumbnails (SPEC.md §9: cached thumbnails): run the rule
/// to its thumbnail step on a background task and rasterise the track
/// bounding box, block-max downsampled, in the Paper palette.
enum Thumbnailer {
    static let maxSide = 160
    /// The step valve: covers every shipped preset — the self-replicator's
    /// 7,537,601 (one full generation, ~0.25 s in Release) was silently
    /// clipped at 2,000,000 and the card showed a copy a quarter done
    /// (review F215/F257). PresetValidationTests pins every thumbnailStep
    /// under it.
    static let maxSteps: UInt64 = 8_000_000

    static func render(preset: Preset) async -> CGImage? {
        let raster = await Task.detached(priority: .utility) { () -> Raster? in
            rasterise(preset: preset)
        }.value
        guard let raster else { return nil }
        return makeImage(raster)
    }

    struct Raster: Sendable {
        var width: Int
        var height: Int
        var rgba: [UInt8]
    }

    private static func rasterise(preset: Preset) -> Raster? {
        guard let rule = try? preset.machineRule(),
            let simulator = try? Simulator(
                rule: rule,
                initialCondition: preset.initial ?? .blank,
                topology: preset.topology ?? .infinite)
        else { return nil }
        simulator.step(Int(min(preset.thumbnailStep, Self.maxSteps)))

        let palette = Palettes.paper
        let snapshot = simulator.snapshot(dirtySince: 0)

        // Frame everything: the track bbox unioned with every written cell
        // (initial patterns can hold cells the head never visited — those
        // must clip safely, never index out of bounds).
        var bbox = simulator.stats.trackBoundingBox ?? CellRect(cell: CellCoord(x: 0, y: 0))
        for tile in snapshot.dirtyTiles {
            for index in 0..<(tile.width * tile.height) where tile.symbols[index] != 0 {
                bbox.formUnion(
                    CellCoord(
                        x: tile.origin.x + Int32(index % tile.width),
                        y: tile.origin.y + Int32(index / tile.width)))
            }
        }

        // Block-max downsample: f world cells per output pixel. 0 = empty,
        // 1 = visited-but-blank (track grey, Turk's convention — the trivial
        // R preset is pure track), 2+k = symbol k.
        let f = max(1, (max(bbox.width, bbox.height) + maxSide - 1) / maxSide)
        let width = (bbox.width + f - 1) / f
        let height = (bbox.height + f - 1) / f
        var classIndex = [UInt16](repeating: 0, count: width * height)

        func paint(_ cell: CellCoord, _ value: UInt16) {
            let px = Int(cell.x - bbox.minX) / f
            let py = Int(bbox.maxY - cell.y) / f  // +y North; rows go down
            guard px >= 0, px < width, py >= 0, py < height else { return }
            let index = py * width + px
            classIndex[index] = max(classIndex[index], value)
        }

        for tile in snapshot.dirtyTiles {
            for index in 0..<(tile.width * tile.height) {
                let cell = CellCoord(
                    x: tile.origin.x + Int32(index % tile.width),
                    y: tile.origin.y + Int32(index / tile.width))
                let symbol = tile.symbols[index]
                if symbol != 0 {
                    paint(cell, 2 &+ UInt16(symbol))
                } else if tile.track[index >> 3]
                    & (1 << (UInt8(truncatingIfNeeded: index) & 7)) != 0
                {
                    paint(cell, 1)
                }
            }
        }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            let color: SIMD4<Float>
            switch classIndex[index] {
            case 0: color = palette.background
            case 1: color = palette.trackColor
            case let value: color = palette.colors[min(Int(value) - 2, 255)]
            }
            rgba[index * 4] = UInt8(color.x * 255)
            rgba[index * 4 + 1] = UInt8(color.y * 255)
            rgba[index * 4 + 2] = UInt8(color.z * 255)
            rgba[index * 4 + 3] = 255
        }
        return Raster(width: width, height: height, rgba: rgba)
    }

    private static func makeImage(_ raster: Raster) -> CGImage? {
        let data = Data(raster.rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: raster.width, height: raster.height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: raster.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent)
    }
}
