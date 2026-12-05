# raymarch-transcribe

Speech to text for [Raymarch](../raymarch) with NVIDIA Parakeet TDT 0.6B v3, on device through
[FluidAudio](https://github.com/FluidInference/FluidAudio) Core ML models (Apple Neural Engine).

## Install

```sh
make install        # builds and copies raymarch-transcribe to ~/.local/bin
```

Models load from `~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3`
(`$RAYMARCH_TRANSCRIBE_MODELS` to change). FluidAudio fetches missing files on first use.

## Use

```sh
raymarch-transcribe record           # record until SIGINT/SIGTERM, then print the entry as JSON
raymarch-transcribe file talk.m4a    # transcribe files
raymarch-transcribe history [--json] [--limit N]
raymarch-transcribe last             # newest text
raymarch-transcribe clear
raymarch-transcribe path
```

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

The process that records needs microphone permission: Raymarch asks for it the first time.
