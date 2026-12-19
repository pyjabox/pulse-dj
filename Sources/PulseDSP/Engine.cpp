// Real-time engine: see include/PulseDSP.h.
//
// Per deck, every 256-frame sub-block:
//   sources (original float + 4 stems int16, interleaved, at the engine rate) mixed with "original +
//   stem differences" gains, read through a virtual looped timeline (crossfaded seam)
//   → resampling (Lanczos; pitch follows tempo) or time-stretching (Signalsmith Stretch; key lock)
//   → trim → EQ (low shelf / peaking / high shelf) → LPF + HPF filter knob → [PFL tap] → fader
// then crossfader, safety limiter, master volume; headphones = PFL mix blended with the master.
//
// Positions are "heard" positions: the track frame that reaches the output at the start of the next
// block. With the stretcher that is the input position minus its input + output latency.
//
// No allocation, lock or system call on the render path. Tracks, stems and grids are immutable objects
// swapped through atomics and freed by the control thread once no render can still be using them.

#include "PulseDSP.h"

#include <mach/mach_time.h>
#include <signalsmith-stretch/signalsmith-stretch.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>
#include <vector>

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kSqrt2 = 1.41421356237309504880;
constexpr double kMaxRate = 2.0;
constexpr double kMinRate = 0.25;
constexpr int kSub = 256;          // processing block
constexpr int kDeclick = 256;      // jump / mode-change crossfade
constexpr int kStartFade = 32;     // fade-in when starting from silence
constexpr int kLoopSeam = 256;     // loop seam crossfade (max)
// smart key lock (|tempo - 1|): stretches above 2 %; once on, stays on until back near the track's own
// tempo (releasing at 1.6 % would move the pitch by 27 cents; under 0.2 % it moves by less than 4)
constexpr double kStretchOn = 0.02, kStretchOff = 0.002;
constexpr double kLockHold = 1.0;   // s: shortest time between two automatic key lock switches
constexpr double kPitchGlide = 0.8; // s: pitch glide when the key lock engages / releases
constexpr double kModeFade = 0.05;  // s: crossfade between the resampling and stretching paths

float clampf(float v, float lo, float hi) { return std::max(lo, std::min(hi, v)); }

// ------------------------------------------------------------------------------------------ biquads
struct BiquadCoefs {
    float b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;
};

// Web Audio BiquadFilterNode formulas (RBJ cookbook): shelves with S = 1, LPF/HPF Q in dB, peaking Q linear
BiquadCoefs lowShelf(double sr, double f, double gainDb) {
    double A = std::pow(10.0, gainDb / 40), w0 = 2 * kPi * f / sr, c = std::cos(w0);
    double alpha = std::sin(w0) / 2 * std::sqrt(2.0), k = 2 * std::sqrt(A) * alpha;
    double a0 = (A + 1) + (A - 1) * c + k;
    return {float(A * ((A + 1) - (A - 1) * c + k) / a0), float(2 * A * ((A - 1) - (A + 1) * c) / a0),
            float(A * ((A + 1) - (A - 1) * c - k) / a0), float(-2 * ((A - 1) + (A + 1) * c) / a0),
            float(((A + 1) + (A - 1) * c - k) / a0)};
}

BiquadCoefs highShelf(double sr, double f, double gainDb) {
    double A = std::pow(10.0, gainDb / 40), w0 = 2 * kPi * f / sr, c = std::cos(w0);
    double alpha = std::sin(w0) / 2 * std::sqrt(2.0), k = 2 * std::sqrt(A) * alpha;
    double a0 = (A + 1) - (A - 1) * c + k;
    return {float(A * ((A + 1) + (A - 1) * c + k) / a0), float(-2 * A * ((A - 1) + (A + 1) * c) / a0),
            float(A * ((A + 1) + (A - 1) * c - k) / a0), float(2 * ((A - 1) - (A + 1) * c) / a0),
            float(((A + 1) - (A - 1) * c - k) / a0)};
}

BiquadCoefs peaking(double sr, double f, double q, double gainDb) {
    double A = std::pow(10.0, gainDb / 40), w0 = 2 * kPi * f / sr, c = std::cos(w0);
    double alpha = std::sin(w0) / (2 * q);
    double a0 = 1 + alpha / A;
    return {float((1 + alpha * A) / a0), float(-2 * c / a0), float((1 - alpha * A) / a0), float(-2 * c / a0),
            float((1 - alpha / A) / a0)};
}

BiquadCoefs lowPass(double sr, double f, double qDb) {
    double w0 = 2 * kPi * std::min(f, sr * 0.49) / sr, c = std::cos(w0);
    double alpha = std::sin(w0) / (2 * std::pow(10.0, qDb / 20));
    double a0 = 1 + alpha;
    return {float((1 - c) / 2 / a0), float((1 - c) / a0), float((1 - c) / 2 / a0), float(-2 * c / a0),
            float((1 - alpha) / a0)};
}

BiquadCoefs highPass(double sr, double f, double qDb) {
    double w0 = 2 * kPi * std::min(f, sr * 0.49) / sr, c = std::cos(w0);
    double alpha = std::sin(w0) / (2 * std::pow(10.0, qDb / 20));
    double a0 = 1 + alpha;
    return {float((1 + c) / 2 / a0), float(-(1 + c) / a0), float((1 + c) / 2 / a0), float(-2 * c / a0),
            float((1 - alpha) / a0)};
}

struct StereoBiquad {
    BiquadCoefs k;
    float z1[2] = {0, 0}, z2[2] = {0, 0};

    void clear() { z1[0] = z1[1] = z2[0] = z2[1] = 0; }

    void process(float *L, float *R, int n) {
        float *ch[2] = {L, R};
        for (int c = 0; c < 2; ++c) {
            float s1 = z1[c], s2 = z2[c];
            float *x = ch[c];
            for (int i = 0; i < n; ++i) {
                float in = x[i];
                float out = k.b0 * in + s1;
                s1 = k.b1 * in - k.a1 * out + s2;
                s2 = k.b2 * in - k.a2 * out;
                x[i] = out;
            }
            z1[c] = s1;
            z2[c] = s2;
        }
    }
};

// --------------------------------------------------------------------------------- lanczos kernel
constexpr int kTaps = 16; // Lanczos a = 8 (same as the web app's offline resampler)
constexpr int kHalf = kTaps / 2;
constexpr int kPhases = 512;

struct LanczosTable {
    std::vector<float> w;
    LanczosTable() : w((kPhases + 1) * kTaps) {
        for (int ph = 0; ph <= kPhases; ++ph) {
            double f = double(ph) / kPhases, sum = 0;
            for (int j = 0; j < kTaps; ++j) {
                double x = j - (kHalf - 1) - f;
                double v = x == 0 ? 1
                           : std::fabs(x) >= kHalf ? 0
                                                    : kHalf * std::sin(kPi * x) * std::sin(kPi * x / kHalf) / (kPi * kPi * x * x);
                w[ph * kTaps + j] = float(v);
                sum += v;
            }
            for (int j = 0; j < kTaps; ++j) w[ph * kTaps + j] = float(w[ph * kTaps + j] / sum);
        }
    }
};

const LanczosTable &lanczos() {
    static const LanczosTable table;
    return table;
}

// ------------------------------------------------------------------------------------- beat grid
struct Grid {
    double bpm = 0, offset = 0;
    int downbeat = 0;
    std::vector<double> map;

    bool hasMap() const { return map.size() >= 8; }
    bool valid() const { return hasMap() || bpm > 0; }

    double beatAt(double t) const {
        if (hasMap()) {
            const size_t n = map.size();
            if (t <= map[0]) return (t - map[0]) / (map[1] - map[0]);
            if (t >= map[n - 1]) return double(n - 1) + (t - map[n - 1]) / (map[n - 1] - map[n - 2]);
            size_t lo = 0, hi = n - 1;
            while (hi - lo > 1) {
                size_t mid = (lo + hi) >> 1;
                if (map[mid] <= t) lo = mid;
                else hi = mid;
            }
            return double(lo) + (t - map[lo]) / (map[hi] - map[lo]);
        }
        return (t - offset) / (60.0 / bpm);
    }

    double timeAt(double b) const {
        if (hasMap()) {
            const size_t n = map.size();
            if (b <= 0) return map[0] + b * (map[1] - map[0]);
            if (b >= double(n - 1)) return map[n - 1] + (b - double(n - 1)) * (map[n - 1] - map[n - 2]);
            size_t i = size_t(b);
            return map[i] + (b - double(i)) * (map[i + 1] - map[i]);
        }
        return offset + b * (60.0 / bpm);
    }

    /// Local beat duration (±8 beats, like localBpmAt), blended from one beat to the next so that it
    /// never steps; where the map changes octave (a beat tracker's half / double time) it switches at once
    /// instead, and the sync re-pairs the beats in the same block
    double beatSec(double t) const {
        if (!hasMap()) return 60.0 / bpm;
        const double b = beatAt(t), f = std::floor(b);
        const long c = long(f);
        const double a = around(c), n = around(c + 1);
        if (n > a * 1.3 || a > n * 1.3) return b - f < 0.5 ? a : n;
        return a + (n - a) * (b - f);
    }

    /// Mean beat interval around beat `c`, intervals more than 25 % off the window's median left out (a
    /// missed beat, or the other side of an octave change)
    double around(long c) const {
        const long n = long(map.size());
        c = std::clamp<long>(c, 0, n - 1);
        const long lo = std::max(0L, c - 8), hi = std::min(n - 1, c + 8);
        if (hi - lo < 2) return bpm > 0 ? 60.0 / bpm : 0.5;
        double iv[16];
        int count = 0;
        for (long i = lo; i < hi && count < 16; ++i) iv[count++] = map[size_t(i + 1)] - map[size_t(i)];
        double sorted[16];
        std::copy(iv, iv + count, sorted);
        std::nth_element(sorted, sorted + count / 2, sorted + count);
        const double med = sorted[count / 2];
        double sum = 0;
        int kept = 0;
        for (int i = 0; i < count; ++i) {
            if (iv[i] > med * 0.75 && iv[i] < med * 1.25) {
                sum += iv[i];
                ++kept;
            }
        }
        return kept > 0 ? sum / kept : med;
    }
};

// ------------------------------------------------------------------------------- shared objects
struct TrackData {
    uint64_t token = 0;
    int64_t frames = 0;
    std::vector<float> lr; // interleaved stereo
};

} // namespace

struct PulseStems {
    uint64_t token = 0;
    int64_t frames = 0;
    std::array<std::vector<int16_t>, 4> lr; // interleaved stereo per stem
};

namespace {

/// Frees objects retired by the control thread once no render can still hold them.
struct Retirer {
    struct Item {
        void *p;
        void (*del)(void *);
        uint64_t epoch;
    };
    std::mutex mutex;
    std::vector<Item> items;

    void retire(void *p, void (*del)(void *), uint64_t epoch) {
        if (!p) return;
        std::lock_guard<std::mutex> lock(mutex);
        items.push_back({p, del, epoch});
    }

    void collect(uint64_t epoch, bool inRender) {
        std::lock_guard<std::mutex> lock(mutex);
        auto it = std::remove_if(items.begin(), items.end(), [&](const Item &item) {
            if (inRender && epoch <= item.epoch) return false;
            item.del(item.p);
            return true;
        });
        items.erase(it, items.end());
    }

    ~Retirer() {
        for (auto &item : items) item.del(item.p);
    }
};

/// Single writer, many readers; readers retry (never the audio thread).
template <class T>
struct SeqLock {
    std::atomic<uint32_t> seq{0};
    T data{};

    void write(const T &v) {
        uint32_t s = seq.load(std::memory_order_relaxed);
        seq.store(s + 1, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        data = v;
        seq.store(s + 2, std::memory_order_release);
    }

    T read() const {
        for (;;) {
            uint32_t s1 = seq.load(std::memory_order_acquire);
            if (s1 & 1) continue;
            T v = data;
            std::atomic_thread_fence(std::memory_order_acquire);
            if (seq.load(std::memory_order_relaxed) == s1) return v;
        }
    }

    /// Non-blocking read for the audio thread: false if a write is in progress
    bool tryRead(T &out) const {
        uint32_t s1 = seq.load(std::memory_order_acquire);
        if (s1 & 1) return false;
        T v = data;
        std::atomic_thread_fence(std::memory_order_acquire);
        if (seq.load(std::memory_order_relaxed) != s1) return false;
        out = v;
        return true;
    }
};

struct LoopParams {
    bool on = false;
    double start = 0, end = 0;
};

struct Smoothed {
    float value = 0, target = 0;
    void snap(float v) { value = target = v; }
    float step(float coef, int n) {
        value = target + (value - target) * std::pow(coef, float(n));
        if (std::fabs(value - target) < 1e-5f) value = target;
        return value;
    }
    bool moving() const { return value != target; }
};

void atomicAdd(std::atomic<double> &a, double v) {
    double cur = a.load(std::memory_order_relaxed);
    while (!a.compare_exchange_weak(cur, cur + v, std::memory_order_relaxed)) {
    }
}

// ------------------------------------------------------------------------------------------- deck
struct Deck {
    double sr = 48000;

    // shared (control thread → audio thread)
    std::atomic<TrackData *> track{nullptr};
    std::atomic<PulseStems *> stems{nullptr};
    std::atomic<Grid *> grid{nullptr};
    std::atomic<bool> playing{false}, keylock{true}, syncOn{false}, pfl{false};
    std::atomic<uint32_t> syncGen{0};
    std::atomic<double> seekTo{NAN}, tempo{1.0}, bend{0.0}, nudgeAcc{0.0};
    std::atomic<float> stemTarget[4] = {1, 1, 1, 1};
    std::atomic<float> eqLow{0}, eqMid{0}, eqHigh{0}, filter{0}, trim{0.72f}, fader{0.88f};
    SeqLock<LoopParams> loopParams;
    SeqLock<PulseDeckStatus> status;

    // automation layer, set by the engine's transition program (audio thread): replaces the knob
    // values while a transition runs
    bool autoEQ = false, autoStems = false;
    float autoLow = 0, autoMid = 0, autoHigh = 0, autoFilter = 0;
    float autoStem[4] = {1, 1, 1, 1};
    float echoTarget = 0, echoPrev = 0; // echo send on the voice (stem transitions)
    bool echoFull = false;              // the send takes the whole track (echo out)
    float autoDry = 1, dryPrev = 1;     // dry level under the transition (the echo rings on)

    // tempo glide back to the track's own tempo after a transition
    std::atomic<uint32_t> tempoGen{0};
    uint32_t tempoGenSeen = 0;
    bool gliding = false;
    double glideFrom = 1, glideLen = 0, glideAt = 0;

    // render state (audio thread only)
    bool wasPlaying = false;
    bool stretchMode = false; // the stretcher is the path heard (or faded in)
    // key lock: wanted (hysteresis, hold), the stretcher's transposition (0: original pitch, 1: the pitch
    // resampling gives), the path crossfade in progress (from the other path)
    bool locked = false, lastKeylock = true;
    double pitchFollow = 0, pitchTarget = 0;
    int64_t lockHold = 0;
    int xfLeft = 0, xfLen = 0;
    float xfRho = 1; // correlation of the two paths over the last block
    double pos = 0;  // heard position (frames) at the start of the next block
    double rpos = 0; // resample path read position
    int64_t sIn = 0; // stretch path: next input frame
    double sCarry = 0;
    int64_t wrapStart = 0, wrapLen = 0; // stretch input wrapped around the loop, not heard yet
    uint64_t lastToken = 0;
    double pendingNudge = 0; // frames still to be absorbed by speed (unsynced)
    double pendingJump = NAN; // frames, set by sync
    float stemGains[4] = {1, 1, 1, 1};
    LoopParams loop;
    int64_t loopS = 0, loopE = 0;
    // sync
    bool synced = false;
    uint32_t syncGenSeen = 0;
    uint32_t jumps = 0; // heard-position discontinuities (seek, loop wrap)
    uint32_t endings = 0; // times it stopped at the end of its track
    uint32_t seenSelfJumps = 0, seenMasterJumps = 0;
    double lastBm1 = NAN;
    double phi = 0, k = 1;
    double errF = NAN; // phase error, low-passed (s)
    double heldRate = NAN, heldTempo = NAN; // last speed while the master played (kept while it doesn't)
    double pullIn = 0;                      // seconds left of the stronger phase pull (the master started under it)
    float peak = 0;

    Smoothed sLow, sMid, sHigh, sFilter, sTrim, sFader;
    StereoBiquad bLow, bMid, bHigh, bLpf, bHpf;
    bool lowOn = false, midOn = false, highOn = false, filterOn = false;
    signalsmith::stretch::SignalsmithStretch<float> stretch;
    /// The voice alone, stretched in step with `stretch`, for the echo send while key-locked
    signalsmith::stretch::SignalsmithStretch<float> vStretch;
    bool vActive = false;
    int inLat = 0, outLat = 0;
    std::vector<float> inL, inR, oldL, oldR, histL, histR, pflL, pflR;
    // echo: send (voice at the output rate), ¾-beat delay line with filtered feedback
    std::vector<float> vInL, vInR, sendL, sendR, echoL, echoR;
    int echoPos = 0;
    int64_t echoTail = 0;
    bool sendFilled = false;
    float hpL = 0, hpR = 0, lpL = 0, lpR = 0;

    void prepare(double sampleRate) {
        sr = sampleRate;
        stretch.configure(2, int(sr * 0.1), int(sr * 0.025), false);
        vStretch.configure(2, int(sr * 0.1), int(sr * 0.025), false);
        inLat = stretch.inputLatency();
        outLat = stretch.outputLatency();
        size_t in = size_t(kSub * kMaxRate) + kTaps + 8;
        inL.assign(in, 0);
        inR.assign(in, 0);
        oldL.assign(kSub, 0);
        oldR.assign(kSub, 0);
        vInL.assign(in, 0);
        vInR.assign(in, 0);
        sendL.assign(kSub, 0);
        sendR.assign(kSub, 0);
        echoL.assign(size_t(sr * 2) + 1, 0);
        echoR.assign(size_t(sr * 2) + 1, 0);
        pflL.assign(kSub, 0);
        pflR.assign(kSub, 0);
        size_t hist = size_t(stretch.seekLength() + inLat + kMaxRate * outLat) + 64;
        histL.assign(hist, 0);
        histR.assign(hist, 0);
        sTrim.snap(trim);
        sFader.snap(fader);
        updateFilters(true);
    }

    // ---- sources --------------------------------------------------------------------------------
    void readLoop() {
        LoopParams p;
        if (!loopParams.tryRead(p)) return;
        loop = p;
        loopS = int64_t(std::llround(p.start * sr));
        loopE = int64_t(std::llround(p.end * sr));
        if (loopE - loopS < 64) loop.on = false;
    }

    bool looping() const { return loop.on; }

    int64_t wrap(int64_t v) const {
        if (!loop.on || v < loopE) return v;
        int64_t L = loopE - loopS;
        return loopS + (v - loopS) % L;
    }

    double wrapPos(double p) const {
        if (!loop.on || p < double(loopE)) return p;
        double L = double(loopE - loopS);
        return double(loopS) + std::fmod(p - double(loopS), L);
    }

    /// Mixes the virtual (looped) source frames [start, start + count) into L / R
    void mixVirtual(const TrackData *T, const PulseStems *S, int64_t start, int count, const float *g0, const float *g1,
                    float *L, float *R) const {
        float b0 = 1, b1 = 1, d0[4] = {0, 0, 0, 0}, d1[4] = {0, 0, 0, 0};
        bool anyStem = false;
        if (S) {
            b0 = std::min(std::min(g0[0], g0[1]), std::min(g0[2], g0[3]));
            b1 = std::min(std::min(g1[0], g1[1]), std::min(g1[2], g1[3]));
            for (int s = 0; s < 4; ++s) {
                d0[s] = g0[s] - b0;
                d1[s] = g1[s] - b1;
                anyStem |= d0[s] > 1e-6f || d1[s] > 1e-6f;
            }
        }
        const int64_t frames = T->frames;
        const float *orig = T->lr.data();
        const float inv = count > 1 ? 1.0f / float(count - 1) : 0;
        const float k16 = 1.0f / 32768.0f;
        const int64_t L_ = loopE - loopS;
        const int64_t seam = loop.on ? std::min<int64_t>(kLoopSeam, L_ / 4) : 0;
        auto frame = [&](int64_t v, float b, const float *d, float &l, float &r) {
            if (v < 0 || v >= frames) {
                l = r = 0;
                return;
            }
            l = orig[2 * v] * b;
            r = orig[2 * v + 1] * b;
            if (anyStem && v < S->frames) {
                for (int s = 0; s < 4; ++s) {
                    if (d[s] == 0) continue;
                    const int16_t *p = S->lr[s].data() + 2 * v;
                    l += float(p[0]) * k16 * d[s];
                    r += float(p[1]) * k16 * d[s];
                }
            }
        };
        for (int i = 0; i < count; ++i) {
            float t = float(i) * inv;
            float b = b0 + (b1 - b0) * t;
            float d[4];
            for (int s = 0; s < 4; ++s) d[s] = d0[s] + (d1[s] - d0[s]) * t;
            int64_t v = wrap(start + i);
            float l, r;
            frame(v, b, d, l, r);
            if (seam > 0 && v >= loopE - seam && v < loopE) {
                // approach the loop end blended with the frames before the loop start: seamless wrap
                float w = float(v - (loopE - seam) + 1) / float(seam + 1);
                float l2, r2;
                frame(v - L_, b, d, l2, r2);
                l = l * (1 - w) + l2 * w;
                r = r * (1 - w) + r2 * w;
            }
            L[i] = l;
            R[i] = r;
        }
    }

    /// One stem's frames [start, start + count) (looped timeline), gain ramping a0 → a1
    void mixStem(const PulseStems *S, int stem, int64_t start, int count, float a0, float a1, float *L, float *R) const {
        const float inv = count > 1 ? 1.0f / float(count - 1) : 0;
        const float k16 = 1.0f / 32768.0f;
        for (int i = 0; i < count; ++i) {
            const int64_t v = wrap(start + i);
            if (v < 0 || v >= S->frames) {
                L[i] = R[i] = 0;
                continue;
            }
            const float g = (a0 + (a1 - a0) * float(i) * inv) * k16;
            const int16_t *p = S->lr[stem].data() + 2 * v;
            L[i] = float(p[0]) * g;
            R[i] = float(p[1]) * g;
        }
    }

    // ---- playback paths -------------------------------------------------------------------------
    void renderResample(const TrackData *T, const PulseStems *S, double rate, int n, const float *g0, const float *g1,
                        float *L, float *R) {
        // echo send: the voice stem at its own level × the send, at the output rate
        const float e0 = echoPrev * g0[PULSE_STEM_VOCALS], e1 = echoTarget * g1[PULSE_STEM_VOCALS];
        sendFilled = S && !echoFull && (e0 > 0 || e1 > 0);
        if (rate == 1.0 && rpos == std::floor(rpos)) {
            mixVirtual(T, S, int64_t(rpos), n, g0, g1, L, R);
            if (sendFilled) mixStem(S, PULSE_STEM_VOCALS, int64_t(rpos), n, e0, e1, sendL.data(), sendR.data());
            rpos = wrapPos(rpos + n);
            return;
        }
        const int64_t first = int64_t(std::floor(rpos));
        const int64_t base = first - (kHalf - 1);
        const int span = int(int64_t(std::floor(rpos + (n - 1) * rate)) - first) + kTaps + 1;
        mixVirtual(T, S, base, span, g0, g1, inL.data(), inR.data());
        if (sendFilled) mixStem(S, PULSE_STEM_VOCALS, base, span, e0, e1, vInL.data(), vInR.data());
        const float *K = lanczos().w.data();
        for (int i = 0; i < n; ++i) {
            double p = rpos + i * rate;
            int64_t ip = int64_t(std::floor(p));
            const float *w = K + int((p - double(ip)) * kPhases + 0.5) * kTaps;
            const int64_t off = ip - (kHalf - 1) - base;
            const float *xl = inL.data() + off;
            const float *xr = inR.data() + off;
            float l = 0, r = 0;
            for (int j = 0; j < kTaps; ++j) {
                l += xl[j] * w[j];
                r += xr[j] * w[j];
            }
            L[i] = l;
            R[i] = r;
            if (sendFilled) {
                float vl = 0, vr = 0;
                for (int j = 0; j < kTaps; ++j) {
                    vl += vInL[off + j] * w[j];
                    vr += vInR[off + j] * w[j];
                }
                sendL[i] = vl;
                sendR[i] = vr;
            }
        }
        rpos = wrapPos(rpos + n * rate);
    }

    double stretchLatency(double rate) const { return inLat + outLat * rate; }

    /// Heard position: the input position minus the stretcher latency. Right after the input wrapped
    /// around a loop, what is heard is still the end of the previous pass.
    double stretchHeard(double rate) {
        double h = double(sIn) - stretchLatency(rate);
        if (wrapLen > 0) {
            if (h < double(wrapStart)) h += double(wrapLen);
            else wrapLen = 0;
        }
        return h;
    }

    void renderStretch(const TrackData *T, const PulseStems *S, double rate, int n, const float *g0, const float *g1,
                       float *L, float *R) {
        sendFilled = false;
        double want = sCarry + n * rate;
        int count = int(want);
        sCarry = want - count;
        mixVirtual(T, S, sIn, count, g0, g1, inL.data(), inR.data());
        float *ins[2] = {inL.data(), inR.data()};
        float *outs[2] = {L, R};
        stretch.process(ins, count, outs, n);
        // echo send: the voice through its own stretcher, fed the same input frames
        const float e0 = echoPrev * g0[PULSE_STEM_VOCALS], e1 = echoTarget * g1[PULSE_STEM_VOCALS];
        if (S && !echoFull && (e0 > 0 || e1 > 0)) {
            if (!vActive) {
                // primed on the frames just before this block's input: its output lines up with the main one
                const int len = int(inLat + rate * outLat);
                mixStem(S, PULSE_STEM_VOCALS, sIn - len, len, 1, 1, histL.data(), histR.data());
                float *hist[2] = {histL.data(), histR.data()};
                vStretch.outputSeek(hist, len);
                vActive = true;
            }
            mixStem(S, PULSE_STEM_VOCALS, sIn, count, 1, 1, vInL.data(), vInR.data());
            float *vins[2] = {vInL.data(), vInR.data()};
            float *vouts[2] = {sendL.data(), sendR.data()};
            vStretch.process(vins, count, vouts, n);
            for (int i = 0; i < n; ++i) {
                const float g = e0 + (e1 - e0) * float(i) / float(n);
                sendL[i] *= g;
                sendR[i] *= g;
            }
            sendFilled = true;
        } else {
            vActive = false;
        }
        int64_t next = sIn + count;
        if (loop.on && next >= loopE) {
            wrapStart = loopS;
            wrapLen = loopE - loopS;
        }
        sIn = wrap(next);
    }

    /// Restarts the stretcher so that its next output is exactly frame `h`
    void stretchStartAt(const TrackData *T, const PulseStems *S, double h, double rate, const float *g) {
        int len = int(inLat + rate * outLat);
        int64_t start = int64_t(std::llround(h));
        mixVirtual(T, S, start, len, g, g, histL.data(), histR.data());
        float *ins[2] = {histL.data(), histR.data()};
        stretch.outputSeek(ins, len);
        vActive = false;
        wrapLen = 0;
        sIn = wrap(start + len);
        if (sIn != start + len) {
            wrapStart = loopS;
            wrapLen = loopE - loopS;
        }
        sCarry = 0;
    }

    /// Moves the stretcher's input without interrupting its output (its own crossfade)
    void stretchJumpTo(const TrackData *T, const PulseStems *S, double h, double rate, const float *g) {
        int64_t target = int64_t(std::llround(h + stretchLatency(rate)));
        int len = stretch.seekLength();
        mixVirtual(T, S, target - len, len, g, g, histL.data(), histR.data());
        float *ins[2] = {histL.data(), histR.data()};
        stretch.seek(ins, len, rate);
        vActive = false;
        wrapLen = 0;
        sIn = wrap(target);
        if (sIn != target) {
            wrapStart = loopS;
            wrapLen = loopE - loopS;
        }
        sCarry = 0;
    }

    void renderPath(const TrackData *T, const PulseStems *S, double rate, int n, const float *g0, const float *g1, float *L,
                    float *R) {
        renderPath(stretchMode, T, S, rate, n, g0, g1, L, R);
    }

    void renderPath(bool stretched, const TrackData *T, const PulseStems *S, double rate, int n, const float *g0,
                    const float *g1, float *L, float *R) {
        if (stretched) renderStretch(T, S, rate, n, g0, g1, L, R);
        else renderResample(T, S, rate, n, g0, g1, L, R);
    }

    void setTranspose(double rate) {
        const double u = std::clamp(pitchFollow, 0.0, 1.0);
        const float f = float(std::pow(rate, 0.5 - 0.5 * std::cos(kPi * u)));
        stretch.setTransposeFactor(f);
        vStretch.setTransposeFactor(f);
    }

    /// Key lock wanted: above 2 % off the track's tempo, released near it (at its end when gliding back to
    /// it, where both paths have the same pitch); at most one automatic switch a second (the key lock
    /// button acts at once)
    void updateLock(double modeRate, int n) {
        const bool kl = keylock.load(std::memory_order_relaxed);
        const double dev = std::fabs(modeRate - 1);
        const bool now = kl && (locked ? dev > kStretchOff || (gliding && dev > 1e-6) : dev > kStretchOn);
        if (kl != lastKeylock || !wasPlaying) {
            lastKeylock = kl;
            locked = now;
            lockHold = 0;
        } else if (now != locked && lockHold <= 0) {
            locked = now;
            lockHold = int64_t(kLockHold * sr);
        }
        lockHold -= n;
    }

    /// Switches between resampling and stretching without a pitch jump: engaging, the stretcher starts at
    /// the resampled pitch, fades in, then glides to the original pitch; releasing, it glides to the
    /// resampled pitch, then fades out
    void renderSwitching(const TrackData *T, const PulseStems *S, double rate, int n, const float *g1, float *L, float *R) {
        bool oldDone = false;
        if (xfLeft == 0) {
            if (locked && !stretchMode) {
                pitchFollow = 1;
                pitchTarget = 0;
                stretchMode = true;
                setTranspose(rate);
                stretchStartAt(T, S, pos, rate, stemGains);
                xfLeft = xfLen = std::max(1, int(kModeFade * sr));
                xfRho = -1;
            } else if (stretchMode) {
                pitchTarget = locked ? 0 : 1;
                if (!locked && pitchFollow >= 1) {
                    // the stretcher's block first, then resampling from where it lines up with it best
                    setTranspose(rate);
                    renderStretch(T, S, rate, n, stemGains, g1, oldL.data(), oldR.data());
                    oldDone = true;
                    stretchMode = false;
                    rpos = wrapPos(std::max(0.0, pos + bestLag(T, S, pos, rate, n)));
                    xfLeft = xfLen = std::max(1, int(kModeFade * sr));
                    xfRho = -1;
                }
            }
        }
        if (stretchMode) {
            const double step = n / (kPitchGlide * sr);
            pitchFollow = pitchTarget > pitchFollow ? std::min(pitchTarget, pitchFollow + step)
                                                    : std::max(pitchTarget, pitchFollow - step);
        }
        setTranspose(rate);
        if (xfLeft == 0) {
            renderPath(T, S, rate, n, stemGains, g1, L, R);
            return;
        }
        // both paths at the same position and pitch, the new one rendered last (it owns the echo send)
        if (!oldDone) renderPath(!stretchMode, T, S, rate, n, stemGains, g1, oldL.data(), oldR.data());
        renderPath(stretchMode, T, S, rate, n, stemGains, g1, L, R);
        // the gains keep the level whatever the two paths' correlation (in phase: a plain crossfade;
        // unrelated: equal power)
        double so = 0, sn = 0, sx = 0;
        for (int i = 0; i < n; ++i) {
            so += double(oldL[i]) * oldL[i] + double(oldR[i]) * oldR[i];
            sn += double(L[i]) * L[i] + double(R[i]) * R[i];
            sx += double(oldL[i]) * L[i] + double(oldR[i]) * R[i];
        }
        const float rho = so > 1e-9 && sn > 1e-9 ? float(std::clamp(sx / std::sqrt(so * sn), 0.0, 1.0)) : 1.0f;
        const float rho0 = xfRho < 0 ? rho : xfRho;
        xfRho = rho;
        const int done = xfLen - xfLeft;
        for (int i = 0; i < n; ++i) {
            const double u = std::min(1.0, double(done + i + 1) / double(xfLen + 1));
            const float b = float(0.5 - 0.5 * std::cos(kPi * u)), a = 1 - b;
            const float r = rho0 + (rho - rho0) * float(i + 1) / float(n);
            const float g = 1 / std::sqrt(std::max(0.5f, a * a + b * b + 2 * r * a * b));
            L[i] = (oldL[i] * a + L[i] * b) * g;
            R[i] = (oldR[i] * a + R[i] * b) * g;
        }
        xfLeft = std::max(0, xfLeft - n);
    }

    /// Offset (frames, within ±3 ms) at which resampling from `h` best matches the block in oldL / oldR
    double bestLag(const TrackData *T, const PulseStems *S, double h, double rate, int n) {
        const int D = int(0.003 * sr);
        const int64_t start = int64_t(std::floor(h)) - D - 2;
        const int span = int(n * rate) + 2 * D + 6;
        if (span > int(histL.size())) return 0;
        mixVirtual(T, S, start, span, stemGains, stemGains, histL.data(), histR.data());
        double energy = 0;
        for (int i = 0; i < n; ++i) energy += double(oldL[i]) * oldL[i] + double(oldR[i]) * oldR[i];
        if (energy < 1e-9) return 0;
        double best = -1e300;
        int lag = 0;
        for (int d = -D; d <= D; ++d) {
            double c = 0, e = 0;
            for (int i = 0; i < n; i += 2) {
                const double p = h + d + i * rate - double(start);
                const int k = int(p);
                const float f = float(p - k);
                const float xl = histL[k] + (histL[k + 1] - histL[k]) * f;
                const float xr = histR[k] + (histR[k + 1] - histR[k]) * f;
                c += double(oldL[i]) * xl + double(oldR[i]) * xr;
                e += double(xl) * xl + double(xr) * xr;
            }
            const double score = e > 1e-12 ? c / std::sqrt(e) : -1e300;
            if (score > best) {
                best = score;
                lag = d;
            }
        }
        return lag;
    }

    /// Echo on the voice (web app: ¾ beat, feedback 0.46 through HPF 320 Hz + LPF 5.2 kHz, wet 0.62).
    /// Runs while sending and for 4 s after, so the tail rings on once the voice is gone.
    void processEcho(float *L, float *R, int n, double rate) {
        if (sendFilled) echoTail = int64_t(4 * sr);
        if (echoTail <= 0) return;
        const Grid *g = grid.load(std::memory_order_acquire);
        const double beat = g && g->valid() ? g->beatSec(pos / sr) : 0.5;
        const int cap = int(echoL.size());
        const int D = std::clamp(int(0.75 * beat / std::max(0.25, rate) * sr), 1, cap - 1);
        const float aH = 1 - std::exp(float(-2 * kPi * 320 / sr)), aL = 1 - std::exp(float(-2 * kPi * 5200 / sr));
        for (int i = 0; i < n; ++i) {
            int rd = echoPos - D;
            if (rd < 0) rd += cap;
            const float yl = echoL[rd], yr = echoR[rd];
            hpL += aH * (yl - hpL);
            hpR += aH * (yr - hpR);
            lpL += aL * ((yl - hpL) - lpL);
            lpR += aL * ((yr - hpR) - lpR);
            echoL[echoPos] = (sendFilled ? sendL[i] : 0) + 0.46f * lpL;
            echoR[echoPos] = (sendFilled ? sendR[i] : 0) + 0.46f * lpR;
            L[i] += 0.62f * lpL;
            R[i] += 0.62f * lpR;
            if (++echoPos == cap) echoPos = 0;
        }
        echoTail -= n;
        if (echoTail <= 0) { // rung out: clear (no denormals, no stale tail next time)
            std::fill(echoL.begin(), echoL.end(), 0.0f);
            std::fill(echoR.begin(), echoR.end(), 0.0f);
            hpL = hpR = lpL = lpR = 0;
        }
    }

    static void crossfade(const float *oldL, const float *oldR, float *L, float *R, int n, int len) {
        len = std::min(len, n);
        for (int i = 0; i < len; ++i) {
            float w = float(i + 1) / float(len + 1);
            L[i] = oldL[i] * (1 - w) + L[i] * w;
            R[i] = oldR[i] * (1 - w) + R[i] * w;
        }
    }

    // ---- block ----------------------------------------------------------------------------------
    /// `rate`: speed for this block; `modeRate`: steady tempo used for the key-lock decision
    void render(float *L, float *R, int n, double rate, double modeRate) {
        TrackData *T = track.load(std::memory_order_acquire);
        PulseStems *S = stems.load(std::memory_order_acquire);
        if (S && (!T || S->token != T->token)) S = nullptr;
        const uint64_t token = T ? T->token : 0;
        if (token != lastToken) {
            // another track: nothing of the previous one may be heard (no fade-out block from it)
            lastToken = token;
            wasPlaying = false;
            wrapLen = 0;
            pendingNudge = 0;
            echoTail = 1; // cleared on the next block
            echoPrev = echoTarget = 0;
            echoFull = false;
            autoDry = dryPrev = 1;
            sendFilled = false;
        }
        readLoop();
        const bool want = playing.load(std::memory_order_relaxed) && T;
        double seek = seekTo.exchange(NAN, std::memory_order_acq_rel);
        // a sync snap already accounts for a seek requested in the same block
        if (!std::isnan(pendingJump)) seek = pendingJump / sr;
        pendingJump = NAN;
        if (!std::isnan(seek)) ++jumps;
        const double posBefore = pos;
        float g1[4];
        for (int s = 0; s < 4; ++s) g1[s] = autoStems ? autoStem[s] : stemTarget[s].load(std::memory_order_relaxed);
        updateLock(modeRate, n);

        if (!want) {
            if (wasPlaying && T) {
                // one last block, faded out (no click on pause)
                renderPath(T, S, rate, n, stemGains, g1, L, R);
                for (int i = 0; i < n; ++i) {
                    float g = 1 - float(i + 1) / float(n);
                    L[i] *= g;
                    R[i] *= g;
                }
                strip(L, R, n);
            } else {
                std::memset(L, 0, sizeof(float) * n);
                std::memset(R, 0, sizeof(float) * n);
                std::memset(pflL.data(), 0, sizeof(float) * n);
                std::memset(pflR.data(), 0, sizeof(float) * n);
                peak = 0;
            }
            if (wasPlaying && T) pos = stretchMode ? stretchHeard(rate) : rpos;
            wasPlaying = false;
            xfLeft = 0;
            if (!std::isnan(seek)) pos = seek * sr;
            rpos = pos;
            for (int s = 0; s < 4; ++s) stemGains[s] = g1[s];
            return;
        }

        if (!wasPlaying) {
            // start from silence: settings apply at once, the path starts exactly at the position
            wasPlaying = true;
            if (!std::isnan(seek)) pos = seek * sr;
            for (int s = 0; s < 4; ++s) stemGains[s] = g1[s];
            sTrim.snap(trim.load());
            sFader.snap(fader.load());
            updateFilters(true);
            stretchMode = locked;
            pitchFollow = pitchTarget = 0;
            xfLeft = 0;
            if (stretchMode) {
                setTranspose(rate);
                stretchStartAt(T, S, pos, rate, g1);
            } else {
                rpos = pos;
            }
            renderPath(T, S, rate, n, g1, g1, L, R);
            for (int i = 0; i < std::min(n, kStartFade); ++i) {
                float g = float(i + 1) / float(kStartFade + 1);
                L[i] *= g;
                R[i] *= g;
            }
        } else if (!std::isnan(seek)) {
            // a jump: a pending key lock switch happens with it (both declicked together)
            const double target = seek * sr;
            xfLeft = 0;
            if (stretchMode && locked) {
                pitchTarget = 0;
                stretchJumpTo(T, S, target, rate, g1);
                renderPath(T, S, rate, n, stemGains, g1, L, R);
            } else {
                renderPath(T, S, rate, n, stemGains, g1, oldL.data(), oldR.data());
                stretchMode = locked;
                pitchFollow = pitchTarget = 0;
                if (stretchMode) {
                    setTranspose(rate);
                    stretchStartAt(T, S, target, rate, g1);
                } else {
                    rpos = target;
                }
                renderPath(T, S, rate, n, stemGains, g1, L, R);
                crossfade(oldL.data(), oldR.data(), L, R, n, kDeclick);
            }
        } else {
            renderSwitching(T, S, rate, n, g1, L, R);
        }
        for (int s = 0; s < 4; ++s) stemGains[s] = g1[s];
        pos = stretchMode ? stretchHeard(rate) : rpos;
        // echo out: the whole track into the echo, its dry sound leaving
        if (echoFull && (echoPrev > 0 || echoTarget > 0)) {
            for (int i = 0; i < n; ++i) {
                const float g = echoPrev + (echoTarget - echoPrev) * float(i) / float(n);
                sendL[i] = L[i] * g;
                sendR[i] = R[i] * g;
            }
            sendFilled = true;
        }
        if (autoDry != 1 || dryPrev != 1) {
            for (int i = 0; i < n; ++i) {
                const float d = dryPrev + (autoDry - dryPrev) * float(i + 1) / float(n);
                L[i] *= d;
                R[i] *= d;
            }
        }
        dryPrev = autoDry;
        processEcho(L, R, n, rate);
        echoPrev = echoTarget;
        // loop wraps show up as a discontinuity of the heard position (seeks are counted above)
        if (std::isnan(seek) && std::fabs(pos - (posBefore + n * rate)) > 0.02 * sr) ++jumps;
        if (pos >= double(T->frames)) {
            if (playing.load(std::memory_order_relaxed)) ++endings;
            playing.store(false, std::memory_order_relaxed);
        }
        strip(L, R, n);
    }

    // ---- channel strip --------------------------------------------------------------------------
    static float eqDb(float v) {
        v = clampf(v, -1, 1);
        return v >= 0 ? v * 6 : v * 28;
    }

    void updateFilters(bool snap) {
        if (snap) {
            sLow.snap(autoEQ ? autoLow : eqLow.load());
            sMid.snap(autoEQ ? autoMid : eqMid.load());
            sHigh.snap(autoEQ ? autoHigh : eqHigh.load());
            sFilter.snap(autoEQ ? autoFilter : filter.load());
        }
        bLow.k = lowShelf(sr, 260, eqDb(sLow.value));
        bMid.k = peaking(sr, 1050, 0.85, eqDb(sMid.value));
        bHigh.k = highShelf(sr, 3800, eqDb(sHigh.value));
        float v = clampf(sFilter.value, -1, 1);
        double lpf = 20000, lpq = 0.707, hpf = 10, hpq = 0.707;
        if (std::fabs(v) >= 0.025f) {
            if (v < 0) {
                lpf = 18000 * std::pow(160.0 / 18000, -v);
                lpq = 0.8 + -v * 3.0;
            } else {
                hpf = 35 * std::pow(8500.0 / 35, v);
                hpq = 0.8 + v * 3.0;
            }
        }
        bLpf.k = lowPass(sr, lpf, lpq);
        bHpf.k = highPass(sr, hpf, hpq);
    }

    void strip(float *L, float *R, int n) {
        // smoothing like the web app's setTargetAtTime: EQ 15 ms, filter 25 ms, gains 12 ms
        const float eqCoef = std::exp(float(-1.0 / (0.015 * sr)));
        const float fCoef = std::exp(float(-1.0 / (0.025 * sr)));
        const float gCoef = std::exp(float(-1.0 / (0.012 * sr)));
        sLow.target = autoEQ ? autoLow : eqLow.load(std::memory_order_relaxed);
        sMid.target = autoEQ ? autoMid : eqMid.load(std::memory_order_relaxed);
        sHigh.target = autoEQ ? autoHigh : eqHigh.load(std::memory_order_relaxed);
        sFilter.target = autoEQ ? autoFilter : filter.load(std::memory_order_relaxed);
        sTrim.target = trim.load(std::memory_order_relaxed);
        sFader.target = fader.load(std::memory_order_relaxed);
        float pk = 0;
        for (int off = 0; off < n; off += 32) {
            int m = std::min(32, n - off);
            if (sLow.moving() || sMid.moving() || sHigh.moving() || sFilter.moving()) {
                sLow.step(eqCoef, m);
                sMid.step(eqCoef, m);
                sHigh.step(eqCoef, m);
                sFilter.step(fCoef, m);
                updateFilters(false);
            }
            float *l = L + off, *r = R + off;
            float g0 = sTrim.value;
            float g1 = sTrim.step(gCoef, m);
            for (int i = 0; i < m; ++i) {
                float g = g0 + (g1 - g0) * float(i) / float(m);
                l[i] *= g;
                r[i] *= g;
            }
            // bypassed bands keep no stale state (no click when they come back)
            bool on = sLow.value != 0;
            if (on && !lowOn) bLow.clear();
            lowOn = on;
            if (on) bLow.process(l, r, m);
            on = sMid.value != 0;
            if (on && !midOn) bMid.clear();
            midOn = on;
            if (on) bMid.process(l, r, m);
            on = sHigh.value != 0;
            if (on && !highOn) bHigh.clear();
            highOn = on;
            if (on) bHigh.process(l, r, m);
            on = std::fabs(sFilter.value) >= 0.025f || sFilter.moving();
            if (on && !filterOn) {
                bLpf.clear();
                bHpf.clear();
            }
            filterOn = on;
            if (on) {
                bLpf.process(l, r, m);
                bHpf.process(l, r, m);
            }
            std::memcpy(pflL.data() + off, l, sizeof(float) * m);
            std::memcpy(pflR.data() + off, r, sizeof(float) * m);
            float f0 = std::pow(sFader.value, 1.35f);
            float f1 = std::pow(sFader.step(gCoef, m), 1.35f);
            for (int i = 0; i < m; ++i) {
                pk = std::max(pk, std::max(std::fabs(l[i]), std::fabs(r[i])));
                float g = f0 + (f1 - f0) * float(i) / float(m);
                l[i] *= g;
                r[i] *= g;
            }
        }
        peak = pk;
    }
};

} // namespace

// ------------------------------------------------------------------------------------------ engine
namespace {

/// Headphones on another device. Single producer (master render) / single consumer (headphone render)
/// ring of stereo frames at the engine rate. The consumer reads with a Hermite interpolator whose step
/// follows the nominal rate ratio, corrected by a slow PI loop on the fill level: the two devices'
/// clocks drift apart, and the fill must neither run dry (dropout) nor grow (latency).
struct CueBridge {
    static constexpr int64_t kCap = 1 << 15; // 32768 frames ≈ 0.7 s at 48 kHz
    static constexpr int64_t kMask = kCap - 1;
    std::vector<float> buf = std::vector<float>(size_t(kCap) * 2, 0.0f);
    std::atomic<int64_t> w{0}, r{0};
    double step = 1; // engine frames per headphone frame (nominal)
    double target = 2048;
    double engineRate = 48000, cueRate = 48000;

    // consumer state
    double frac = 0, fillAvg = 0, integ = 0, corr = 0;
    bool primed = false;
    std::atomic<uint32_t> underruns{0}, overruns{0};
    SeqLock<PulseCueStatus> status;

    void write(const float *L, const float *R, int n) {
        const int64_t wi = w.load(std::memory_order_relaxed), ri = r.load(std::memory_order_acquire);
        if (wi - ri + n > kCap - 8) { // the headphone side stalled: drop rather than overwrite its history
            overruns.fetch_add(1, std::memory_order_relaxed);
            return;
        }
        for (int i = 0; i < n; ++i) {
            const int64_t k = (wi + i) & kMask;
            buf[2 * k] = L[i];
            buf[2 * k + 1] = R[i];
        }
        w.store(wi + n, std::memory_order_release);
    }

    void read(float *L, float *R, int n) {
        const int64_t wi = w.load(std::memory_order_acquire);
        int64_t ri = r.load(std::memory_order_relaxed);
        const double fill = double(wi - ri) - frac;
        auto silence = [&] {
            std::memset(L, 0, sizeof(float) * n);
            std::memset(R, 0, sizeof(float) * n);
        };
        if (!primed) {
            // wait for the steady fill before starting (and after a dropout)
            if (fill < target) {
                silence();
                publish(fill);
                return;
            }
            primed = true;
            fillAvg = fill;
            integ = 0;
        }
        if (fill > target * 3 + n * step) {
            // far too much latency (e.g. the headphone device paused): jump to the target fill
            ri = wi - int64_t(target);
            frac = 0;
            fillAvg = target;
            integ = 0;
        }
        // Drift control. In seconds of buffered audio the plant is a pure integrator:
        // d(excess)/dt = drift − correction. PI with ωn = 0.5 rad/s, ζ = 1 (Kp = 2ζωn, Ki = ωn²):
        // settles in ≈ 4 s without overshoot; the fill is smoothed over 0.2 s (it saw-tooths with the
        // two devices' buffer sizes). Corrections stay within ±0.5 % (inaudible).
        const double dt = double(n) / cueRate;
        fillAvg += (fill - fillAvg) * (1 - std::exp(-dt / 0.2));
        const double excess = (fillAvg - target) / engineRate;
        integ = std::clamp(integ + 0.25 * excess * dt, -0.005, 0.005);
        corr = std::clamp(1.0 * excess + integ, -0.005, 0.005);
        const double s = step * (1 + corr);
        const double need = frac + n * s + 3;
        if (double(wi - ri) < need) {
            underruns.fetch_add(1, std::memory_order_relaxed);
            primed = false;
            silence();
            publish(fill);
            return;
        }
        auto at = [&](int64_t i, int c) { return buf[2 * ((ri + i) & kMask) + c]; };
        double p = frac;
        for (int k = 0; k < n; ++k) {
            const int64_t i = int64_t(p);
            const float t = float(p - double(i));
            for (int c = 0; c < 2; ++c) {
                // 4-point Hermite on frames i-1 ... i+2 (i-1 is kept: the writer never reaches it)
                const float y0 = at(i - 1, c), y1 = at(i, c), y2 = at(i + 1, c), y3 = at(i + 2, c);
                const float c1 = 0.5f * (y2 - y0);
                const float c2 = y0 - 2.5f * y1 + 2 * y2 - 0.5f * y3;
                const float c3 = 0.5f * (y3 - y0) + 1.5f * (y1 - y2);
                const float v = ((c3 * t + c2) * t + c1) * t + y1;
                (c == 0 ? L : R)[k] = v;
            }
            p += s;
        }
        const int64_t consumed = int64_t(p);
        frac = p - double(consumed);
        r.store(ri + consumed, std::memory_order_release);
        publish(fill);
    }

    void publish(double fill) {
        PulseCueStatus st{};
        st.active = primed ? 1 : 0;
        st.fill = float(primed ? fillAvg : fill);
        st.correction = float(1 + corr);
        st.underruns = underruns.load(std::memory_order_relaxed);
        st.overruns = overruns.load(std::memory_order_relaxed);
        status.write(st);
    }
};

// ------------------------------------------------------------------------------ transition curves
// Port of web/src/audio/transitionRecipe.ts (automationAt / stemGainsAt): same shapes, same numbers.
double lin(double p, double a, double b) { return b <= a ? (p >= b ? 1 : 0) : std::clamp((p - a) / (b - a), 0.0, 1.0); }
double fin(double p, double a, double b) { return std::sin(kPi / 2 * lin(p, a, b)); }   // equal-power in
double fout(double p, double a, double b) { return std::cos(kPi / 2 * lin(p, a, b)); }  // equal-power out
double ease(double t) { return 0.5 - 0.5 * std::cos(kPi * std::clamp(t, 0.0, 1.0)); }
double seg(double p, double a, double b) { return b <= a ? (p >= b ? 1 : 0) : ease((p - a) / (b - a)); }
double lerpd(double a, double b, double t) { return a + (b - a) * t; }

void txAutomation(const PulseTransition &r, double p, PulseMixPoint &m) {
    m = PulseMixPoint{};
    m.dryOut = 1;
    for (int i = 0; i < 4; ++i) m.stemsOut[i] = m.stemsIn[i] = 1;
    if (r.style == PULSE_TX_ECHO_OUT) {
        // the outgoing track throws its last beats into the echo and leaves on the swap; the echo rings on
        // while the incoming one (started at the swap) plays: both channels open, the dry level and the echo mix
        const double L = std::max(1.0, r.lengthBars);
        const double s = std::max(0.25, std::min(L, r.swapBars));
        m.stemMix = 1;
        m.fullSend = 1;
        m.x = float(p >= s ? 1 : 0);
        m.echoOut = float(lin(p, s - 1, s - 0.5) * (p < s ? 1 : 0));
        m.dryOut = float(p < s ? 1 : 0);
        return;
    }
    const bool stemStyle = r.style >= PULSE_TX_VOCAL_RIDE;
    if (stemStyle && r.useStems) {
        m.stemMix = 1;
        const double L = std::max(2.0, r.lengthBars);
        const double s = std::max(1.0, std::min(L - 1, r.swapBars));
        m.x = float(std::clamp(p / L, 0.0, 1.0)); // shown only: stem levels do the mixing
        float *A = m.stemsOut, *B = m.stemsIn;
        enum { D = PULSE_STEM_DRUMS, Ba = PULSE_STEM_BASS, O = PULSE_STEM_OTHER, V = PULSE_STEM_VOCALS };
        if (p < 0) {
            for (int i = 0; i < 4; ++i) B[i] = 0;
            return;
        }
        if (r.style == PULSE_TX_DRUM_BRIDGE) {
            const double enter = std::min(L, s + 4); // the incoming music lands on the next phrase
            A[V] = float(fout(p, s - 3, s - 1));
            A[O] = float(fout(p, s - 4, s - 1));
            A[Ba] = float(fout(p, s - 1, s));
            A[D] = float(fout(p, s + 1, s + 2));
            B[D] = float(fin(p, s, s + 1));
            B[O] = float(fin(p, enter - 2, enter));
            B[Ba] = float(fin(p, enter - 0.25, enter));
            B[V] = float(fin(p, enter - 0.25, enter));
            m.echoOut = float(lin(p, s - 3.5, s - 2) * (1 - lin(p, s - 1, s)));
        } else if (r.style == PULSE_TX_STEM_BLEND) {
            A[V] = float(fout(p, s - 2, s));
            A[Ba] = float(fout(p, s - 0.25, s));
            A[O] = float(fout(p, s, L - 1));
            A[D] = float(fout(p, s, L));
            B[D] = float(fin(p, 0, s));
            B[O] = float(fin(p, s / 2, s + 1));
            B[Ba] = float(fin(p, s - 0.25, s));
            B[V] = float(fin(p, s, s + 0.5));
            m.echoOut = float(lin(p, s - 2.5, s - 1) * (1 - lin(p, s, s + 1)));
        } else { // vocal ride: the incoming beat takes over while the outgoing voice rides on top
            A[D] = float(fout(p, s - 0.25, s));
            A[Ba] = float(fout(p, s - 0.25, s));
            A[O] = float(fout(p, s - 1, s + 0.5));
            A[V] = float(fout(p, L - 2, L));
            B[D] = float(fin(p, 0, 1));
            B[Ba] = float(fin(p, s - 0.25, s));
            B[O] = float(0.6 * fin(p, 0, s / 2) + 0.4 * fin(p, s - 1, s));
            B[V] = float(fin(p, L - 0.5, L));
            m.echoOut = float(lin(p, L - 2.5, L - 1) * (1 - lin(p, L, L + 1)));
        }
        return;
    }
    // EQ / filter styles (stem styles without their stems play their EQ version)
    const int style = stemStyle ? (r.style == PULSE_TX_DRUM_BRIDGE ? PULSE_TX_FILTER_BLEND : PULSE_TX_EQ_SWAP) : r.style;
    const double L = std::max(0.25, r.lengthBars);
    const double s = std::max(0.0, std::min(L, r.swapBars));
    if (p >= L) {
        m.x = 1;
        m.outLow = -1;
        m.outMid = -0.6f;
        m.outFilter = 0.4f;
        return;
    }
    if (style == PULSE_TX_CUT) {
        const bool cut = p >= s;
        m.x = cut ? 1 : 0;
        m.outLow = cut ? -1 : 0;
        return;
    }
    if (style == PULSE_TX_FILTER_BLEND) {
        const double blendEnd = std::max(1.0, s);
        m.x = float(lerpd(0, 0.5, seg(p, 0, blendEnd)) + lerpd(0, 0.5, seg(p, s, L)));
        m.outLow = float(lerpd(0, -1, seg(p, s - 0.5, s)));
        m.outFilter = float(lerpd(0, 0.6, seg(p, s, L)));
        m.inLow = float(lerpd(-1, 0, seg(p, s - 0.5, s)));
        m.inFilter = float(lerpd(0.75, 0, seg(p, 0, s)));
        return;
    }
    // eq-swap: in without bass and with scooped mids, crossfader to the middle, bass + mids swap in
    // half a bar on the phrase, then the outgoing filters out
    const double blendEnd = std::max(1.0, std::min(s - 0.5, std::min(8.0, std::max(2.0, s / 2))));
    const double hold = std::min(2.0, (L - s) / 3);
    m.x = float(lerpd(0, 0.5, seg(p, 0, blendEnd)) + lerpd(0, 0.5, seg(p, s + hold, L)));
    m.outLow = float(lerpd(0, -1, seg(p, s - 0.5, s)));
    m.outMid = float(lerpd(0, -0.6, seg(p, s - 0.5, s)));
    m.outHigh = float(lerpd(0, -0.12, seg(p, 0, blendEnd)));
    m.outFilter = float(lerpd(0, 0.4, seg(p, s + hold, L)));
    m.inLow = float(lerpd(-1, 0, seg(p, s - 0.5, s)));
    m.inMid = float(lerpd(-0.6, 0, seg(p, s - 0.5, s)));
    m.inHigh = float(lerpd(-0.1, 0, seg(p, 0, blendEnd * 0.8)));
}

/// Test tone on the master or the headphones
struct Tone {
    std::atomic<int32_t> output{-1};
    std::atomic<int64_t> framesLeft{0};
    double phase = 0;

    /// Adds the tone to L / R if it targets `out`
    void add(int out, float *L, float *R, int n, double sr) {
        if (output.load(std::memory_order_relaxed) != out) return;
        int64_t left = framesLeft.load(std::memory_order_relaxed);
        if (left <= 0) return;
        const int m = int(std::min<int64_t>(left, n));
        const double inc = 2 * kPi * 1000 / sr;
        for (int i = 0; i < m; ++i) {
            // 10 ms fades at both ends
            const double edge = std::min({1.0, double(left - i) / (0.01 * sr), phase / inc / (0.01 * sr) + 0.0});
            const float v = float(0.126 * std::sin(phase) * std::min(1.0, edge));
            L[i] += v;
            R[i] += v;
            phase += inc;
        }
        framesLeft.store(left - m, std::memory_order_relaxed);
        if (left - m <= 0) phase = 0;
    }
};

} // namespace

struct PulseEngine {
    double sampleRate = 48000;
    int maxFrames = 4096;
    Deck decks[2];
    Retirer retirer;
    std::atomic<uint64_t> epoch{0};
    std::atomic<bool> inRender{false};
    std::atomic<uint64_t> nextToken{1};
    double ticksPerSecond = 24e6;

    // mixer params
    std::atomic<float> crossfader{-1}, master{1}, hpMix{0}, hpVolume{0.85f};
    /// Set by the crossfader's setter: a hand on it during a transition keeps its position when it cancels
    std::atomic<bool> xfTouched{false};
    std::atomic<int32_t> curve{PULSE_CURVE_SMOOTH};
    std::atomic<uint32_t> fadeGen{0};
    std::atomic<float> fadeTarget{0};
    std::atomic<double> fadeSeconds{0};

    // render state
    uint32_t fadeGenSeen = 0;
    bool autoFading = false;
    double fadeFrom = 0, fadeTo = 0, fadeLen = 0, fadeAt = 0;
    Smoothed sXfade, sMaster, sHpMix, sHpVol;
    float limiterGain = 1;
    float peakL = 0, peakR = 0;
    float loadMax = 0, loadShown = 0;
    double loadWindow = 0;
    std::vector<float> aL, aR, bL, bR, cueL, cueR;
    std::atomic<float> cueToMaster{0};

    // headphone preview: a rendered clip (e.g. a planned transition) replacing the headphone mix
    struct PreviewClip {
        std::vector<float> lr;
        int64_t frames = 0;
        uint32_t gen = 0;
    };
    std::atomic<PreviewClip *> previewClip{nullptr};

    // recording of the master mix (after the limiter, before the master volume): a ring for one reader
    struct RecordRing {
        std::vector<float> lr;
        int64_t cap = 0;
        std::atomic<int64_t> written{0}, read{0};
        std::atomic<uint32_t> dropped{0};
    };
    std::atomic<RecordRing *> recordRing{nullptr};
    std::vector<float> recL, recR;
    std::atomic<bool> previewOn{false};
    std::atomic<uint32_t> previewGens{0};
    uint32_t previewGenSeen = 0;
    int64_t previewPos = 0;
    float previewGain = 0;
    double previewShown = 0;
    bool previewPlayingShown = false;
    Tone tone;
    std::atomic<CueBridge *> bridge{nullptr};
    // transitions: parameters from the control thread, program on the audio thread
    SeqLock<PulseTransition> txParams;
    std::atomic<uint32_t> txGen{0}, txCancelGen{0};
    uint32_t txGenSeen = 0, txCancelSeen = 0, txSerial = 0;
    int txState = PULSE_TX_IDLE;
    PulseTransition tx{};
    double txBars = 0, txTakeAt = 0;
    bool txStarted = false, txTaking = false;
    uint64_t txTokenO = 0, txTokenI = 0;
    int32_t txEndReason = PULSE_TX_END_NONE;
    float xShown = 0; // a stem transition's progress, as a crossfader position
    uint32_t txEndsO = 0; // the outgoing deck's endings count when the transition was set
    SeqLock<PulseTransitionStatus> txStatus;
    // crossfader override: 0 none, 1 position (xAutoPos), 2 both decks rising to full level (xUnity)
    int xMode = 0;
    float xAutoPos = -1, xUnity = 0;
    std::vector<CueBridge *> oldBridges; // freed with the engine (the headphone thread may still hold one)
    double usedRate[2] = {1, 1}, usedTempo[2] = {1, 1};
    SeqLock<PulseMasterStatus> status;

    void collect() { retirer.collect(epoch.load(), inRender.load()); }

    template <class T>
    void retire(T *p) {
        retirer.retire(p, [](void *q) { delete static_cast<T *>(q); }, epoch.load());
        collect();
    }

    // ---- sync -----------------------------------------------------------------------------------
    /// Beats of the synced deck per master beat: 1, or ½ / 2 (half / double tempo) so that its speed stays
    /// within ×0.71…×1.41
    static double pairing(double ratio) {
        double k = 1;
        while (k * ratio > kSqrt2 && k > 0.5) k /= 2;
        while (k * ratio < 1 / kSqrt2 && k < 2) k *= 2;
        return k;
    }

    /// Speed of a synced deck for this block: follows the master's beat position (in beats).
    ///
    /// Target: slave beat = k · master beat + phi (k = 1, or ½ / 2 for half / double tempo; phi a whole
    /// number of beats, so beats line up). Engaging or starting snaps to the nearest beat; afterwards a
    /// bounded speed correction keeps the heard positions locked (both decks run on one sample clock).
    double syncRate(Deck &s, Deck &m, double masterRate, int n, double &modeRate, bool &ok) {
        ok = false;
        const TrackData *ts = s.track.load(std::memory_order_acquire);
        const TrackData *tm = m.track.load(std::memory_order_acquire);
        const Grid *gs = s.grid.load(std::memory_order_acquire);
        const Grid *gm = m.grid.load(std::memory_order_acquire);
        if (!ts || !tm || !gs || !gm || !gs->valid() || !gm->valid()) return 1;
        const double sr = sampleRate;
        // a seek requested for this block is where the slave will be
        const double slaveSeek = s.seekTo.load(std::memory_order_acquire);
        const double hm = m.pos / sr;
        const double hs = std::isnan(slaveSeek) ? s.pos / sr : slaveSeek;
        const bool slavePlaying = s.playing.load(std::memory_order_relaxed);
        const bool masterPlaying = m.playing.load(std::memory_order_relaxed) && m.wasPlaying;
        const bool slaveStarting = slavePlaying && !s.wasPlaying;
        const bool masterStarting = m.playing.load(std::memory_order_relaxed) && !m.wasPlaying;
        const uint32_t gen = s.syncGen.load(std::memory_order_relaxed);
        const bool selfJumped = s.jumps != s.seenSelfJumps || !std::isnan(slaveSeek);
        const bool masterJumped = m.jumps != s.seenMasterJumps;
        s.seenSelfJumps = s.jumps;
        s.seenMasterJumps = m.jumps;
        ok = true;
        s.synced = true;
        const double bm0 = gm->beatAt(hm);
        const double ratio = gs->beatSec(hs) / (gm->beatSec(hm) / std::max(1e-6, masterRate));

        if (!slavePlaying) {
            // a waiting deck only matches the tempo; it aligns its phase when it starts
            s.nudgeAcc.exchange(0.0, std::memory_order_relaxed);
            double kk = pairing(ratio);
            modeRate = kk * masterRate * gs->beatSec(hs) / gm->beatSec(hm);
            s.lastBm1 = NAN;
            s.errF = NAN;
            s.heldRate = NAN;
            return std::clamp(modeRate, kMinRate, kMaxRate);
        }

        // playing on its own (its master stopped): the deck keeps its speed, whatever is loaded or retuned on
        // the stopped deck; it follows again once the master plays
        if (!masterPlaying && !masterStarting && s.wasPlaying && gen == s.syncGenSeen && !std::isnan(s.heldRate)) {
            s.nudgeAcc.exchange(0.0, std::memory_order_relaxed);
            modeRate = s.heldTempo;
            return s.heldRate;
        }

        bool allowJump = false;
        if (gen != s.syncGenSeen || slaveStarting || std::isnan(s.lastBm1)) {
            // engaging or starting: snap to the nearest beat
            s.syncGenSeen = gen;
            s.k = pairing(ratio);
            s.phi = std::round(gs->beatAt(hs) - s.k * bm0);
            allowJump = true;
        } else if (masterStarting) {
            // the master starting under a playing synced deck: re-target, pulled in smoothly (no jump)
            s.phi = std::round(gs->beatAt(hs) - s.k * bm0);
            s.errF = NAN;
            s.pullIn = 8;
        } else if (masterJumped) {
            // master seek / loop wrap: the slave carries on, beats realigned by the fraction left over
            s.phi += std::round(s.k * (s.lastBm1 - bm0));
            allowJump = true;
        } else if (selfJumped) {
            // own seek / loop wrap: keep the nearest-beat relation from the new position
            s.phi = std::round(gs->beatAt(hs) - s.k * bm0);
            allowJump = true;
        }

        // a live grid that turns to half / double time (beat trackers do, in some sections): the beats pair
        // up again at the same speed and phase (with a fixed pairing the deck would double / halve its speed)
        if (!allowJump) {
            const double eff = s.k * ratio;
            const double k2 = eff > kSqrt2 && s.k > 0.5 ? s.k / 2 : eff < 1 / kSqrt2 && s.k < 2 ? s.k * 2 : s.k;
            if (k2 != s.k) {
                s.k = k2;
                s.phi = gs->beatAt(hs) - s.k * bm0;
            }
        }

        // bend / nudge on a synced deck shift its phase
        const double beatS = gs->beatSec(hs);
        double take = s.nudgeAcc.exchange(0.0, std::memory_order_relaxed);
        s.phi += take / beatS + s.bend.load(std::memory_order_relaxed) * (n / sr) / beatS;

        const double bm1 = gm->beatAt(hm + n * masterRate / sr);
        const double ts0 = gs->timeAt(s.k * bm0 + s.phi);
        s.lastBm1 = bm1;
        // the speed comes from both tracks' local tempos (±8-beat averages), not from the beat maps beat
        // by beat: a live drummer's beats wander by a few ms, and following each of them makes the speed
        // step at every beat (a warble without key lock)
        const double steady = s.k * masterRate * gs->beatSec(hs) / gm->beatSec(hm);
        modeRate = steady;
        double rate = steady;
        if (masterPlaying || masterStarting) {
            const double err = ts0 - hs; // seconds the slave is behind
            if (allowJump && std::fabs(err) > 0.005) {
                s.pendingJump = ts0 * sr; // snap (declicked; exact when starting from silence)
                s.errF = 0;
                s.pullIn = 0;
            } else {
                // phase lock on the error low-passed over 0.5 s, corrected over 2 s (critically damped:
                // beat-to-beat wobbles barely move the speed), ≤ 1 %: a live track's beat map strays from the
                // drums here and there (a few beats on the off-beat); a stronger pull would follow it and drag
                // the real beats apart. Up to 4 % only to pull a large error in after the master started under
                // a playing deck (until within 10 ms, 8 s at most)
                if (allowJump || std::isnan(s.errF)) s.errF = err;
                s.errF += (err - s.errF) * std::min(1.0, n / (0.5 * sr));
                double cap = 0.01;
                if (s.pullIn > 0) {
                    s.pullIn = std::fabs(s.errF) < 0.01 ? 0 : s.pullIn - n / sr;
                    cap += 0.03 * std::clamp((std::fabs(s.errF) - 0.02) / 0.06, 0.0, 1.0);
                }
                rate += std::clamp(s.errF / 2.0, -cap, cap);
            }
        }
        s.heldRate = std::clamp(rate, kMinRate, kMaxRate);
        s.heldTempo = std::clamp(steady, kMinRate, kMaxRate);
        return s.heldRate;
    }

    // ---- transitions ----------------------------------------------------------------------------
    Deck &txOut() { return decks[tx.outgoing & 1]; }
    Deck &txIn() { return decks[1 - (tx.outgoing & 1)]; }

    void stepTransition(int n) {
        const uint32_t g = txGen.load(std::memory_order_acquire);
        if (g != txGenSeen) {
            PulseTransition t;
            if (txParams.tryRead(t)) {
                txGenSeen = g;
                if (txTaking) holdAutomation();
                tx = t;
                txState = PULSE_TX_ARMED;
                txEndReason = PULSE_TX_END_NONE;
                txEndsO = txOut().endings;
                txStarted = txTaking = false;
                xfTouched = false;
                txBars = 0;
                ++txSerial;
                const TrackData *a = txOut().track.load(std::memory_order_acquire), *b = txIn().track.load(std::memory_order_acquire);
                txTokenO = a ? a->token : 0;
                txTokenI = b ? b->token : 0;
            }
        }
        const uint32_t c = txCancelGen.load(std::memory_order_acquire);
        if (c != txCancelSeen) {
            txCancelSeen = c;
            if (txState == PULSE_TX_ARMED || txState == PULSE_TX_RUNNING) {
                holdAutomation();
                txState = PULSE_TX_CANCELLED;
                txEndReason = PULSE_TX_END_CANCELLED;
            }
        }
        if (txState == PULSE_TX_ARMED || txState == PULSE_TX_RUNNING) runTransition(n);
        PulseTransitionStatus st{};
        st.state = txState;
        st.bars = txBars;
        st.serial = txSerial;
        st.transition = tx;
        st.endReason = txEndReason;
        txStatus.write(st);
    }

    void runTransition(int n) {
        Deck &O = txOut(), &I = txIn();
        const Grid *gO = O.grid.load(std::memory_order_acquire), *gI = I.grid.load(std::memory_order_acquire);
        const TrackData *tO = O.track.load(std::memory_order_acquire), *tI = I.track.load(std::memory_order_acquire);
        if (!gO || !gI || !tO || !tI || !gO->valid() || !gI->valid() || tO->token != txTokenO || tI->token != txTokenI) {
            holdAutomation(); // a deck changed track: the transition no longer applies
            txState = PULSE_TX_CANCELLED;
            txEndReason = PULSE_TX_END_TRACK_CHANGED;
            return;
        }
        const double p = (gO->beatAt(O.pos / sampleRate) - gO->downbeat) / 4 - tx.startBarA;
        txBars = p;
        const bool oPlaying = O.playing.load(std::memory_order_relaxed);
        if (txState == PULSE_TX_ARMED) {
            if (!oPlaying && O.endings != txEndsO) {
                holdAutomation(); // its track ran out before the transition started
                txState = PULSE_TX_CANCELLED;
                txEndReason = PULSE_TX_END_OUTGOING_ENDED;
                return;
            }
            if (!oPlaying) return; // waits for the outgoing deck
            if (!txTaking && p >= -(tx.preBars + 1)) {
                txTaking = true; // the mixer is taken over a bar ahead, blended in over 0.6 s
                txTakeAt = 0;
            }
            const double swapAt = std::max(0.0, std::min(std::max(0.25, tx.lengthBars), tx.swapBars));
            if (!txStarted && (tx.noSync == 1 ? p >= swapAt : p >= -tx.preBars)) {
                if (O.syncOn.load()) { // the outgoing deck leads now: it keeps its speed
                    O.tempo.store(usedRate[tx.outgoing & 1]);
                    O.syncOn = false;
                }
                if (tx.noSync) {
                    // not beat-matched: on its cue bar at its own tempo, at the swap (cut, echo out) or at the start
                    // (its beatless intro under the outgoing track)
                    I.seekTo.store(std::max(0.0, gI->timeAt(tx.cueBarB * 4 + gI->downbeat)));
                    I.tempoGen.fetch_add(1);
                    I.syncOn = false;
                    I.tempo.store(1.0);
                } else {
                    // the incoming deck starts on its bar, beat-locked to the outgoing one (bars already
                    // passed are skipped: arming late keeps the bars aligned)
                    const double beatI = (tx.cueBarB + p) * 4 + gI->downbeat;
                    I.seekTo.store(std::max(0.0, gI->timeAt(beatI)));
                    I.tempoGen.fetch_add(1);
                    I.syncOn = true;
                    I.syncGen.fetch_add(1);
                }
                I.playing = true;
                txStarted = true;
                txState = PULSE_TX_RUNNING;
            }
        } else if (!oPlaying) {
            if (O.endings != txEndsO) {
                // its track ran out before the end of the transition: the incoming deck takes the air now (the
                // mixer held where it was would leave it half muted, or the crossfader on the silent deck)
                finishTransition();
                txEndReason = PULSE_TX_END_OUTGOING_ENDED;
                return;
            }
            holdAutomation(); // the outgoing deck was stopped by hand
            txState = PULSE_TX_CANCELLED;
            txEndReason = PULSE_TX_END_OUTGOING_STOPPED;
            return;
        }
        PulseMixPoint m;
        txAutomation(tx, p, m);
        if (txTaking) {
            txTakeAt += n;
            applyAutomation(m, float(std::min(1.0, txTakeAt / (0.6 * sampleRate))));
        }
        if (txState == PULSE_TX_RUNNING && p >= std::max(0.25, tx.lengthBars) + (m.stemMix ? 1 : 0)) finishTransition();
    }

    /// Automation blended with the knob values by `tb` (0 → 1 over the takeover)
    void applyAutomation(const PulseMixPoint &m, float tb) {
        Deck &O = txOut(), &I = txIn();
        auto mix = [tb](float user, float a) { return user + (a - user) * tb; };
        if (m.stemMix) {
            for (Deck *d : {&O, &I}) {
                d->autoEQ = false;
                d->autoStems = true;
            }
            for (int s = 0; s < 4; ++s) {
                O.autoStem[s] = mix(O.stemTarget[s].load(std::memory_order_relaxed), m.stemsOut[s]);
                I.autoStem[s] = mix(I.stemTarget[s].load(std::memory_order_relaxed), m.stemsIn[s]);
            }
            O.echoTarget = m.echoOut;
            O.echoFull = m.fullSend != 0;
            O.autoDry = 1 + (m.dryOut - 1) * tb;
            xMode = 2;
            xUnity = tb;
            // the crossfader doesn't move: the transition's progress is shown on it instead
            xShown = mix(crossfader.load(std::memory_order_relaxed), (tx.outgoing & 1) == 0 ? 2 * m.x - 1 : 1 - 2 * m.x);
        } else {
            O.autoEQ = I.autoEQ = true;
            O.autoStems = I.autoStems = false;
            O.echoTarget = 0;
            O.echoFull = false;
            O.autoDry = 1;
            O.autoLow = mix(O.eqLow.load(), m.outLow);
            O.autoMid = mix(O.eqMid.load(), m.outMid);
            O.autoHigh = mix(O.eqHigh.load(), m.outHigh);
            O.autoFilter = mix(O.filter.load(), m.outFilter);
            I.autoLow = mix(I.eqLow.load(), m.inLow);
            I.autoMid = mix(I.eqMid.load(), m.inMid);
            I.autoHigh = mix(I.eqHigh.load(), m.inHigh);
            I.autoFilter = mix(I.filter.load(), m.inFilter);
            const float target = (tx.outgoing & 1) == 0 ? 2 * m.x - 1 : 1 - 2 * m.x;
            xMode = 1;
            xAutoPos = mix(crossfader.load(std::memory_order_relaxed), target);
        }
    }

    /// Ends the automation where it is: its values become the knob values (no jump)
    void holdAutomation() {
        Deck &O = txOut(), &I = txIn();
        float stemSum[2] = {0, 0};
        for (Deck *d : {&O, &I}) {
            if (d->autoEQ) {
                d->eqLow = d->autoLow;
                d->eqMid = d->autoMid;
                d->eqHigh = d->autoHigh;
                d->filter = d->autoFilter;
            }
            if (d->autoStems)
                for (int s = 0; s < 4; ++s) d->stemTarget[s] = d->autoStem[s];
            d->autoEQ = d->autoStems = false;
            d->echoTarget = 0;
            d->echoFull = false;
            if (d == &O && d->autoDry < 0.5f) d->playing = false; // it had left (echo out)
            d->autoDry = 1;
        }
        for (int s = 0; s < 4; ++s) {
            stemSum[0] += O.stemTarget[s].load();
            stemSum[1] += I.stemTarget[s].load();
        }
        if (xfTouched.load()) {
            // the hand that cancelled it is on the crossfader: its position wins
        } else if (xMode == 1) {
            crossfader = xAutoPos;
        } else if (xMode == 2) {
            // the crossfader cannot hold both decks at full level: the deck carrying more stems keeps the air (the
            // incoming one if the outgoing deck has stopped)
            const bool inWins = !O.playing.load(std::memory_order_relaxed) || stemSum[1] > stemSum[0];
            crossfader = ((tx.outgoing & 1) == 0) == inWins ? 1.0f : -1.0f;
        }
        xMode = 0;
        txTaking = false;
    }

    /// The outgoing deck stops; the mixer goes back to neutral with the incoming deck on air, which
    /// leaves sync and glides back to its own tempo (≈ 30 s per 1 %, 12–60 s)
    void finishTransition() {
        Deck &O = txOut(), &I = txIn();
        O.playing = false;
        for (Deck *d : {&O, &I}) {
            d->eqLow = 0;
            d->eqMid = 0;
            d->eqHigh = 0;
            d->filter = 0;
            for (int s = 0; s < 4; ++s) d->stemTarget[s] = 1;
            d->autoEQ = d->autoStems = false;
            d->echoTarget = 0;
            d->echoFull = false;
            if (d == &O && d->autoDry < 0.5f) d->playing = false; // it had left (echo out)
            d->autoDry = 1;
        }
        const float side = (tx.outgoing & 1) == 0 ? 1.0f : -1.0f;
        crossfader = side;
        sXfade.snap(side);
        autoFading = false;
        xMode = 0;
        txTaking = false;
        const double r = usedRate[1 - (tx.outgoing & 1)]; // carries on at the speed it plays (no step)
        I.syncOn = false;
        I.tempo.store(r);
        I.tempoGenSeen = I.tempoGen.load();
        const double dev = std::fabs(r - 1);
        if (dev >= 0.003) {
            I.gliding = true;
            I.glideFrom = r;
            I.glideAt = 0;
            I.glideLen = std::clamp(dev * 100 * 30, 12.0, 60.0) * sampleRate;
        }
        txState = PULSE_TX_DONE;
        txEndReason = PULSE_TX_END_FINISHED;
    }

    // ---- render ---------------------------------------------------------------------------------
    void renderSub(float *mL, float *mR, float *cL, float *cR, int n) {
        stepTransition(n);
        double rates[2], modeRates[2];
        for (int d = 0; d < 2; ++d) {
            Deck &D = decks[d];
            // tempo glide (cancelled by any tempo or sync change from the control side)
            const uint32_t tg = D.tempoGen.load(std::memory_order_relaxed);
            if (tg != D.tempoGenSeen) {
                D.tempoGenSeen = tg;
                D.gliding = false;
            }
            if (D.gliding && D.wasPlaying) {
                D.glideAt += n;
                const double u = std::min(1.0, D.glideAt / std::max(1.0, D.glideLen));
                D.tempo.store(u >= 1 ? 1.0 : D.glideFrom + (1 - D.glideFrom) * ease(u), std::memory_order_relaxed);
                if (u >= 1) D.gliding = false;
            }
            const double tempo = D.tempo.load(std::memory_order_relaxed);
            double r = tempo + D.bend.load(std::memory_order_relaxed);
            if (!D.syncOn.load(std::memory_order_relaxed)) {
                D.pendingNudge += D.nudgeAcc.exchange(0.0, std::memory_order_relaxed) * sampleRate;
                double portion = std::clamp(D.pendingNudge, -0.08 * n, 0.08 * n);
                D.pendingNudge -= portion;
                r += portion / n;
            }
            rates[d] = std::clamp(r, kMinRate, kMaxRate);
            modeRates[d] = tempo;
        }
        for (int d = 0; d < 2; ++d) {
            Deck &D = decks[d];
            bool ok = false;
            if (D.syncOn.load(std::memory_order_relaxed)) {
                double rate = syncRate(D, decks[1 - d], rates[1 - d], n, modeRates[d], ok);
                if (ok) rates[d] = rate;
            }
            if (!ok) D.synced = false;
        }
        for (int d = 0; d < 2; ++d) {
            usedRate[d] = rates[d];
            usedTempo[d] = std::clamp(modeRates[d], kMinRate, kMaxRate);
        }
        decks[0].render(aL.data(), aR.data(), n, rates[0], modeRates[0]);
        decks[1].render(bL.data(), bR.data(), n, rates[1], modeRates[1]);

        // crossfader: manual (smoothed 10 ms) or auto fade (ease in-out)
        const uint32_t fg = fadeGen.load(std::memory_order_acquire);
        if (fg != fadeGenSeen) {
            fadeGenSeen = fg;
            double secs = fadeSeconds.load(std::memory_order_relaxed);
            if (secs > 0) {
                autoFading = true;
                fadeFrom = sXfade.value;
                fadeTo = fadeTarget.load(std::memory_order_relaxed);
                fadeLen = secs * sampleRate;
                fadeAt = 0;
            } else {
                autoFading = false;
            }
        }
        if (xMode == 1) autoFading = false;
        float x0 = sXfade.value, x1;
        if (xMode == 1) {
            sXfade.target = xAutoPos;
            x1 = sXfade.step(std::exp(float(-1.0 / (0.010 * sampleRate))), n);
        } else if (autoFading) {
            fadeAt = std::min(fadeLen, fadeAt + n);
            double t = fadeLen > 0 ? fadeAt / fadeLen : 1;
            x1 = float(fadeFrom + (fadeTo - fadeFrom) * (0.5 - 0.5 * std::cos(kPi * t)));
            sXfade.snap(x1);
            crossfader.store(x1, std::memory_order_relaxed);
            if (fadeAt >= fadeLen) autoFading = false;
        } else {
            sXfade.target = crossfader.load(std::memory_order_relaxed);
            x1 = sXfade.step(std::exp(float(-1.0 / (0.010 * sampleRate))), n);
        }
        const float c15 = std::exp(float(-1.0 / (0.015 * sampleRate)));
        sMaster.target = master.load(std::memory_order_relaxed);
        float m0 = std::pow(sMaster.value, 1.3f), m1 = std::pow(sMaster.step(c15, n), 1.3f);
        sHpMix.target = hpMix.load(std::memory_order_relaxed);
        sHpVol.target = hpVolume.load(std::memory_order_relaxed);
        float hm0 = sHpMix.value, hm1 = sHpMix.step(c15, n);
        float hv0 = std::pow(sHpVol.value, 1.25f), hv1 = std::pow(sHpVol.step(c15, n), 1.25f);
        const int cv = curve.load(std::memory_order_relaxed);
        const bool pflA = decks[0].pfl.load(std::memory_order_relaxed), pflB = decks[1].pfl.load(std::memory_order_relaxed);
        const float practice = cueToMaster.load(std::memory_order_relaxed);
        PreviewClip *pc = previewClip.load(std::memory_order_acquire);
        if (pc && pc->gen != previewGenSeen) {
            previewGenSeen = pc->gen;
            previewPos = 0;
        }
        bool pvWant = pc && previewOn.load(std::memory_order_relaxed) && previewPos < pc->frames;
        const float pvCoef = 1 - std::exp(float(-1.0 / (0.006 * sampleRate))); // ≈ 20 ms in / out
        RecordRing *ring = recordRing.load(std::memory_order_acquire);

        // limiter: -1 dBFS ceiling, ~2 ms attack, ~120 ms release
        const float thr = 0.891250938f;
        const float att = 1 - std::exp(float(-1.0 / (0.002 * sampleRate)));
        const float rel = 1 - std::exp(float(-1.0 / (0.120 * sampleRate)));
        float lg = limiterGain;
        for (int i = 0; i < n; ++i) {
            float t = float(i) / float(n);
            float xx = ((x0 + (x1 - x0) * t) + 1) * 0.5f;
            float ga, gb;
            if (cv == PULSE_CURVE_LINEAR) {
                ga = 1 - xx;
                gb = xx;
            } else if (cv == PULSE_CURVE_CUT) {
                ga = clampf(xx < 0.88f ? 1 : (1 - xx) / 0.12f, 0, 1);
                gb = clampf(xx > 0.12f ? 1 : xx / 0.12f, 0, 1);
            } else {
                ga = std::cos(xx * float(kPi) * 0.5f);
                gb = std::sin(xx * float(kPi) * 0.5f);
            }
            if (xMode == 2) { // stem transition: both decks rise to full level, the stems do the mixing
                ga += (1 - ga) * xUnity;
                gb += (1 - gb) * xUnity;
            }
            float busL = aL[i] * ga + bL[i] * gb;
            float busR = aR[i] * ga + bR[i] * gb;
            if (practice > 0) {
                // no headphones: what is cued is heard softly in the room
                busL += practice * ((pflA ? decks[0].pflL[i] : 0) + (pflB ? decks[1].pflL[i] : 0));
                busR += practice * ((pflA ? decks[0].pflR[i] : 0) + (pflB ? decks[1].pflR[i] : 0));
            }
            float pkv = std::max(std::fabs(busL), std::fabs(busR));
            float want = pkv > thr ? thr / pkv : 1.0f;
            lg += (want < lg ? att : rel) * (want - lg);
            float m = m0 + (m1 - m0) * t;
            mL[i] = busL * lg * m;
            mR[i] = busR * lg * m;
            if (ring) {
                recL[i] = busL * lg;
                recR[i] = busR * lg;
            }
            peakL = std::max(peakL, std::fabs(mL[i]));
            peakR = std::max(peakR, std::fabs(mR[i]));
            if (cL && cR) {
                float mix = hm0 + (hm1 - hm0) * t;
                float pf = std::cos(mix * float(kPi) * 0.5f), ms = std::sin(mix * float(kPi) * 0.5f);
                float cueL = (pflA ? decks[0].pflL[i] : 0) + (pflB ? decks[1].pflL[i] : 0);
                float cueR = (pflA ? decks[0].pflR[i] : 0) + (pflB ? decks[1].pflR[i] : 0);
                float hv = hv0 + (hv1 - hv0) * t;
                float hl = (cueL * pf + busL * ms) * hv, hr = (cueR * pf + busR * ms) * hv;
                previewGain += ((pvWant ? 1.0f : 0.0f) - previewGain) * pvCoef;
                if (previewGain > 1e-4f && pc) {
                    const bool in = previewPos < pc->frames;
                    const float pl = in ? pc->lr[size_t(2 * previewPos)] : 0, pr = in ? pc->lr[size_t(2 * previewPos + 1)] : 0;
                    hl += (pl * hv - hl) * previewGain;
                    hr += (pr * hv - hr) * previewGain;
                }
                cL[i] = hl;
                cR[i] = hr;
            }
            if (pvWant && ++previewPos >= pc->frames) {
                pvWant = false;
                previewOn.store(false, std::memory_order_relaxed);
            }
        }
        previewShown = double(previewPos) / sampleRate;
        previewPlayingShown = pvWant;
        if (ring) {
            const int64_t w = ring->written.load(std::memory_order_relaxed), r = ring->read.load(std::memory_order_acquire);
            if (w + n - r > ring->cap) {
                ring->dropped.fetch_add(uint32_t(n), std::memory_order_relaxed); // the reader fell behind: a gap
            } else {
                for (int i = 0; i < n; ++i) {
                    const int64_t k = (w + i) % ring->cap;
                    ring->lr[size_t(2 * k)] = recL[i];
                    ring->lr[size_t(2 * k + 1)] = recR[i];
                }
                ring->written.store(w + n, std::memory_order_release);
            }
        }
        limiterGain = lg;
        tone.add(0, mL, mR, n, sampleRate);
        if (cL && cR) tone.add(1, cL, cR, n, sampleRate);
    }

    void publishDeck(int d, uint64_t hostTime, double rate, double tempo, double startPos) {
        Deck &D = decks[d];
        const TrackData *T = D.track.load(std::memory_order_relaxed);
        const PulseStems *S = D.stems.load(std::memory_order_relaxed);
        PulseDeckStatus st{};
        st.position = startPos / sampleRate;
        st.rate = D.wasPlaying ? rate : 0;
        st.tempo = tempo;
        st.hostTime = hostTime;
        st.duration = T ? double(T->frames) / sampleRate : 0;
        st.token = T ? T->token : 0;
        st.peak = D.peak;
        st.loaded = T ? 1 : 0;
        st.playing = D.wasPlaying ? 1 : 0;
        st.stretching = D.wasPlaying && D.stretchMode ? 1 : 0;
        st.synced = D.syncOn.load(std::memory_order_relaxed) ? 1 : 0; // sync switched on (locked once both grids are known)
        st.hasStems = (S && T && S->token == T->token) ? 1 : 0;
        st.looping = D.loop.on ? 1 : 0;
        st.loopStart = D.loop.start;
        st.loopEnd = D.loop.end;
        st.eq[0] = D.autoEQ ? D.autoLow : D.eqLow.load(std::memory_order_relaxed);
        st.eq[1] = D.autoEQ ? D.autoMid : D.eqMid.load(std::memory_order_relaxed);
        st.eq[2] = D.autoEQ ? D.autoHigh : D.eqHigh.load(std::memory_order_relaxed);
        st.eq[3] = D.autoEQ ? D.autoFilter : D.filter.load(std::memory_order_relaxed);
        for (int s = 0; s < 4; ++s) st.stems[s] = D.autoStems ? D.autoStem[s] : D.stemTarget[s].load(std::memory_order_relaxed);
        D.status.write(st);
    }

    void render(float *mL, float *mR, float *cL, float *cR, int frames, uint64_t hostTime) {
        inRender.store(true);
        const uint64_t t0 = mach_absolute_time();
        double startPos[2] = {decks[0].pos, decks[1].pos};
        // the speed each block was rendered at (steady; the heard position itself advances by whole
        // input samples under the stretcher, so measuring it would alternate by ±1/256 every block)
        double rateSum[2] = {0, 0};
        int done = 0;
        while (done < frames) {
            int n = std::min(kSub, frames - done);
            CueBridge *br = bridge.load(std::memory_order_acquire);
            if (!cL && br) {
                // headphones on another device: render the cue here, hand it over through the ring
                renderSub(mL + done, mR + done, cueL.data(), cueR.data(), n);
                br->write(cueL.data(), cueR.data(), n);
            } else {
                renderSub(mL + done, mR + done, cL ? cL + done : nullptr, cR ? cR + done : nullptr, n);
            }
            for (int d = 0; d < 2; ++d) rateSum[d] += usedRate[d] * n;
            done += n;
        }
        for (int d = 0; d < 2; ++d) publishDeck(d, hostTime, frames > 0 ? rateSum[d] / frames : 0, usedTempo[d], startPos[d]);

        const double elapsed = double(mach_absolute_time() - t0) / ticksPerSecond;
        const double budget = frames / sampleRate;
        loadMax = std::max(loadMax, float(elapsed / budget));
        loadWindow += budget;
        if (loadWindow >= 1.0) {
            loadShown = loadMax;
            loadMax = 0;
            loadWindow = 0;
        }
        PulseMasterStatus ms{};
        ms.peakLeft = peakL;
        ms.peakRight = peakR;
        ms.limiterGain = limiterGain;
        ms.crossfader = sXfade.value;
        ms.autoFading = autoFading ? 1 : 0;
        ms.crossfaderSet = crossfader.load(std::memory_order_relaxed);
        ms.crossfaderShown = xMode == 2 ? xShown : sXfade.value;
        ms.crossfaderAuto = xMode != 0 || autoFading ? 1 : 0;
        ms.hostTime = hostTime;
        ms.load = loadShown;
        ms.previewPosition = previewShown;
        ms.previewPlaying = previewPlayingShown ? 1 : 0;
        status.write(ms);
        peakL = peakR = 0;
        epoch.fetch_add(1);
        inRender.store(false);
    }
};

// ------------------------------------------------------------------------------------- C interface
namespace {
Deck *deckOf(PulseEngine *e, int32_t d) { return (e && (d == 0 || d == 1)) ? &e->decks[d] : nullptr; }
} // namespace

extern "C" {

PulseEngine *pulse_engine_create(double sampleRate, int32_t maxFramesPerRender) {
    auto *e = new PulseEngine();
    e->sampleRate = sampleRate;
    e->maxFrames = maxFramesPerRender;
    for (auto &d : e->decks) d.prepare(sampleRate);
    e->aL.assign(kSub, 0);
    e->aR.assign(kSub, 0);
    e->bL.assign(kSub, 0);
    e->bR.assign(kSub, 0);
    e->cueL.assign(kSub, 0);
    e->recL.assign(kSub, 0);
    e->recR.assign(kSub, 0);
    e->cueR.assign(kSub, 0);
    e->sXfade.snap(e->crossfader);
    e->sMaster.snap(e->master);
    e->sHpMix.snap(e->hpMix);
    e->sHpVol.snap(e->hpVolume);
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    e->ticksPerSecond = 1e9 * double(tb.denom) / double(tb.numer);
    (void)lanczos();
    return e;
}

void pulse_engine_destroy(PulseEngine *engine) {
    if (!engine) return;
    delete engine->bridge.exchange(nullptr);
    for (auto *b : engine->oldBridges) delete b;
    for (auto &d : engine->decks) {
        delete d.track.exchange(nullptr);
        delete d.stems.exchange(nullptr);
        delete d.grid.exchange(nullptr);
    }
    delete engine->previewClip.exchange(nullptr);
    delete engine->recordRing.exchange(nullptr);
    delete engine;
}

double pulse_engine_sample_rate(const PulseEngine *engine) { return engine ? engine->sampleRate : 0; }

uint64_t pulse_deck_load(PulseEngine *engine, int32_t deck, const float *left, const float *right, int64_t frames) {
    Deck *d = deckOf(engine, deck);
    if (!d) return 0;
    auto *t = new TrackData();
    t->token = engine->nextToken.fetch_add(1);
    t->frames = frames;
    t->lr.resize(size_t(frames) * 2);
    for (int64_t i = 0; i < frames; ++i) {
        t->lr[2 * i] = left[i];
        t->lr[2 * i + 1] = right ? right[i] : left[i];
    }
    d->playing = false;
    d->syncOn = false;
    d->seekTo = 0.0;
    d->loopParams.write(LoopParams{});
    engine->retire(d->stems.exchange(nullptr));
    engine->retire(d->grid.exchange(nullptr));
    engine->retire(d->track.exchange(t));
    return t->token;
}

void pulse_deck_unload(PulseEngine *engine, int32_t deck) {
    Deck *d = deckOf(engine, deck);
    if (!d) return;
    d->playing = false;
    d->syncOn = false;
    engine->retire(d->stems.exchange(nullptr));
    engine->retire(d->grid.exchange(nullptr));
    engine->retire(d->track.exchange(nullptr));
}

PulseStems *pulse_stems_create(int64_t frames) {
    auto *s = new PulseStems();
    s->frames = frames;
    for (auto &v : s->lr) v.assign(size_t(frames) * 2, 0);
    return s;
}

void pulse_stems_set(PulseStems *stems, int32_t stem, const float *left, const float *right, int64_t frames) {
    if (!stems || stem < 0 || stem > 3) return;
    auto q = [](float v) { return int16_t(std::lrint(clampf(v, -1.0f, 32767.0f / 32768.0f) * 32768.0f)); };
    auto &dst = stems->lr[stem];
    int64_t n = std::min(frames, stems->frames);
    for (int64_t i = 0; i < n; ++i) {
        dst[2 * i] = q(left[i]);
        dst[2 * i + 1] = q(right ? right[i] : left[i]);
    }
}

void pulse_deck_attach_stems(PulseEngine *engine, int32_t deck, uint64_t token, PulseStems *stems) {
    Deck *d = deckOf(engine, deck);
    if (!d || !stems) {
        delete stems;
        return;
    }
    const TrackData *t = d->track.load();
    if (!t || t->token != token) {
        delete stems;
        return;
    }
    stems->token = token;
    engine->retire(d->stems.exchange(stems));
}

void pulse_deck_set_grid(PulseEngine *engine, int32_t deck, double bpm, double beatOffset, int32_t downbeatIndex,
                         const float *beatMap, int32_t beatCount) {
    Deck *d = deckOf(engine, deck);
    if (!d) return;
    auto *g = new Grid();
    g->bpm = bpm;
    g->offset = beatOffset;
    g->downbeat = downbeatIndex;
    if (beatMap && beatCount >= 8) g->map.assign(beatMap, beatMap + beatCount);
    engine->retire(d->grid.exchange(g));
}

void pulse_deck_set_playing(PulseEngine *engine, int32_t deck, int32_t playing) {
    if (Deck *d = deckOf(engine, deck)) d->playing = playing != 0;
}

void pulse_deck_seek(PulseEngine *engine, int32_t deck, double seconds) {
    if (Deck *d = deckOf(engine, deck)) d->seekTo = std::max(0.0, seconds);
}

void pulse_deck_nudge(PulseEngine *engine, int32_t deck, double seconds) {
    if (Deck *d = deckOf(engine, deck)) atomicAdd(d->nudgeAcc, seconds);
}

void pulse_deck_set_tempo(PulseEngine *engine, int32_t deck, double rate) {
    if (Deck *d = deckOf(engine, deck)) {
        d->tempo = std::clamp(rate, kMinRate, kMaxRate);
        d->tempoGen.fetch_add(1); // a hand on the tempo ends a glide
    }
}

void pulse_deck_set_bend(PulseEngine *engine, int32_t deck, double delta) {
    if (Deck *d = deckOf(engine, deck)) d->bend = std::clamp(delta, -0.5, 0.5);
}

void pulse_deck_set_keylock(PulseEngine *engine, int32_t deck, int32_t on) {
    if (Deck *d = deckOf(engine, deck)) d->keylock = on != 0;
}

void pulse_deck_set_sync(PulseEngine *engine, int32_t deck, int32_t on) {
    Deck *d = deckOf(engine, deck);
    if (!d) return;
    if (on) {
        engine->decks[1 - deck].syncOn = false; // the other deck is the master
        d->syncGen.fetch_add(1);
        d->tempoGen.fetch_add(1);
    }
    d->syncOn = on != 0;
}

void pulse_deck_set_loop(PulseEngine *engine, int32_t deck, int32_t on, double start, double end) {
    if (Deck *d = deckOf(engine, deck)) d->loopParams.write(LoopParams{on != 0 && end > start, start, end});
}

void pulse_deck_set_stem_gains(PulseEngine *engine, int32_t deck, const float gains[4]) {
    if (Deck *d = deckOf(engine, deck))
        for (int s = 0; s < 4; ++s) d->stemTarget[s] = std::max(0.0f, gains[s]);
}

void pulse_deck_set_eq(PulseEngine *engine, int32_t deck, float low, float mid, float high) {
    if (Deck *d = deckOf(engine, deck)) {
        d->eqLow = clampf(low, -1, 1);
        d->eqMid = clampf(mid, -1, 1);
        d->eqHigh = clampf(high, -1, 1);
    }
}

void pulse_deck_set_filter(PulseEngine *engine, int32_t deck, float value) {
    if (Deck *d = deckOf(engine, deck)) d->filter = clampf(value, -1, 1);
}

void pulse_deck_set_trim(PulseEngine *engine, int32_t deck, float gain) {
    if (Deck *d = deckOf(engine, deck)) d->trim = std::max(0.0f, gain);
}

void pulse_deck_set_fader(PulseEngine *engine, int32_t deck, float value) {
    if (Deck *d = deckOf(engine, deck)) d->fader = clampf(value, 0, 1);
}

void pulse_deck_set_pfl(PulseEngine *engine, int32_t deck, int32_t on) {
    if (Deck *d = deckOf(engine, deck)) d->pfl = on != 0;
}

void pulse_engine_set_crossfader(PulseEngine *engine, float position) {
    engine->crossfader = clampf(position, -1, 1);
    engine->xfTouched = true;
    engine->fadeSeconds = 0.0;
    engine->fadeGen.fetch_add(1, std::memory_order_release);
}

void pulse_engine_set_crossfader_curve(PulseEngine *engine, int32_t curve) { engine->curve = curve; }

void pulse_engine_auto_fade(PulseEngine *engine, float target, double seconds) {
    engine->fadeTarget = clampf(target, -1, 1);
    engine->fadeSeconds = std::max(0.01, seconds);
    engine->fadeGen.fetch_add(1, std::memory_order_release);
}

void pulse_engine_set_master(PulseEngine *engine, float value) { engine->master = clampf(value, 0, 1); }

void pulse_engine_set_headphones(PulseEngine *engine, float mix, float volume) {
    engine->hpMix = clampf(mix, 0, 1);
    engine->hpVolume = clampf(volume, 0, 1);
}

void pulse_engine_set_cue_to_master(PulseEngine *engine, float amount) { engine->cueToMaster = clampf(amount, 0, 1); }

void pulse_engine_preview_load(PulseEngine *engine, const float *left, const float *right, int64_t frames) {
    auto *c = new PulseEngine::PreviewClip();
    c->frames = std::max<int64_t>(0, frames);
    c->lr.resize(size_t(2 * c->frames));
    for (int64_t i = 0; i < c->frames; ++i) {
        c->lr[size_t(2 * i)] = left ? left[i] : 0;
        c->lr[size_t(2 * i + 1)] = right ? right[i] : (left ? left[i] : 0);
    }
    c->gen = engine->previewGens.fetch_add(1) + 1;
    engine->previewOn = false;
    engine->retire(engine->previewClip.exchange(c));
}

void pulse_engine_preview_play(PulseEngine *engine, int32_t on) { engine->previewOn = on != 0; }

void pulse_engine_record_start(PulseEngine *engine, int64_t capacityFrames) {
    auto *r = new PulseEngine::RecordRing();
    r->cap = std::max<int64_t>(4096, capacityFrames);
    r->lr.assign(size_t(2 * r->cap), 0);
    engine->retire(engine->recordRing.exchange(r));
}

int64_t pulse_engine_record_read(PulseEngine *engine, float *left, float *right, int64_t maxFrames) {
    PulseEngine::RecordRing *r = engine->recordRing.load(std::memory_order_acquire);
    if (!r) return 0;
    const int64_t w = r->written.load(std::memory_order_acquire), rd = r->read.load(std::memory_order_relaxed);
    const int64_t n = std::min(maxFrames, w - rd);
    for (int64_t i = 0; i < n; ++i) {
        const int64_t k = (rd + i) % r->cap;
        left[i] = r->lr[size_t(2 * k)];
        right[i] = r->lr[size_t(2 * k + 1)];
    }
    r->read.store(rd + n, std::memory_order_release);
    return n;
}

uint32_t pulse_engine_record_dropped(const PulseEngine *engine) {
    PulseEngine::RecordRing *r = engine->recordRing.load(std::memory_order_acquire);
    return r ? r->dropped.load(std::memory_order_relaxed) : 0;
}

void pulse_engine_record_stop(PulseEngine *engine) { engine->retire(engine->recordRing.exchange(nullptr)); }

void pulse_engine_test_tone(PulseEngine *engine, int32_t output, double seconds) {
    engine->tone.framesLeft = 0;
    engine->tone.output = output;
    engine->tone.framesLeft = int64_t(std::max(0.0, seconds) * engine->sampleRate);
}

void pulse_engine_cue_bridge(PulseEngine *engine, int32_t enable, double cueDeviceRate, int32_t targetFrames) {
    CueBridge *next = nullptr;
    if (enable) {
        next = new CueBridge();
        next->engineRate = engine->sampleRate;
        next->cueRate = std::max(1.0, cueDeviceRate);
        next->step = engine->sampleRate / next->cueRate;
        next->target = std::clamp(double(targetFrames), 256.0, double(CueBridge::kCap) / 4);
    }
    if (CueBridge *old = engine->bridge.exchange(next)) engine->oldBridges.push_back(old);
}

void pulse_engine_render_cue(PulseEngine *engine, float *left, float *right, int32_t frames) {
    CueBridge *br = engine->bridge.load(std::memory_order_acquire);
    if (!br) {
        std::memset(left, 0, sizeof(float) * frames);
        std::memset(right, 0, sizeof(float) * frames);
        return;
    }
    br->read(left, right, frames);
}

void pulse_cue_status(const PulseEngine *engine, PulseCueStatus *out) {
    if (!engine || !out) return;
    const CueBridge *br = engine->bridge.load(std::memory_order_acquire);
    *out = br ? br->status.read() : PulseCueStatus{};
}

void pulse_transition_automation(const PulseTransition *transition, double bars, PulseMixPoint *out) {
    if (transition && out) txAutomation(*transition, bars, *out);
}

void pulse_engine_transition_start(PulseEngine *engine, const PulseTransition *transition) {
    if (!engine || !transition) return;
    engine->txParams.write(*transition);
    engine->txGen.fetch_add(1, std::memory_order_release);
}

void pulse_engine_transition_cancel(PulseEngine *engine) {
    if (engine) engine->txCancelGen.fetch_add(1, std::memory_order_release);
}

void pulse_transition_status(const PulseEngine *engine, PulseTransitionStatus *out) {
    if (engine && out) *out = engine->txStatus.read();
}

void pulse_deck_status(const PulseEngine *engine, int32_t deck, PulseDeckStatus *out) {
    if (!engine || !out || (deck != 0 && deck != 1)) return;
    *out = engine->decks[deck].status.read();
    const_cast<PulseEngine *>(engine)->collect();
}

void pulse_master_status(const PulseEngine *engine, PulseMasterStatus *out) {
    if (!engine || !out) return;
    *out = engine->status.read();
}

void pulse_engine_render(PulseEngine *engine, float *masterLeft, float *masterRight, float *cueLeft, float *cueRight,
                         int32_t frames, uint64_t hostTime) {
    engine->render(masterLeft, masterRight, cueLeft, cueRight, frames, hostTime);
}

} // extern "C"
