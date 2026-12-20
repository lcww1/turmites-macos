import Foundation
import TurmiteCore

/// One "Try it" button's script (SPEC.md §8) — parsed from a ```try fence in
/// a chapter file. The format is deliberately tiny and strictly validated:
/// an unknown key or a malformed value fails the chapter at load, so a typo
/// in content cannot ship as a dead button.
struct TryItDirective: Hashable {
    var label: String
    var presetID: String?
    var ruleText: String?
    var head: Head?
    var step: UInt64?
    /// Steps per second; `.infinity` = Max (unthrottled).
    var speed: Double?
    var run = false
    var view: CanvasViewMode?
    var diagonals: Bool?
    var contour: Bool?
    var probe: Bool?
    var originProbeRadius: Int?
    var follow: Bool?
    var showHeads: Bool?
    var inspector: LabSession.InspectorTab?
    var stepBack: Int?
    var scatter: Int?
    var compare: PlacedCell?

    enum ParseError: Error, CustomStringConvertible {
        case malformed(line: String, reason: String)
        var description: String {
            if case .malformed(let line, let reason) = self {
                return "try block line '\(line)': \(reason)"
            }
            return "malformed try block"
        }
    }

    /// Exactly `true` or `false` (Docs/learn-format.md): a misspelling
    /// used to read as false and ship a button that did less than written
    /// (review F220).
    private static func boolean(_ value: String, line: String) throws -> Bool {
        switch value {
        case "true": return true
        case "false": return false
        default: throw ParseError.malformed(line: line, reason: "expected true or false")
        }
    }

    static func parse(_ body: String) throws -> TryItDirective {
        var directive = TryItDirective(label: "")
        for rawLine in body.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else {
                throw ParseError.malformed(line: line, reason: "expected 'key: value'")
            }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            switch key {
            case "label":
                directive.label = value
            case "preset":
                directive.presetID = value
            case "rule":
                directive.ruleText = value
            case "head":
                let parts = value.split(separator: " ")
                guard parts.count == 4,
                    let x = Int32(parts[0]), let y = Int32(parts[1]),
                    let direction = ["N": Direction.north, "E": .east, "S": .south, "W": .west][
                        String(parts[2])],
                    let state = UInt8(parts[3]), state >= 1
                else { throw ParseError.malformed(line: line, reason: "expected 'x y N|E|S|W state'") }
                directive.head = Head(
                    id: 0, position: CellCoord(x: x, y: y), direction: direction, state: state)
            case "step":
                guard let step = UInt64(value.replacingOccurrences(of: ",", with: "")) else {
                    throw ParseError.malformed(line: line, reason: "expected a step count")
                }
                directive.step = step
            case "speed":
                if value.lowercased() == "max" {
                    directive.speed = .infinity
                } else if let speed = Double(value.replacingOccurrences(of: ",", with: "")),
                    speed >= 1
                {
                    directive.speed = speed
                } else {
                    throw ParseError.malformed(line: line, reason: "expected steps/s or 'max'")
                }
            case "run":
                directive.run = try Self.boolean(value, line: line)
            case "view":
                guard let mode = CanvasViewMode.allCases.first(where: {
                    "\($0)".lowercased() == value.lowercased()
                }) else {
                    throw ParseError.malformed(line: line, reason: "unknown view mode")
                }
                directive.view = mode
            case "diagonals": directive.diagonals = try Self.boolean(value, line: line)
            case "contour": directive.contour = try Self.boolean(value, line: line)
            case "probe": directive.probe = try Self.boolean(value, line: line)
            case "originProbeRadius":
                guard let radius = Int(value), (0...Simulator.windowCensusMaxRadius).contains(radius)
                else { throw ParseError.malformed(line: line, reason: "invalid probe radius") }
                directive.originProbeRadius = radius
            case "follow": directive.follow = try Self.boolean(value, line: line)
            case "heads": directive.showHeads = try Self.boolean(value, line: line)
            case "inspector":
                guard let tab = LabSession.InspectorTab.allCases.first(where: {
                    $0.rawValue.lowercased() == value.lowercased()
                }) else {
                    throw ParseError.malformed(line: line, reason: "unknown inspector tab")
                }
                directive.inspector = tab
            case "stepBack":
                guard let n = Int(value), n >= 1 else {
                    throw ParseError.malformed(line: line, reason: "expected a positive count")
                }
                directive.stepBack = n
            case "scatter":
                guard let n = Int(value), n >= 1, n <= 500 else {
                    throw ParseError.malformed(line: line, reason: "expected 1…500 cells")
                }
                directive.scatter = n
            case "compare":
                let parts = value.split(separator: ",")
                guard parts.count == 2,
                    let x = Int32(parts[0].trimmingCharacters(in: .whitespaces)),
                    let y = Int32(parts[1].trimmingCharacters(in: .whitespaces))
                else { throw ParseError.malformed(line: line, reason: "expected 'x,y'") }
                directive.compare = PlacedCell(x: x, y: y, symbol: 1)
            case "section":
                // Historical key: every try block lands in the Lab.
                continue
            default:
                throw ParseError.malformed(line: line, reason: "unknown key '\(key)'")
            }
        }
        guard !directive.label.isEmpty else {
            throw ParseError.malformed(line: "label:", reason: "a label is required")
        }
        return directive
    }
}

/// A rendered chapter element, in document order.
enum LearnBlock: Hashable {
    case heading(String)
    case paragraph(AttributedString)
    case quote(AttributedString)
    case list([AttributedString])
    case tryIt(TryItDirective)
}

struct LearnChapter: Identifiable, Hashable {
    let number: Int
    let title: String
    let blocks: [LearnBlock]
    var id: Int { number }
}

/// Parses the Docs/learn-format.md subset: front matter, `##` headings, paragraphs,
/// `> ` blockquotes, `- ` lists, and ```try fences. Inline styling
/// (bold/italic/code) goes through Foundation's Markdown parser.
enum LearnParser {
    enum ChapterError: Error, CustomStringConvertible {
        case badFrontMatter
        case badTryBlock(String)
        var description: String {
            switch self {
            case .badFrontMatter: "missing or malformed front matter"
            case .badTryBlock(let detail): "bad try block: \(detail)"
            }
        }
    }

    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    static func parse(_ text: String) throws -> LearnChapter {
        var lines = text.components(separatedBy: "\n")[...]
        // Front matter: --- / chapter: N / title: … / ---
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            throw ChapterError.badFrontMatter
        }
        lines = lines.dropFirst()
        var number: Int?
        var title: String?
        var closed = false
        while let line = lines.first {
            lines = lines.dropFirst()
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" {
                closed = true
                break
            }
            if trimmed.hasPrefix("chapter:") {
                number = Int(trimmed.dropFirst("chapter:".count).trimmingCharacters(in: .whitespaces))
            } else if trimmed.hasPrefix("title:") {
                title = String(trimmed.dropFirst("title:".count).trimmingCharacters(in: .whitespaces))
            }
        }
        // An unterminated front matter swallowed the whole body into a
        // title-only chapter that loaded clean (review F288).
        guard closed, let number, let title else { throw ChapterError.badFrontMatter }

        var blocks: [LearnBlock] = []
        var paragraph: [String] = []
        var quote: [String] = []
        var list: [String] = []

        func flush() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(inline(paragraph.joined(separator: " "))))
                paragraph = []
            }
            if !quote.isEmpty {
                blocks.append(.quote(inline(quote.joined(separator: " "))))
                quote = []
            }
            if !list.isEmpty {
                blocks.append(.list(list.map(inline)))
                list = []
            }
        }

        while let line = lines.first {
            lines = lines.dropFirst()
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```try") {
                flush()
                var body: [String] = []
                while let inner = lines.first, !inner.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    body.append(inner)
                    lines = lines.dropFirst()
                }
                lines = lines.dropFirst()  // closing fence
                do {
                    blocks.append(.tryIt(try TryItDirective.parse(body.joined(separator: "\n"))))
                } catch {
                    throw ChapterError.badTryBlock("\(error)")
                }
            } else if trimmed.hasPrefix("## ") {
                flush()
                blocks.append(.heading(String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("> ") || trimmed == ">" {
                if !paragraph.isEmpty || !list.isEmpty { flush() }
                quote.append(String(trimmed.dropFirst(min(2, trimmed.count))))
            } else if trimmed.hasPrefix("- ") {
                if !paragraph.isEmpty || !quote.isEmpty { flush() }
                list.append(String(trimmed.dropFirst(2)))
            } else if trimmed.isEmpty {
                flush()
            } else {
                if !quote.isEmpty || !list.isEmpty { flush() }
                paragraph.append(trimmed)
            }
        }
        flush()
        return LearnChapter(number: number, title: title, blocks: blocks)
    }
}
