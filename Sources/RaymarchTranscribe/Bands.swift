import Accelerate
import Foundation

/// The loudness of 96 frequency bands of the live microphone, for a visualizer. Only these levels leave
/// the process, never samples, and only while a client asks for them. Each update is one datagram to the
/// client's Unix socket: the RMS of the last 20 ms, then the peak amplitude in each band, as Float32.
/// Nothing is sent or kept when nobody listens at the socket.
final class Bands: @unchecked Sendable {
    static let count = 96
    private static let size = 2048, window = 768

    private let lock = NSLock()
    private var address: sockaddr_un?
    // Used on the capture queue only.
    private let socket = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
    private var recent = [Float](repeating: 0, count: window)
    private var fresh = 0
    private let setup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(size), .FORWARD)
    /// Periodic Hann, scaled so a sine of amplitude 1 has the level 1 (vDSP's real transform doubles).
    private let hann = (0..<window).map { (1 - cos(2 * Float.pi * Float($0) / Float(window))) / Float(window) }
    /// Linear in the bass, then logarithmic. No band is empty.
    static let edges: [Int] = (0...count).map { i in
        let extra = Double(size / 2 - 1 - count)
        return 1 + i + Int((extra * (exp2(Double(i) / Double(count) * 6) - 1) / 63).rounded())
    }

    init() { _ = fcntl(socket, F_SETFL, O_NONBLOCK) }

    deinit {
        close(socket)
        setup.map(vDSP_DFT_DestroySetup)
    }

    /// Nil stops it. False when the path is too long for a socket.
    func send(to path: String?) -> Bool {
        var next: sockaddr_un?
        if let path {
            var a = sockaddr_un()
            let bytes = Array(path.utf8)
            guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { return false }
            a.sun_family = sa_family_t(AF_UNIX)
            a.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: bytes) }
            next = a
        }
        lock.withLock { address = next }
        return true
    }

    /// 16 kHz samples, as they arrive.
    func add(_ chunk: [Float]) {
        guard var address = lock.withLock({ address }) else {
            if fresh >= 0 { recent = [Float](repeating: 0, count: Self.window); fresh = -1 }
            return
        }
        recent.append(contentsOf: chunk)
        recent.removeFirst(recent.count - Self.window)
        fresh = max(0, fresh) + chunk.count
        guard fresh >= 160 else { return }   // at most each 10 ms
        fresh = 0
        let levels = [vDSP.rootMeanSquare(recent.suffix(320))] + Self.levels(recent, hann, setup)
        levels.withUnsafeBytes { data in
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = sendto(socket, data.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        }
    }

    private static func levels(_ samples: [Float], _ hann: [Float], _ setup: vDSP_DFT_Setup?) -> [Float] {
        guard let setup else { return [Float](repeating: 0, count: count) }
        let half = size / 2
        var even = [Float](repeating: 0, count: half), odd = even, re = even, im = even
        for i in 0..<window / 2 {
            even[i] = samples[2 * i] * hann[2 * i]
            odd[i] = samples[2 * i + 1] * hann[2 * i + 1]
        }
        vDSP_DFT_Execute(setup, even, odd, &re, &im)
        return (0..<count).map { b in
            var peak: Float = 0
            for i in edges[b]..<edges[b + 1] { peak = max(peak, re[i] * re[i] + im[i] * im[i]) }
            return peak.squareRoot()
        }
    }
}
