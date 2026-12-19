# Pulse (native)

Native macOS rewrite of the PULSE DJ web app (`../web`). It reads the web app's caches in
`../music/.pulse` as they are: nothing is re-analysed and the web app keeps working alongside.
Its own data lives in `../music/.pulse/native/` (decoder offsets, tag / cover cache, DJ edits).

## Run it

Needs an Apple silicon Mac (macOS 15+), Xcode (Swift 6) and Homebrew's `ffmpeg`. Clone this repository as
`native/` in the folder that holds `music/` (the app finds `../music`), then:

```sh
scripts/fetch-deps.sh            # once: ONNX Runtime + the Beat This! model (build-app.sh runs it if needed)
scripts/install-app.sh --open    # builds and installs /Applications/Pulse.app (remembers the music folder)
scripts/build-app.sh --open      # or: builds build/Pulse.app (release) and opens it in place
scripts/setup-stems.sh           # once: stem separation for new tracks (Python 3.12 + demucs-mlx, ≈ 450 MB)
scripts/make-dmg.sh              # a disk image to install it on a Mac: build/Pulse <version> (<build>).dmg
```

The app finds `music/` by walking up from its own location, else the remembered folder (File ▸ Choose Music
Folder…). The icon is drawn by `scripts/make-icon.swift` (full-bleed: macOS 26 applies its own tile shape).
A web app export (`pulse-edits.json`, see below) found in `music/.pulse/` or `~/Downloads/` is imported
once at launch: hot cues, manual BPM / grid fixes. `PULSE_SELFTEST=1 build/Pulse.app/Contents/MacOS/Pulse`
plays two synced decks with the master volume at zero (a check that needs no listening).

## Layout

| Folder | What |
|---|---|
| `Sources/PulseCore` | Library scan, cache readers (analysis v11, stem curves v2, stem audio, former keys), beat grid, decoding, decoder calibration + offset store, DJ edits store (with web app import), planners (`Mix/`), the native analysis (`AnalysisEngine/`: port of web/src/audio/dsp + Beat This!), background jobs (`Jobs/`: MLX stem separator + writer, the web app's script as a fallback) |
| `Sources/PulseJSMath`, `Sources/PulseORT` | V8's own cos / sin / exp / log (Node's last digits decide beat tracking outcomes), ONNX Runtime loaded at run time |
| `Sources/PulseDSP` | Real-time engine in C++ (C interface): 2 decks × (original + 4 stems), loops, beat sync, key lock (Signalsmith Stretch), EQ / filter / faders / crossfader / limiter, headphone cue mix |
| `Sources/PulseAudio` | Swift side of the engine: Core Audio output (AUHAL), track / stem loading |
| `Sources/PulseApp` | The app: SwiftUI panels, Metal-drawn waveforms / meters / labels, keyboard shortcuts, library jobs, session, recorder, MIDI (`Midi/`) |
| `tools/pulse_stems.py` | Stem separation helper (HTDemucs on MLX), bundled into the app |
| `Sources/PulseLab` | `pulse-lab` command-line checks and benchmarks |
| `Vendor/` | signalsmith-stretch (commit 88061fd, MIT), signalsmith-linear 0.6.6 (MIT), onnxruntime 1.31.1 (MIT: dylib + C headers) |
| `reports/` | Output of `pulse-lab` (decoder offsets) |

## Commands

```sh
swift build -c release
.build/release/pulse-lab verify-cache            # every track ↔ its cached analysis / stems
.build/release/pulse-lab calibrate --all --store # Core Audio vs ffmpeg start offsets → reports/ + the app's store
.build/release/pulse-lab resample-check <relPath>
.build/release/pulse-lab bench-engine            # engine CPU, 2 decks on stems (incl. a synced deck)
.build/release/pulse-lab play "<relPath A>" "<relPath B>"   # listen: a synced stem hand-over, 40 s

.build/release/pulse-lab devices                 # outputs: channels, rate, transport, macOS mute / volume
.build/release/pulse-lab bridge-test             # headphones on a 2nd device, silent: drift, fill, dropouts
.build/release/pulse-lab sync-check [A B]        # silent: B synced to A (live-played pairs by default): speed steps, key lock, beats apart
.build/release/pulse-lab glide-check A B         # silent: transition A → B, then B's glide back to its own tempo
.build/release/pulse-lab plan-compare [--stats] [--mode club|party|songs]   # proposals for real pairs: web rules vs Pulse's
.build/release/pulse-lab stems-check [relPath]   # MLX stems of one track into a temp cache, compared with the web app's
.build/release/pulse-lab analyze-golden [--all] [--beats]   # native analysis vs the cached web analyses (265/265 byte-identical)

swift test                                       # 69 tests: cache keys, beat grid, engine (exact playback, loops, sync, key lock, echo, headphone bridge, preview, recording, transitions…)
```

## Timeline rule

Every beat grid, hot cue and stem was made on **ffmpeg's** decode. Core Audio starts 79 of the library's MP3s
529 samples (12 ms) later, so each track is shifted by its measured `offsetFrames` when loaded
(`DecodedAudio.shifted(byFrames:)`), before resampling to the output rate. Without it, those MP3s would be
off-grid and out of phase with their own stems.

## Phase 0 results (M4 Pro, 18 Dec 2026)

- Cache reuse: 267 / 267 tracks matched (analysis, stem curves, stem audio) via the web app's keys.
  Scan 15 ms; waveforms + beat maps of the whole library decode in 70 ms.
- Decoder offsets: all 267 files measured in 34 s, all reliable (offset identical at the start and at 70 %,
  correlation ≥ 0.9995). M4A and Opus: 0. MP3: 90 at 0, 79 at +529 frames.
- Load path: decode + resample of a 4-min track ≈ 0.2 s; 4 stems decoded in parallel ≈ 0.4 s more.
  Resampling keeps the ffmpeg timeline (checked by cross-correlation).
- Engine: 2 decks with live stems, ±3 % tempo with key lock, all knobs moving: 0.85 % of one core,
  worst 256-frame block 166 µs of a 5,333 µs budget.
- MLX stems (demucs-mlx, htdemucs): 42–45× realtime warm (≈ 5.5 s for a 4-min track vs ≈ 50 s with the
  web app's ONNX job). Differences to the existing stems are mostly the existing stems' 96 kbps Opus coding.

## Phase 1 (player) — status

Works: library (scan, tags / covers cache, crates with style colours, search, sort, BPM match, energy 1–10,
harmonic key highlight, drag to deck), 2 decks (CDJ cue, 4 hot cues, beat loops ½–8, tempo ±8/16/50 %,
smart key lock, sync incl. per-beat grids and half / double tempo, nudge, bend, tap / ½× / 2× / grid shift,
live stem mutes), mixer (gain, 3-band EQ, filter, faders, crossfader with curves and auto fade, master),
Metal waveforms (scrolling dual lanes on one clock, overviews, meters, phase meter), the web app's keyboard
shortcuts. Cue point, hot cues and grid fixes are saved per track.

Measured (M4 Pro): engine ≈ 1.2 % of a core with both decks on stems, key lock and sync; app ≈ 4 % idle,
≈ 15–20 % with two decks playing; a track plays ≈ 0.2 s after loading, stems ≈ 0.4 s later.
Scrolling is drawn for each frame's presentation time (display link) with steady speeds: with two synced
decks, lane wobble 0.00 pt, scale wobble 0.03 pt at 800 pt from the playhead, 2 of 600 frames late on a 60 Hz
display (`PULSE_SELFTEST=1 PULSE_JITTER=1 build/Pulse.app/Contents/MacOS/Pulse` prints these numbers).


## Phase 3 (Auto-DJ, transitions) — status

Planning is a port of the web app's TypeScript (`PulseCore/Mix`): per-bar content from the stem curves,
transition candidates (DJ rules, scores, labels, reasons), suggestions, library profiles, Up next queue.
Checked against the web app's own code on this library:

```sh
node tests-golden/make-fixtures.mjs   # runs web/src/audio/* on the library → reports/golden-planner.json
.build/release/pulse-lab golden       # 2 322 checks: 0 differences
```

Transitions run inside the engine (`pulse_engine_transition_start`): evaluated every 256 frames from the
outgoing deck's beat position, the incoming deck started on its bar and beat-locked by the sync, the mixer
(crossfader, EQ, filter, per-stem levels, the outgoing voice's echo) following the web app's curves (shared
with the UI's timeline), then the outgoing deck stopped, the mixer back to neutral and the new track gliding to
its own tempo. Stem techniques play live from the stems (no rendering). A hand on an involved control hands
the mixer back where it is. `PULSE_SELFTEST=mix build/Pulse.app/Contents/MacOS/Pulse` runs a muted Auto-DJ
hand-over and logs it.

Speed and pitch stay smooth with live-played tracks (beat maps): a synced deck runs at both tracks' local
tempo (±8-beat averages, blended beat to beat) with a gentle phase lock (error low-passed over 0.5 s,
corrected over 2 s, ≤ 1 %), not beat by beat. A stronger pull (up to 4 %) only when the master starts under a
deck that kept playing, until within 10 ms: everywhere else it would chase the stretches where a live map slips
onto the off-beat and drag the real beats apart (Fame → Easy Lover (Live): 200 ms → under 50 ms). The BPM
shown is the tempo the decks are matched on (the same stray-beat filtering). Smart key lock stretches above 2 % and, once on, stays on
until the deck is back within 0.2 % of its own tempo (at the end of a glide back to it); switching glides the
pitch over 0.8 s, and the release crossfade starts the resampling where it lines up with the stretcher's output.

Tempo: Auto-DJ and Up next only pick tracks the playing one can be beat-matched with (≤ 8 % speed change,
half / double tempo included; style preferences apply within that, a farther track only when nothing else is
left). A track further away (picked by hand) gets a clean cut on a phrase of the outro instead of a blend: it
comes in on its cue bar at its own tempo, not synced. Loading a track never moves the one on air: a playing deck
synced to the deck being loaded lets go at its current speed, and a synced deck whose master stops keeps its
speed. Sync re-pairs the beats when a live grid turns to half / double time (no doubling of the speed), and the
local tempo ignores beat intervals more than 25 % off their neighbours (missed beats).

A transition never outlives the outgoing track: the planner (Pulse's rules) keeps every proposal, echo tail
included, before the end of its audio; Mix now / Arm shorten one that doesn't fit (16 → 8 → 4 → 2 bars); and
if the track runs out anyway, the engine finishes the transition (the incoming deck on air with all its stems,
out of sync) instead of holding the mixer where it was (`PULSE_SELFTEST=ending`).

Move on (NEXT ⏭, N, or Now ⏭ on Up next): the next track comes in on the next 4-bar phrase in a blend of at
most 8 bars (the planned technique and entry point kept); an armed transition is brought forward, and the next
track is loaded first if needed. The planned transition is marked on both tracks (MIX IN / SWAP / OUT, START
HERE; MIX / IN on the overviews; MIX @ / IN @ in the deck headers), and sections are named as they scroll in.

## Phase 2 (outputs) — status

Audio Outputs… (⌘, or the output tag in the top bar):
- Main output: System default (follows macOS) or a chosen device, any stereo pair of a multichannel interface.
  The engine runs at the main device's rate; the device is switched to it when it supports it.
- Headphones (cue / PFL): off, another pair of the main device (sample-aligned, one callback: DJ interfaces),
  or another device through a lock-free ring buffer whose reader follows the clock drift (PI loop on the fill,
  corrections ≤ ±0.5 %, Hermite interpolation). Headphone mix (cue ↔ master) and volume in the mixer.
- Devices are remembered by UID; on unplug the main output falls back to the default and comes back when the
  device returns. Only what changed restarts (plugging headphones in never interrupts the room).
- macOS mute / 0 % volume of a chosen device is flagged with a one-click Unmute; test tones; practice mode
  (cued decks softly in the main output when there are no headphones); IO buffer 128–1024.

Measured on this Mac (camera USB at 48 kHz → MacBook speakers at 44.1 kHz, 30 s): 0 dropouts, 0 overruns,
drift correction settled within ±0.02 %, headphone latency ≈ 40 ms (`pulse-lab bridge-test`, silent).
`pulse-lab devices` lists the outputs with their channels, rate, transport and macOS mute / volume.

## Phase 4 (new tracks) — status

The music folder is watched (FSEvents; `.pulse` ignored). A new or replaced file appears in the library once it
has stopped changing (≈ 4 s), then, in the background, into the shared caches (so the web app benefits too):
- analysis: native (`PulseCore/AnalysisEngine`, ≈ 2–6 s a track): byte-identical to the web app's
  `analyze-library.mjs` on the whole library (`pulse-lab analyze-golden --all --beats`: grid, key, sections, mix
  points, waveforms, beat maps, Beat This! beats). The model and ONNX Runtime ship in the app; the web app's
  script is the fallback if they can't load;
- MP3 decoder offset measured;
- stems: `tools/pulse_stems.py` (HTDemucs on MLX, the model of the web app's ONNX job, decoded by ffmpeg the
  same way), then the curves, Opus files and JSON written exactly like `stems-library.mjs`
  (`pulse-lab stems-check`: same duration, no offset, curves within 0.4–0.6 dB of the web app's stems).
  ≈ 8 s for a 4-min track. Separation keeps the GPU busy and the waveforms would stutter, so it waits while a
  deck plays (the analysis does not: no effect measured), except for a deck's track with STEMS NOW.

Needs Homebrew's ffmpeg / ffprobe (decoding exactly like the web app). A deck holding the track picks the
results up without stopping: grid, key, waveform, then stems. Top bar:
progress (details on hover), SET UP STEMS when the MLX environment is missing. The library shows NEW while a
track is analysed. While the web app's own jobs run, Pulse's wait (two writers of one file would spoil it).
`PULSE_SELFTEST=newtrack` checks it end to end (a copied file, loaded and played before its analysis, stems
held, then STEMS NOW; the file and its caches removed after).

## Phase 5 (polish) — status

- Preview in headphones (transition panel): the planned transition rendered offline by a private engine running
  the same transition program (4 bars before → 4 after, ≈ 0.5 s to prepare), heard in the headphones only while
  the room keeps the current track; its playhead on the timeline (`PULSE_SELFTEST=preview`).
- The outgoing voice's echo also when its deck is time-stretched (a second stretcher for the voice).
- The session comes back at launch: decks (tracks paused where they were, tempo, key lock, channel strip),
  crossfader, master, zoom; the played list and skips if less than 12 hours old (`.pulse/native/session.json`).
- A transition stopped by hand: the crossfader stays where the hand put it; a deck whose stems stayed muted
  shows ALL ON (and the status line says so).
- Known: SwiftUI's `Table` logs one harmless "reentrant operation in its NSTableView delegate" warning at
  launch (timing-dependent, inside SwiftUI).

## Better transition proposals (Pulse's rules)

From `reports/Better DJ transition proposals.md` (items 1–5). The app plans with Pulse's rules; the web app's
are kept unchanged behind `PlannerRules.web` (what `pulse-lab golden` checks: still 0 differences).
- Phrases: each track's phrase grid (the 8-bar offset its sections agree on); starts, swaps (at half the
  blend), cuts and exits land on the outgoing track's phrases, entries on the incoming one's 4-bar grid; an
  edited swap off the phrase is flagged. Move on / Mix now aim the swap (or the cut) at the next phrase line.
- Styles and mode (MODE menu in the transition panel, remembered): Auto follows both tracks' styles (house /
  nu-disco / 90s dance blend 16–32 bars; disco / funk / tropical 8–16; songs — 80s, chanson, pop, rock — 4–8,
  cuts and echo-outs; slow / lounge 4–8); Club, Party (short, in on the next track's hook) and Songs (outro
  to start only). At most two options of one technique, so the four differ.
- Grid trust per track (from the analysis: grid source, beat drift, tempo confidence): a shaky grid (live
  drums) costs long beat-matched blends and is flagged; cuts and echo-outs gain.
- Echo out (ECHO): the outgoing track's last bar into the echo (the whole track, not just the voice), its dry
  sound cut on the swap, the echo ringing 2 bars while the next track drops in on the one at its own tempo.
  Tempo jumps now offer an echo out first, a cut into the next track's first full section, its beatless intro
  under the last bars (unsynced, when it has one), and the plain cut.
- Your transitions: an edited transition keeps its score and warnings (rescored), comes back the next time the
  same two tracks meet ("Your transition"; Auto forgets it), stored in `.pulse/native/transitions.json`. What
  happens to the proposals (armed — how —, played, cancelled, picked, edited, skipped) is logged to
  `.pulse/native/transition-log.jsonl` (self-tests write to a temp folder instead).
- Measured on the library (`pulse-lab plan-compare --stats`, the top proposal for neighbouring tracks of each
  crate with 9 pairs or more): swaps on an 8-bar phrase 20–53 % → 68–94 %; average length 10–17 bars whatever
  the style → house 15, disco edits 18, disco 6, funk 5, 80s 5 (echo-outs and short blends).

## Up next, edited by hand

Drag tracks from the library (several at once) into Up next at any position, move rows by their handle,
drop a row on a deck to load it, ⌫ / ✕ / right-click to remove (⌘Z undoes any change); library and
Suggested rows also have Play Next / Add to Up Next. Rows placed by hand are pinned (📌): the planner keeps
them in order, puts a bridge track (🔗) between two of them that don't mix well together (if one fits both
clearly better), and carries on with its own suggestions (✨) after the last one. A line above each row rates
the join with the track before (tempo, key, energy: smooth / ok / hard), and the insertion line shows how a
dragged track would fit before it is dropped. Row 1 is next: the free deck follows it (not while it plays or a
transition runs). Picks are saved with the session. With nothing pinned, the planner is the web app's
(`pulse-lab golden`: 2 320 checks, 0 differences).

## Extras

- Setup assistant (first launch on a new Mac, Pulse ▸ Setup Assistant…, or SETUP NEEDED / SET UP STEMS in the
  top bar): music folder; ffmpeg / ffprobe (Homebrew's if present, else downloaded into
  `~/Library/Application Support/Pulse/bin`: FFmpeg 9.1 static builds, SHA-256 and the publisher's Developer ID
  checked); stem separation (`scripts/setup-stems.sh`: fetches uv, pinned and checked, which fetches Python 3.12,
  when the Mac has neither); headphones; the library's analysis progress. No admin password, no Terminal.
  Without ffmpeg, tracks still play (MP3s on their own timeline) and new ones wait for it. Checked end to end
  as a Mac without Homebrew's tools (`PULSE_SELFTEST=setup`, `PULSE_IGNORE_SYSTEM_TOOLS=1`, scratch music,
  tools and stems folders).

- Activity log (Help ▸ Show Activity Log): every action, one line each, in `~/Library/Logs/Pulse/Pulse <date>.log`
  (14 days kept; also in Console.app): decks (load, play, cue, seeks, hot cues, loops, tempo, sync, grid edits,
  gain / EQ / filter / fader, stems), mixer (crossfader, including where a transition leaves it), keys and MIDI
  controls, Up next edits, the planner's choice, transitions (armed and how, running, done or stopped and why,
  both decks and the mixer every second while one runs), listens, recordings, audio devices, background jobs.
  Knobs and faders are written once they settle ("from → to"). Self-tests write to a temp folder.

- Listen in the headphones (🎧 on Up next, Suggested and library rows; right-click ▸ Listen in Headphones): 30 s
  of the track from its hook (its first peak, else its first main part), ⌥-click from its intro, at the decks'
  loudness match; again to stop. It plays on the headphone preview (the room never hears it; the transition
  preview and a listen take turns), decoded by ffmpeg straight from the file (≈ 0.15–0.5 s).
  Without a headphone output the button opens Audio Outputs. `PULSE_SELFTEST=listen` checks it (muted).

- Recording (REC in the top bar): the master mix after the limiter, before the master volume, to
  `~/Music/Pulse Recordings/Pulse Mix <date>.m4a` (AAC 256 kbps) with a timed tracklist (`.txt`, `.cue`).
- MIDI controllers (MIDI in the top bar, or Pulse ▸ MIDI Controllers…): learn any control for the deck, mixer
  and Auto-DJ actions, with soft takeover, jog wheels (relative encodings), shift, and LED feedback;
  bindings in `.pulse/native/midi.json`.
- Proper app: icon, version, credits (About), `scripts/install-app.sh` into /Applications, signed with a local
  certificate (`scripts/make-signing-cert.sh`) so macOS keeps its privacy answers (Documents access) across
  rebuilds. Not notarised: this Mac has no Developer ID, so it is for this Mac.
- No Node needed any more (the web app still uses it).
