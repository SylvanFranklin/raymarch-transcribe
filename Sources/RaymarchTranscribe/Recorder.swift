import AVFoundation
import Foundation

/// Records one input device to a 16 kHz mono WAV file with AVCaptureSession, which opens only that
/// device: recording the Mac's microphone leaves AirPods playing at full quality.
final class Recorder: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioFileOutput()
    let url: URL
    /// nil records the system's default input.
    let device: InputDevice?
    private let lock = NSLock()
    private var finished = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(url: URL, device: InputDevice?) { self.url = url; self.device = device }

    static func permission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start() throws {
        let capture = device.flatMap { AVCaptureDevice(uniqueID: $0.uid) } ?? AVCaptureDevice.default(for: .audio)
        guard let capture else { throw Failure("no microphone") }
        let input = try AVCaptureDeviceInput(device: capture)
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else { throw Failure("could not open \(capture.localizedName)") }
        session.addInput(input)
        session.addOutput(output)
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        session.commitConfiguration()
        session.startRunning()
        output.startRecording(to: url, outputFileType: .wav, recordingDelegate: self)
        FileHandle.standardError.write(Data("input: \(capture.localizedName)\n".utf8))
    }

    /// Stops, waits for the file to be closed and returns seconds recorded.
    func stop() async -> Double {
        let seconds = output.recordedDuration.seconds
        if output.isRecording {
            output.stopRecording()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if finished { lock.unlock(); c.resume(); return }
                waiter = c
                lock.unlock()
            }
        }
        session.stopRunning()
        return seconds.isFinite ? seconds : 0
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        if let error { FileHandle.standardError.write(Data("recording ended: \(error.localizedDescription)\n".utf8)) }
        lock.lock()
        finished = true
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume()
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
