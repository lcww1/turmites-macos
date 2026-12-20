import Foundation
import TurmiteCore
import simd

/// A named 256-entry palette (SPEC.md §5.3). Index 0 is the blank symbol's
/// colour and doubles as the canvas background; `trackColor` renders
/// visited-but-blank cells in Track view (Turk 2025's figure convention).
struct Palette: Identifiable, Hashable {
    let name: String
    /// 256 opaque RGB entries with components in 0…1.
    let colors: [SIMD4<Float>]
    let trackColor: SIMD4<Float>
    /// Head sprite accents — colour-blind-checked orange/dark pair that
    /// reads on every shipped background.
    let headFill: SIMD4<Float>

    /// True when the canvas background is light (Paper, Turk): the Lab
    /// titlebar text switches to a dark scheme so it stays readable over
    /// the transparent toolbar (author report).
    var hasLightBackground: Bool {
        0.2126 * background.x + 0.7152 * background.y + 0.0722 * background.z > 0.6
    }
    let headOutline: SIMD4<Float>

    var id: String { name }
    var background: SIMD4<Float> { colors[0] }
    /// The coarse overview and Truchet lines encode density or geometry.
    /// Recolouring b must not recolour every other symbol at coarse zoom.
    var inkColor: SIMD4<Float> { Palettes.named(name).colors[1] }

    func applying(_ overrides: [SymbolColour]) -> Palette {
        guard !overrides.isEmpty else { return self }
        var entries = colors
        for colour in overrides { entries[Int(colour.index)] = colour.rgba }
        return Palette(name: name, colors: entries, trackColor: trackColor,
            headFill: headFill, headOutline: headOutline)
    }
}

extension SymbolColour {
    var rgba: SIMD4<Float> { SIMD4(Float(red) / 255, Float(green) / 255, Float(blue) / 255, 1) }

    init(index: UInt8, rgba: SIMD4<Float>) {
        func byte(_ channel: Float) -> UInt8 {
            guard channel.isFinite else { return 0 }
            return UInt8((min(max(channel, 0), 1) * 255).rounded())
        }
        self.init(index: index, red: byte(rgba.x), green: byte(rgba.y), blue: byte(rgba.z))
    }

    init?(index: UInt8, hex: String) {
        var digits = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if digits.first == "#" { digits.removeFirst() }
        guard digits.utf8.count == 6, digits.allSatisfy(\.isHexDigit),
            let number = UInt32(digits, radix: 16) else { return nil }
        self.init(index: index, red: UInt8(number >> 16),
            green: UInt8(truncatingIfNeeded: number >> 8), blue: UInt8(truncatingIfNeeded: number))
    }

    var hex: String { String(format: "#%02X%02X%02X", red, green, blue) }
}

/// Presentation state only. Store the name separately so the Picker always
/// selects a shipped palette, including when a single entry is customised.
struct SymbolPalette: Equatable, Sendable {
    var baseName: String
    var overrides: [UInt8: SymbolColour]

    init(baseName: String = "Paper", colours: [SymbolColour] = []) {
        self.baseName = Palettes.named(baseName).name
        overrides = [:]
        for colour in colours { overrides[colour.index] = colour }
    }

    var resolved: Palette { Palettes.named(baseName).applying(Array(overrides.values)) }

    func limited(to count: Int) -> SymbolPalette {
        var copy = self
        copy.overrides = overrides.filter { Int($0.key) < count }
        return copy
    }
}

enum Palettes {
    static let all: [Palette] = [paper, terminal, langton, turk, spectral]

    static func named(_ name: String) -> Palette {
        all.first { $0.name == name } ?? paper
    }

    private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> SIMD4<Float> {
        SIMD4(Float(r), Float(g), Float(b), 1)
    }

    /// Fills indices beyond the hand-picked prefix with an evenly spaced hue
    /// ramp so every symbol up to 256 stays distinguishable.
    private static func filled(_ prefix: [SIMD4<Float>], saturation: Double = 0.55, value: Double = 0.75)
        -> [SIMD4<Float>]
    {
        var colors = prefix
        var hue = 0.083
        while colors.count < 256 {
            colors.append(hsv(hue, saturation, value))
            hue += 0.381966  // golden-angle steps: consecutive symbols contrast
            hue -= hue >= 1 ? 1 : 0
        }
        return colors
    }

    private static func hsv(_ h: Double, _ s: Double, _ v: Double) -> SIMD4<Float> {
        let i = Int(h * 6) % 6
        let f = h * 6 - Double(Int(h * 6))
        let p = v * (1 - s)
        let q = v * (1 - f * s)
        let t = v * (1 - (1 - f) * s)
        let rgb: (Double, Double, Double) =
            switch i {
            case 0: (v, t, p)
            case 1: (q, v, p)
            case 2: (p, v, t)
            case 3: (p, q, v)
            case 4: (t, p, v)
            default: (v, p, q)
            }
        return SIMD4(Float(rgb.0), Float(rgb.1), Float(rgb.2), 1)
    }

    private static let headFillDefault = rgb(1.00, 0.50, 0.05)  // orange
    private static let headOutlineDefault = rgb(0.10, 0.08, 0.05)

    /// Default: near-white paper, ink and warm accents.
    static let paper = Palette(
        name: "Paper",
        colors: filled([
            rgb(0.98, 0.97, 0.94),  // a — paper
            rgb(0.13, 0.12, 0.11),  // b — ink
            rgb(0.79, 0.25, 0.20),  // c — red
            rgb(0.18, 0.38, 0.68),  // d — blue
            rgb(0.24, 0.55, 0.30),  // e — green
            rgb(0.85, 0.62, 0.15),  // f — ochre
            rgb(0.51, 0.30, 0.62),  // g — violet
            rgb(0.45, 0.44, 0.42),  // h — grey
        ]),
        trackColor: rgb(0.80, 0.78, 0.73),
        headFill: headFillDefault, headOutline: headOutlineDefault)

    static let terminal = Palette(
        name: "Terminal",
        colors: filled(
            [
                rgb(0.05, 0.07, 0.05),  // near-black
                rgb(0.25, 0.95, 0.45),  // green
                rgb(0.98, 0.75, 0.20),  // amber
                rgb(0.30, 0.85, 0.95),  // cyan
                rgb(0.95, 0.40, 0.55),  // magenta
                rgb(0.75, 0.95, 0.35),  // lime
            ], saturation: 0.7, value: 0.9),
        trackColor: rgb(0.22, 0.30, 0.22),
        headFill: headFillDefault, headOutline: rgb(0.9, 0.95, 0.9))

    /// Langton (1986, p. 134) uses blue for blank and yellow for marked cells.
    static let langton = Palette(
        name: "Langton",
        colors: filled([
            rgb(0.10, 0.26, 0.60),  // blue
            rgb(1.00, 0.83, 0.25),  // yellow
        ]),
        trackColor: rgb(0.28, 0.45, 0.78),
        headFill: headFillDefault, headOutline: rgb(0.98, 0.98, 0.95))

    /// Turk 2025's figure look: white ground, red writes, grey tones after.
    static let turk = Palette(
        name: "Turk",
        colors: filled(
            [
                rgb(1.00, 1.00, 1.00),
                rgb(0.80, 0.22, 0.20),  // red
                rgb(0.45, 0.45, 0.45),
                rgb(0.65, 0.65, 0.65),
                rgb(0.30, 0.30, 0.30),
                rgb(0.18, 0.18, 0.18),  // distinct from the 0.80 track grey
            ], saturation: 0.35, value: 0.6),
        trackColor: rgb(0.80, 0.80, 0.80),
        headFill: headFillDefault, headOutline: headOutlineDefault)

    /// Full spectral ramp across the symbol range.
    static let spectral: Palette = {
        var colors: [SIMD4<Float>] = [rgb(0.08, 0.08, 0.10)]
        for i in 1..<256 {
            colors.append(hsv(Double(i - 1) / 255 * 0.83, 0.75, 0.95))
        }
        return Palette(
            name: "Spectral", colors: colors,
            trackColor: rgb(0.30, 0.30, 0.36),
            headFill: rgb(1, 1, 1), headOutline: rgb(0, 0, 0))
    }()
}
