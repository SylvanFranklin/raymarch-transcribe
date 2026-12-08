# raymarch-transcribe

Speech to text plugin for [Raymarch](https://github.com/SylvanFranklin/raymarch) with Phonon-2 and NVIDIA Parakeet TDT 0.6B v3, on device
through [FluidAudio](https://github.com/FluidInference/FluidAudio) Core ML models (Apple Neural Engine).

## Install

```sh
brew install sylvanfranklin/raymarch/raymarch-transcribe   # Apple Silicon, macOS 14 or later
```

From source: `make install` builds and copies raymarch-transcribe to `~/.local/bin`.
`make release VERSION=x.y.z` publishes a new version to the tap.

Models load from `~/Library/Application Support/FluidAudio/Models` (`$RAYMARCH_TRANSCRIBE_MODELS` names
the v3 folder; the others are beside it). A missing model is fetched from Hugging Face on first use:
Phonon-2 (360 MB), Parakeet TDT 0.6B v3 (460 MB), and Parakeet CTC 110M (100 MB) when there is a
vocabulary. The first load of Phonon-2 takes about 4 minutes (Core ML builds it for the Neural Engine, once).
`raymarch-transcribe models` shows which are installed. `record` and `file` write the download progress
to stderr; `serve` writes `{"event":"models","models":[{"id","name","megabytes","needed","state","percent"}]}`
lines, and Raymarch shows them and does not record until the models are ready.

## Speed

Two models, each where it is the fastest:

- A recording up to 15 s: [Phonon-2](https://huggingface.co/FermionResearch/Phonon-2), a re-training of
  Parakeet v3 for English. Its encoder has 5, 10 and 15 s functions, so a short recording runs on a
  short encoder.
- A longer recording: Parakeet TDT 0.6B v3, in 15 s windows. `serve` decodes the complete windows while
  you talk, so the stop decodes only the end.

Time from the end of the recording to the text, on an M3 (`raymarch-transcribe bench`):

| Recording | v3 only (0.1) | Now |
|---|---:|---:|
| 2.5 s | 65 ms | 17 ms |
| 4 s | 52 ms | 22 ms |
| 9 s | 91 ms | 45 to 60 ms |
| 14 s | 103 ms | 65 ms |
| 30 s | 145 to 400 ms | 90 ms |
| 60 s | 290 to 310 ms | 90 ms |

`RAYMARCH_TRANSCRIBE_MODEL=v3` uses v3 for all recordings: 25 languages, and a little more accurate on
English (LibriSpeech test-clean 2.27 % word errors, Phonon-2 2.47 %). macOS 14 uses v3 always: Phonon-2
needs macOS 15. `RAYMARCH_TRANSCRIBE_ENCODER=gpu` runs the encoders on the GPU; on an M3 the Neural
Engine is faster.

## Use

```sh
raymarch-transcribe record           # record until SIGINT/SIGTERM, then print the entry as JSON
raymarch-transcribe serve            # stay running for Raymarch: models loaded, recording starts in ~40 ms
raymarch-transcribe serve --warm     # also keep the microphone on: recording starts at once, with 0.3 s before it
raymarch-transcribe devices          # input devices; record/serve take --device builtin|default|<name>
raymarch-transcribe file talk.m4a    # transcribe files
raymarch-transcribe history [--json] [--limit N]
raymarch-transcribe last             # newest text
raymarch-transcribe clear
raymarch-transcribe path
raymarch-transcribe models [--json]  # the models and whether each is installed
raymarch-transcribe bench talk.wav   # time the transcription of files
raymarch-transcribe correct "ray march"   # apply the vocabulary and the filler removal to text
```

## Vocabulary

Words the transcription bends toward: list them, nothing more. A second, small model (Parakeet CTC
110M, ~100 MB, fetched once) listens for each word in the audio; a heard word spelled like it is
replaced when the audio fits the vocabulary word better ("Telphibious" → "Talthybius", "types" →
"Typst"). This is NVIDIA NeMo's CTC word spotting, through FluidAudio's vocabulary boosting. Then case,
spaces and hyphens are fixed ("stormy seas" → "StormySeas"). Real words that sound like a listed word
can be pulled toward it ("herder" → "Herdr"). Adds under 50 ms per recording.

Give it as JSON with `--vocabulary` or `$RAYMARCH_TRANSCRIBE_VOCABULARY`; `serve` also takes a
`vocabulary <json>` line on stdin. `correct` applies only the spelling pass.

```json
{"words": ["Raymarch", "Talthybius", "Typst"]}
```

## Fillers

Verbal fillers are removed from every transcription: um, uh, uhm, er, erm, ah, hmm, mm, with the
comma or full stop that goes with them ("So, um, I think, uh." → "So, I think."). "uh-huh" and "ER"
stay. `--keep-fillers` or `$RAYMARCH_TRANSCRIBE_KEEP_FILLERS=1` keeps them; `serve` also takes a
`fillers remove` or `fillers keep` line on stdin.

Recording uses the Mac's own microphone by default, so AirPods keep full audio quality. Quiet audio
is normalized and padded with silence before transcription. The last recording, as heard, is kept
as `last.wav` beside the history.

History: `$XDG_DATA_HOME/raymarch-transcribe/history.jsonl` (default `~/.local/share`), one
`{"id","date","duration","text"}` object per line. Empty transcriptions are not kept.

## Raymarch

Raymarch's `transcribe` extension runs this tool:

```toml
[extensions.transcribe]
enabled = true

[hotkeys.commands]
"transcribe:toggle" = "alt+t"          # start; press again to stop, transcribe and paste
"transcribe:history" = "alt+shift+t"   # browse past transcriptions; Enter pastes one
```

Vocabulary in the Raymarch config (applied without a restart):

```toml
[extensions.transcribe]
vocabulary = ["Raymarch", "Talthybius", "Typst"]
remove_fillers = true   # the default; false keeps um and uh
```

The process that records needs microphone permission: Raymarch asks for it the first time.
