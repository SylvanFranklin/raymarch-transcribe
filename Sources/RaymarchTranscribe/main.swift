import Foundation

let usage = """
usage: raymarch-transcribe <command>

  record [--device D] record the microphone until SIGINT or SIGTERM, then transcribe;
                      prints the entry as JSON and adds it to the history. D: builtin
                      (default; the Mac's own microphone, so AirPods keep full audio
                      quality), default (the system input) or part of a device name;
                      also $RAYMARCH_TRANSCRIBE_DEVICE
  devices             input devices
  file <audio>...     transcribe files (wav, m4a, mp3, flac) and add them to the history
  history [--json] [--limit N]
                      past transcriptions, newest first
  last                the text of the newest transcription
  clear               delete the history
  path                where the history and models are

Models: $RAYMARCH_TRANSCRIBE_MODELS, else ~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3
History: $XDG_DATA_HOME/raymarch-transcribe/history.jsonl (default ~/.local/share)
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("raymarch-transcribe: \(message)\n".utf8))
    exit(1)
}

func json(_ entry: Entry) -> String {
    String(decoding: (try? History.encoder.encode(entry)) ?? Data(), as: UTF8.self)
}

/// Catches SIGINT and SIGTERM from the moment it is made, so a stop sent while models load is kept.
final class Stop: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var sources: [DispatchSourceSignal] = []

    init() {
        let queue = DispatchQueue(label: "signals")
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            s.setEventHandler { [unowned self] in fire() }
            s.resume()
            sources.append(s)
        }
    }

    private func fire() {
        lock.lock()
        fired = true
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired { lock.unlock(); c.resume(); return }
            waiter = c
            lock.unlock()
        }
    }
}

func record(_ args: [String]) async {
    let stop = Stop()
    var spec = ProcessInfo.processInfo.environment["RAYMARCH_TRANSCRIBE_DEVICE"] ?? "builtin"
    if let i = args.firstIndex(of: "--device") {
        guard i + 1 < args.count else { fail("--device needs builtin, default or a device name") }
        spec = args[i + 1]
    }
    let device = InputDevice.find(spec)
    if device == nil && spec.lowercased() != "default" { fail("no input device matches \(spec); have: \(InputDevice.all().map(\.name).joined(separator: ", "))") }
    guard await Recorder.permission() else { fail("no microphone permission") }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("raymarch-transcribe-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let recorder = Recorder(url: url, device: device)
    // Models load while recording, so stopping only waits for the transcription.
    let loading = Task { try await Transcriber.load() }
    do { try recorder.start() } catch { fail("could not record: \(error)") }
    FileHandle.standardError.write(Data("recording; send SIGINT to stop\n".utf8))
    await stop.wait()
    let duration = await recorder.stop()
    do {
        let manager = try await loading.value
        let text = try await Transcriber.transcribe(url, with: manager)
        let entry = Entry(id: UUID().uuidString, date: Date(), duration: duration, text: text)
        if !text.isEmpty { try History.append(entry) }
        print(json(entry))
    } catch { fail("\(error)") }
}

func transcribeFiles(_ paths: [String]) async {
    guard !paths.isEmpty else { fail("file needs at least one audio file") }
    do {
        let manager = try await Transcriber.load()
        for path in paths {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            let text = try await Transcriber.transcribe(url, with: manager)
            let samples = (try? AudioDuration.seconds(url)) ?? 0
            let entry = Entry(id: UUID().uuidString, date: Date(), duration: samples, text: text)
            if !text.isEmpty { try History.append(entry) }
            print(text)
        }
    } catch { fail("\(error)") }
}

func history(_ args: [String]) {
    var asJSON = false, limit = Int.max
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--json": asJSON = true
        case "--limit":
            i += 1
            guard i < args.count, let n = Int(args[i]) else { fail("--limit needs a number") }
            limit = n
        default: fail("unknown option \(args[i])")
        }
        i += 1
    }
    let entries = Array(History.all().prefix(limit))
    if asJSON {
        let e = History.encoder
        print(String(decoding: (try? e.encode(entries)) ?? Data("[]".utf8), as: UTF8.self))
    } else {
        let f = ISO8601DateFormatter()
        for entry in entries { print("\(f.string(from: entry.date))\t\(entry.text)") }
    }
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "record": await record(Array(args.dropFirst()))
case "devices":
    for d in InputDevice.all() { print(d.name + (d.builtIn ? "\t(builtin)" : "")) }
case "file": await transcribeFiles(Array(args.dropFirst()))
case "history": history(Array(args.dropFirst()))
case "last":
    guard let e = History.all().first else { exit(1) }
    print(e.text)
case "clear":
    do { try History.clear() } catch { fail("\(error)") }
case "path":
    print("history: \(History.file.path)")
    print("models:  \(Transcriber.modelDir.path)")
case "-h", "--help", "help": print(usage)
default:
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(2)
}
