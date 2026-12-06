import Foundation

/// Spellings fixed in every transcription.
/// words: spelled as written, in any case, with or without spaces or hyphens ("ray march" → "Raymarch").
/// replacements: the right spelling, then what the model writes instead ("Sylvan": ["silvan", "sylvain"]).
/// As JSON: {"words":["Raymarch"],"replacements":{"Sylvan":["silvan"]}}.
struct Vocabulary: Codable, Equatable {
    var words: [String] = []
    var replacements: [String: [String]] = [:]

    init(words: [String] = [], replacements: [String: [String]] = [:]) {
        self.words = words
        self.replacements = replacements
        compile()
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        words = try c.decodeIfPresent([String].self, forKey: .words) ?? []
        replacements = try c.decodeIfPresent([String: [String]].self, forKey: .replacements) ?? [:]
        compile()
    }

    enum CodingKeys: String, CodingKey { case words, replacements }

    static func == (a: Vocabulary, b: Vocabulary) -> Bool { a.words == b.words && a.replacements == b.replacements }

    /// From JSON text; nil when it does not parse.
    static func parse(_ json: String) -> Vocabulary? {
        try? JSONDecoder().decode(Vocabulary.self, from: Data(json.utf8))
    }

    private var rules: [(NSRegularExpression, String)] = []

    private static let edge = "(?<![\\p{L}\\p{N}])", end = "(?![\\p{L}\\p{N}])"
    private static func escape(_ s: String) -> String { NSRegularExpression.escapedPattern(for: s) }

    /// Longest patterns first, so "fluid audio kit" wins over "fluid audio".
    private mutating func compile() {
        var found: [(String, String)] = []
        for (right, wrongs) in replacements {
            for wrong in wrongs {
                let parts = wrong.split(whereSeparator: { $0.isWhitespace || $0 == "-" }).map { Self.escape(String($0)) }
                if !parts.isEmpty { found.append((parts.joined(separator: "[\\s\\-]+"), right)) }
            }
        }
        for word in words {
            let letters = word.filter { !$0.isWhitespace && $0 != "-" }.map { Self.escape(String($0)) }
            if !letters.isEmpty { found.append((letters.joined(separator: "[\\s\\-]?"), word)) }
        }
        rules = found.sorted { $0.0.count > $1.0.count }.compactMap { pattern, right in
            guard let re = try? NSRegularExpression(pattern: Self.edge + pattern + Self.end, options: [.caseInsensitive]) else { return nil }
            return (re, NSRegularExpression.escapedTemplate(for: right))
        }
    }

    var isEmpty: Bool { rules.isEmpty }

    func apply(_ text: String) -> String {
        rules.reduce(text) { t, rule in
            rule.0.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: rule.1)
        }
    }
}
