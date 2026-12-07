import FluidAudio
import Foundation

/// Parakeet TDT 0.6B v3 through FluidAudio's Core ML models.
enum Transcriber {
    /// $RAYMARCH_TRANSCRIBE_MODELS, else the folder FluidAudio keeps v3 in. FluidAudio fetches
    /// files missing from it the first time.
    static var modelDir: URL {
        if let p = ProcessInfo.processInfo.environment["RAYMARCH_TRANSCRIBE_MODELS"], !p.isEmpty {
            return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models/parakeet-tdt-0.6b-v3", isDirectory: true)
    }

    static func load() async throws -> AsrManager {
        let tracker = ModelTracker.shared
        do {
            let models = try await AsrModels.load(from: modelDir, version: .v3, progressHandler: tracker.progress(for: .speech, scale: 2))
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            tracker.set(.speech, .installed)
            return manager
        } catch {
            tracker.set(.speech, Model.speech.installed ? .installed : .failed)
            throw error
        }
    }

    static func transcribe(_ url: URL, with manager: AsrManager, booster: Booster) async throws -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "" }
        return try await transcribe(samples: AudioConverter().resampleAudioFile(path: url.path), with: manager, booster: booster)
    }

    /// 16 kHz mono samples.
    static func transcribe(samples: [Float], with manager: AsrManager, booster: Booster) async throws -> String {
        guard samples.count >= 16000 / 4 else { return "" }   // under a quarter second
        // Silence padding on both ends: the model drops words that start or end right at the edge.
        let pad = [Float](repeating: 0, count: 16000 / 4)
        let input = pad + Audio.normalized(samples) + pad
        var state = try TdtDecoderState(decoderLayers: 2)
        let result = try await manager.transcribe(input, decoderState: &state)
        let text = await booster.correct(result.text, timings: result.tokenTimings ?? [], audio: input)
        return clean(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
