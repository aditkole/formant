# Phase 0 spike

Command-line tool used before building the app, to measure whether Apple's on-device speech stack (SpeechAnalyzer + FoundationModels) is fast and accurate enough for hold-to-talk dictation. It uses Apple frameworks only.

```sh
swift build -c release
./.build/release/spike info                       # model facts and startup costs
./run_phase0.sh | tee results/phase0_replay.log   # replays WAVs at real-time pace (~25 min)
```

## Live test (needs you)

1. Quit any other dictation app, so it doesn't grab the key or the mic.
2. Give your terminal app access in **System Settings › Privacy & Security**:
   - **Microphone**: macOS asks the first time the tool runs.
   - **Input Monitoring**: add it by hand, then restart the terminal.
3. Run:

```sh
cd spike
./.build/release/spike live --audio prepared --takes 10 --expect-first testing --cleanup --json results/live_prepared.jsonl
```

4. Do each of the 10 takes the same way:
   - Hold **Right Option**.
   - Say "testing" **right away**, then keep talking for 5–30 s.
   - Release.
5. While it says the engine is prepared, check the menu bar: the orange mic dot should be **off**.
6. To compare start-up modes, rerun with `--audio cold` and with `--audio warm`. Warm keeps the mic on all the time and adds 0.5 s of audio from before the key press.

Each take prints the key-up → text time, the key-down → first-sample time, and the raw and cleaned text. The run ends with p50/max figures and a count of how many takes clipped the first word.
