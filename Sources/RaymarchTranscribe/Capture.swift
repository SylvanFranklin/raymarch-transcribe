import Accelerate
import AVFoundation
import Foundation

/// Captures one input device as 16 kHz mono Float32 samples in memory. The session is set up once,
/// so starting only starts the device; AVCaptureSession opens only that device, so recording the Mac's
/// microphone leaves AirPods playing at full quality. `warm` keeps the device running between recordings:
/// a recording starts at once, with the last `preroll` seconds before it, so a word said with the
/// keypress is kept. macOS shows the microphone as in use all the time.
final class Capture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "capture")
    /// Starts and stops the session, in order, off the caller's path.
    private let control = DispatchQueue(label: "capture.control")
    private let lock = NSLock()
    private var samples: [Float] = []
    private var recording = false
    private var announced = false
    private var startedAt: Date?
    let warm: Bool
    /// While warm and not recording: the newest audio, at most `prerollCount` samples.
    private var preroll: [Float] = []
    private static let prerollCount = 16000 * 3 / 10
    /// Called once per recording, when the first audio arrives: the microphone is live.
    var onLive: ((_ afterMs: Int) -> Void)?
    /// Band levels for a visualizer, whenever the microphone runs.
    let bands = Bands()
    let deviceName: String

    init(device: InputDevice?, warm: Bool = false) throws {
        self.warm = warm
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
        if warm { control.async { [session] in session.startRunning() } }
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
        samples = warm ? preroll : []
        preroll = []
        samples.reserveCapacity(16000 * 30)
        recording = true
        announced = !samples.isEmpty   // warm and running: live already
        startedAt = Date()
        lock.unlock()
        if announced { onLive?(0) }
        // After a stop still running there; warm, only if the device stopped (sleep, unplugged).
        control.sync { if !session.isRunning { session.startRunning() } }
    }

    /// Stops the device and returns what was recorded. The device stops on `control`, so this returns at once.
    func stop() -> [Float] {
        lock.lock()
        recording = false
        let out = samples
        samples = []
        lock.unlock()
        if !warm { control.async { [session] in session.stopRunning() } }
        return out
    }

    /// The number of samples recorded so far.
    var count: Int { lock.withLock { samples.count } }

    /// What is recorded so far; the recording goes on.
    func snapshot() -> [Float] { lock.withLock { samples } }

    /// Waits after the hotkey is let go so the last word is kept: at least 50 ms (audio still in flight),
    /// then until the last 150 ms are quiet, at most 300 ms. People mostly stop talking before they let go,
    /// so this is usually 50 ms, not a fixed 300.
    func tail() async {
        let begin = Date()
        try? await Task.sleep(nanoseconds: 50_000_000)
        while Date().timeIntervalSince(begin) < 0.3 {
            if quiet(last: 16000 * 150 / 1000) { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// The last `n` samples peak under a tenth of the recording's peak (or are near silence).
    private func quiet(last n: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard samples.count > n else { return false }
        var all: Float = 0, end: Float = 0
        for (i, s) in samples.enumerated() {
            let a = abs(s)
            all = max(all, a)
            if i >= samples.count - n { end = max(end, a) }
        }
        return end < max(all * 0.1, 0.002)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return }
        let bytes = CMBlockBufferGetDataLength(block)
        var chunk = [Float](repeating: 0, count: bytes / MemoryLayout<Float>.size)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: &chunk) == kCMBlockBufferNoErr else { return }
        bands.add(chunk)
        lock.lock()
        guard recording else {
            if warm {
                preroll.append(contentsOf: chunk)
                if preroll.count > Self.prerollCount { preroll.removeFirst(preroll.count - Self.prerollCount) }
            }
            lock.unlock()
            return
        }
        let first = !announced
        announced = true
        samples.append(contentsOf: chunk)
        let started = startedAt
        lock.unlock()
        if first, let started { onLive?(Int(Date().timeIntervalSince(started) * 1000)) }
    }
}

enum Audio {
    /// Quiet speech (the built-in microphone at arm's length) comes out as "uh": raise its peak to
    /// about half scale, at most 20 times louder.
    static func normalized(_ s: [Float]) -> [Float] { scaled(s, by: gain(peak: peak(s))) }

    static func peak(_ s: [Float]) -> Float { vDSP.maximumMagnitude(s) }

    static func gain(peak: Float) -> Float { peak > 0 ? max(1, min(0.5 / peak, 20)) : 1 }

    static func scaled(_ s: [Float], by gain: Float) -> [Float] { gain > 1 ? vDSP.multiply(gain, s) : s }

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
