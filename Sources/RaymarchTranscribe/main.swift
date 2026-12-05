import Foundation

let usage = """
usage: raymarch-transcribe <command>

  record              record the microphone until SIGINT or SIGTERM, then transcribe;
                      prints the entry as JSON and adds it to the history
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

/// Waits for SIGINT or SIGTERM.
func untilSignal() async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        var sources: [DispatchSourceSignal] = []
        var fired = false
        let queue = DispatchQueue(label: "signals")
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            s.setEventHandler {
                guard !fired else { return }
                fired = true
                sources.forEach { $0.cancel() }
                done.resume()
            }
            s.resume()
            sources.append(s)
        }
    }
}

func record() async {
    guard await Recorder.permission() else { fail("no microphone permission") }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("raymarch-transcribe-\(UUID().uuidString).caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let recorder = Recorder(url: url)
    // Models load while recording, so stopping only waits for the transcription.
    let loading = Task { try await Transcriber.load() }
    do { try recorder.start() } catch { fail("could not record: \(error)") }
    FileHandle.standardError.write(Data("recording; send SIGINT to stop\n".utf8))
    await untilSignal()
    let duration = recorder.stop()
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
case "record": await record()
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
