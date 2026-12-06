import Foundation

/// Removes verbal fillers (um, uh, uhm, er, erm, ah, hmm, mm) from a transcription, with the comma
/// or full stop that goes with them: "So, um, I think, uh." → "So, I think."
/// Words that only contain one are kept ("uh-huh", "umbrella"), and so is "ER" in capitals.
enum Fillers {
    private static let word = try! NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{N}'’\\-])(?:u+h+m*|u+m+|e+r+m*|a+h+|h+m+|m+m+)(?![\\p{L}\\p{N}'’\\-])",
        options: [.caseInsensitive])
    private static let soft: Set<Character> = [",", ";", ":"]
    private static let terminal: Set<Character> = [".", "!", "?", "…"]

    static func remove(_ text: String) -> String {
        var out = text
        var from = 0   // UTF-16 offset to search from
        while let m = word.firstMatch(in: out, range: NSRange(location: from, length: (out as NSString).length - from)),
              let r = Range(m.range, in: out) {
            let heard = out[r]
            if heard.count > 1, heard == heard.uppercased() { from = m.range.upperBound; continue }   // ER
            var prefix = String(out[..<r.lowerBound])
            while prefix.last?.isWhitespace == true { prefix.removeLast() }
            var rest = out[r.upperBound...]
            let atStart = prefix.isEmpty || terminal.contains(prefix.last!)
            var end = ""   // the sentence end that stays
            if let c = rest.first, soft.contains(c) {
                rest = rest.dropFirst()
            } else if let c = rest.first, terminal.contains(c) {
                let run = rest.prefix { terminal.contains($0) }
                rest = rest.dropFirst(run.count)
                if !atStart { end = String(run) }   // else the filler was the whole sentence
            }
            var tail = String(rest.drop { $0.isWhitespace })
            if !end.isEmpty || tail.isEmpty { while let c = prefix.last, soft.contains(c) || c.isWhitespace { prefix.removeLast() } }
            if atStart, end.isEmpty, heard.first?.isUppercase == true || prefix.isEmpty, let c = tail.first, c.isLowercase {
                tail = c.uppercased() + tail.dropFirst()
            }
            prefix += end
            from = (prefix as NSString).length
            out = prefix + (prefix.isEmpty || tail.isEmpty ? "" : " ") + tail
        }
        return out
    }
}
