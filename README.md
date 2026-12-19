<p align="center">
  <img src="Resources/AppIcon.png" width="160" alt="Pulse logo">
</p>

<h1 align="center">Pulse</h1>

<p align="center">
  A DJ application for macOS that analyses your music library, plans beat-matched transitions and mixes them live.
</p>

<p align="center">
  <a href="https://github.com/pyjabox/pulse-dj/releases/latest">Download</a> ·
  <a href="#features">Features</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#building-from-source">Building from source</a>
</p>

---

Pulse turns a folder of tracks into a DJ library. Every track is analysed for tempo, beats, key and structure,
and split into drums, bass, melody and vocals on the Mac's GPU. Two decks, a mixer and a transition planner then
work from that knowledge: they line up phrases, pick techniques suited to the music and run each transition with
sample accuracy, under your control or on Auto-DJ.

## Features

### Decks and mixer
- Two decks with CDJ-style cue, four hot cues per track, beat loops (½ to 8 beats), nudge and pitch bend
- Tempo control with ±8, ±16 and ±50 % ranges, and a key lock that time-stretches only beyond a 2 % speed change
- Beat sync that follows the tempo variations of live-played recordings, including half and double tempo
- Live stems on each deck: drums, bass, melody and vocals can be muted or brought back at any moment
- Gain with automatic loudness matching, three-band EQ, filter, channel faders, crossfader (smooth, linear and
  cut curves) and timed auto fades, master limiter
- Scrolling waveforms of both decks on a shared clock, track overviews with their sections, phase meter and
  level meters, drawn with Metal
- Beat grid editing: tap tempo, half / double tempo, grid shift; cue points, hot cues and grid fixes are saved
  per track

### Library and analysis
- Crates from the folders of your music folder, with search, sorting, played marks, energy ratings, a tempo
  filter matched to the playing deck and harmonic key highlighting (Camelot)
- Automatic analysis of every track in a few seconds: tempo and beat grid (with the Beat This! neural beat
  tracker), per-beat tempo maps for live recordings, downbeats, key, sections (intro, build, main, peak,
  breakdown, outro), mix-in and mix-out points, loudness and waveforms
- Stem separation (HTDemucs) on the Apple GPU, about ten seconds per track; it pauses while you play so the
  display stays smooth, and can be forced for the track on a deck
- New and changed files are picked up while the app runs
- Quick listen: 30 seconds of any track from its hook (or its intro) in the headphones, at matched loudness

### Transitions
- A transition planner that scores the possible transitions between two tracks and proposes the best four, each
  with its reasons and warnings
- Seven techniques: smooth swap (EQ), filter blend, cut on the phrase, voice over beat, stem blend, drum bridge
  and echo out
- Swaps and cuts land on the phrases of both tracks; lengths and techniques follow the music's style, or a
  mode of your choice: Auto, Club (long blends), Party (short mixes on the hook) and Songs (outro to intro)
- Beat-grid reliability is taken into account: tracks with drifting live drums get shorter blends, cuts or
  echo-outs; tracks too far apart in tempo get a tempo-jump transition at their own tempo
- An editable timeline shows each stem of both tracks with the mixer's moves; start, entry point, length, swap
  and technique can all be adjusted, and your edits are remembered for that pair of tracks
- Preview a planned transition in the headphones before it happens, while the room keeps hearing the current
  track
- Arm a transition for its planned bar, start it on the next phrase, or move on at once with a short blend;
  any hand on an involved control takes the mixer back

### Auto-DJ and Up next
- Suggestions for the next track ranked by tempo, key, style, energy and sound similarity, with their reasons
- An Up next queue planned ahead of the music, with arrival times and a rating of every join (tempo, key,
  energy); drag tracks in, reorder, pin your picks, and let the planner insert bridge tracks between picks
  that don't mix well together
- Auto-DJ mixes the queue on its own, loading each next track on the free deck

### Audio, control and recording
- Main output on any device or any stereo pair of a multichannel interface
- Headphone cue on a second pair of the same interface, or on another device with clock-drift compensation;
  cue / master mix and volume, practice mode without headphones
- Devices are remembered and come back when reconnected; changing the headphone output never interrupts the room
- MIDI controllers: learn any control, with soft takeover, jog wheels, 14-bit controls, shift and LED feedback
- Keyboard shortcuts for both decks, the crossfader and moving on
- Mix recording to AAC with a timed tracklist (`.txt` and `.cue`)

### Everyday use
- A setup assistant that installs what Pulse needs with one click per step, without an administrator password
  or the Terminal
- The session is restored at launch: tracks, positions, tempo, mixer and the played list
- An activity log of every action, for troubleshooting (Help ▸ Show Activity Log)

## Requirements

- A Mac with Apple silicon
- macOS 15 or later
- An internet connection for the first setup

## Installation

1. Download `Pulse-<version>.dmg` from the [latest release](https://github.com/pyjabox/pulse-dj/releases/latest),
   open it and drag Pulse onto Applications.
2. The first time, macOS blocks the app because it is not signed with an Apple Developer ID: open it once, then
   choose **Open Anyway** in System Settings ▸ Privacy & Security.
3. The setup assistant guides you through the rest:
   - **Music folder** — the folder with your tracks; each subfolder becomes a crate
   - **Audio decoder** (FFmpeg, 55 MB) — required to analyse tracks
   - **Stem separation** (about 450 MB, a few minutes) — recommended
   - **Headphones** — optional, to cue and preview privately

   Everything installs for your user account only, with no administrator password. Downloads are verified
   against pinned checksums and their publishers' Apple signatures before installation. The assistant is
   available at any time from Pulse ▸ Setup Assistant….

## Building from source

Requires Xcode with Swift 6.

```sh
git clone https://github.com/pyjabox/pulse-dj.git native   # next to (or inside) the folder holding music/
cd native
scripts/fetch-deps.sh          # ONNX Runtime and the Beat This! model (run by build-app.sh when missing)
scripts/build-app.sh --open    # build/Pulse.app
scripts/install-app.sh --open  # or: build and install into /Applications
scripts/make-dmg.sh            # a disk image in build/
swift test                     # unit and engine tests
```

Developer documentation (architecture, test tools, self-tests, data formats): [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Data and privacy

Pulse works offline. Its only network access is the setup assistant's downloads.

| Location | Contents |
|---|---|
| `<music>/.pulse/` | Analysis, stems, cue points and grid edits, session, MIDI mappings, remembered transitions |
| `~/Library/Application Support/Pulse/` | FFmpeg and the stem separation environment installed by the setup assistant |
| `~/.cache/demucs-mlx/` | Stem separation model |
| `~/.local/share/uv/`, `~/.cache/uv/` | Python 3.12 and its package cache, when the setup assistant had to download them |
| `~/Library/Logs/Pulse/` | Activity log (14 days) |
| `~/Music/Pulse Recordings/` | Mix recordings and their tracklists |

## Acknowledgements

Pulse builds on these open-source projects:

| Component | Use | Licence |
|---|---|---|
| [ONNX Runtime](https://onnxruntime.ai) | Runs the beat tracker | MIT |
| [Beat This!](https://github.com/CPJKU/beat_this) (Foscarin, Schlüter & Widmer, ISMIR 2024) | Beat and downbeat tracking | MIT |
| [Signalsmith Stretch](https://github.com/Signalsmith-Audio/signalsmith-stretch) and Signalsmith Linear | Key lock (time stretching) | MIT |
| [demucs-mlx](https://pypi.org/project/demucs-mlx/) (HTDemucs) | Stem separation on the Apple GPU | MIT |
| [FFmpeg](https://ffmpeg.org) | Audio decoding (downloaded by the setup assistant) | GPL / LGPL |
| [uv](https://github.com/astral-sh/uv) and Python | Stem separation environment (downloaded by the setup assistant) | MIT / Apache 2.0, PSF |
