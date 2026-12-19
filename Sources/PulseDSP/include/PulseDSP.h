#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Real-time DJ engine: two decks (original + 4 stems each), channel strips, crossfader, master,
/// headphone cue mix. Times are in seconds on the track's own timeline (ffmpeg's, the analysis one).
///
/// Threading: pulse_engine_render runs on the audio thread. Every other call may come from any
/// other thread (normally the main thread); parameters are atomics and tracks / stems / grids are
/// swapped in without locks and freed once the audio thread no longer uses them.
typedef struct PulseEngine PulseEngine;

enum {
    PULSE_STEM_DRUMS = 0,
    PULSE_STEM_BASS = 1,
    PULSE_STEM_OTHER = 2,
    PULSE_STEM_VOCALS = 3,
};

enum {
    PULSE_CURVE_SMOOTH = 0, // equal power
    PULSE_CURVE_LINEAR = 1,
    PULSE_CURVE_CUT = 2,
};

PulseEngine *pulse_engine_create(double sampleRate, int32_t maxFramesPerRender);
void pulse_engine_destroy(PulseEngine *engine);
double pulse_engine_sample_rate(const PulseEngine *engine);

// MARK: loading (copies the data; safe while the other deck plays)

/// Loads a stereo track already at the engine sample rate. The deck stops at 0 s. Returns a token
/// identifying this load (for pulse_deck_attach_stems).
uint64_t pulse_deck_load(PulseEngine *engine, int32_t deck, const float *left, const float *right, int64_t frames);
void pulse_deck_unload(PulseEngine *engine, int32_t deck);

/// Stems are built off the audio thread, then attached to the track they belong to.
typedef struct PulseStems PulseStems;
PulseStems *pulse_stems_create(int64_t frames);
/// Copies one stereo stem (PULSE_STEM_*) at the engine rate, kept as 16-bit.
void pulse_stems_set(PulseStems *stems, int32_t stem, const float *left, const float *right, int64_t frames);
/// Takes ownership of `stems`. Ignored (and freed) if `token` is no longer the deck's track.
void pulse_deck_attach_stems(PulseEngine *engine, int32_t deck, uint64_t token, PulseStems *stems);

/// Beat grid (sync, transitions): constant (bpm, first beat at beatOffset) or a per-beat map (seconds,
/// >= 8 beats). Beat k is a bar downbeat when (k - downbeatIndex) mod 4 == 0.
void pulse_deck_set_grid(PulseEngine *engine, int32_t deck, double bpm, double beatOffset, int32_t downbeatIndex,
                         const float *beatMap, int32_t beatCount);

// MARK: transport

void pulse_deck_set_playing(PulseEngine *engine, int32_t deck, int32_t playing);
/// Jumps (declicked) so that `seconds` is heard next.
void pulse_deck_seek(PulseEngine *engine, int32_t deck, double seconds);
/// Moves the deck by `seconds` of track time without a jump (a short speed change; phase shift when synced).
void pulse_deck_nudge(PulseEngine *engine, int32_t deck, double seconds);
/// Base speed (1 = original tempo).
void pulse_deck_set_tempo(PulseEngine *engine, int32_t deck, double rate);
/// Temporary speed offset (pitch bend buttons / jog), added to the tempo.
void pulse_deck_set_bend(PulseEngine *engine, int32_t deck, double delta);
/// Key lock: keeps the pitch when the tempo moves more than 2 % (closer to 1, plain resampling sounds cleaner).
void pulse_deck_set_keylock(PulseEngine *engine, int32_t deck, int32_t on);
/// Beat sync to the other deck (which becomes master). Engaging snaps to the nearest beat.
void pulse_deck_set_sync(PulseEngine *engine, int32_t deck, int32_t on);
/// Loop between two track times; the seam is crossfaded. on = 0 releases it (playback continues).
void pulse_deck_set_loop(PulseEngine *engine, int32_t deck, int32_t on, double start, double end);

// MARK: channel strip

/// Linear gains per stem; equal gains play the original audio.
void pulse_deck_set_stem_gains(PulseEngine *engine, int32_t deck, const float gains[4]);
/// Knob units -1...+1, same mapping as the web app (eqGainDb / filterSettings).
void pulse_deck_set_eq(PulseEngine *engine, int32_t deck, float low, float mid, float high);
void pulse_deck_set_filter(PulseEngine *engine, int32_t deck, float value);
/// Linear trim (headroom × auto gain × gain knob).
void pulse_deck_set_trim(PulseEngine *engine, int32_t deck, float gain);
/// Channel fader 0...1 (curved inside, like the web app).
void pulse_deck_set_fader(PulseEngine *engine, int32_t deck, float value);
/// Headphone cue (PFL).
void pulse_deck_set_pfl(PulseEngine *engine, int32_t deck, int32_t on);

// MARK: mixer

/// -1 = deck A only, +1 = deck B only. Cancels an auto fade.
void pulse_engine_set_crossfader(PulseEngine *engine, float position);
void pulse_engine_set_crossfader_curve(PulseEngine *engine, int32_t curve);
/// Sweeps the crossfader to `target` over `seconds` (ease in-out).
void pulse_engine_auto_fade(PulseEngine *engine, float target, double seconds);
/// Master volume 0...1.
void pulse_engine_set_master(PulseEngine *engine, float value);
/// Headphones: mix 0 = cue only ... 1 = master only; volume 0...1.
void pulse_engine_set_headphones(PulseEngine *engine, float mix, float volume);
/// Single-output practice mode: PFL'd decks also go softly to the master (0 = off, web app: 0.45).
void pulse_engine_set_cue_to_master(PulseEngine *engine, float amount);
/// 1 kHz tone at -18 dBFS for `seconds` on the master (output 0) or the headphones (output 1).
void pulse_engine_test_tone(PulseEngine *engine, int32_t output, double seconds);

// MARK: headphones on another device

/// Headphones on a second device: the master render feeds a lock-free ring buffer that the headphone
/// device's own callback drains on its own clock, resampling slightly to follow the clock drift.
/// `targetFrames` (engine rate) is the steady fill: about twice the larger of the two IO buffers.
void pulse_engine_cue_bridge(PulseEngine *engine, int32_t enable, double cueDeviceRate, int32_t targetFrames);
/// The headphone device's render callback (its own thread). Real-time safe.
void pulse_engine_render_cue(PulseEngine *engine, float *left, float *right, int32_t frames);

typedef struct {
    int32_t active;
    /// Frames waiting in the ring (engine rate), smoothed
    float fill;
    /// Current drift correction (1 = none)
    float correction;
    uint32_t underruns;
    uint32_t overruns;
} PulseCueStatus;

void pulse_cue_status(const PulseEngine *engine, PulseCueStatus *out);

// MARK: transitions

enum {
    PULSE_TX_EQ_SWAP = 0,      // smooth swap: bass + mids hand over on the phrase
    PULSE_TX_FILTER_BLEND = 1, // incoming rises through a high-pass, outgoing filters away
    PULSE_TX_CUT = 2,          // straight cut on the downbeat
    PULSE_TX_VOCAL_RIDE = 3,   // stems: outgoing voice over the incoming beat
    PULSE_TX_STEM_BLEND = 4,   // stems: each part crosses on its own
    PULSE_TX_DRUM_BRIDGE = 5,  // stems: drums carry the change, no chords overlap
    PULSE_TX_ECHO_OUT = 6,     // the outgoing track's last beats into an echo, then gone; the echo rings over the next
};

/// A transition as data (port of the web app's TransitionRecipe). Bars count from each track's first
/// downbeat; the incoming deck is the one that isn't `outgoing`.
typedef struct {
    int32_t style;
    int32_t outgoing;
    double startBarA;  // bar of the outgoing track where the incoming one comes in
    double cueBarB;    // bar of the incoming track at that moment
    double lengthBars; // until the outgoing track is gone
    double swapBars;   // bass / vocals hand over (or the cut)
    double preBars;    // the incoming deck starts this many bars earlier, silent (0 = exactly on its cue)
    int32_t useStems;  // stem styles: both decks have their stems (otherwise their EQ / filter version)
    int32_t noSync;    // 0: beat-matched; 1: the incoming track drops in at the swap, on its cue bar, at its own
                       // tempo (cut, echo out); 2: it starts at the start, unsynced (a beatless intro under the other)
} PulseTransition;

/// Mixer state of a transition `p` bars after its start (the same curves drive the engine and the UI)
typedef struct {
    float x; // 0 = all outgoing … 1 = all incoming (crossfader)
    float outLow, outMid, outHigh, outFilter;
    float inLow, inMid, inHigh, inFilter;
    float stemsOut[4], stemsIn[4]; // PULSE_STEM_* order
    float echoOut;                 // echo send on the outgoing voice (the whole track with fullSend)
    int32_t stemMix;               // 1: mixed by stem levels (both decks at full level, no crossfader curve)
    float dryOut;                  // the outgoing track's dry level (its echo rings on)
    int32_t fullSend;              // 1: the echo takes the whole outgoing track, not just its voice
} PulseMixPoint;

void pulse_transition_automation(const PulseTransition *transition, double bars, PulseMixPoint *out);

/// Arms a transition. The engine starts the incoming deck exactly on its bar (beat-locked to the
/// outgoing one), drives the crossfader, EQs, filters and stem levels from the outgoing deck's beat
/// position, then stops the outgoing deck, releases the mixer to neutral and glides the incoming deck
/// back to its own tempo. Replaces any armed / running transition.
void pulse_engine_transition_start(PulseEngine *engine, const PulseTransition *transition);
/// Hands the mixer back: the automation stops where it is (no jump), the crossfader goes to the side
/// that dominates. Both decks keep playing.
void pulse_engine_transition_cancel(PulseEngine *engine);

enum { PULSE_TX_IDLE = 0, PULSE_TX_ARMED = 1, PULSE_TX_RUNNING = 2, PULSE_TX_DONE = 3, PULSE_TX_CANCELLED = 4 };

/// Why a transition ended
enum {
    PULSE_TX_END_NONE = 0,
    PULSE_TX_END_FINISHED = 1,         // ran to its end
    PULSE_TX_END_CANCELLED = 2,        // cancelled by the app (a hand on a control, stop)
    PULSE_TX_END_OUTGOING_STOPPED = 3, // the outgoing deck was stopped
    PULSE_TX_END_TRACK_CHANGED = 4,    // a deck changed track
    PULSE_TX_END_OUTGOING_ENDED = 5,   // the outgoing track ran out: finished early, the incoming one on air
};

typedef struct {
    int32_t state;
    /// Bars since the start (negative while armed)
    double bars;
    /// Counts transitions started (to tell a finished one from the next)
    uint32_t serial;
    PulseTransition transition;
    /// PULSE_TX_END_* once done or cancelled
    int32_t endReason;
} PulseTransitionStatus;

void pulse_transition_status(const PulseEngine *engine, PulseTransitionStatus *out);

// MARK: status (lock-free snapshots for the UI)

typedef struct {
    /// Track time heard at `hostTime` (the start of the last rendered buffer, before output latency)
    double position;
    /// Track seconds per real second the deck plays at (0 when stopped)
    double rate;
    /// Steady speed: the tempo setting, or the synced tempo without its phase corrections. For display scales.
    double tempo;
    uint64_t hostTime;
    double duration;
    uint64_t token;
    /// Pre-fader peak of the last buffer (linear)
    float peak;
    int32_t loaded;
    int32_t playing;
    int32_t stretching;
    int32_t synced;
    int32_t hasStems;
    int32_t looping;
    double loopStart;
    double loopEnd;
    /// Effective EQ low / mid / high and filter (knob units), automation included
    float eq[4];
    /// Effective stem levels (PULSE_STEM_* order), automation included
    float stems[4];
} PulseDeckStatus;

typedef struct {
    float peakLeft;
    float peakRight;
    /// Gain applied by the safety limiter (1 = idle)
    float limiterGain;
    /// Crossfader as applied (smoothed; moved by an auto fade or an EQ / filter transition)
    float crossfader;
    int32_t autoFading;
    /// Where the crossfader rests (the value it is set to; after a transition, where it left it)
    float crossfaderSet;
    /// Where to show it: as applied, or a stem transition's progress (both decks stay up, the stems mix)
    float crossfaderShown;
    /// 1 while the engine moves it (auto fade, transition): the display follows crossfaderShown
    int32_t crossfaderAuto;
    uint64_t hostTime;
    /// Worst render time of the last second, as a fraction of the buffer duration
    float load;
    /// Headphone preview: position in the clip (seconds) and whether it plays
    double previewPosition;
    int32_t previewPlaying;
} PulseMasterStatus;

void pulse_deck_status(const PulseEngine *engine, int32_t deck, PulseDeckStatus *out);
void pulse_master_status(const PulseEngine *engine, PulseMasterStatus *out);

/// Headphone preview: a stereo clip at the engine rate (copied), heard in the headphones instead of the
/// headphone mix while it plays (headphone volume applies), the room unaffected. Loading stops the previous one.
void pulse_engine_preview_load(PulseEngine *engine, const float *left, const float *right, int64_t frames);
/// Starts (from the beginning after a load) / pauses the clip; it stops by itself at its end
void pulse_engine_preview_play(PulseEngine *engine, int32_t on);

/// Recording: the master mix (after the limiter, before the master volume) buffered for ONE reader thread,
/// which calls read regularly (frames that don't fit while it is late are dropped and counted). Start, read
/// and stop from that same thread.
void pulse_engine_record_start(PulseEngine *engine, int64_t capacityFrames);
int64_t pulse_engine_record_read(PulseEngine *engine, float *left, float *right, int64_t maxFrames);
uint32_t pulse_engine_record_dropped(const PulseEngine *engine);
void pulse_engine_record_stop(PulseEngine *engine);

// MARK: audio thread

/// Renders `frames` of master (and headphone cue, if non-null) output. Real-time safe.
/// `hostTime` is the mach host time of the buffer (AudioTimeStamp.mHostTime), only reported back.
void pulse_engine_render(PulseEngine *engine, float *masterLeft, float *masterRight, float *cueLeft, float *cueRight,
                         int32_t frames, uint64_t hostTime);

#ifdef __cplusplus
}
#endif
