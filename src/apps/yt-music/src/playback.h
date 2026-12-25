#pragma once

// Playback coordinator: the single authoritative playback state machine,
// owned by the service on the main Qt thread. It drives the FFmpeg
// decoder worker and the PipeWire output, owns the playback clock and
// the queue, and fences every asynchronous completion by generation.
// User intent (wantPlay) is kept distinct from engine state.

#include "decoder.h"
#include "mixer.h"
#include "domain.h"
#include "pipewireout.h"
#include "queue.h"

#include <QElapsedTimer>
#include <QJsonObject>
#include <QTimer>
#include <QObject>

#include <atomic>
#include <functional>
#include <optional>

namespace vb::ytmusic {

enum class PlayState {
    Idle,
    Resolving,
    Buffering,
    Playing,
    Paused,
    Seeking,
    Ended,
    Error,
};

struct PlaybackOrigin {
    QString kind;
    QString id;
};

inline QString stateName(PlayState s)
{
    switch (s) {
    case PlayState::Idle: return QStringLiteral("idle");
    case PlayState::Resolving: return QStringLiteral("resolving");
    case PlayState::Buffering: return QStringLiteral("buffering");
    case PlayState::Playing: return QStringLiteral("playing");
    case PlayState::Paused: return QStringLiteral("paused");
    case PlayState::Seeking: return QStringLiteral("seeking");
    case PlayState::Ended: return QStringLiteral("ended");
    case PlayState::Error: return QStringLiteral("error");
    }
    return QStringLiteral("idle");
}

// Media position anchored by a decoder timestamp and advanced by real
// PCM handed to the output. Device latency and inserted silence are
// outside the media timeline.
struct PlaybackClock {
    double anchorSec = 0;
    qint64 anchorConsumed = 0;
    double durationSec = 0;
    void reset()
    {
        anchorSec = 0;
        anchorConsumed = 0;
        durationSec = 0;
    }
    void anchor(double sec, qint64 consumedAt)
    {
        anchorSec = sec;
        anchorConsumed = consumedAt;
    }
    double positionSec(qint64 consumed) const
    {
        double p = anchorSec + double(consumed - anchorConsumed) / kOutSampleRate;
        if (p < 0)
            p = 0;
        if (durationSec > 0 && p > durationSec)
            p = durationSec;
        return p;
    }
};

class PlaybackCoordinator : public QObject {
    Q_OBJECT
public:
    // Resolves a track to an authorized source (async). The service
    // backs this with the provider adapter; fixture mode resolves to
    // local files under the fixture media directory. `signedRetry` is the
    // explicit signed retry; `signedAuto` allows the setting-backed
    // automatic signed fallback for foreground playback. Preparation
    // passes both false so it stays anonymous.
    using Resolver = std::function<std::function<void()>(
        const Track &, quint64 generation, bool contentConfirmed, bool signedRetry,
        bool signedAuto, std::function<void(std::optional<SourceDesc>, ProviderError)> done)>;

    PlaybackCoordinator(Resolver resolver, QObject *parent = nullptr);
    ~PlaybackCoordinator() override;

    void startAudio(const QString &mode); // "pipewire" | "null" | "null-fast"
    // Store the mode for ensureAudio() (the play paths' fallback
    // start); the service normally starts audio eagerly at startup
    // so the stream node — and its volume mirror — exist before
    // the first play.
    void setAudioMode(const QString &mode);
    void stopAudio();

    PlayState state() const { return _state; }
    bool wantPlay() const { return _wantPlay; }
    const Queue &queue() const { return _queue; }
    Queue &queue() { return _queue; }
    const Track *currentTrack() const;
    quint64 currentEntryId() const { return _directSource ? 0 : _queue.currentEntryId(); }
    quint64 generation() const { return _generation; }
    double positionSec() const;
    double durationSec() const { return _clock.durationSec; }
    bool seekable() const { return _seekable; }
    QString errorCode() const { return _errorCode; }
    QString errorMessage() const { return _errorMessage; }
    QString errorScope() const { return _errorScope; }
    // Last decoder failure as evidence for diagnostics: stage code,
    // classification, exact HTTP status, FFmpeg's text (never a URL),
    // position and source codec. Empty until a failure happens.
    QJsonObject lastMediaFailure() const { return _lastMediaFailure; }
    bool errorRetryable() const { return _errorRetryable; }
    int workerCount() const;
    qint64 underruns() const { return _out ? _out->underruns() : 0; }
    QString audioBackend() const { return _out ? _out->backendName() : QString(); }
    QString outputState() const { return _out ? _out->outputState() : QStringLiteral("unavailable"); }
    // Mirror of the live PipeWire stream node (0..1 UI cubic scale).
    double volume() const { return _out ? _out->volume() : 1.0; }
    bool muted() const { return _out && _out->muted(); }
    QJsonObject outputDiagnostics() const { return _out ? _out->diagnostics() : QJsonObject{}; }
    qsizetype bufferedFrames() const { return _mixer.ring(_slot)->availableFrames(); }
    // Playable audio ahead of the output: decoded PCM plus the encoded
    // read-ahead converted at the stream's bitrate.
    double bufferedMs() const
    {
        const Decoder &d = _slot == 0 ? _decoderA : _decoderB;
        return double(bufferedFrames()) * 1000.0 / kOutSampleRate
            + double(d.compressedAheadMs());
    }

    QJsonObject snapshot() const;

    // Transport / queue actions (all funnel here; MPRIS and IPC alike).
    void playEntry(quint64 entryId);
    quint64 playTracks(const QList<Track> &tracks, int startIndex, PlaybackOrigin origin = {});
    quint64 appendTrack(const Track &track);
    quint64 continueQueue(const QList<Track> &tracks);
    // Endless radio preload: appends continuation tracks (provider order,
    // also in shuffle) without changing the current entry, and returns
    // their entry ids.
    QList<quint64> appendContinuationTracks(const QList<Track> &tracks);
    quint64 playNextTrack(const Track &track);
    bool removeEntry(quint64 entryId);
    bool moveEntry(quint64 entryId, int toIndex);
    void clearQueue();
    void play();
    void pause();
    void togglePlay();
    // Retries the current queue entry after an error:
    // succeeds only in Error state with a current queue entry. Sets a
    // one-shot content-confirmation flag consumed by the next
    // loadCurrent (renewal and preparation always resolve without it)
    // and loads the entry with wantPlay set.
    bool retryCurrent(bool contentConfirmed);
    // Same one-shot retry, carrying the explicit signed-playback intent
    // for an age-restricted track (the manual fallback when automatic
    // signed playback did not run). Nothing else requests it.
    bool retryCurrentSigned();
    void stop();
    void next();
    void previous();
    bool seek(double positionSec);
    bool setVolume(double level);
    bool setMuted(bool muted);
    // Track cache hand-off: this entry is now complete on disk. For the
    // current entry, the next seek (and any recovery, via the resolver)
    // plays from the local file instead of the network; for the prepared
    // next entry, the prepared descriptor is replaced by the local file.
    void offerLocalSource(quint64 entryId, const SourceDesc &local);
    // Drops a prepared next-track descriptor that came from the network
    // (after an anonymous-session reset its URL belongs to the old session).
    void dropRemotePreparation();
    void sourcePolicyChanged();
    void setShuffle(bool on);
    void setRepeat(RepeatMode m);
    // Direct source playback (fixture/test seam; bypasses the queue
    // entry machinery but not the state machine).
    void playSource(const SourceDesc &src, const Track &track);

    // Restores the persisted queue paused; `resumeSec` is where the
    // current entry continues when it is next played (0 = from start).
    void restoreQueue(Queue restored, double resumeSec = 0);
    // Next-track preparation (ARCHITECTURE.md "Next-track preparation").
    // Enabled by the service from provider capabilities; disabling
    // cancels any in-flight preparation immediately.
    void setPreparationEnabled(bool on);
    // Crossfade length (ARCHITECTURE.md "Crossfade"): 0 disables it and
    // keeps the gapful end-of-track path exactly as before. Takes effect
    // from the next transition; turning it off resolves a fade in flight.
    void setCrossfade(double seconds);
    double crossfadeSec() const { return _crossfadeMs / 1000.0; }
    // Secret-free counters: {crossfades, aborted, active}.
    QJsonObject crossfadeDiagnostics() const;

signals:
    void queueExhausted();
    void stateChanged(); // snapshot-worthy transition (coalesced by owner)
    void queuePersistRequested(); // persist queue+settings (bounded, async in store)
    void seekCompleted(double positionSec);

private:
    void loadCurrent(bool autoplay);
    void retireSegment();
    void openSource(SourceDesc source, const QString &title);
    void updateTransport();
    void checkDrain();
    void setState(PlayState s);
    // scope/retryable follow ProviderError semantics; engine-side
    // failures (decoder, output) are "media" and not retryable as-is.
    void fail(const QString &code, const QString &message,
              const QString &scope = QStringLiteral("media"), bool retryable = false);
    // Source recovery (ARCHITECTURE.md "Source recovery"). Remote sources
    // fail mid-play for three different reasons that need opposite
    // responses, so the decision uses evidence rather than the symptom:
    // expired the descriptor's own monotonic deadline has passed
    // (provider-declared lifetime). Only this counts: a
    // 403 alone is NOT proof of expiry, because YouTube also
    // answers 403 for refusals we must respect.
    // -> renewSource: re-resolve the same entry once.
    // denied explicit 4xx on an unexpired descriptor
    // -> terminal `source-access-denied`, EXCEPT one open retry:
    // a denial before
    // the first decoded byte (position 0, no recovery yet
    // for this segment) re-resolves exactly once after a
    // short delay, same profile, counted in
    // diagnostics.media.openRetries. Mid-stream denials
    // and second refusals stay final.
    // transport connection loss / premature end / 5xx / 429 on an
    // unexpired descriptor -> reopenCurrentSource: same
    // URL once, at the current position.
    // Bounds: one recovery per episode (the budget refills after a
    // successful anchor) and kMaxSegmentRecoveries per track load, so a
    // server that keeps cutting cannot cause a reconnect storm. Every
    // path keeps the generation, entry, intent (paused stays paused) and
    // position, so a late completion can never resurrect a replaced track.
    void recoverFromFailure(const DecoderEvent &ev);
    void maybePrepare();
    void schedulePreparation();
    void cancelPreparation();
    bool preparedUsable(const SourceDesc &source) const;
    void renewSource();
    void reopenCurrentSource();
    bool sourceExpired() const;
    void onDecoderEvent(const DecoderEvent &ev); // any thread -> reposted
    void handleEnded(); // decoder EOF: drain-pending aware
    void finishEnded(); // audible end reached: advance/repeat/stop
    void clearDrainPending();
    // Pause/resume transport fades (hardcoded length; see
    // kTransportFadeFrames in playback.cpp): pause arms a mixer gain
    // fade-out and defers the decoder pause + output stop to
    // onPauseFadeDone; play reverses the envelope from its current
    // gain. Seeks and segment retirement cancel silently (full gain).
    void onPauseFadeDone();
    void cancelPauseFade();
    // Manual track switches and Previous restarts fade out first, then
    // run `proceed` and fade in at the next anchor. Rapid switches share
    // the first fade deadline. With no audible output, proceed immediately.
    enum class ManualSwitch { None, TrackChange, Restart };
    void beginManualSwitch(std::function<void(bool)> proceed,
                           ManualSwitch kind = ManualSwitch::TrackChange);
    void cancelManualSwitch();
    void onSwitchFadeDone();
    void restartCurrent();
    void postSeek(double sec);

    // --- Crossfade (ARCHITECTURE.md "Crossfade") --------------------------
    // Two decoder slots alternate. The current track plays from _slot; the
    // next one is opened on the other slot a few seconds before the fade
    // (from the prepared descriptor, no second resolution) and the mixer is
    // armed with a frame-exact plan on the output timeline. At the planned
    // start the incoming track becomes current (promote: queue advance, its
    // own generation, clock anchored at the fade's first frame) and the
    // outgoing one becomes the tail, stopped once the mixer releases it.
    // Every transport action resolves a fade first (resolveCrossfade), so
    // a stale tail or an orphaned incoming track can never outlive it.
    Decoder &decoder(int slot) { return slot == 0 ? _decoderA : _decoderB; }
    Decoder &dec() { return decoder(_slot); }
    void scheduleCrossfade();
    void beginIncoming();
    void armCrossfade();
    void promoteIncoming();
    void releaseTail();
    void abortIncoming();
    void resolveCrossfade();
    void pollCrossfade();
    void noteCurrentEndedDuringFade();
    qint64 fadeLengthFrames(double outgoingSec, double incomingSec) const;
    struct Incoming {
        quint64 entryId = 0;
        quint64 generation = 0;
        int slot = 1;
        SourceDesc source;
        QString title;
        double durationSec = 0;
        bool seekable = false;
        bool anchored = false;
        bool ended = false;
        double startSec = 0;
    };
    std::optional<Incoming> _incoming;
    int _crossfadeMs = 0;
    int _slot = 0; // slot of the current track's decoder and ring
    quint64 _tailGeneration = 0; // the outgoing track after promotion
    bool _tailActive = false;
    bool _currentEnded = false; // current decoder reached EOF while a fade is planned
    quint64 _fadesSeen = 0; // mixer completedFades already handled
    quint64 _crossfades = 0;
    quint64 _crossfadeAborts = 0;
    QTimer _xfadeTimer; // opens the incoming track shortly before the fade
    QTimer _xfadePoll; // while planned/active: promote at start, release at end

    Resolver _resolver;
    std::function<void()> _cancelResolution;
    enum class RetryKind { None, ContentConfirmed, Signed };
    // One-shot retry kind for the next loadCurrent retry only.
    // Consumed (and cleared) at the top of loadCurrent; retireSegment
    // clears it for every other load, so it can never leak into a
    // later different track.
    RetryKind _pendingRetry = RetryKind::None;
    // Signed retry intent survives recovery re-resolutions of the same
    // entry only; retireSegment clears it on every track change.
    RetryKind _currentRetryKind = RetryKind::None;
    Queue _queue;
    struct {
        PlaybackOrigin origin;
        quint64 firstEntry = 0;
        quint64 lastEntry = 0;
    } _queuePlayback;
    // Resume point restored from the last session: applies once, to the
    // first open of this entry, then is cleared.
    std::optional<SourceDesc> _localUpgrade; // for _localUpgradeEntry, see offerLocalSource
    quint64 _localUpgradeEntry = 0;
    quint64 _resumeEntryId = 0;
    double _resumeSec = 0;
    PlayState _state = PlayState::Idle;
    bool _wantPlay = false;
    bool _ready = false;
    quint64 _generation = 0;
    bool _seekable = false;
    QString _errorCode;
    QString _errorMessage;
    // The descriptor feeding the decoder (recovery reopens or renews it)
    // and the per-episode recovery budget (refilled on Anchor, cleared
    // when the segment retires).
    SourceDesc _currentSource;
    bool _hasCurrentSource = false;
    int _recoveryBudget = 0;
    // Hard cap across one segment (a track load). The per-episode
    // budget resets on every Anchor, and a recovery itself produces an
    // Anchor, so without this cap a server that keeps cutting the
    // stream would cause unbounded reconnects.
    int _segmentRecoveries = 0;
    // one-shot open retry: armed by an AccessDenied failure at
    // position 0 before any segment recovery; the timer is stopped
    // and the flag cleared when the segment retires. _openRetries is
    // the cumulative diagnostics counter (never reset).
    QTimer _openRetryTimer;
    quint64 _openRetryGeneration = 0;
    bool _openRetried = false;
    qint64 _openRetries = 0;
    QJsonObject _lastMediaFailure;
    // The prepared next-track descriptor (at most one). Keyed by queue
    // entry id: entry ids are unique and never re-pointed at another
    // track, so a matching id at advance time means the same track.
    struct PreparedSource {
        quint64 entryId = 0;
        quint64 queueRevision = 0;
        SourceDesc source;
    };
    std::optional<PreparedSource> _prepared;
    std::function<void()> _prepCancel;
    quint64 _prepSerial = 0;
    quint64 _prepEntryId = 0;
    quint64 _prepRevision = 0;
    bool _preparationEnabled = false;
    QTimer _prepTimer;
    QString _errorScope;
    bool _errorRetryable = false;
    PlaybackClock _clock;

    // Generations come from one counter so the incoming track's can never
    // collide with the current one's.
    quint64 _genCounter = 0;
    PcmRing _ringA{kPcmCapacityFrames};
    PcmRing _ringB{kPcmCapacityFrames};
    std::atomic<qint64> _consumed{0};
    PcmMixer _mixer{&_ringA, &_ringB, &_consumed};
    Decoder _decoderA;
    Decoder _decoderB;
    // Ensure the output and decoders exist once playback is requested.
    void ensureAudio();
    QString _audioMode;
    PipeWireOut *_out = nullptr;
    bool _backendIsPipeWire = true;
    bool _drainPending = false;
    bool _drainRequested = false;
    QElapsedTimer _drainDeadline;
    // Direct-source (playUrl) track kept for snapshot/MPRIS/tray
    // display: playSource bypasses the queue, and losing the title
    // there made MPRIS metadata empty for local playback.
    Track _directTrack;
    std::optional<SourceDesc> _directSource;
    QTimer _drainTimer;
    QTimer _bufferPoll; // while paused: republishes bufferedMs while the buffers fill
    double _lastPolledBufferedMs = -1;
    QTimer _pauseFadeTimer; // deferred decoder-pause/output-stop after a fade-out
    QTimer _trimTimer; // returns freed heap to the kernel once playback settles
    bool _pauseFadePending = false; // fade-out armed, finalization outstanding
    QTimer _switchFadeTimer; // deferred track change or restart after the fade-out
    ManualSwitch _manualSwitch = ManualSwitch::None;
    bool _switchFadeInPending = false; // fade the next anchored segment in from silence
    std::function<void(bool)> _pendingSwitch; // latest manual switch to run at fade end
};

} // namespace vb::ytmusic
