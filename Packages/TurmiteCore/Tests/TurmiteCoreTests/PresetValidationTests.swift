import Foundation
import ImageIO
import Testing
import TurmiteCore
import TurmiteTestSupport
import UniformTypeIdentifiers

/// Validates the app's shipped presets (SPEC.md §9) with the engine's own
/// codecs, and pins acceptance A's engine-side half. The JSON lives in the
/// app target; `PresetFixtures` (TurmiteTestSupport) is the one place that
/// knows the path (review F092).
@Suite struct PresetValidationTests {
    typealias PresetData = PresetFixtures.PresetData

    static var presetsAvailable: Bool { PresetFixtures.available }
    static func loadPresets() throws -> [PresetData] { try PresetFixtures.load() }

    /// §9's landmark chips that name a symmetry are exact symmetric states
    /// (fix phase Batch 5, review F252: the survival pass asserted nothing
    /// about a chip's claim): run each preset with detectors to the chip
    /// and require the readout to hold a symmetry at exactly that step —
    /// the §11.4 pin's own reading (an episode EVENT may have opened
    /// earlier: RRLL holds mirror-H dozens of times around 16,464).
    @Test(.enabled(if: Self.presetsAvailable)) func symmetryChipsAreExactSymmetricStates() throws {
        let exactNames: Set<String> = ["symmetry", "the beaver", "crowning symmetry"]
        var pinned = 0
        for preset in try Self.loadPresets() {
            let chips = preset.landmarks.filter { exactNames.contains($0.name) }.sorted { $0.step < $1.step }
            guard !chips.isEmpty else { continue }
            let rule = try RuleText.detect(preset.rule).rule
            let simulator = try Simulator(
                rule: rule, initialCondition: preset.initial ?? .blank,
                topology: preset.topology ?? .infinite)
            simulator.attachDetectors(.standard)
            for chip in chips {
                simulator.step(Int(chip.step - simulator.stepCount))
                _ = simulator.drainEvents()
                let holds = simulator.detectorReadout?.symmetryLastHold.values.contains(chip.step) ?? false
                #expect(holds, "\(preset.id): chip '\(chip.name)' at \(chip.step) is a symmetric state")
                pinned += 1
            }
        }
        #expect(pinned >= 12, "the roster's symmetry chips were pinned (\(pinned))")
    }

    /// §9's chips that NAME a highway have one live in the readout at the
    /// chip step (review F250/F254/F255: Ant 13's chip sat 6,000 steps
    /// before its highway, the mirror vant's and the 2-vant colony's
    /// before their detections). "highway begins" marks the road's first
    /// steps on purpose and is not held to a detection.
    @Test(.enabled(if: Self.presetsAvailable)) func highwayChipsHaveALiveDetection() throws {
        var pinned = 0
        for preset in try Self.loadPresets() {
            let chips = preset.landmarks.filter { $0.name == "highway" || $0.name == "twin highways" }
                .sorted { $0.step < $1.step }
            guard !chips.isEmpty else { continue }
            let simulator = try Simulator(
                rule: RuleText.detect(preset.rule).rule,
                initialCondition: preset.initial ?? .blank, topology: preset.topology ?? .infinite)
            simulator.attachDetectors(.standard)
            for chip in chips {
                simulator.step(Int(chip.step - simulator.stepCount))
                _ = simulator.drainEvents()
                let highways = simulator.detectorReadout?.highways ?? []
                let expected = chip.name == "twin highways" ? 2 : 1
                #expect(highways.count >= expected, "\(preset.id): chip '\(chip.name)' at \(chip.step) has \(expected) live highway(s): \(highways)")
                #expect(
                    highways.allSatisfy { $0.readout.detectedAtStep <= chip.step && !$0.readout.isBoundedCycle },
                    "\(preset.id) at \(chip.step)")
                pinned += 1
            }
        }
        #expect(pinned >= 9, "the roster's highway chips were pinned (\(pinned))")
    }

    /// F249: every remaining chip (neither a symmetry nor a highway claim)
    /// is pinned by the digest of the world it lands on, so an engine or
    /// detector change that moves what a chip shows turns a test red. The
    /// chips past 10⁷ steps are release-only.
    @Test(.enabled(if: Self.presetsAvailable)) func landmarkChipsArePinnedByDigest() throws {
        let claims: Set<String> = ["symmetry", "the beaver", "crowning symmetry", "highway", "twin highways"]
        let cap: UInt64 = TestSupport.isDebug ? 1_000_000 : .max
        var seen: [String: UInt64] = [:]
        for preset in try Self.loadPresets() {
            let chips = preset.landmarks.filter { !claims.contains($0.name) && $0.step <= cap }
                .sorted { $0.step < $1.step }
            guard !chips.isEmpty else { continue }
            // The sieve is O(n²); its 10,000 chip costs seconds in debug.
            let limit: UInt64 = preset.id == "turk-sieve" && TestSupport.isDebug ? 5_000 : .max
            let simulator = try Simulator(
                rule: RuleText.detect(preset.rule).rule,
                initialCondition: preset.initial ?? .blank, topology: preset.topology ?? .infinite)
            for chip in chips where chip.step <= limit {
                simulator.step(Int(chip.step - simulator.stepCount))
                seen["\(preset.id)@\(chip.step)"] = simulator.digest()
            }
        }
        // TURMITE_PRINT_CHIP_DIGESTS=1 prints the table to paste below.
        if ProcessInfo.processInfo.environment["TURMITE_PRINT_CHIP_DIGESTS"] != nil {
            for (key, digest) in seen.sorted(by: { $0.key < $1.key }) {
                print("CHIPDIGEST \"\(key)\": \(digest),")
            }
        }
        for (key, expected) in Self.chipDigests where seen[key] != nil {
            #expect(seen[key] == expected, "\(key): digest \(seen[key]!) (pinned \(expected))")
        }
        let unpinned = seen.keys.filter { Self.chipDigests[$0] == nil }.sorted()
        #expect(unpinned.isEmpty, "every chip has a pinned digest; missing: \(unpinned)")
    }

    /// Engine-measured digests of the world at each named chip (F249).
    static let chipDigests: [String: UInt64] = [
        "ant-12-rrll@186848": 11258230938623305752,
        "ant-12-rrll@281498": 16925106518887333423,
        "ant-13-rrlr@250000": 14397077758409419002,
        "ant-27-rrlrr@10000": 17022132523088582833,
        "ant-27-rrlrr@100000": 1589172911154973633,
        "ant-27-rrlrr@1000000": 18266611196792000386,
        "ant-4-rll@236": 9925360300590304571,
        "ant-5-rlr@100000": 14580119870163134105,
        "ant-5-rlr@150000000": 12582395313384838997,
        "ant-6-rrl@786": 14205964172349676465,
        "convoluted-highway@20000": 2938983597900004053,
        "gale-cohen-bounded@10000": 59018357633089715,
        "gale-cohen-bounded@104": 1468628906578836349,
        "gale-cohen-bounded@52": 13033702783770093289,
        "gale-web-spinner@3000": 12126805037357800647,
        "gale-web-spinner@600": 6530187209689581711,
        "langton-2vant@2000": 5068780742335292028,
        "langton-8vant@2000": 10996744012725582060,
        "langton-8vant@6100": 8593412943489213196,
        "langton-8vant@90000": 2617641294791119393,
        "langton-lr@10000": 3539784907615600960,
        "langton-lr@11200": 9674664349324975619,
        "langton-rl@10000": 6041864626423459778,
        "langton-rl@11200": 6998442503622411417,
        "rf-counter@12": 13835702923447703875,
        "rf-counter@28": 3662250993627870623,
        "rf-counter@4": 14548518183766567563,
        "rf-counter@60": 3567696672457259879,
        "rf-counter@72": 12779216805508668771,
        "rrf-counter@16": 5408263372508979311,
        "rrf-counter@4": 14548518183766567563,
        "rrf-counter@40": 17801551536643732871,
        "rrrf-counter@12": 75052466940923983,
        "rrrf-counter@4": 14548518183766567563,
        "rrrf-counter@40": 6617038559486864787,
        "square-lrrrrrllr@10000": 1090164046778661698,
        "square-lrrrrrllr@100000": 4761775806642395175,
        "square-lrrrrrllr@1000000": 13609793236900349212,
        "triangle-rrlllrlllrrr@15000": 8071064956923848126,
        "triangle-rrlllrlllrrr@15900": 2840097210609732104,
        "triangle-rrlllrlllrrr@20000": 6815757028635330235,
        "triangle-rrlllrlllrrr@200000": 2530248623587283446,
        "triangle-rrlllrlllrrr@50000": 14063313892923866267,
        "trivial-r@4": 14149494824425903347,
        "turk-dragon@11044": 16114119351643550835,
        "turk-dragon@175268": 5090435590075302037,
        "turk-dragon@2798244": 10605003130093548349,
        "turk-dragon@44747428": 7075970601243247694,
        "turk-dragon@708": 13901512316844245534,
        "turk-fibonacci@10231296": 14093442412915981660,
        "turk-fibonacci@13111": 2982406062455645218,
        "turk-fibonacci@135810": 9332438315718608295,
        "turk-fibonacci@32524": 16491866188124077890,
        "turk-fibonacci@52318": 453224883386861628,
        "turk-fibonacci@924098": 16989572045316583461,
        "turk-replicator@15075198": 7548247247279553377,
        "turk-replicator@153": 11073894315253315167,
        "turk-replicator@40717": 12603461180639966161,
        "turk-replicator@7425270": 10057668695782528515,
        "turk-replicator@7456782": 8772431103475908942,
        "turk-replicator@7537500": 6335659017200974056,
        "turk-replicator@7537597": 5973897059164779175,
        "turk-rl-simulator@158519": 12403762259536527001,
        "turk-rl-simulator@350": 989501275294040823,
        "turk-rl-simulator@446131": 2951436331166594108,
        "turk-rl-simulator@4670411": 15637903783660609562,
        "turk-rl-simulator@4815109": 7743712408687803331,
        "turk-rl-simulator@79841": 3148265590309628405,
        "turk-sieve@10000": 4196972133907525461,
        "turk-sieve@2050": 3764522270179777439,
        "turk-sieve@5000": 9747602009065697315,
        "turk-sir-dieout@40": 3087824405320902276,
        "turk-sir-dieout@58": 105521845883123879,
        "turk-sir-dieout@6": 5685726036567583814,
        "turk-sir-sweep@137": 16513472207876195161,
        "turk-sir-sweep@251": 5916582194843586194,
        "turk-sir-sweep@3043": 18121975797681764790,
        "turk-sir-sweep@483": 22947470953935946,
        "turk-sir-sweep@571": 13229553061183411015,
    ]

    /// F215/F257: the Library's thumbnailer runs a preset to
    /// `min(thumbnailStep, 8,000,000)` (Turmites/Library/Thumbnailer.swift);
    /// a preset past that cap would silently render a different step.
    @Test(.enabled(if: Self.presetsAvailable)) func thumbnailStepsAreWithinTheThumbnailerCap() throws {
        for preset in try Self.loadPresets() {
            #expect(preset.thumbnailStep <= 8_000_000, "\(preset.id): thumbnailStep \(preset.thumbnailStep) exceeds the thumbnailer's cap")
        }
    }

    @Test(.enabled(if: Self.presetsAvailable)) func presetsDecodeAndParse() throws {
        let presets = try Self.loadPresets()
        #expect(presets.count == 32, "M3 roster + M5 colonies + the Wikipedia ants + the M6 Turk showcase + the M7 Gale-book presets")
        #expect(Set(presets.map(\.id)).count == presets.count, "unique ids")
        for preset in presets {
            let rule = try RuleText.detect(preset.rule).rule
            #expect(rule.stateCount >= 1, "\(preset.id)")
            #expect(!preset.citation.isEmpty, "\(preset.id): citation required (§9)")
            let words = preset.blurb.split(whereSeparator: \.isWhitespace).count
            #expect(words <= 50, "\(preset.id): blurb ≤ 50 words (§9), has \(words)")
            #expect(preset.thumbnailStep > 0, "\(preset.id)")
            // Composite chart classes (M6, SIR) must name real, distinct states.
            if let classes = preset.stateClasses {
                var seen: Set<Int> = []
                for cls in classes {
                    #expect(!cls.states.isEmpty, "\(preset.id): class \(cls.name) empty")
                    for state in cls.states {
                        #expect(state >= 1 && state <= rule.stateCount, "\(preset.id): class \(cls.name) state \(state)")
                        #expect(seen.insert(state).inserted, "\(preset.id): state \(state) in two classes")
                    }
                }
            }
            for landmark in preset.landmarks {
                #expect(landmark.step > 0, "\(preset.id): \(landmark.name)")
            }
        }
    }

    /// The specific §9 roster rows this milestone promises.
    @Test(.enabled(if: Self.presetsAvailable)) func rosterMatchesSpec() throws {
        let byID = Dictionary(
            uniqueKeysWithValues: try Self.loadPresets().map { ($0.id, $0) })
        #expect(byID["langton-rl"]?.rule == "RL")
        #expect(byID["langton-rl"]?.landmarks.contains { $0.step == 11_200 } == true)
        #expect(byID["ant-12-rrll"]?.landmarks.contains { $0.step == 16_464 } == true)
        #expect(byID["ant-9-rllr"]?.landmarks.contains { $0.step == 38_836 } == true)
        #expect(byID["ant-6-rrl"]?.landmarks.contains { $0.step == 786 } == true)
        #expect(byID["rf-counter"]?.landmarks.contains { $0.step == 4 } == true)
        // Ant numbering sanity via the engine's own codec.
        let ant51 = try RuleText.detect(byID["ant-51"]!.rule).rule
        #expect(AntNumber.of(ant51)?.decimal == 51)
        let ant9 = try RuleText.detect(byID["ant-9-rllr"]!.rule).rule
        #expect(AntNumber.of(ant9)?.decimal == 9)

        // Session 5: Wikipedia's multi-colour ants (author request). Ant
        // numbers per §2.3 — L-leading strings are mirror twins of the
        // canonical leading-1 numeral.
        func antNumber(_ id: String) throws -> (decimal: Int?, binary: String, isMirrorTwin: Bool)? {
            let preset = try #require(byID[id], "preset \(id) present")
            return AntNumber.of(try RuleText.detect(preset.rule).rule)
        }
        let ant5 = try antNumber("ant-5-rlr")
        #expect(ant5?.decimal == 5 && ant5?.isMirrorTwin == false)
        let square = try antNumber("square-lrrrrrllr")
        #expect(square?.decimal == 262 && square?.isMirrorTwin == true)
        let convoluted = try antNumber("convoluted-highway")
        #expect(convoluted?.decimal == 3158 && convoluted?.isMirrorTwin == true)
        let triangle = try antNumber("triangle-rrlllrlllrrr")
        #expect(triangle?.decimal == 3143 && triangle?.isMirrorTwin == false)
        #expect(byID["ant-5-rlr"]?.landmarks.contains { $0.step == 616 } == true)
        #expect(byID["ant-5-rlr"]?.citation.contains("Gale 1998") == true, "SPEC §9's Ant 5 row")
        #expect(byID["convoluted-highway"]?.landmarks.contains { $0.step == 35_840 } == true)
        #expect(byID["triangle-rrlllrlllrrr"]?.landmarks.contains { $0.step == 15_900 } == true)

        // M5: the Langton colonies (§9) — RL with multi-head starts. The
        // 2-vant pair is a 180° rotation of itself; the 8-vant octet is a
        // 90° rotation of itself (the symmetric starts behind Plates 10–11).
        let pair = try #require(byID["langton-2vant"])
        #expect(pair.rule == "RL")
        let pairHeads = try #require(pair.initial?.heads)
        #expect(pairHeads.count == 2)
        // 180° about the centre of cell (1, 0): (x, y) → (2−x, −y), d + 2.
        #expect(
            Self.isSymmetric(pairHeads) { (2 - $0, -$1, ($2 &+ 2) & 3) },
            "the pair must start centrally symmetric (Plate 10)")
        let octet = try #require(byID["langton-8vant"])
        #expect(octet.rule == "RL")
        let octetHeads = try #require(octet.initial?.heads)
        #expect(octetHeads.count == 8)
        // 90° clockwise about the grid point (0, 0): (x, y) → (y, −x−1), d + 1.
        #expect(
            Self.isSymmetric(octetHeads) { ($1, -$0 - 1, ($2 &+ 1) & 3) },
            "the octet must start fourfold symmetric (Plate 11)")
    }

    /// True when the transform permutes the head poses onto themselves.
    private static func isSymmetric(
        _ heads: [Head], under transform: (Int32, Int32, UInt8) -> (Int32, Int32, UInt8)
    ) -> Bool {
        let poses = Set(heads.map { "\($0.position.x),\($0.position.y),\($0.direction.rawValue)" })
        return heads.allSatisfy { head in
            let (x, y, direction) = transform(
                head.position.x, head.position.y, head.direction.rawValue)
            return poses.contains("\(x),\(y),\(direction)")
        }
    }

    /// Every preset survives a run to its largest landmark (capped), from
    /// its own initial condition — a preset that dies or crashes must not
    /// ship (§9).
    @Test(.enabled(if: Self.presetsAvailable)) func presetsRunToTheirLandmarks() throws {
        for preset in try Self.loadPresets() {
            let rule = try RuleText.detect(preset.rule).rule
            // The sieve spawns 1.5 heads per step forever, so its cost is
            // quadratic; its own §11.8 test covers it to 3,000, and this
            // survival pass stops at the decided-column chip.
            let cap: UInt64 = preset.id == "turk-sieve" ? 2_050 : 300_000
            let target = min(
                max(preset.landmarks.map(\.step).max() ?? 0, preset.thumbnailStep), cap)
            let simulator = try Simulator(
                rule: rule,
                initialCondition: preset.initial ?? .blank,
                topology: preset.topology ?? .infinite)
            let executed = simulator.step(Int(target))
            #expect(
                executed == Int(target),
                "\(preset.id) survived to \(target) (rule \(preset.rule))")
        }
    }

    /// Acceptance A, engine half: Langton to landmark 11,200 far inside 2 s.
    @Test(.timeLimit(.minutes(1)))
    func acceptanceALandmarkJumpIsFast() throws {
        let clock = ContinuousClock()
        let simulator = try Simulator(rule: RuleStringCodec.parse("RL"))
        let elapsed = clock.measure { simulator.step(11_200) }
        #expect(elapsed < .seconds(2), "acceptance A: landmark 11,200 < 2 s")
        #expect(simulator.stats.nonBlankCellCount == 860, "frozen golden cell count")
    }

    /// Writes the acceptance-A reference render (engine-rendered, 1 px/cell)
    /// when TURMITE_WRITE_ACCEPTANCE names a destination — the "screenshot
    /// in repo" §11.A compares against, with Q11's 180° note.
    @Test func writeAcceptanceReferenceIfRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["TURMITE_WRITE_ACCEPTANCE"]
        else { return }
        let simulator = try Simulator(rule: RuleStringCodec.parse("RL"))
        simulator.step(11_200)
        let bbox = try #require(simulator.stats.trackBoundingBox)
        let width = bbox.width
        let height = bbox.height
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for (cell, symbol) in simulator.nonBlankCellsSorted() where symbol != 0 {
            let px = Int(cell.x - bbox.minX)
            let py = Int(bbox.maxY - cell.y)
            let index = (py * width + px) * 4
            rgba[index] = 20
            rgba[index + 1] = 20
            rgba[index + 2] = 20
        }
        let data = Data(rgba)
        let provider = try #require(CGDataProvider(data: data as CFData))
        let image = try #require(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent))
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let destination = try #require(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }
}
