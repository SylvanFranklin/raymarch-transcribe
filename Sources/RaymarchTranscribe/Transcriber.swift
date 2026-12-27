import CoreML
import FluidAudio
import Foundation

/// The speech models to choose from, all Parakeet TDT 0.6B v3 or a re-training of it, through
/// FluidAudio's Core ML models. $RAYMARCH_TRANSCRIBE_MODEL or --model selects one.
enum Speech: String, CaseIterable, Sendable {
    /// Phonon-2: English only. Its encoder has 5, 10 and 15 s functions, so a short recording runs
    /// on a short encoder. The fastest. macOS 15 or later.
    case phonon2
    /// Parakeet TDT 0.6B v3: 25 languages, a little more accurate on English, one 15 s encoder.
    case v3

    static var current: Speech {
        let named = ProcessInfo.processInfo.environment["RAYMARCH_TRANSCRIBE_MODEL"].flatMap { Speech(rawValue: $0.lowercased()) }
        if let named { return named }
        if #available(macOS 15, *) { return .phonon2 }
        return .v3
    }

    var version: AsrModelVersion { self == .phonon2 ? .phonon2 : .v3 }
    var name: String { self == .phonon2 ? "Phonon-2" : "Parakeet TDT 0.6B v3" }
    var megabytes: Int { self == .phonon2 ? 360 : 460 }
    var folder: String { self == .phonon2 ? "phonon-2" : "parakeet-tdt-0.6b-v3" }
}

/// The loaded speech models. A recording that fits the model's 15 s window goes to `short`. A longer
/// one is decoded in windows, and goes to `long`: Phonon-2 cuts its windows at pauses with no overlap,
/// which leaves wrong capitals and punctuation at the cuts; v3 overlaps its windows and merges them.
struct Engine: Sendable {
    let short: AsrManager
    let long: AsrManager

    /// samples: as the model gets them, with the silence.
    func manager(for samples: Int) -> AsrManager { samples > ASRConstants.maxModelSamples ? long : short }

    /// After an idle time the first use of an encoder can wait about 3 s for the Neural Engine, it seems for
    /// each size (5, 10, 15 s) separately. Use each on silence while the speaker talks, so the wait overlaps
    /// the recording. Skips a size the recording has outgrown.
    func wake(for capture: Capture) async {
        for seconds in Speech.current == .phonon2 ? [4, 9, 14] : [14] {
            guard !Task.isCancelled else { return }
            guard capture.count < 16000 * (seconds + 1), var state = try? TdtDecoderState(decoderLayers: 2) else { continue }
            _ = try? await short.transcribe([Float](repeating: 0, count: 16000 * seconds), decoderState: &state)
        }
    }
}

enum Transcriber {
    /// The folder with one folder per model: beside $RAYMARCH_TRANSCRIBE_MODELS (the v3 folder), else
    /// where FluidAudio keeps its models.
    static var modelsDir: URL {
        if let p = ProcessInfo.processInfo.environment["RAYMARCH_TRANSCRIBE_MODELS"], !p.isEmpty {
            return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true).deletingLastPathComponent()
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }

    /// The folder of a speech model. FluidAudio fetches files missing from it the first time.
    static func dir(_ speech: Speech) -> URL {
        if speech == .v3, let p = ProcessInfo.processInfo.environment["RAYMARCH_TRANSCRIBE_MODELS"], !p.isEmpty {
            return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true)
        }
        return modelsDir.appendingPathComponent(speech.folder, isDirectory: true)
    }

    /// $RAYMARCH_TRANSCRIBE_ENCODER: ane (the default; the fastest on an M3), gpu or cpu.
    static var encoderUnits: MLComputeUnits? {
        switch ProcessInfo.processInfo.environment["RAYMARCH_TRANSCRIBE_ENCODER"]?.lowercased() {
        case "gpu": return .cpuAndGPU
        case "cpu": return .cpuOnly
        default: return nil
        }
    }

    private static func load(_ speech: Speech, as model: Model) async throws -> AsrManager {
        let tracker = ModelTracker.shared
        do {
            let models = try await AsrModels.load(from: dir(speech), version: speech.version, encoderComputeUnits: encoderUnits,
                                                  progressHandler: tracker.progress(for: model, scale: 2))
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            // The first transcription of a model is slow (140 to 220 ms more): do it now, on silence.
            var state = try TdtDecoderState(decoderLayers: 2)
            for seconds in speech == .phonon2 ? [4, 9, 14] : [14] {
                _ = try? await manager.transcribe([Float](repeating: 0, count: 16000 * seconds), decoderState: &state)
            }
            tracker.set(model, .installed)
            return manager
        } catch {
            tracker.set(model, model.installed ? .installed : .failed)
            throw error
        }
    }

    /// Both models at the same time; with v3 as the speech model, it is the two of them.
    static func load() async throws -> Engine {
        guard Speech.current != .v3 else {
            let manager = try await load(.v3, as: .speech)
            return Engine(short: manager, long: manager)
        }
        async let short = load(Speech.current, as: .speech)
        async let long = load(.v3, as: .long)
        return try await Engine(short: short, long: long)
    }

    static func transcribe(_ url: URL, with engine: Engine, booster: Booster) async throws -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "" }
        return try await transcribe(samples: AudioConverter().resampleAudioFile(path: url.path), with: engine, booster: booster)
    }

    /// Silence padding: the model drops words that start or end right at the edge.
    static let pad = [Float](repeating: 0, count: 16000 / 4)

    /// 16 kHz mono samples. `live`: the recording they are from, if previews ran on it.
    static func transcribe(samples: [Float], with engine: Engine, booster: Booster, live: Live? = nil) async throws -> String {
        guard samples.count >= 16000 / 4 else { return "" }   // under a quarter second
        let input: [Float]
        if let live { input = await live.input(samples) + pad } else { input = pad + Audio.normalized(samples) + pad }
        var state = try TdtDecoderState(decoderLayers: 2)
        let result = try await engine.manager(for: input.count).transcribe(input, decoderState: &state, reuse: live?.reuse)
        let text = await booster.correct(result.text, timings: result.tokenTimings ?? [], audio: input)
        return clean(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One recording while it is made. A recording longer than the model's 15 s window is decoded in
/// windows; preview() decodes the windows that are complete while the speaker talks, and FluidAudio
/// keeps them, so the transcription at the stop decodes only the end. The windows must be the same
/// samples each time, so the gain is set once.
actor Live {
    nonisolated let reuse = BatchWindowReuseContext()
    private var gain: Float?

    /// No preview before this many samples: one window holds them.
    static let first = 16000 * 15
    /// Samples between previews.
    static let step = 16000 * 3

    /// The samples as the model gets them, without the silence at the end.
    func input(_ samples: [Float]) -> [Float] {
        let peak = Audio.peak(samples)
        // Louder than before and it would clip: a new gain, and the windows are decoded again.
        if gain.map({ $0 * peak > 1 }) ?? true { gain = Audio.gain(peak: peak) }
        return Transcriber.pad + Audio.scaled(samples, by: gain ?? 1)
    }

    func preview(_ samples: [Float], with engine: Engine) async {
        guard samples.count > Self.first, var state = try? TdtDecoderState(decoderLayers: 2) else { return }
        _ = try? await engine.long.transcribe(input(samples), decoderState: &state, reuse: reuse)
    }

    /// Previews the recording as it grows, until cancelled.
    nonisolated func follow(_ capture: Capture, with engine: Engine) async {
        var done = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 250_000_000)
            let n = capture.count
            guard !Task.isCancelled, n > Self.first, n - done >= Self.step else { continue }
            done = n
            await preview(capture.snapshot(), with: engine)
        }
    }
}
