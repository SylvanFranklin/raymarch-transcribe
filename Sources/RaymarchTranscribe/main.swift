import FluidAudio
import Foundation

let usage = """
usage: raymarch-transcribe <command>

  record [--device D] record the microphone until SIGINT or SIGTERM, then transcribe;
                      prints the entry as JSON and adds it to the history. D: builtin
                      (default; the Mac's own microphone, so AirPods keep full audio
                      quality), default (the system input) or part of a device name;
                      also $RAYMARCH_TRANSCRIBE_DEVICE
  serve [--device D] [--warm]
                      stay running for Raymarch: models loaded, recording starts at once;
                      stdin lines start, stop, cancel; JSON lines out. --warm keeps the
                      microphone on between recordings: no start delay, and 0.3 s before
                      start is kept
                      stdin "vocabulary <json>" sets the vocabulary; "fillers remove" or
                      "fillers keep" sets the filler removal
  devices             input devices
  file <audio>...     transcribe files (wav, m4a, mp3, flac) and add them to the history
  correct [text]      apply the vocabulary and the filler removal to text (else stdin)
  history [--json] [--limit N]
                      past transcriptions, newest first
  last                the text of the newest transcription
  clear               delete the history
  path                where the history and models are
  models [--json]     the models and whether each is installed; a missing one is fetched from
                      Hugging Face when it is first needed (record, serve, file), with its
                      progress on stderr; serve writes {"event":"models",…} lines instead

Vocabulary (record, serve, file, correct): --vocabulary JSON, else $RAYMARCH_TRANSCRIBE_VOCABULARY;
  {"words":["Raymarch","Talthybius"]}. A second model (Parakeet CTC 110M, fetched once) listens for
  each word and fixes what was misheard as it; then case, spaces and hyphens are fixed. correct
  does only the spelling pass.

Fillers (record, serve, file, correct): um, uh, uhm, er, erm, ah, hmm and mm are removed, with their
  comma or full stop. --keep-fillers or $RAYMARCH_TRANSCRIBE_KEEP_FILLERS=1 keeps them.

Models: $RAYMARCH_TRANSCRIBE_MODELS, else ~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3
Last recording as heard: <history dir>/last.wav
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

func device(_ args: [String]) -> InputDevice? {
    var spec = ProcessInfo.processInfo.environment["RAYMARCH_TRANSCRIBE_DEVICE"] ?? "builtin"
    if let i = args.firstIndex(of: "--device") {
        guard i + 1 < args.count else { fail("--device needs builtin, default or a device name") }
        spec = args[i + 1]
    }
    let device = InputDevice.find(spec)
    if device == nil && spec.lowercased() != "default" { fail("no input device matches \(spec); have: \(InputDevice.all().map(\.name).joined(separator: ", "))") }
    return device
}

/// Spellings fixed in every transcription: --vocabulary JSON, else $RAYMARCH_TRANSCRIBE_VOCABULARY;
/// serve also takes "vocabulary <json>" on stdin.
nonisolated(unsafe) var vocabulary = Vocabulary()
let booster = Booster()

func loadVocabulary(_ args: [String]) {
    var json = ProcessInfo.processInfo.environment["RAYMARCH_TRANSCRIBE_VOCABULARY"] ?? ""
    if let i = args.firstIndex(of: "--vocabulary") {
        guard i + 1 < args.count else { fail("--vocabulary needs JSON") }
        json = args[i + 1]
    }
    guard !json.isEmpty else { return }
    guard let v = Vocabulary.parse(json) else { fail("--vocabulary is not valid JSON: \(json)") }
    vocabulary = v
}

/// Removes --vocabulary and its value, and --keep-fillers.
func withoutVocabulary(_ args: [String]) -> [String] {
    var a = args.filter { $0 != "--keep-fillers" }
    guard let i = a.firstIndex(of: "--vocabulary") else { return a }
    a.removeSubrange(i..<min(i + 2, a.count))
    return a
}

/// Verbal fillers (um, uh) are removed from every transcription: --keep-fillers or
/// $RAYMARCH_TRANSCRIBE_KEEP_FILLERS=1 keeps them; serve also takes "fillers remove|keep" on stdin.
nonisolated(unsafe) var removeFillers = true

/// The text passes after the acoustic one: spelling is done by the caller, this removes fillers.
func clean(_ text: String) -> String { removeFillers ? Fillers.remove(text) : text }

/// The last recording, as heard (before normalizing), for checking a bad transcription.
nonisolated var lastAudio: URL { History.dir.appendingPathComponent("last.wav") }

/// Transcribes and returns an entry for a recording.
func transcribe(_ samples: [Float], with manager: AsrManager) async throws -> Entry {
    let text = try await Transcriber.transcribe(samples: samples, with: manager, booster: booster)
    return Entry(id: UUID().uuidString, date: Date(), duration: Double(samples.count) / 16000, text: text)
}

/// Adds the entry to the history and keeps the audio as last.wav.
func keep(_ entry: Entry, _ samples: [Float]) throws {
    try? FileManager.default.createDirectory(at: History.dir, withIntermediateDirectories: true)
    Audio.write(samples, to: lastAudio)
    if !entry.text.isEmpty { try History.append(entry) }
}

/// Transcribes, keeps and returns an entry for a recording.
func finish(_ samples: [Float], with manager: AsrManager) async throws -> Entry {
    let entry = try await transcribe(samples, with: manager)
    try keep(entry, samples)
    return entry
}

func record(_ args: [String]) async {
    let stop = Stop()
    let dev = device(args)
    guard await Capture.permission() else { fail("no microphone permission") }
    let loading = Task { try await Transcriber.load() }
    let capture: Capture
    do { capture = try Capture(device: dev) } catch { fail("could not record: \(error)") }
    capture.onLive = { ms in FileHandle.standardError.write(Data("live after \(ms) ms: \(capture.deviceName)\n".utf8)) }
    capture.start()
    await stop.wait()
    let samples = capture.stop()
    do { print(json(try await finish(samples, with: try await loading.value))) } catch { fail("\(error)") }
}

/// Stays running for Raymarch with the models loaded and the device set up, so recording starts at once.
/// Reads lines on stdin: "start", "stop" (after a tail that ends when the speaker is quiet, so the last
/// word is kept without a fixed wait), "cancel".
/// Writes JSON lines: {"event":"models","models":[…]} at the start and each time a model's state or
/// download percent changes (state: installed, missing, downloading, preparing, failed),
/// {"event":"ready"}, {"event":"live","ms":N}, {"event":"done","entry":{…}},
/// {"event":"error","message":"…"}. Exits when stdin closes.
func serve(_ args: [String]) async {
    setvbuf(stdout, nil, _IOLBF, 0)
    func emit(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        print(String(decoding: data, as: UTF8.self))
    }
    let dev = device(args)
    ModelTracker.shared.onChange = { all, _ in emit(["event": "models", "models": all.map(\.json)]) }
    ModelTracker.shared.say()
    // A missing model downloads while the permission question is open.
    let loading = Task { try await Transcriber.load() }
    guard await Capture.permission() else { emit(["event": "error", "message": "no microphone permission"]); exit(1) }
    let capture: Capture
    do { capture = try Capture(device: dev, warm: args.contains("--warm")) } catch { emit(["event": "error", "message": "\(error)"]); exit(1) }
    capture.onLive = { ms in emit(["event": "live", "ms": ms]) }
    let manager: AsrManager
    do { manager = try await loading.value } catch {
        emit(["event": "error", "message": "\(Model.speech.name) did not load: \(error.localizedDescription)"])
        exit(1)
    }
    emit(["event": "ready", "device": capture.deviceName])
    for await line in stdinLines() {
        switch line.trimmingCharacters(in: .whitespaces) {
        case "start":
            capture.start()
        case "stop":
            await capture.tail()
            let samples = capture.stop()
            do {
                let entry = try await transcribe(samples, with: manager)
                let object = try JSONSerialization.jsonObject(with: History.encoder.encode(entry))
                emit(["event": "done", "entry": object])
                try keep(entry, samples)   // after done: the text is pasted first
            } catch { emit(["event": "error", "message": "\(error)"]) }
        case "cancel":
            _ = capture.stop()
        case let l where l.hasPrefix("vocabulary "):
            if let v = Vocabulary.parse(String(l.dropFirst("vocabulary ".count))) { vocabulary = v; await booster.set(v) }
            else { emit(["event": "error", "message": "vocabulary is not valid JSON"]) }
        case "fillers remove": removeFillers = true
        case "fillers keep": removeFillers = false
        case "": break
        default: emit(["event": "error", "message": "unknown command \(line)"])
        }
    }
    exit(0)
}

func stdinLines() -> AsyncStream<String> {
    AsyncStream { continuation in
        Thread.detachNewThread {
            while let line = readLine() { continuation.yield(line) }
            continuation.finish()
        }
    }
}

func transcribeFiles(_ paths: [String]) async {
    guard !paths.isEmpty else { fail("file needs at least one audio file") }
    do {
        let manager = try await Transcriber.load()
        for path in paths {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            let text = try await Transcriber.transcribe(url, with: manager, booster: booster)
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

let allArgs = Array(CommandLine.arguments.dropFirst())
loadVocabulary(allArgs)
removeFillers = !allArgs.contains("--keep-fillers")
    && !["1", "true", "yes"].contains((ProcessInfo.processInfo.environment["RAYMARCH_TRANSCRIBE_KEEP_FILLERS"] ?? "").lowercased())
let args = withoutVocabulary(allArgs)
if args.first != "serve" {
    ModelTracker.shared.onChange = { all, changed in
        guard let s = all.first(where: { $0.model == changed }), s.state != .missing, s.state != .installed else { return }
        FileHandle.standardError.write(Data((s.line + "\n").utf8))
    }
}
if args.first == "models" { ModelTracker.shared.need(.vocabulary, !vocabulary.words.isEmpty) }
else if args.first != "correct" { await booster.set(vocabulary) }
switch args.first {
case "record": await record(Array(args.dropFirst()))
case "serve": await serve(Array(args.dropFirst()))
case "devices":
    for d in InputDevice.all() { print(d.name + (d.builtIn ? "\t(builtin)" : "")) }
case "file": await transcribeFiles(Array(args.dropFirst()))
case "correct":
    let rest = args.dropFirst()
    if rest.isEmpty { while let line = readLine() { print(clean(vocabulary.apply(line))) } }
    else { print(clean(vocabulary.apply(rest.joined(separator: " ")))) }
case "history": history(Array(args.dropFirst()))
case "last":
    guard let e = History.all().first else { exit(1) }
    print(e.text)
case "clear":
    do { try History.clear() } catch { fail("\(error)") }
case "path":
    print("history: \(History.file.path)")
    print("models:  \(Transcriber.modelDir.path)")
case "models":
    let all = ModelTracker.shared.all
    if args.contains("--json") {
        let data = (try? JSONSerialization.data(withJSONObject: all.map(\.json), options: [.sortedKeys])) ?? Data("[]".utf8)
        print(String(decoding: data, as: UTF8.self))
    } else {
        for s in all { print(s.line) }
        print("in \(Transcriber.modelDir.deletingLastPathComponent().path)")
    }
case "-h", "--help", "help": print(usage)
default:
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(2)
}
