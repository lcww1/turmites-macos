import Foundation
import TurmiteCore

/// Load the app's Library for tests and benchmarks from the full checkout.
/// A standalone copy of the Swift package can skip preset-dependent tests.
/// Missing presets in a full checkout must fail the tests.
public enum PresetFixtures {
    /// Minimal mirror of the app's Preset model (kept in sync by the tests
    /// failing to decode if the schema drifts).
    public struct PresetData: Codable, Sendable {
        public struct Landmark: Codable, Sendable {
            public var name: String
            public var step: UInt64
        }
        public struct StateClass: Codable, Sendable {
            public var name: String
            public var states: [Int]
        }
        public var id: String
        public var name: String
        public var rule: String
        public var blurb: String
        public var citation: String
        public var conventionNote: String?
        public var landmarks: [Landmark]
        public var thumbnailStep: UInt64
        public var topology: Topology?
        public var initial: InitialCondition?
        public var stateClasses: [StateClass]?
    }

    /// The repo root: five directories up from this file.
    public static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // → TurmiteTestSupport/
            .deletingLastPathComponent()  // → Sources/
            .deletingLastPathComponent()  // → TurmiteCore/
            .deletingLastPathComponent()  // → Packages/
            .deletingLastPathComponent()  // → repo root
    }

    /// True when the package sits inside the app repo (SPEC.md is there).
    public static var available: Bool {
        FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent("SPEC.md").path)
    }

    public static var presetsURL: URL {
        repoRoot
            .appendingPathComponent("Turmites")
            .appendingPathComponent("Resources")
            .appendingPathComponent("Presets.json")
    }

    public struct PresetsMissing: Error, CustomStringConvertible {
        public let path: String
        public var description: String {
            "the app's preset file is not at \(path) — moved? (PresetFixtures reads the app's Presets.json)"
        }
    }

    public static func load() throws -> [PresetData] {
        guard let data = FileManager.default.contents(atPath: presetsURL.path) else {
            throw PresetsMissing(path: presetsURL.path)
        }
        return try JSONDecoder().decode([PresetData].self, from: data)
    }
}
