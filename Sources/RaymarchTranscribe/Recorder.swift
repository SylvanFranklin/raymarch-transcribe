import AVFoundation
import Foundation

/// Records the default input device to a file in its own format.
final class Recorder {
    private let engine = AVAudioEngine()
    private var file: AVAudioFile?
    let url: URL
    private(set) var frames: AVAudioFramePosition = 0
    private var sampleRate = 16000.0

    init(url: URL) { self.url = url }

    static func permission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Failure("no microphone input") }
        sampleRate = format.sampleRate
        let out = try AVAudioFile(forWriting: url, settings: format.settings,
                                  commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        file = out
        let lock = NSLock()
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            lock.lock(); defer { lock.unlock() }
            guard let self, let file = self.file else { return }
            do { try file.write(from: buffer); self.frames += AVAudioFramePosition(buffer.frameLength) }
            catch { FileHandle.standardError.write(Data("raymarch-transcribe: write failed: \(error)\n".utf8)) }
        }
        engine.prepare()
        try engine.start()
    }

    /// Stops and closes the file; returns seconds recorded.
    func stop() -> Double {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        file = nil
        return Double(frames) / sampleRate
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
