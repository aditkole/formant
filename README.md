# Formant

**Hold a key, talk, let go — your words are typed into whatever text box you're in.**

Formant is a tiny macOS menu bar app for push-to-talk dictation. Speech recognition runs entirely
on your Mac with Apple's on-device speech model — no account, no server, no audio leaves the machine.

> **Status: beta (v0.3.0-beta.1).** It works well day to day on the author's Mac, but it hasn't been
> tested widely. Expect rough edges.

## Features

- **Hold-to-talk:** hold **Right Option** (or Right Command), speak, release. Text appears in about 0.1–0.25 s.
- **Pastes anywhere:** native apps, browsers, Electron apps, terminals. Your clipboard is restored afterwards.
- **Liquid Glass droplet:** a glass drop beads up under the notch (or the menu bar on an external display),
  pinches off into a pill and shows your voice level while you talk.
- **Live words:** keep talking for a couple of seconds and the pill widens to show the words as they're heard,
  each one rippling in. Long dictations scroll.
- **Cleaner text:** "um" and "uh" are dropped, and each dictation ends with a space so the next one doesn't run into it.
- **Headphone-friendly:** if your default mic is a Bluetooth headset, Formant records from the Mac's
  built-in mic instead. Your headphones stay in high-quality playback mode and your music keeps playing.
- **Lightweight:** about 16 MB of memory and ~0.1% CPU when idle. The mic is closed until you hold the key.
- **Esc** or any other shortcut while holding the key cancels the take.

## Requirements

- macOS 26.4 or later, Apple Silicon
- Xcode 26 command-line tools (to build)

## Build and run

```sh
cd App
./build.sh --run        # builds, signs, installs to ~/Applications/Formant.app and opens it
```

`build.sh` signs with your Apple Development certificate if you have one (so macOS keeps the permissions
you grant across rebuilds); otherwise it signs ad hoc.

On first launch macOS asks for three permissions:

| Permission | Why |
|---|---|
| Microphone | to hear you while the key is held |
| Input Monitoring | to notice the hold-to-talk key |
| Accessibility | to press ⌘V for you so the text lands in the focused field |

Formant adds itself as a login item on first run; turn that off from its menu.

## Menu

Click the pill icon in the menu bar for: Paste Last Dictation, hotkey choice, microphone choice
(Automatic / System Default), Launch at Login, and Quit.

## Privacy

- Audio is processed in memory by Apple's on-device speech model and never written to disk.
- Transcripts are kept locally in `~/Library/Application Support/Formant/history.jsonl` (for Paste Last).
- Diagnostics log (`~/Library/Logs/Formant.log`) records timings only, not what you said.

## Repository layout

| Path | What |
|---|---|
| `App/` | The app (Swift Package, SwiftUI + AppKit, Apple frameworks only) |
| `spike/` | Command-line tool used to measure Apple's speech stack before building the app |
| `bench/` | Benchmark harness comparing on-device speech and cleanup models (LibriSpeech) |

## How it works

- **Audio:** a raw input-only Core Audio unit (AUHAL), initialized while idle and started on key-down,
  so recording starts in ~50–90 ms without keeping the mic open.
- **Speech:** `SpeechAnalyzer` + `SpeechTranscriber` (macOS 26). A fresh analyzer is prepared for every
  take while idle, which gives much better accuracy than one long-lived session.
- **Paste:** text goes on the pasteboard with transient/concealed markers (so clipboard managers skip it),
  ⌘V is posted, and the previous clipboard is restored.
- **Hidden test modes:** `--selftest`, `--stress N` (random presses, cancels, device changes against the
  real mic) and `--hud-demo`.

## License

MIT. See [LICENSE](LICENSE).
