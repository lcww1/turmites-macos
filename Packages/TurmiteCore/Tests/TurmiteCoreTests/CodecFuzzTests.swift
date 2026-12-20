import Foundation
import Testing
import TurmiteCore

/// SPEC.md §11.6: "parser fuzzing never crashes". Deterministic (seeded);
/// scale via TURMITE_FUZZ_ITERATIONS (defaults higher in release builds).
@Suite struct CodecFuzzTests {
    static var iterations: Int {
        if let text = ProcessInfo.processInfo.environment["TURMITE_FUZZ_ITERATIONS"],
            let n = Int(text)
        {
            return n
        }
        #if DEBUG
            return 2_000
        #else
            return 20_000
        #endif
    }

    private static let alphabet = Array(
        "RLFBH-abcdefzAZ#0123456789[]()/ \t\n.anthead" + "🐜é\u{0}" + "\rß\u{FB01}")

    private func randomText(_ rng: inout SplitMix64, maxLength: Int = 40) -> String {
        let length = Int.random(in: 0...maxLength, using: &rng)
        return String((0..<length).map { _ in Self.alphabet.randomElement(using: &rng)! })
    }

    @Test func ruleTextDetectionNeverCrashes() {
        var rng = SplitMix64(seed: 0xF0_5511)
        for i in 0..<Self.iterations {
            // Every twentieth text runs long enough to cross the 256-letter
            // bound (review F267 trapped at 257).
            let text = randomText(&rng, maxLength: i % 20 == 0 ? 320 : 40)
            _ = try? RuleText.detect(text)
        }
    }

    @Test func mutatedValidRuleTextsNeverCrash() {
        var rng = SplitMix64(seed: 99)
        let seeds = [
            "Rb1 La1", "Lb1 Fa2 / Rb1 Rb1", "Rb1[L2] H / -- Fa2", "RL", "RRLL",
            "(B)RL", "ant 12", "1100", "R#341 L#ff1 " + (0..<51).map { _ in "Ra1" }.joined(separator: " "),
        ]
        for _ in 0..<Self.iterations {
            var text = Array(seeds.randomElement(using: &rng)!)
            for _ in 0...Int.random(in: 0...4, using: &rng) {
                guard !text.isEmpty else { break }
                let i = Int.random(in: 0..<text.count, using: &rng)
                switch Int.random(in: 0..<3, using: &rng) {
                case 0: text[i] = Self.alphabet.randomElement(using: &rng)!
                case 1: text.remove(at: i)
                default: text.insert(Self.alphabet.randomElement(using: &rng)!, at: i)
                }
            }
            _ = try? RuleText.detect(String(text))
        }
    }

    @Test func patternParserNeverCrashes() {
        var rng = SplitMix64(seed: 7_777)
        let valid = "turmite-pattern v1\nanchor -1 1\nhead 0 0 E 2\n\nb.c\n.d.\n"
        for _ in 0..<Self.iterations {
            // Half raw garbage, half mutated valid patterns.
            if Bool.random(using: &rng) {
                _ = try? PatternCodec.parse(randomText(&rng, maxLength: 120))
            } else {
                var text = Array(valid)
                for _ in 0..<Int.random(in: 1...6, using: &rng) {
                    let i = Int.random(in: 0..<text.count, using: &rng)
                    text[i] = Self.alphabet.randomElement(using: &rng)!
                }
                _ = try? PatternCodec.parse(String(text))
            }
        }
    }

    @Test func experimentDecoderNeverCrashesOnGarbage() {
        var rng = SplitMix64(seed: 31_337)
        for _ in 0..<(Self.iterations / 10) {
            let data = Data((0..<Int.random(in: 0...200, using: &rng)).map { _ in
                UInt8.random(in: 0...255, using: &rng)
            })
            _ = try? ExperimentDocument.decode(from: data)
        }
    }

    /// F090: random bytes never pass JSONDecoder, so the documents' own
    /// validation (topology, region caps, head populations, the version
    /// gate) was never fuzzed. Structured mutations of a VALID document —
    /// integer literals swapped for boundary values, keys dropped, enum
    /// tags swapped — reach it, and decode + rule + resolve must either
    /// succeed or throw.
    @Test func mutatedValidDocumentsNeverCrash() throws {
        var rng = SplitMix64(seed: 0xD0C5)
        let experiment = ExperimentDocument(
            name: "fuzz", rule: "Rb1[L2] H / Lb2 Fa1", initial: InitialCondition(
                components: [
                    .randomRegion(
                        RandomRegion(
                            rect: CellRect(minX: -3, minY: -3, maxX: 3, maxY: 3),
                            weights: [0.5, 0.5], seed: 7)),
                    .pattern("turmite-pattern v1\nanchor 0 0\nhead 1 1 E 2\n\nb.\n.b\n"),
                ],
                heads: [Head(id: 0, position: CellCoord(x: 0, y: 0), direction: .north, state: 1)]),
            topology: .torus(width: 16, height: 16), palette: "Paper", notes: "", log: [],
            step: 11_200, headCap: 8, capAnnounced: true, digest: "0123456789abcdef", state: Data([1, 2, 3]),
            savedWith: "fuzz", createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let survey = SurveyDocument(
            scope: SurveyScope(
                kind: .random(
                    count: 3, constraints: RandomRuleConstraints(stateRange: 1...2, symbolRange: 2...3),
                    seed: 1),
                extraInitialConditions: 2, initialConditionSeed: 5),
            budget: SurveyBudget(maxSteps: 100, wallClockSeconds: 1, maxHeads: 8),
            rows: [], createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let sources = [String(decoding: try experiment.encoded(), as: UTF8.self),
                       String(decoding: try survey.encoded(), as: UTF8.self)]
        let boundaries = ["0", "-1", "1", "2147483647", "-2147483648", "2147483648",
                          "9223372036854775807", "-9223372036854775808", "4611686018427387904",
                          "1e30", "-0", "256", "65536", "null", "true", "\"x\""]
        let tags = ["infinite", "torus", "pattern", "randomRegion", "randomHeads", "cells",
                    "exhaustiveLR", "exhaustiveLRFB", "random", "north", "east", "south", "west"]
        let numberPattern = try NSRegularExpression(pattern: "-?[0-9]+(\\.[0-9]+)?")
        for iteration in 0..<(Self.iterations / 4) {
            var text = sources[iteration % 2]
            for _ in 0...Int.random(in: 0...3, using: &rng) {
                let whole = NSRange(text.startIndex..., in: text)
                switch Int.random(in: 0..<3, using: &rng) {
                case 0:
                    let matches = numberPattern.matches(in: text, range: whole)
                    guard !matches.isEmpty else { continue }
                    let match = matches[Int.random(in: 0..<matches.count, using: &rng)]
                    let range = Range(match.range, in: text)!
                    text.replaceSubrange(range, with: boundaries.randomElement(using: &rng)!)
                case 1:
                    // Drop one `"key":value` pair (roughly: cut from a quote
                    // to the next comma or brace).
                    guard let quote = text.indices.filter({ text[$0] == "\"" }).randomElement(using: &rng),
                        let end = text[quote...].firstIndex(where: { $0 == "," || $0 == "}" })
                    else { continue }
                    text.removeSubrange(quote..<end)
                default:
                    let from = tags.randomElement(using: &rng)!
                    let to = tags.randomElement(using: &rng)!
                    text = text.replacingOccurrences(of: "\"\(from)\"", with: "\"\(to)\"")
                }
            }
            let data = Data(text.utf8)
            if iteration % 2 == 0 {
                if let document = try? ExperimentDocument.decode(from: data),
                    let rule = try? document.machineRule()
                {
                    _ = document.topology.isValid
                    _ = try? document.initial.resolve(symbolCount: rule.symbolCount)
                    _ = try? document.initial.validate(
                        symbolCount: rule.symbolCount, stateCount: rule.stateCount, headLimit: 1 << 20)
                }
            } else {
                if let document = try? SurveyDocument.decode(from: data) {
                    _ = SurveyRunner.items(for: document.scope).count
                }
            }
        }
    }
}
