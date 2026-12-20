import Foundation

/// Pattern text — SPEC.md §4.6: "character grid text à la Turk 2025
/// Appendix 3 (one char per cell, `a` or `.` for empty, row per line), with a
/// small header (anchor coordinate, head list: position/direction/state)".
///
/// Pinned concrete format (the spec pins content, not syntax):
///
///     turmite-pattern v1
///     anchor -2 3
///     head 0 0 N 1
///
///     ..b.c
///     a.bb.
///
/// `anchor x y` is the grid coordinate of the FIRST character of the FIRST
/// grid row. Text rows read downward while +y is North, so row r column c is
/// cell (anchor.x + c, anchor.y − r). Heads are `head x y D s` with
/// D ∈ {N,E,S,W} and a 1-based state. The header ends at the first blank
/// line; symbols use the table codec's letters (a…z, A…Z — patterns cannot
/// express symbols ≥ 52).
public struct Pattern: Hashable, Sendable {
    /// Non-blank cells only.
    public var cells: [CellCoord: UInt8]
    public var heads: [Head]

    public init(cells: [CellCoord: UInt8] = [:], heads: [Head] = []) {
        self.cells = cells.filter { $0.value != 0 }
        self.heads = heads
    }
}

public enum PatternCodec {
    static let magic = "turmite-pattern v1"

    public static func parse(_ text: String) throws -> Pattern {
        var cells: [CellCoord: UInt8] = [:]
        var heads: [Head] = []
        var anchor = CellCoord(x: 0, y: 0)
        var inGrid = false
        var gridRow = 0
        var offset = 0
        var lineIndex = 0

        // "\r\n" is a single Character, so a CRLF document split on "\n"
        // alone was one line that never matched the magic (F047). Each
        // terminator is one Character either way, so offsets stay faithful.
        let lines = text.split(
            omittingEmptySubsequences: false,
            whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
        for line in lines {
            defer {
                offset += line.count + 1
                lineIndex += 1
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if lineIndex == 0 {
                guard trimmed == Self.magic else {
                    throw RuleParseError(
                        offset: 0, reason: "expected '\(Self.magic)' on the first line")
                }
                continue
            }

            if !inGrid {
                if trimmed.isEmpty {
                    inGrid = true
                    continue
                }
                let fields = trimmed.split(separator: " ", omittingEmptySubsequences: true)
                switch fields.first {
                case "anchor":
                    guard fields.count == 3, let x = Int32(fields[1]), let y = Int32(fields[2])
                    else {
                        throw RuleParseError(offset: offset, reason: "expected 'anchor x y'")
                    }
                    anchor = CellCoord(x: x, y: y)
                case "head":
                    guard fields.count == 5, let x = Int32(fields[1]), let y = Int32(fields[2]),
                        let direction = Self.direction(fields[3]),
                        let state = UInt8(fields[4]), state >= 1
                    else {
                        throw RuleParseError(
                            offset: offset, reason: "expected 'head x y N|E|S|W state'")
                    }
                    heads.append(
                        Head(
                            id: UInt32(heads.count), position: CellCoord(x: x, y: y),
                            direction: direction, state: state))
                default:
                    throw RuleParseError(
                        offset: offset,
                        reason: "unknown header line '\(fields.first.map(String.init) ?? "")'")
                }
                continue
            }

            // Grid rows (raw line, not trimmed — leading blanks are cells).
            var column = 0
            for ch in line {
                defer { column += 1 }
                if ch == "." || ch == "a" || ch == " " { continue }
                guard let symbol = RuleTableCodec.symbolValue(letter: ch) else {
                    throw RuleParseError(
                        offset: offset + column,
                        reason: "'\(ch)' is not a cell symbol (expected ., a…z, or A…Z)")
                }
                // In Int, then range-checked: an anchor within a row's width
                // of ±2³¹ used to overflow the Int32 sum and trap (F043).
                let cx = Int(anchor.x) + column
                let cy = Int(anchor.y) - gridRow
                guard let x = Int32(exactly: cx), let y = Int32(exactly: cy) else {
                    throw RuleParseError(
                        offset: offset + column,
                        reason: "cell (\(cx), \(cy)) lies outside the ±2³¹ grid")
                }
                cells[CellCoord(x: x, y: y)] = UInt8(symbol)
            }
            gridRow += 1
        }

        return Pattern(cells: cells, heads: heads)
    }

    /// Canonical text. Throws if any cell symbol is ≥ 52 (not expressible as
    /// one character per cell).
    public static func format(_ pattern: Pattern) throws -> String {
        var lines = [Self.magic]
        var bbox: CellRect?
        for cell in pattern.cells.keys {
            if bbox == nil { bbox = CellRect(cell: cell) } else { bbox!.formUnion(cell) }
        }

        let anchor = bbox.map { CellCoord(x: $0.minX, y: $0.maxY) } ?? CellCoord(x: 0, y: 0)
        lines.append("anchor \(anchor.x) \(anchor.y)")
        for head in pattern.heads {
            lines.append(
                "head \(head.position.x) \(head.position.y) \(Self.letter(head.direction)) \(head.state)")
        }
        lines.append("")

        if let bbox {
            for row in 0..<bbox.height {
                var line = ""
                for column in 0..<bbox.width {
                    let cell = CellCoord(x: anchor.x + Int32(column), y: anchor.y - Int32(row))
                    let symbol = pattern.cells[cell] ?? 0
                    if symbol == 0 {
                        line.append(".")
                    } else if symbol < 52 {
                        line.append(RuleTableCodec.symbolText(symbol))
                    } else {
                        // The format's own limit, typed as an export error
                        // (review F277: a RuleParseError with offset 0
                        // reported a parse position for a formatting limit).
                        throw PatternExportError.symbolNotRepresentable(symbol: symbol)
                    }
                }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func direction(_ text: Substring) -> Direction? {
        switch text {
        case "N": .north
        case "E": .east
        case "S": .south
        case "W": .west
        default: nil
        }
    }

    static func letter(_ direction: Direction) -> String {
        switch direction {
        case .north: "N"
        case .east: "E"
        case .south: "S"
        case .west: "W"
        }
    }
}

/// Errors for the live-world pattern export (§7's Exports).
public enum PatternExportError: Error, Equatable, Sendable {
    /// The pattern's bounding box has more cells than the cap — formatting
    /// materialises every cell of the box (§7.8 never-hang policy).
    case patternTooLarge(cells: Int, limit: Int)
    /// §4.6's character grid names symbols 0…51 (a…z, A…Z); a world holding
    /// a higher symbol has no pattern text (review F277).
    case symbolNotRepresentable(symbol: UInt8)
}

extension Simulator {
    /// §7 Exports: the current world as §4.6 pattern text — every non-blank
    /// cell plus the live heads. The box is capped (default 4M cells ≈ a
    /// 2,048² pattern) because formatting walks the whole bounding box.
    public func patternText(maxCells: Int = 1 << 22) throws -> String {
        // Pass 1: bound the export BEFORE materialising anything — a
        // 10⁸-cell world must fail the cap with O(1) memory, not after
        // three O(n) copies (adversarial review, M7). Cell count ≤ box
        // area, so exceeding the cap in count alone already condemns the
        // box; the exact area check follows once the box is known.
        var bbox: CellRect?
        var count = 0
        var overLimit = false
        forEachNonBlankCellFast { x, y, _ in
            guard !overLimit else { return }
            count += 1
            if count > maxCells { overLimit = true; return }
            let cell = CellCoord(x: x, y: y)
            if bbox == nil { bbox = CellRect(cell: cell) } else { bbox!.formUnion(cell) }
        }
        if overLimit {
            throw PatternExportError.patternTooLarge(cells: count, limit: maxCells)
        }
        if let bbox {
            let (area, overflow) = bbox.width.multipliedReportingOverflow(by: bbox.height)
            guard !overflow, area <= maxCells else {
                throw PatternExportError.patternTooLarge(
                    cells: overflow ? .max : area, limit: maxCells)
            }
        }
        // Pass 2: the export fits; now materialise it.
        var cells: [CellCoord: UInt8] = [:]
        cells.reserveCapacity(count)
        forEachNonBlankCellFast { x, y, symbol in
            cells[CellCoord(x: x, y: y)] = symbol
        }
        return try PatternCodec.format(Pattern(cells: cells, heads: heads))
    }
}
