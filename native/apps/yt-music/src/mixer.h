#pragma once

// Crossfade mixer between the two PCM rings and the output (ARCHITECTURE.md
// "Crossfade").
//
// Two decoder slots each own one PcmRing. Normally the output reads only the
// primary slot's ring, exactly as before. A crossfade is armed from the
// control thread as a frame-exact plan on the OUTPUT timeline (the same
// consumed-frame counter the playback clock uses):
//
//   consumed < start                  primary ring only (the outgoing track)
//   start <= consumed < start+length  outgoing * cos(t*pi/2) + incoming * sin(t*pi/2)
//   consumed >= start+length          incoming ring only; the mixer itself
//                                     makes it primary and disarms
//
// Equal-power curves keep perceived loudness steady through the overlap.
// Nothing here waits, allocates or locks: read() runs on the PipeWire
// realtime thread. Control and realtime sides meet only through atomics:
//   - arm() publishes length, then start (release), then the armed state;
//   - the realtime side finishes a fade with a compare-exchange on the
//     state, so a concurrent cut() and the natural finish cannot both flip
//     the primary slot;
//   - a callback already in progress keeps its local copy of the plan; the
//     next callback observes any change.
// If the outgoing track runs dry before the planned start (its container
// duration was optimistic) and its decoder has finished, the fade starts
// right there instead of stalling the output.
//
// A second, independent envelope handles transport fades (pause /
// resume): a gain ramp on the same consumed-frame timeline, applied
// after the crossfade mix, so the two compose. The coordinator arms a
// fade-out on pause and a fade-in from the current gain on resume
// (reversing cleanly when the user changes their mind mid-fade); the
// curve is a smoothstep, so reversing at any point starts at zero
// slope. The envelope is purely positional — past its end the gain
// rests at the target value until cancelled or re-armed.

#include "domain.h"
#include "ring.h"

#include <QtGlobal>

#include <atomic>
#include <cmath>
#include <cstring>
#include <vector>

namespace vb::ytmusic {

class PcmMixer {
public:
    PcmMixer(PcmRing *slot0, PcmRing *slot1, std::atomic<qint64> *consumedFrames,
             qsizetype maxChunkFrames = 8192)
        : _rings{slot0, slot1}
        , _consumed(consumedFrames)
        , _scratch(size_t(maxChunkFrames) * kOutChannels)
        , _chunk(maxChunkFrames)
    {
    }
    PcmMixer(const PcmMixer &) = delete;
    PcmMixer &operator=(const PcmMixer &) = delete;

    PcmRing *ring(int slot) const { return _rings[slot & 1]; }
    int primary() const { return _primary.load(std::memory_order_acquire); }
    // Frames the output can read without mixing: the primary ring's backlog.
    qsizetype availableFrames() const { return _rings[primary()]->availableFrames(); }
    bool armed() const { return _state.load(std::memory_order_acquire) == kArmed; }
    qint64 fadeStart() const { return _start.load(std::memory_order_acquire); }
    qint64 fadeLength() const { return _length.load(std::memory_order_acquire); }
    // Completed (not cut) fades, for the coordinator to notice a release.
    quint64 completedFades() const { return _completed.load(std::memory_order_acquire); }

    // --- control thread ---------------------------------------------------

    // Only while not armed: which slot the output reads.
    void setPrimary(int slot)
    {
        if (!armed())
            _primary.store(slot & 1, std::memory_order_release);
    }

    // Fade from the primary slot into the other one, starting at output
    // frame `startFrame`, over `lengthFrames` (> 0).
    void arm(qint64 startFrame, qint64 lengthFrames)
    {
        _fromEnded.store(false, std::memory_order_relaxed);
        _length.store(qMax<qint64>(1, lengthFrames), std::memory_order_relaxed);
        _start.store(startFrame, std::memory_order_release);
        _state.store(kArmed, std::memory_order_release);
    }

    // Moves a planned start earlier (never later), e.g. once the outgoing
    // track's true end is known. No effect when not armed.
    void advanceStart(qint64 startFrame, qint64 lengthFrames)
    {
        if (!armed())
            return;
        if (startFrame < _start.load(std::memory_order_acquire)) {
            _length.store(qMax<qint64>(1, lengthFrames), std::memory_order_relaxed);
            _start.store(startFrame, std::memory_order_release);
        }
    }

    // The outgoing slot's decoder reached end of input: once its ring is
    // empty, an unreached start begins immediately (no stall).
    void noteOutgoingEnded() { _fromEnded.store(true, std::memory_order_release); }

    // Ends an armed fade now. The caller decides which side survives: the
    // incoming slot once it is the current track (after promotion), the
    // outgoing one otherwise. A fade the realtime side already completed
    // is not undone here; the caller re-asserts its slot with setPrimary.
    void cut(bool keepIncoming)
    {
        int expected = kArmed;
        if (_state.compare_exchange_strong(expected, kIdle, std::memory_order_acq_rel) && keepIncoming)
            _primary.store(1 - _primary.load(std::memory_order_relaxed), std::memory_order_release);
    }

    // Transport fade (pause/resume): ramp the output gain from `from`
    // to `to` over `lengthFrames` starting at output frame `startFrame`
    // (smoothstep curve). Re-arming replaces the current envelope; the
    // caller passes transportFadeGainAt(now) as `from` to reverse
    // mid-fade without a click.
    void armTransportFade(qint64 startFrame, float from, float to, qint64 lengthFrames)
    {
        _tLength.store(qMax<qint64>(1, lengthFrames), std::memory_order_relaxed);
        _tFrom.store(from, std::memory_order_relaxed);
        _tTo.store(to, std::memory_order_relaxed);
        _tStart.store(startFrame, std::memory_order_release);
        _tState.store(kTActive, std::memory_order_release);
    }

    // Gain back to unity with no envelope (track changes, seeks).
    void cancelTransportFade()
    {
        _tFrom.store(1.0f, std::memory_order_relaxed);
        _tTo.store(1.0f, std::memory_order_relaxed);
        _tState.store(kTIdle, std::memory_order_release);
    }

    bool transportFadeActive() const { return _tState.load(std::memory_order_acquire) == kTActive; }

    // Envelope gain at an output-frame position (control thread; the
    // resting gain when no envelope is active).
    float transportFadeGainAt(qint64 consumed) const
    {
        if (_tState.load(std::memory_order_acquire) != kTActive)
            return _tTo.load(std::memory_order_relaxed);
        const float from = _tFrom.load(std::memory_order_relaxed);
        const float to = _tTo.load(std::memory_order_relaxed);
        const qint64 start = _tStart.load(std::memory_order_acquire);
        const qint64 length = qMax<qint64>(1, _tLength.load(std::memory_order_relaxed));
        if (consumed <= start)
            return from;
        if (consumed >= start + length)
            return to;
        const double t = double(consumed - start) / double(length);
        return float(from + (to - from) * (t * t * (3.0 - 2.0 * t)));
    }

    // --- realtime consumer ------------------------------------------------

    qsizetype read(float *out, qsizetype frames)
    {
        const qint64 base = _consumed->load(std::memory_order_acquire);
        const qsizetype done = readMixed(out, frames);
        if (done == 0 || _tState.load(std::memory_order_acquire) != kTActive)
            return done;
        const qint64 start = _tStart.load(std::memory_order_acquire);
        const qint64 length = qMax<qint64>(1, _tLength.load(std::memory_order_relaxed));
        const float from = _tFrom.load(std::memory_order_relaxed);
        const float to = _tTo.load(std::memory_order_relaxed);
        if (from == 1.0f && to == 1.0f)
            return done;
        for (qsizetype i = 0; i < done; ++i) {
            const qint64 pos = base + qsizetype(i);
            float gain = to;
            if (pos < start) {
                gain = from;
            } else if (pos < start + length) {
                const double t = double(pos - start) / double(length);
                gain = float(from + (to - from) * (t * t * (3.0 - 2.0 * t)));
            }
            if (gain != 1.0f) {
                float *sample = out + size_t(i) * kOutChannels;
                for (int ch = 0; ch < kOutChannels; ++ch)
                    sample[ch] *= gain;
            }
        }
        return done;
    }

private:
    qsizetype readMixed(float *out, qsizetype frames)
    {
        if (_state.load(std::memory_order_acquire) != kArmed)
            return _rings[_primary.load(std::memory_order_acquire)]->read(out, frames);
        const int from = _primary.load(std::memory_order_acquire);
        const int to = 1 - from;
        qint64 start = _start.load(std::memory_order_acquire);
        const qint64 length = _length.load(std::memory_order_acquire);
        const qint64 base = _consumed->load(std::memory_order_acquire);
        qsizetype done = 0;
        while (done < frames) {
            const qint64 pos = base + done;
            float *dest = out + done * kOutChannels;
            if (pos < start) {
                // Before the fade: the outgoing track alone.
                const qsizetype want = qsizetype(qMin<qint64>(frames - done, start - pos));
                const qsizetype got = _rings[from]->read(dest, want);
                done += got;
                if (got < want) {
                    if (!_fromEnded.load(std::memory_order_acquire))
                        break; // a real underrun of the outgoing track
                    start = base + done; // ran dry early: fade from here
                    _start.store(start, std::memory_order_release);
                }
                continue;
            }
            if (pos < start + length) {
                const qsizetype want = qsizetype(qMin<qint64>(qMin<qint64>(frames - done, start + length - pos), _chunk));
                const qsizetype gotIn = _rings[to]->read(_scratch.data(), want);
                if (gotIn <= 0)
                    break; // incoming underrun: report it, retry next cycle
                const qsizetype gotOut = _rings[from]->read(dest, gotIn);
                if (gotOut < gotIn)
                    std::memset(dest + gotOut * kOutChannels, 0, size_t(gotIn - gotOut) * kOutChannels * sizeof(float));
                for (qsizetype i = 0; i < gotIn; ++i) {
                    const double t = double(pos + i - start) / double(length);
                    const float gOut = float(std::cos(t * M_PI_2));
                    const float gIn = float(std::sin(t * M_PI_2));
                    for (int ch = 0; ch < kOutChannels; ++ch) {
                        const size_t k = size_t(i) * kOutChannels + size_t(ch);
                        dest[k] = dest[k] * gOut + _scratch[k] * gIn;
                    }
                }
                done += gotIn;
                if (gotIn < want)
                    break;
                continue;
            }
            // Fade complete: the incoming slot is the only source from now on.
            int expected = kArmed;
            if (_state.compare_exchange_strong(expected, kIdle, std::memory_order_acq_rel)) {
                _primary.store(to, std::memory_order_release);
                _completed.fetch_add(1, std::memory_order_acq_rel);
            }
            done += _rings[_primary.load(std::memory_order_acquire)]->read(dest, frames - done);
            break;
        }
        return done;
    }

private:
    static constexpr int kIdle = 0;
    static constexpr int kArmed = 1;
    static constexpr int kTIdle = 0;
    static constexpr int kTActive = 1;

    PcmRing *_rings[2];
    std::atomic<qint64> *_consumed;
    std::vector<float> _scratch; // realtime-only, preallocated
    qsizetype _chunk;
    std::atomic<int> _primary{0};
    std::atomic<int> _state{kIdle};
    std::atomic<qint64> _start{0};
    std::atomic<qint64> _length{1};
    std::atomic<bool> _fromEnded{false};
    std::atomic<quint64> _completed{0};
    // Transport-fade envelope (pause/resume), on the consumed timeline.
    std::atomic<int> _tState{kTIdle};
    std::atomic<qint64> _tStart{0};
    std::atomic<qint64> _tLength{1};
    std::atomic<float> _tFrom{1.0f};
    std::atomic<float> _tTo{1.0f};
};

} // namespace vb::ytmusic
