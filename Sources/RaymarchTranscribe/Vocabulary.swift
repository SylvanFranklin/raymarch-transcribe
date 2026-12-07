import FluidAudio
import Foundation

/// Words the transcription bends toward. Two passes:
/// 1. Acoustic: a second, small model (Parakeet CTC 110M) spots each word in the audio, and a heard
///    word or phrase that is spelled like it is replaced when the audio fits the vocabulary word
///    better ("Telphibious" → "Talthybius"). NVIDIA NeMo CTC word spotting (arXiv:2406.07096),
///    through FluidAudio's VocabularyBoostingSession.
/// 2. Spelling: any case, with or without spaces or hyphens ("stormy seas" → "StormySeas").
/// As JSON: {"words":["Raymarch","Talthybius"]}.
struct Vocabulary: Codable, Equatable {
    var words: [String] = []

    init(words: [String] = []) {
        self.words = words
        compile()
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        words = try c.decodeIfPresent([String].self, forKey: .words) ?? []
        compile()
    }

    enum CodingKeys: String, CodingKey { case words }

    static func == (a: Vocabulary, b: Vocabulary) -> Bool { a.words == b.words }

    /// From JSON text; nil when it does not parse.
    static func parse(_ json: String) -> Vocabulary? {
        try? JSONDecoder().decode(Vocabulary.self, from: Data(json.utf8))
    }

    private var rules: [(NSRegularExpression, String)] = []

    private mutating func compile() {
        let edge = "(?<![\\p{L}\\p{N}])", end = "(?![\\p{L}\\p{N}])"
        rules = words.sorted { $0.count > $1.count }.compactMap { word in
            let letters = word.filter { !$0.isWhitespace && $0 != "-" }.map { NSRegularExpression.escapedPattern(for: String($0)) }
            guard !letters.isEmpty,
                  let re = try? NSRegularExpression(pattern: edge + letters.joined(separator: "[\\s\\-]?") + end, options: [.caseInsensitive])
            else { return nil }
            return (re, NSRegularExpression.escapedTemplate(for: word))
        }
    }

    /// The spelling pass.
    func apply(_ text: String) -> String {
        rules.reduce(text) { t, rule in
            rule.0.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: rule.1)
        }
    }
}

/// The acoustic pass. Loads the CTC model (~100 MB, fetched once to the folder beside the speech model,
/// ~/Library/Application Support/FluidAudio/Models) only when there are words.
actor Booster {
    private(set) var vocabulary = Vocabulary()
    private var ctc: CtcModels?
    private var session: VocabularyBoostingSession?
    private var building: Task<VocabularyBoostingSession?, Never>?

    /// Starts building the session at once, so the first recording does not wait for it.
    func set(_ v: Vocabulary) {
        vocabulary = v
        session = nil
        let words = v.words.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        ModelTracker.shared.need(.vocabulary, !words.isEmpty)
        guard !words.isEmpty else { building = nil; return }
        let previous = building
        building = Task { [weak self] in
            _ = await previous?.value
            guard let self else { return nil }
            return await self.build(words)
        }
    }

    private func build(_ words: [String]) async -> VocabularyBoostingSession? {
        do {
            if ctc == nil {
                let tracker = ModelTracker.shared
                ctc = try await CtcModels.downloadAndLoad(to: Model.vocabulary.directory, variant: .ctc110m,
                                                          progressHandler: tracker.progress(for: .vocabulary, scale: 4))
                tracker.set(.vocabulary, .installed)
            }
            guard let ctc else { return nil }
            let context = CustomVocabularyContext(terms: words.map { CustomVocabularyTerm(text: $0) })
            // FluidAudio's defaults favour recall: a word that sounds like a vocabulary word ("herder",
            // "typist") is pulled toward it. Stricter thresholds missed most misheard words in tests.
            let s = try await VocabularyBoostingSession(vocabulary: context, ctcModels: ctc)
            session = s
            return s
        } catch {
            if ctc == nil { ModelTracker.shared.set(.vocabulary, Model.vocabulary.installed ? .installed : .failed) }
            FileHandle.standardError.write(Data("raymarch-transcribe: vocabulary model: \(error)\n".utf8))
            return nil
        }
    }

    /// Both passes. audio: the samples the timings refer to.
    func correct(_ text: String, timings: [TokenTiming], audio: [Float]) async -> String {
        var out = text
        if !text.isEmpty, !timings.isEmpty, let s = await currentSession(),
           let rescored = await s.rescore(text: text, tokenTimings: timings, audioSamples: audio) {
            out = rescored.text
        }
        return vocabulary.apply(out)
    }

    private func currentSession() async -> VocabularyBoostingSession? {
        if let session { return session }
        return await building?.value
    }
}
