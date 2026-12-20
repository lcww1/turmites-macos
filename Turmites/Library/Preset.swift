import CoreGraphics
import Foundation
import TurmiteCore

/// A landmark chip: jumps the Lab to a step and fits the view (SPEC.md §9).
struct PresetLandmark: Codable, Hashable, Identifiable {
    var name: String
    var step: UInt64

    var id: String { "\(name)@\(step)" }
}

/// One shipped Library preset (SPEC.md §9): metadata + rule text + landmark
/// chips + a thumbnail step. Loaded from Resources/Presets.json.
/// A named group of head states for the Measure tab's heads-by-state chart
/// (M6: Turk's SIR model charts susceptible / infectious / recovered
/// composites, not its eight raw states — Fig. 15b).
struct PresetStateClass: Codable, Hashable, Identifiable {
    var name: String
    /// 1-based states summed into this class.
    var states: [Int]
    var id: String { name }
}

struct Preset: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    /// Any accepted rule text form (§2.4).
    var rule: String
    /// ≤ 50 words (§9).
    var blurb: String
    var citation: String
    /// Start-heading / mirror-form notes where the source differs (§2.5).
    var conventionNote: String?
    var landmarks: [PresetLandmark]
    var thumbnailStep: UInt64
    /// nil = infinite.
    var topology: Topology?
    /// Optional composite state classes for the heads-by-state chart.
    var stateClasses: [PresetStateClass]?
    /// nil = blank grid with the default head (§2.5).
    var initial: InitialCondition?
    /// A head cap that is part of the experiment (a Survey row's budget —
    /// review F207); nil = Settings' spawn cap. Absent from every shipped
    /// preset.
    var headCap: Int?

    func machineRule() throws -> MachineRule {
        try RuleText.detect(rule).rule
    }
}

/// One card's thumbnail state — its own observable, so a completion
/// invalidates that card alone (review F228: every completion re-rendered
/// every visible card, twice).
@MainActor @Observable
final class ThumbnailSlot {
    private(set) var image: CGImage?
    private(set) var failed = false
    fileprivate var requested = false

    fileprivate func finish(_ rendered: CGImage?) {
        if let rendered {
            image = rendered
        } else {
            failed = true
        }
    }
}

/// Loads and validates the bundled presets, and caches thumbnails.
@MainActor @Observable
final class PresetStore {
    private(set) var presets: [Preset] = []
    /// Parsed once at load (review F228: each card body re-parsed its rule
    /// text twice; Turk's tables run to hundreds of entries).
    private(set) var rules: [String: MachineRule] = [:]
    private(set) var slots: [String: ThumbnailSlot] = [:]
    /// Generation runs through one queue, two at a time (review F227: a
    /// detached simulation per visible card saturated the cooperative
    /// pool and starved the engine actor's step batches).
    private var queue: [Preset] = []
    private var running = 0
    private static let concurrency = 2

    init() {
        load()
    }

    private func load() {
        guard let url = Bundle.main.url(forResource: "Presets", withExtension: "json"),
            let data = try? Data(contentsOf: url)
        else {
            NSLog("Turmites: Presets.json missing from the bundle")
            return
        }
        do {
            let all = try JSONDecoder().decode([Preset].self, from: data)
            // A preset whose rule text fails to parse must not ship (§9);
            // drop it loudly rather than crash the Library.
            presets = all.filter { preset in
                guard let rule = try? preset.machineRule() else {
                    NSLog("Turmites: preset '\(preset.id)' has invalid rule text — hidden")
                    return false
                }
                rules[preset.id] = rule
                slots[preset.id] = ThumbnailSlot()
                return true
            }
        } catch {
            NSLog("Turmites: Presets.json failed to decode: \(error)")
        }
    }

    /// The parsed rule of a shipped preset.
    func rule(for preset: Preset) -> MachineRule? { rules[preset.id] }

    /// The card's slot; `requestThumbnail` fills it on first appearance.
    func slot(for preset: Preset) -> ThumbnailSlot {
        if let slot = slots[preset.id] { return slot }
        let slot = ThumbnailSlot()
        slots[preset.id] = slot
        return slot
    }

    /// Queues generation for a card that has appeared (a `.task(id:)`, so
    /// off-screen cards never start one). A failed render is remembered —
    /// never retried in a loop.
    func requestThumbnail(for preset: Preset) {
        let slot = slot(for: preset)
        guard !slot.requested else { return }
        slot.requested = true
        queue.append(preset)
        drainQueue()
    }

    private func drainQueue() {
        while running < Self.concurrency, !queue.isEmpty {
            let preset = queue.removeFirst()
            running += 1
            Task { [preset] in
                let rendered = await Thumbnailer.render(preset: preset)
                if rendered == nil {
                    NSLog("Turmites: thumbnail render failed for preset '\(preset.id)'")
                }
                self.slot(for: preset).finish(rendered)
                self.running -= 1
                self.drainQueue()
            }
        }
    }
}
