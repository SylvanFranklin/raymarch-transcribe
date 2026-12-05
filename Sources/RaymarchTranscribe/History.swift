import Foundation

/// One transcription.
struct Entry: Codable {
    let id: String
    let date: Date
    /// Seconds of audio.
    let duration: Double
    let text: String
}

/// Transcriptions, one JSON object per line, oldest first, in
/// $XDG_DATA_HOME/raymarch-transcribe/history.jsonl (default ~/.local/share).
enum History {
    static var dir: URL {
        let env = ProcessInfo.processInfo.environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        let base = env.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        return base.appendingPathComponent("raymarch-transcribe")
    }
    static var file: URL { dir.appendingPathComponent("history.jsonl") }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func append(_ entry: Entry) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var line = try encoder.encode(entry)
        line.append(0x0A)
        if let h = try? FileHandle(forWritingTo: file) {
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: line)
        } else {
            try line.write(to: file)
        }
    }

    /// Newest first; lines that do not parse are skipped.
    static func all() -> [Entry] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? decoder.decode(Entry.self, from: Data($0.utf8)) }.reversed()
    }

    static func clear() throws {
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }
}
