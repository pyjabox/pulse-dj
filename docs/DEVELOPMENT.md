# Pulse — developer documentation

## Architecture

| Module | Contents |
|---|---|
| `Sources/PulseDSP` | Real-time audio engine in C++ with a C interface: two decks (original + four stems each), loops, beat sync, key lock (Signalsmith Stretch), EQ, filter, faders, crossfader, limiter, voice / full echo, headphone cue mix and preview player, recording tap, and the transition programs (evaluated every 256 frames from the outgoing deck's beat position) |
| `Sources/PulseAudio` | Swift side of the engine: Core Audio output (AUHAL), headphone bridge to a second device, track and stem loading |
| `Sources/PulseCore` | Library scan, cache readers and writers (`.pulse/`), beat grid, decoding (Core Audio, FFmpeg), decoder calibration, DJ edits store; `AnalysisEngine/` (tempo, beats, key, sections, mix points, waveforms, Beat This! on ONNX Runtime); `Mix/` (transition planner, suggestions, Up next queue, library profiles); `Jobs/` (stem separator and writer) |
| `Sources/PulseJSMath`, `Sources/PulseORT` | Bit-exact `cos / sin / exp / log` (the analysis results depend on their last digits), ONNX Runtime's C API loaded at run time |
| `Sources/PulseApp` | The SwiftUI application: panels, Metal-drawn waveforms, meters and labels, keyboard shortcuts, library jobs, session, recorder, setup assistant, activity log, MIDI (`Midi/`) |
| `Sources/PulseLab` | `pulse-lab`, command-line checks and benchmarks |
| `tools/pulse_stems.py` | Stem separation helper (HTDemucs on MLX), bundled into the app |
| `Vendor/` | signalsmith-stretch (commit 88061fd, MIT), signalsmith-linear 0.6.6 (MIT), ONNX Runtime 1.31.1 C headers (MIT; the library itself is fetched by `scripts/fetch-deps.sh`) |
| `Tests/` | Engine tests (exact playback, loops, sync, key lock, echo, headphone bridge, preview, recording, transitions) and core tests (cache keys, beat grid, planner rules, Up next) |

## Scripts

| Script | Does |
|---|---|
| `scripts/fetch-deps.sh` | Downloads ONNX Runtime 1.31.1 and the Beat This! model into `Vendor/` (run by `build-app.sh` when missing) |
| `scripts/build-app.sh [--open]` | Release build into `build/Pulse.app`, signed with the local certificate if present (else ad hoc) |
| `scripts/install-app.sh [--open]` | Builds and installs `/Applications/Pulse.app` |
| `scripts/make-dmg.sh` | Disk image `build/Pulse <version> (<build>).dmg` (app, Applications shortcut, read-me) |
| `scripts/make-signing-cert.sh` | Creates a local code-signing certificate, so macOS keeps its privacy answers (Documents access) across rebuilds |
| `scripts/setup-stems.sh` | Stem separation environment (also run by the setup assistant); prints `STEP:` lines for the assistant |
| `scripts/make-icon.swift` | Draws the app icon |
| `scripts/make-banner.swift` | Draws the README banner (`Resources/Banner.png`) from the icon |

The version is set in `scripts/build-app.sh` (`VERSION`); the build number is the build's date and time.

## Tests and tools

```sh
swift test                                          # unit and engine tests
swift build -c release --product pulse-lab
.build/release/pulse-lab verify-cache               # every track ↔ its cached analysis / stems
.build/release/pulse-lab calibrate --all --store    # Core Audio vs FFmpeg start offsets
.build/release/pulse-lab resample-check <relPath>   # the load path keeps FFmpeg's timeline
.build/release/pulse-lab bench-engine               # engine CPU, two decks on stems
.build/release/pulse-lab devices                    # outputs: channels, rate, transport, macOS mute / volume
.build/release/pulse-lab bridge-test                # headphones on a second device (silent): drift, fill, dropouts
.build/release/pulse-lab sync-check [A B] [--at-a S --at-b S] [--trace]   # silent: B synced to A, speed and beat alignment
.build/release/pulse-lab glide-check A B            # silent: a transition, then B's glide back to its own tempo
.build/release/pulse-lab plan-compare [--stats] [--mode club|party|songs] # planner proposals on real pairs
.build/release/pulse-lab stems-check [relPath]      # stem separation of one track into a temp cache
.build/release/pulse-lab play A B                   # audible: a synced stem hand-over through the default output
.build/release/pulse-lab render-set <set.json> [--out f.mp3]   # a set replayed offline by the engine → MP3 + chapters + .txt / .cue
```

`pulse-lab analyze-golden` and `pulse-lab golden` compare the analysis and the planner's reference rules
(`PlannerRules.web`) with fixtures produced by the reference JavaScript implementation of the cache format
(`tests-golden/make-fixtures.mjs`; that implementation is not part of this repository). Both currently match
exactly (265 / 265 analyses byte-identical, 2 320 planner checks without a difference).

### Self-tests

The app runs scripted, muted checks and logs to stderr; they never write the user's settings or activity log.
Launch a separate instance, for example:

```sh
open -g -n --env PULSE_SELFTEST=mix --stderr /tmp/pulse.log build/Pulse.app
```

| `PULSE_SELFTEST=` | Checks |
|---|---|
| `1` | Two synced decks (`PULSE_JITTER=1`: display timing) |
| `mix`, `next` | An Auto-DJ hand-over; *move on* during playback |
| `tempo` | A tempo-jump pair: echo out / cut at the incoming track's own tempo |
| `ending` | A transition started too late for the outgoing track: shortened, then a clean hand-over |
| `upnext` | Up next editing through its API, undo |
| `preview`, `listen` | Transition preview and quick listens on the (muted) headphone bus |
| `newtrack` | A new file: loaded and played before its analysis, stems held during playback |
| `session-save`, `session-restore` | Session persistence (`PULSE_SESSION_FILE`) |
| `setup` | A Mac without the tools: FFmpeg installed by the assistant, then the analysis (`PULSE_SELFTEST_STEMS=1`: stem separation too) |

| Variable | Effect |
|---|---|
| `PULSE_MUSIC_ROOT` | Music folder (scratch libraries) |
| `PULSE_TOOLS_DIR`, `PULSE_STEMS_VENV` | Where FFmpeg / uv and the stem environment go |
| `PULSE_IGNORE_SYSTEM_TOOLS=1` | Ignore Homebrew's FFmpeg, uv and Python (a bare Mac) |
| `PULSE_LOG_DIR`, `PULSE_TRANSITIONS_DIR`, `PULSE_RECORDINGS_DIR` | Activity log, transition memory, recordings |
| `PULSE_SELFTEST_HOLD=<s>` | Pause for screenshots |
| `PULSE_JOBS_LOG=1` | Background jobs on stderr |
| `PULSE_COMPACT=1` | Compact deck layout |

## Engine notes

**Timeline.** Beat grids, cues and stems are made on FFmpeg's decode. Core Audio starts some MP3s 529 samples
(12 ms) later, so each MP3 is shifted by its measured offset when loaded (`DecodedAudio.shifted(byFrames:)`)
before resampling to the output rate. Without FFmpeg the offset is taken as 0.

**Sync.** A synced deck runs at both tracks' local tempo (±8-beat averages, intervals more than 25 % off the
median ignored, blended beat to beat) plus a phase lock on the error low-passed over 0.5 s and corrected over 2 s,
at most 1 %. A stronger pull (up to 4 %) is used only when the master starts under a deck that kept playing,
until within 10 ms: elsewhere it would follow stretches where a live beat map slips onto the off-beat. Beats
re-pair when a live grid turns to half / double time. Loading a deck never moves the one on air; a synced deck
whose master stops keeps its speed. The BPM displayed is the tempo the decks are matched on.

**Key lock.** Stretching engages above 2 % and stays on until the deck is back within 0.2 % of its own tempo;
switching glides the pitch over 0.8 s, and the release crossfade starts where the resampler lines up with the
stretcher's output.

**Transitions.** The incoming deck starts on its bar, beat-locked, and the mixer (crossfader, EQ, filter,
per-stem levels, echo) follows the technique's curves; the timeline in the app draws the same curves. At the
end the outgoing deck stops, the mixer returns to neutral and the incoming track glides back to its own tempo
(about 30 s per 1 %, 12–60 s). A hand on an involved control hands the mixer back where it is. The engine reports
why a transition ended (`PULSE_TX_END_*`); when the outgoing track runs out, the transition finishes with the
incoming deck on air. The crossfader position to display (`crossfaderShown`) is the applied crossfader, or a stem
transition's progress.

**Outputs.** The engine runs at the main device's rate. Headphones use another pair of the same device
(sample-aligned, one callback) or another device through a lock-free ring buffer whose reader follows the clock
drift (PI loop on the fill, corrections within ±0.5 %, Hermite interpolation). Devices are remembered by UID.

**Previews.** A transition preview is rendered offline by a private engine running the same program (4 bars
before to 4 after, about 0.5 s to prepare). Previews and quick listens play on the headphone bus only.

## Planner

`PulseCore/Mix/TransitionCandidates.swift` scores start bar × entry bar × length × technique. Two rule sets:
`PlannerRules.web` (the reference rules, kept unchanged for the golden checks) and `PlannerRules.pulse(mode)`
(used by the app), which adds:

- **Phrases**: each track's 8-bar phrase origin (from its sections); swaps at half the blend, cuts and exits
  on the outgoing track's phrases, entries on the incoming track's 4-bar grid
- **Styles and modes**: lengths and techniques per style family (club 16–32 bars, groove 8–16, songs 4–8 with
  cuts and echo-outs, slow 4–8), or the chosen mode; at most two proposals per technique
- **Grid trust** per track (grid source, beat drift, tempo confidence) penalising long synced blends
- **Echo out** and tempo-jump options (echo out, cut into the first full section, beatless intro)
- **End of track**: nothing runs past the end of the outgoing audio; *Mix now* / *Arm* shorten a transition that
  doesn't fit (16 → 8 → 4 → 2 bars)

Edited transitions are rescored and remembered per pair (`.pulse/native/transitions.json`); proposals and what
happened to them are logged to `.pulse/native/transition-log.jsonl`.

## Library jobs

The music folder is watched (FSEvents, `.pulse` ignored); a new or changed file joins the library once it has
stopped changing (about 4 s). In the background: analysis (2–6 s per track, also during playback), MP3 decoder
offsets, stems (about 8 s per 4-minute track; paused while a deck plays, except STEMS NOW). A deck holding the
track picks up the results without stopping. Analysis and stems wait for FFmpeg; the setup assistant installs
it and the jobs resume.

FFmpeg and ffprobe are looked up on each use: Homebrew's (`/opt/homebrew/bin`, `/usr/local/bin`), then
`~/Library/Application Support/Pulse/bin`. The assistant downloads FFmpeg 9.1 static builds (pinned SHA-256, and
the publisher's Developer ID checked with `codesign -R`), and the stem setup downloads uv 0.14.0 (pinned
SHA-256) when the Mac has neither uv nor Python 3.12.

## Data files

| File | Contents |
|---|---|
| `.pulse/analysis/<hash>.json`, `.pulse/stems/<hash>.json`, `.pulse/stem-audio/<hash>/` | Analysis, stem curves, stem audio (Opus); `<hash>`: the first 8 bytes of SHA-1 of the relative path; valid while the file's size and modification time match |
| `.pulse/native/edits.json` | Cue points, hot cues, BPM and grid fixes |
| `.pulse/native/decoder-offsets.json`, `metadata.json`, `covers/` | Decoder offsets, tag and cover cache |
| `.pulse/native/session.json`, `midi.json` | Session, MIDI mappings |
| `.pulse/native/transitions.json`, `transition-log.jsonl` | Remembered transitions, planner log |
| `~/Library/Logs/Pulse/Pulse <date>.log` | Activity log |

## Measurements (M4 Pro)

- Engine: two decks on stems with key lock and sync, all controls moving: about 1 % of one core; worst
  256-frame block 166 µs of a 5 333 µs budget
- Loading: decode and resample of a 4-minute track about 0.2 s, four stems about 0.4 s more
- Display: two synced decks, lane wobble 0.00 pt, 2 late frames out of 600 at 60 Hz
- Headphone bridge (USB device at 48 kHz → built-in speakers at 44.1 kHz, 30 s): no dropout, drift correction
  within ±0.02 %, latency about 40 ms
- Stem separation: 42–45× real time

## Distribution

Builds are signed with the local certificate; they are not notarised (no Apple Developer ID), so macOS asks
for *Open Anyway* on first launch on another Mac. Releases are published on GitHub with the disk image from
`scripts/make-dmg.sh`.

## Known issues

- SwiftUI's `Table` logs one harmless "reentrant operation in its NSTableView delegate" warning at launch.
