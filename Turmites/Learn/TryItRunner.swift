import Foundation
import TurmiteCore

/// Executes a chapter's "Try it" script against the live Lab (SPEC.md §8:
/// the buttons drive the real canvas; running one hands over state exactly
/// as the Library's "Open in Lab" does).
extension LabSession {
    /// Returns an error message for the chapter UI, or nil on success.
    @discardableResult
    func runLearnScript(_ directive: TryItDirective, presets: [Preset]) -> String? {
        // 1. The experiment: a preset, an inline rule, or the current one.
        if let id = directive.presetID {
            guard let preset = presets.first(where: { $0.id == id }) else {
                return String(localized: "Preset '\(id)' is not in the Library.")
            }
            guard let rule = try? preset.machineRule() else {
                return String(localized: "Preset '\(id)' failed to parse.")
            }
            var initial = preset.initial ?? .blank
            if let head = directive.head { initial = Self.overridingHeads(of: initial, with: head) }
            if let scatter = directive.scatter {
                initial.components.append(Self.scatterComponent(count: scatter))
            }
            loadScripted(
                rule: rule, name: preset.name, topology: preset.topology ?? .infinite,
                initial: initial, stateClasses: preset.stateClasses ?? [])
        } else if let text = directive.ruleText {
            guard let rule = try? RuleText.detect(text).rule else {
                return String(localized: "Rule '\(text)' failed to parse.")
            }
            var initial = InitialCondition.blank
            if let head = directive.head { initial = Self.overridingHeads(of: initial, with: head) }
            if let scatter = directive.scatter {
                initial.components.append(Self.scatterComponent(count: scatter))
            }
            loadScripted(rule: rule, name: text, topology: .infinite, initial: initial)
        } else if directive.head != nil || directive.scatter != nil {
            // Head/scatter overrides only make sense with a fresh world.
            var initial = initialCondition
            if let head = directive.head { initial = Self.overridingHeads(of: initial, with: head) }
            if let scatter = directive.scatter {
                initial.components.append(Self.scatterComponent(count: scatter))
            }
            applyWorldSetup(topology: topology, initial: initial)
        }

        // 2. A perturbation comparison rebuilds the pair from step 0.
        if let flip = directive.compare {
            startComparison(flips: [flip])
        }

        // 3. Time: jump, then optional step-backs — as ONE headless owner
        // when both are present (two owners issued in the same pass
        // supersede each other).
        switch (directive.step, directive.stepBack) {
        case (let step?, let back?): jumpThenStepBackAndFit(step, back: back)
        case (let step?, nil): jumpAndFit(step)
        case (nil, let back?): stepBackScripted(back)
        case (nil, nil): break
        }

        // 4. Speed and transport.
        if let speed = directive.speed {
            if speed.isInfinite {
                maxSpeed = true
            } else {
                maxSpeed = false
                speedExponent = min(8, max(0, log10(speed).rounded()))
            }
        }
        if directive.run, !isRunning {
            playScripted()
        }

        // 5. View and overlays.
        if let mode = directive.view { viewMode = mode }
        if let flag = directive.diagonals { showTruchetDiagonals = flag }
        if let flag = directive.contour { showTruchetContour = flag }
        if let radius = directive.originProbeRadius {
            probeCentre = .origin
            probeRadius = radius
        }
        if let flag = directive.probe { showProbeOverlay = flag }
        if let flag = directive.follow { followHead = flag }
        if let flag = directive.showHeads { showHeads = flag }
        if let tab = directive.inspector {
            // "opens that inspector tab" (Docs/learn-format.md) — the panel
            // too, or the directive is a no-op on a fresh install (F120).
            inspectorTab = tab
            inspectorShown = true
        }
        return nil
    }

    /// A deterministic sprinkle of symbol-1 cells in the 41×41 region
    /// around the origin (chapter 3's "scatter black squares" experiment).
    private static func scatterComponent(count: Int) -> InitialComponent {
        var rng = SplitMix64(seed: 0xA11)
        var cells: [PlacedCell] = []
        var seen: Set<CellCoord> = []
        while cells.count < count {
            let x = Int32(rng.next() % 41) - 20
            let y = Int32(rng.next() % 41) - 20
            let cell = CellCoord(x: x, y: y)
            // Keep the start cell clear so the head's first read is blank.
            if cell == CellCoord(x: 0, y: 0) || seen.contains(cell) { continue }
            seen.insert(cell)
            cells.append(PlacedCell(x: x, y: y, symbol: 1))
        }
        return .cells(cells)
    }
}

extension LabSession {
    /// A `head:` override means THE head list is exactly this one head —
    /// including heads a §4.6 pattern component contributes (fibonacci /
    /// rl-simulator / replicator carry theirs inside the pattern text, and
    /// resolve() appends pattern heads independently of the explicit list).
    /// Each pattern is re-formatted without its head lines (M7 review's
    /// latent finding, now closed), and a seeded head population is
    /// dropped (review F213: on the SIR presets the override arrived on top
    /// of hundreds of random heads).
    static func overridingHeads(of initial: InitialCondition, with head: Head)
        -> InitialCondition
    {
        var result = initial
        result.heads = [head]
        result.components = initial.components.compactMap { component in
            if case .randomHeads = component { return nil }
            guard case .pattern(let text) = component,
                var pattern = try? PatternCodec.parse(text),
                !pattern.heads.isEmpty
            else { return component }
            pattern.heads = []
            guard let stripped = try? PatternCodec.format(pattern) else { return component }
            return .pattern(stripped)
        }
        return result
    }
}
