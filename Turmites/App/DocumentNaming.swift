import Foundation

/// The default file name for a saved experiment (QUESTIONS.md Q29):
/// `<name> — <rule> — step N.turmite`, the rule dropped when it IS the
/// name (a survey row's name is its rule) and the step suffix absent at
/// step 0. Pure, so the hostless tests pin it.
enum DocumentNaming {
    /// UTF-8 bytes kept of the experiment name. The rule label is at most
    /// 32 characters by construction and the step at most 20 digits, so
    /// the whole stem stays inside APFS's 255-byte name limit.
    static let nameByteCap = 120

    static func suggestedFileName(name: String, rule: String, step: UInt64) -> String {
        let cleanName = truncated(sanitised(name), toBytes: nameByteCap)
        let cleanRule = sanitised(rule)
        var parts: [String] = []
        if !cleanName.isEmpty { parts.append(cleanName) }
        if !cleanRule.isEmpty, cleanRule != cleanName { parts.append(cleanRule) }
        // Plain digits: a locale-grouped step would vary between machines.
        if step > 0 { parts.append("step \(step)") }
        let stem = parts.isEmpty ? "Experiment" : parts.joined(separator: " — ")
        return stem + ".turmite"
    }

    /// Path separators become dashes and the Finder's colon a spaced dash;
    /// control characters become spaces, whitespace runs one space; a
    /// leading dot (a hidden file) is dropped.
    static func sanitised(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "/":
                out += "-"
            case ":":
                out += " -"
            case "\u{2028}", "\u{2029}":
                out += " "
            default:
                if scalar.properties.generalCategory == .control {
                    out += " "
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        var collapsed = Substring(out.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        while collapsed.first == "." { collapsed = collapsed.dropFirst() }
        return String(collapsed)
    }

    /// Cuts on a Character boundary, so a multibyte name never ends in a
    /// broken scalar, and never leaves a trailing space.
    static func truncated(_ text: String, toBytes cap: Int) -> String {
        guard text.utf8.count > cap else { return text }
        var result = ""
        for character in text {
            if result.utf8.count + character.utf8.count > cap { break }
            result.append(character)
        }
        while result.last == " " { result.removeLast() }
        return result
    }
}
