import AVFoundation
import Foundation

/// Captures one input device as 16 kHz mono Float32 samples in memory. The session is set up once,
/// so starting only starts the device; AVCaptureSession opens only that device, so recording the Mac's
/// microphone leaves AirPods playing at full quality.
final class Capture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "capture")
    private let lock = NSLock()
    private var samples: [Float] = []
    private var recording = false
    private var startedAt: Date?
    /// Called once per recording, when the first audio arrives: the microphone is live.
    var onLive: ((_ afterMs: Int) -> Void)?
    let deviceName: String

    init(device: InputDevice?) throws {
        let capture = device.flatMap { AVCaptureDevice(uniqueID: $0.uid) } ?? AVCaptureDevice.default(for: .audio)
        guard let capture else { throw Failure("no microphone") }
        deviceName = capture.localizedName
        super.init()
        let input = try AVCaptureDeviceInput(device: capture)
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else { throw Failure("could not open \(capture.localizedName)") }
        session.addInput(input)
        session.addOutput(output)
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        session.commitConfiguration()
    }

    static func permission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start() {
        lock.lock()
        samples = []
        samples.reserveCapacity(16000 * 30)
        recording = true
        startedAt = Date()
        lock.unlock()
        session.startRunning()
    }

    /// Stops the device and returns what was recorded.
    func stop() -> [Float] {
        lock.lock()
        recording = false
        let out = samples
        samples = []
        lock.unlock()
        session.stopRunning()
        return out
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return }
        let bytes = CMBlockBufferGetDataLength(block)
        var chunk = [Float](repeating: 0, count: bytes / MemoryLayout<Float>.size)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: &chunk) == kCMBlockBufferNoErr else { return }
        lock.lock()
        guard recording else { lock.unlock(); return }
        let first = samples.isEmpty
        samples.append(contentsOf: chunk)
        let started = startedAt
        lock.unlock()
        if first, let started { onLive?(Int(Date().timeIntervalSince(started) * 1000)) }
    }
}

enum Audio {
    /// Quiet speech (the built-in microphone at arm's length) comes out as "uh": raise its peak to
    /// about half scale, at most 20 times louder.
    static func normalized(_ s: [Float]) -> [Float] {
        let peak = s.reduce(Float(0)) { max($0, abs($1)) }
        guard peak > 0 else { return s }
        let gain = min(0.5 / peak, 20)
        return gain > 1 ? s.map { $0 * gain } : s
    }

    /// Writes 16 kHz mono samples to a WAV file, for checking what was heard.
    static func write(_ s: [Float], to url: URL) {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(s.count, 1))) else { return }
        buffer.frameLength = AVAudioFrameCount(s.count)
        s.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: s.count) }
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        guard let file = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false) else { return }
        try? file.write(from: buffer)
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
