import FluidAudio
import Foundation

/// The models raymarch-transcribe runs. FluidAudio fetches a missing one from Hugging Face when it is
/// first loaded.
enum Model: String, CaseIterable, Sendable {
    /// Speech to text: Phonon-2, or the model $RAYMARCH_TRANSCRIBE_MODEL names. Always needed.
    case speech
    /// Parakeet TDT 0.6B v3 for recordings longer than 15 s. Needed when the speech model is another.
    case long
    /// Parakeet CTC 110M: listens for the vocabulary words. Needed only when there are words.
    case vocabulary

    var speech: Speech? { self == .speech ? Speech.current : self == .long ? .v3 : nil }
    var name: String { speech?.name ?? "Parakeet CTC 110M" }
    /// Size of the download, for display.
    var megabytes: Int { speech?.megabytes ?? 100 }

    /// The vocabulary model is kept beside the speech model.
    var directory: URL {
        switch self {
        case .speech: return Transcriber.dir(Speech.current)
        case .long: return Transcriber.dir(.v3)
        case .vocabulary:
            return Transcriber.modelsDir
                .appendingPathComponent(Repo.parakeetCtc110m.folderName, isDirectory: true)
        }
    }

    var installed: Bool {
        switch self {
        case .speech, .long: return AsrModels.modelsExist(at: directory, version: speech?.version ?? .v3)
        case .vocabulary: return CtcModels.modelsExist(at: directory)
        }
    }
}

/// Where each model is: on disk, missing, on its way from Hugging Face, or being built by Core ML after
/// a download (slow, the first time only). Says so on every change: serve writes a "models" JSON line,
/// the other commands a line on stderr.
final class ModelTracker: @unchecked Sendable {
    static let shared = ModelTracker()

    enum State: String { case installed, missing, downloading, preparing, failed }

    struct Status {
        let model: Model
        var state: State
        /// Of the download, while downloading.
        var percent = 0
        var needed: Bool

        var json: [String: Any] {
            var o: [String: Any] = ["id": model.rawValue, "name": model.name, "megabytes": model.megabytes,
                                    "needed": needed, "state": state.rawValue]
            if state == .downloading { o["percent"] = percent }
            return o
        }

        var line: String {
            switch state {
            case .installed: return "\(model.name): installed"
            case .missing: return "\(model.name): not installed (\(model.megabytes) MB)" + (needed ? "" : model == .long ? ", not needed" : ", not needed without a vocabulary")
            case .downloading: return "\(model.name): downloading \(percent)% of \(model.megabytes) MB"
            case .preparing: return "\(model.name): preparing, the first time only"
            case .failed: return "\(model.name): download failed"
            }
        }
    }

    private let lock = NSLock()
    /// Held from reading the statuses to the end of onChange, so changes are said in order.
    private let saying = NSLock()
    private var statuses: [Status] = Model.allCases.map {
        Status(model: $0, state: $0.installed ? .installed : .missing, needed: $0 == .speech || ($0 == .long && Speech.current != .v3))
    }
    /// All statuses, and the model that changed (nil: none, said on request).
    var onChange: (([Status], Model?) -> Void)?

    var all: [Status] { lock.withLock { statuses } }

    func say(_ changed: Model? = nil) {
        saying.withLock { onChange?(all, changed) }
    }

    private func update(_ model: Model, _ change: (inout Status) -> Void) {
        let changed: Bool = lock.withLock {
            guard let i = statuses.firstIndex(where: { $0.model == model }) else { return false }
            var s = statuses[i]
            change(&s)
            let differs = s.state != statuses[i].state || s.percent != statuses[i].percent || s.needed != statuses[i].needed
            statuses[i] = s
            return differs
        }
        if changed { say(model) }
    }

    func set(_ model: Model, _ state: State) { update(model) { $0.state = state; $0.percent = 0 } }
    func need(_ model: Model, _ needed: Bool) { update(model) { $0.needed = needed } }

    /// A FluidAudio progress handler for loading `model`. A load reports its download in the first
    /// 1/scale of its progress: half for one ModelHub load, a quarter for the two of the CTC models.
    func progress(for model: Model, scale: Double) -> ProgressHandler {
        { [self] p in
            switch p.phase {
            case .listing:
                update(model) { if $0.state != .downloading { $0.state = .downloading; $0.percent = 0 } }
            case .downloading(_, let total) where total > 0:
                let percent = Int(min(1, max(0, p.fractionCompleted * scale)) * 100)
                update(model) { $0.state = .downloading; $0.percent = max($0.percent, percent) }
            case .compiling:
                update(model) { if $0.state == .downloading { $0.state = .preparing; $0.percent = 0 } }
            default: break
            }
        }
    }
}
