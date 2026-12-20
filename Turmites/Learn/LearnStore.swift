import Foundation
import SwiftUI

/// Loads the guided course's chapters (SPEC.md §8) from the bundle. Files
/// are `ch01.md` … `ch11.md`; a chapter that fails to parse is reported in
/// place rather than crashing (content errors must be loud, not fatal).
@MainActor @Observable
final class LearnStore {
    private(set) var chapters: [LearnChapter] = []
    private(set) var loadErrors: [String] = []
    private let prefix: String
    private let numbers: ClosedRange<Int>

    /// The default loads the Learn course; Help reuses the same parser,
    /// renderer, and audit machinery with `prefix: "help"` (M8).
    init(prefix: String = "ch", numbers: ClosedRange<Int> = 1...11) {
        self.prefix = prefix
        self.numbers = numbers
        load()
    }

    private func load() {
        var loaded: [LearnChapter] = []
        for number in numbers {
            let name = String(format: "%@%02d", prefix, number)
            guard let url = Bundle.main.url(forResource: name, withExtension: "md"),
                let text = try? String(contentsOf: url, encoding: .utf8)
            else {
                loadErrors.append(String(localized: "\(name).md missing from the bundle"))
                continue
            }
            do {
                let chapter = try LearnParser.parse(text)
                loaded.append(chapter)
            } catch {
                loadErrors.append(String(localized: "\(name).md: \(String(describing: error))"))
            }
        }
        chapters = loaded.sorted { $0.number < $1.number }
    }
}
