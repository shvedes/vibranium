#include "playback.h"

#ifdef __GLIBC__
#include <malloc.h>
#endif

#include <QRegularExpression>

#include <QMetaObject>

#include <cmath>
#include <utility>

namespace vb::ytmusic {
namespace {
constexpr int kDrainCapMs = 2000;
// Crossfade: the incoming track is opened this long before its fade so its
// ring is full (and any network open is done) when the fade starts.
constexpr double kIncomingLeadSec = 6.0;
constexpr double kMaxCrossfadeSec = 12.0;
// Pause/resume transport fades: a short hardcoded gain ramp in the
// mixer (250 ms), so pausing and resuming do not click or thump.
constexpr qint64 kTransportFadeFrames = kOutSampleRate / 4;
constexpr int kTransportFadeMs = int(kTransportFadeFrames * 1000 / kOutSampleRate);
} // namespace

PlaybackCoordinator::PlaybackCoordinator(Resolver resolver, QObject *parent)
    : QObject(parent)
    , _resolver(std::move(resolver))
    , _decoderA(&_ringA, &_consumed)
    , _decoderB(&_ringB, &_consumed)
{
    _xfadeTimer.setSingleShot(true);
    connect(&_xfadeTimer, &QTimer::timeout, this, [this] { beginIncoming(); });
    _xfadePoll.setInterval(20);
    connect(&_xfadePoll, &QTimer::timeout, this, &PlaybackCoordinator::pollCrossfade);
    _drainTimer.setInterval(20);
    connect(&_drainTimer, &QTimer::timeout, this, &PlaybackCoordinator::checkDrain);
    _pauseFadeTimer.setSingleShot(true);
    connect(&_pauseFadeTimer, &QTimer::timeout, this, &PlaybackCoordinator::onPauseFadeDone);
    _switchFadeTimer.setSingleShot(true);
    connect(&_switchFadeTimer, &QTimer::timeout, this, &PlaybackCoordinator::onSwitchFadeDone);
    // Opening a stream (TLS handshake and CA store, probe, codec setup)
    // and tearing one down free several MiB in the middle of the heap,
    // where free cannot return it. Once the state has settled, trim
    // every arena (glibc madvises free pages inside the heap as well).
    _trimTimer.setSingleShot(true);
    _trimTimer.setInterval(4000);
    connect(&_trimTimer, &QTimer::timeout, this, [] {
#ifdef __GLIBC__
        malloc_trim(0);
#endif
    });
    _bufferPoll.setInterval(500);
    connect(&_bufferPoll, &QTimer::timeout, this, [this] {
        // Stop once a tick shows no growth: both the PCM ring and the
        // read-ahead have reached their high-water mark or the end.
        const double buffered = bufferedMs();
        if (buffered == _lastPolledBufferedMs) {
            _bufferPoll.stop();
            return;
        }
        _lastPolledBufferedMs = buffered;
        emit stateChanged();
    });
    _prepTimer.setSingleShot(true);
    connect(&_prepTimer, &QTimer::timeout, this, [this] { maybePrepare(); });
    _openRetryTimer.setSingleShot(true);
    connect(&_openRetryTimer, &QTimer::timeout, this, [this] {
        // Generation-fenced: retireSegment (stop/skip/new load) bumps
        // the generation and stops this timer, so a stale retry can
        // never resurrect a replaced track.
        if (_openRetryGeneration != _generation || !_hasCurrentSource || !currentTrack())
            return;
        renewSource();
    });
    const auto route = [this](const DecoderEvent &ev) {
        QMetaObject::invokeMethod(this, [this, ev] { onDecoderEvent(ev); },
                                  Qt::QueuedConnection);
    };
    _decoderA.onEvent = route;
    _decoderB.onEvent = route;
}

PlaybackCoordinator::~PlaybackCoordinator()
{
    stopAudio();
}

int PlaybackCoordinator::workerCount() const
{
    int count = int(_decoderA.running()) + int(_decoderB.running());
    if (_out != nullptr && _out->running())
        ++count;
    return count;
}

void PlaybackCoordinator::setAudioMode(const QString &mode)
{
    _audioMode = mode;
}

void PlaybackCoordinator::ensureAudio()
{
    if (_out == nullptr && !_audioMode.isEmpty())
        startAudio(_audioMode);
}

void PlaybackCoordinator::startAudio(const QString &mode)
{
    if (_out)
        return;
    _audioMode = mode;
    _backendIsPipeWire = mode != QLatin1String("null")
        && mode != QLatin1String("null-fast");
    _out = new PipeWireOut(&_mixer, &_consumed);
    _out->onOutputChanged = [this] {
        QMetaObject::invokeMethod(this, [this] {
            if (_out && !_out->available()) {
                _drainRequested = false;
                _drainDeadline.invalidate();
            }
            updateTransport();
            emit stateChanged();
        }, Qt::QueuedConnection);
    };
    _out->start(mode, QStringLiteral("YouTube Music"));
    _decoderA.start();
    _decoderB.start();
}

void PlaybackCoordinator::stopAudio()
{
    retireSegment();
    _decoderA.shutdown();
    _decoderB.shutdown();
    delete _out;
    _out = nullptr;
    _audioMode.clear();
}

const Track *PlaybackCoordinator::currentTrack() const
{
    if (_directSource)
        return &_directTrack;
    const auto *entry = _queue.current();
    return entry ? &entry->track : nullptr;
}

double PlaybackCoordinator::positionSec() const
{
    return _clock.positionSec(_consumed.load(std::memory_order_relaxed));
}

QJsonObject PlaybackCoordinator::snapshot() const
{
    QJsonObject o;
    o.insert(QStringLiteral("state"), stateName(_state));
    o.insert(QStringLiteral("wantPlay"), _wantPlay);
    const Track *track = currentTrack();
    o.insert(QStringLiteral("track"), track ? track->toJson() : QJsonObject());
    o.insert(QStringLiteral("entryId"), double(currentEntryId()));
    o.insert(QStringLiteral("positionSec"), positionSec());
    o.insert(QStringLiteral("durationSec"), _clock.durationSec);
    o.insert(QStringLiteral("volume"), volume());
    o.insert(QStringLiteral("muted"), muted());
    o.insert(QStringLiteral("shuffle"), _queue.shuffle());
    o.insert(QStringLiteral("repeat"),
             _queue.repeat() == RepeatMode::All ? QStringLiteral("all")
             : _queue.repeat() == RepeatMode::One ? QStringLiteral("one")
                                                  : QStringLiteral("off"));
    o.insert(QStringLiteral("queueRevision"), double(_queue.revision()));
    o.insert(QStringLiteral("queueLength"), _queue.length());
    // Queue replacement allocates consecutive entry IDs. The range
    // survives reorder and shuffle without including appended tracks.
    const quint64 entry = _queue.currentEntryId();
    if (!_queuePlayback.origin.id.isEmpty() && entry >= _queuePlayback.firstEntry
        && entry <= _queuePlayback.lastEntry && _state != PlayState::Idle
        && _state != PlayState::Ended && _state != PlayState::Error
        && (_state != PlayState::Paused || _ready || _manualSwitch != ManualSwitch::None)) {
        o.insert(QStringLiteral("playOrigin"),
                 QJsonObject{{QStringLiteral("kind"), _queuePlayback.origin.kind},
                             {QStringLiteral("id"), _queuePlayback.origin.id}});
    }
    o.insert(QStringLiteral("generation"), double(_generation));
    o.insert(QStringLiteral("seekable"), _seekable);
    o.insert(QStringLiteral("bufferedMs"), bufferedMs());
    o.insert(QStringLiteral("crossfading"), _tailActive);
    o.insert(QStringLiteral("underruns"),
             double(_out ? _out->underruns() : 0));
    o.insert(QStringLiteral("audioBackend"),
             _out ? _out->backendName() : QStringLiteral("none"));
    o.insert(QStringLiteral("outputState"),
             _out ? _out->outputState() : QStringLiteral("unavailable"));
    if (_out && _out->outputState() == QLatin1String("unavailable")
        && _backendIsPipeWire)
        o.insert(QStringLiteral("outputUnavailable"), true);
    if (!_errorMessage.isEmpty()) {
        o.insert(QStringLiteral("error"), _errorMessage);
        o.insert(QStringLiteral("errorCode"), _errorCode);
        o.insert(QStringLiteral("errorScope"), _errorScope);
        o.insert(QStringLiteral("errorRetryable"), _errorRetryable);
    }
    return o;
}

void PlaybackCoordinator::setState(PlayState s)
{
    if (_state == s)
        return;
    _state = s;
    // While paused the decoder keeps filling to the high-water
    // mark; poll so snapshots keep publishing the rising
    // bufferedMs (the UI's buffer line must not freeze stale).
    if (s == PlayState::Playing || s == PlayState::Paused || s == PlayState::Idle
        || s == PlayState::Error)
        _trimTimer.start();
    if (s == PlayState::Paused) {
        _lastPolledBufferedMs = -1;
        _bufferPoll.start();
    }
    else
        _bufferPoll.stop();
    emit stateChanged();
}

void PlaybackCoordinator::cancelPauseFade()
{
    _pauseFadeTimer.stop();
    _pauseFadePending = false;
    _mixer.cancelTransportFade();
}

void PlaybackCoordinator::onPauseFadeDone()
{
    if (!_pauseFadePending)
        return;
    _pauseFadePending = false;
    if (_wantPlay)
        return; // play won the race (it also clears the pending flag)
    dec().post({DecoderCommand::Kind::Pause, {}, 0, false});
    if (_out)
        _out->setActive(false);
}

void PlaybackCoordinator::beginManualSwitch(std::function<void(bool)> proceed, ManualSwitch kind)
{
    _pendingSwitch = std::move(proceed); // the latest switch wins
    _switchFadeInPending = true; // the new segment fades in at its anchor
    const bool audible = _ready && _out && _out->available()
        && (_state == PlayState::Playing || _state == PlayState::Buffering)
        && _mixer.availableFrames() > 0;
    if (!audible) {
        _manualSwitch = ManualSwitch::None;
        _switchFadeTimer.stop();
        auto run = std::exchange(_pendingSwitch, {});
        if (run)
            run(_wantPlay);
        return;
    }
    if (std::exchange(_manualSwitch, kind) != ManualSwitch::None)
        return; // a burst of switches shares the first fade-out
    // A pause fade in flight is superseded by the switch fade.
    _pauseFadeTimer.stop();
    _pauseFadePending = false;
    const qint64 now = _consumed.load(std::memory_order_relaxed);
    _mixer.armTransportFade(now, _mixer.transportFadeGainAt(now), 0.0f, kTransportFadeFrames);
    _switchFadeTimer.start(kTransportFadeMs);
}

void PlaybackCoordinator::onSwitchFadeDone()
{
    if (std::exchange(_manualSwitch, ManualSwitch::None) == ManualSwitch::None)
        return;
    auto proceed = std::exchange(_pendingSwitch, {});
    // _wantPlay at fire time wins over the intent captured at switch
    // time: a pause pressed during the fade loads the new track paused.
    if (proceed)
        proceed(_wantPlay);
}

void PlaybackCoordinator::cancelManualSwitch()
{
    _switchFadeTimer.stop();
    _manualSwitch = ManualSwitch::None;
    _pendingSwitch = {};
}

void PlaybackCoordinator::retireSegment()
{
    cancelPauseFade();
    // A superseded manual switch never fires late; the fade-in flag
    // survives retirement so the segment that replaces this one (the
    // switch's own load) still fades in at its anchor.
    cancelManualSwitch();
    resolveCrossfade();
    cancelPreparation();
    _openRetryTimer.stop();
    _openRetried = false; // flag resets with the segment
    _pendingRetry = RetryKind::None; // one-shot: never leak into another track
    _currentRetryKind = RetryKind::None;
    _hasCurrentSource = false;
    _recoveryBudget = 0;
    _segmentRecoveries = 0;
    _generation = ++_genCounter;
    if (_cancelResolution) {
        auto cancel = std::exchange(_cancelResolution, {});
        cancel();
    }
    clearDrainPending();
    _ready = false;
    _seekable = false;
    if (_out)
        _out->discard();
    dec().post({DecoderCommand::Kind::Stop, {}, 0, false});
}

void PlaybackCoordinator::fail(const QString &code, const QString &message,
                               const QString &scope, bool retryable)
{
    retireSegment();
    _switchFadeInPending = false; // a failed load fades nothing in later
    _errorCode = code;
    _errorMessage = message;
    _errorScope = scope;
    _errorRetryable = retryable;
    _wantPlay = false;
    setState(PlayState::Error);
}

void PlaybackCoordinator::setPreparationEnabled(bool on)
{
    _preparationEnabled = on;
    if (!on)
        cancelPreparation();
    else
        schedulePreparation();
}

bool PlaybackCoordinator::preparedUsable(const SourceDesc &source) const
{
    if (source.expires.isForever())
        return true;
    if (source.expires.hasExpired())
        return false;
    // Drop descriptors that would expire moments after consumption.
    return source.expires.remainingTime() > 30000;
}

void PlaybackCoordinator::cancelPreparation()
{
    // The queue's next entry changed (or the segment retires): an incoming
    // track opened for a crossfade is no longer the right one.
    abortIncoming();
    ++_prepSerial;
    if (_prepCancel) {
        auto cancel = std::exchange(_prepCancel, {});
        cancel();
    }
    _prepared.reset();
    _prepEntryId = 0;
    _prepTimer.stop();
}

void PlaybackCoordinator::schedulePreparation()
{
    if (!_preparationEnabled)
        return;
    const double duration = _clock.durationSec;
    if (duration <= 0)
        return; // the segment Anchor reschedules with a real duration
    const double remain = duration - positionSec();
    const int delayMs = int(qMax(0.0, (remain - 30.0) * 1000.0));
    _prepTimer.start(delayMs);
}

void PlaybackCoordinator::maybePrepare()
{
    if (!_preparationEnabled || _directSource) {
        cancelPreparation();
        return;
    }
    const quint64 targetId = _queue.peekAdvance();
    if (_incoming && _incoming->entryId == targetId)
        return; // the next track is already open for the crossfade
    if (targetId == 0 || targetId == _queue.currentEntryId()) {
        // End of queue, or repeat-one (handled by seek/reload at EOS).
        cancelPreparation();
        return;
    }
    if (_prepared && _prepared->entryId == targetId
        && _prepared->queueRevision == _queue.revision()
        && preparedUsable(_prepared->source))
        return; // already prepared for this exact queue state
    if (_prepCancel && _prepEntryId == targetId && _prepRevision == _queue.revision())
        return; // identical preparation already in flight
    const QueueEntry *entry = _queue.byEntry(targetId);
    if (!entry) {
        cancelPreparation();
        return;
    }
    cancelPreparation();
    const Track track = entry->track;
    const quint64 serial = ++_prepSerial;
    _prepEntryId = targetId;
    _prepRevision = _queue.revision();
    // Preparation never carries a content confirmation or signed intent
    // (explicit or automatic).
    auto cancel = _resolver(track, serial, false, false, false, [this, serial, targetId, track](
                                               std::optional<SourceDesc> source, const ProviderError &) {
        if (serial != _prepSerial)
            return; // superseded or cancelled: drop silently
        _prepCancel = {};
        if (!source)
            return; // preparation failure is silent; real advance reports
        if (_queue.peekAdvance() != targetId || _queue.revision() != _prepRevision)
            return;
        if (!preparedUsable(*source))
            return;
        source->startPositionSec = 0;
        _prepared = PreparedSource{targetId, _prepRevision, *source};
        scheduleCrossfade(); // a late descriptor may still make the fade
    });
    if (serial == _prepSerial && !_prepared)
        _prepCancel = std::move(cancel);
}

bool PlaybackCoordinator::sourceExpired() const
{
    // Independent expiration evidence only: the descriptor's own
    // monotonic deadline has passed. An HTTP status alone (403/410
    // included) never counts as expiration.
    return _hasCurrentSource && !_currentSource.expires.isForever()
        && _currentSource.expires.hasExpired();
}

namespace {
QString failKindName(FailKind kind)
{
    switch (kind) {
    case FailKind::Expired: return QStringLiteral("expired");
    case FailKind::AccessDenied: return QStringLiteral("access-denied");
    case FailKind::Transport: return QStringLiteral("transport");
    case FailKind::Decode: return QStringLiteral("decode");
    case FailKind::Unsupported: return QStringLiteral("unsupported");
    case FailKind::None: return QStringLiteral("none");
    case FailKind::Unknown: break;
    }
    return QStringLiteral("unknown");
}
} // namespace

void PlaybackCoordinator::recoverFromFailure(const DecoderEvent &ev)
{
    // A failing current track ends any fade first: before promotion the
    // incoming track is dropped (the normal advance re-opens it later),
    // after promotion the outgoing tail is cut.
    resolveCrossfade();
    constexpr int kMaxSegmentRecoveries = 3;
    const bool expired = sourceExpired();
    // open retry eligibility is decided (and counted) before
    // the diagnostics snapshot below, so the failure record itself
    // carries the granted retry. Conditions: explicit denial, not
    // expiry, nothing consumed yet (position 0), no recovery used
    // for this segment, not already open-retried, and a resumable
    // network descriptor (direct sources have no resolver).
    const bool openRetry = ev.failKind == FailKind::AccessDenied && !expired
        && !_directSource && _hasCurrentSource && _segmentRecoveries == 0
        && !_openRetried && positionSec() == 0;
    if (openRetry) {
        _openRetried = true;
        ++_openRetries;
    }
    static const QRegularExpression url(QStringLiteral("[a-z]+://\\S+"));
    QString detail = ev.message.left(300);
    detail.replace(url, QStringLiteral("…"));
    _lastMediaFailure = {
        {QStringLiteral("stage"), ev.code},
        {QStringLiteral("kind"), failKindName(ev.failKind)},
        {QStringLiteral("httpStatus"), ev.httpStatus},
        {QStringLiteral("detail"), detail},
        {QStringLiteral("positionSec"), positionSec()},
        {QStringLiteral("sourceExpired"), expired},
        {QStringLiteral("codec"), _hasCurrentSource ? _currentSource.codec : QString()},
        {QStringLiteral("segmentRecoveries"), _segmentRecoveries},
        {QStringLiteral("openRetries"), double(_openRetries)},
        {QStringLiteral("trackId"), currentTrack() ? currentTrack()->id : QString()}};
    if (_segmentRecoveries >= kMaxSegmentRecoveries) {
        fail(expired ? QStringLiteral("source-expired") : QStringLiteral("transport-interrupted"),
             QStringLiteral("The media source failed repeatedly; playback stopped."),
             QStringLiteral("track"), true);
        return;
    }
    if (expired && _recoveryBudget > 0) {
        renewSource();
        return;
    }
    switch (ev.failKind) {
    case FailKind::AccessDenied:
        if (openRetry) {
            // one fresh resolution after a short delay, same
            // profile/identity. The timer is generation-fenced and
            // renewSource keeps segment-cap accounting. A user
            // pause during the delay only flips wantPlay; the renewal
            // then opens paused at position 0. Skip/stop retires the
            // segment and cancels the timer before it can fire.
            _openRetryGeneration = _generation;
            _openRetryTimer.start(1500);
            return;
        }
        // Explicit denial on an unexpired descriptor ends this attempt:
        // never retry the same URL. The service resets the anonymous
        // session on this error, so a user-initiated retry
        // gets a fresh session: retryable.
        fail(QStringLiteral("source-access-denied"),
             ev.httpStatus > 0
                 ? QStringLiteral("YouTube refused this stream (HTTP %1). Press play to try again.").arg(ev.httpStatus)
                 : QStringLiteral("YouTube refused this stream. Press play to try again."),
             QStringLiteral("track"), true);
        return;
    case FailKind::Transport:
        if (_recoveryBudget > 0 && _hasCurrentSource) {
            reopenCurrentSource();
            return;
        }
        fail(QStringLiteral("transport-interrupted"), ev.message, QStringLiteral("track"), false);
        return;
    case FailKind::Expired:
        fail(QStringLiteral("source-expired"),
             QStringLiteral("The media source expired and could not be renewed."),
             QStringLiteral("track"), true);
        return;
    case FailKind::Decode:
        fail(QStringLiteral("decoder-failed"), ev.message, QStringLiteral("track"), false);
        return;
    case FailKind::Unsupported:
        fail(QStringLiteral("unsupported-media"), ev.message, QStringLiteral("track"), false);
        return;
    case FailKind::None:
    case FailKind::Unknown:
    default:
        fail(ev.code.isEmpty() ? QStringLiteral("playback-failed") : ev.code, ev.message,
             QStringLiteral("track"), false);
        return;
    }
}

void PlaybackCoordinator::renewSource()
{
    _pendingRetry = RetryKind::None; // renewals never carry a confirmation
    const bool signedRetry = _currentRetryKind == RetryKind::Signed;
    // One bounded renewal per episode. Generation, queue entry,
    // intent and (when seekable) position are preserved; the
    // completion is fenced by the unchanged generation, so a stale
    // renewal can never resurrect a superseded track.
    _recoveryBudget--;
    ++_segmentRecoveries;
    const Track *track = currentTrack();
    if (!track || !_hasCurrentSource) {
        fail(QStringLiteral("source-expired"),
             QStringLiteral("The media source expired and could not be renewed."),
             QStringLiteral("track"), true);
        return;
    }
    const Track trackCopy = *track;
    const double pos = positionSec();
    const bool canSeek = _seekable;
    _ready = false;
    if (_directSource) {
        SourceDesc src = _currentSource;
        src.startPositionSec = canSeek && pos > 0.5 ? pos : 0;
        src.generation = _generation;
        setState(PlayState::Buffering);
        dec().post({DecoderCommand::Kind::Open, std::move(src), 0, _wantPlay});
        return;
    }
    const quint64 gen = _generation;
    setState(PlayState::Resolving);
    emit stateChanged();
    auto cancel = _resolver(trackCopy, gen, false, signedRetry, true, [this, gen, pos, canSeek, trackCopy](
                                          std::optional<SourceDesc> source, const ProviderError &error) {
        if (gen != _generation)
            return;
        _cancelResolution = {};
        if (!source) {
            fail(error.code.isEmpty() ? QStringLiteral("resolve-failed") : error.code,
                 error.message.isEmpty()
                     ? QStringLiteral("The media source could not be renewed.")
                     : error.message,
                 error.scope.isEmpty() ? QStringLiteral("track") : error.scope,
                 error.retryable);
            return;
        }
        if (source->expires.hasExpired()) {
            fail(QStringLiteral("source-expired"),
                 QStringLiteral("The renewed media source is already expired."),
                 QStringLiteral("track"), true);
            return;
        }
        source->startPositionSec = canSeek && pos > 0.5 ? pos : 0;
        openSource(std::move(*source), trackCopy.title);
    });
    if (gen == _generation && _state == PlayState::Resolving)
        _cancelResolution = std::move(cancel);
}

void PlaybackCoordinator::reopenCurrentSource()
{
    // Transport interruption on an unexpired descriptor: reopen the
    // same authorized source once and resume where playback was.
    _recoveryBudget--;
    ++_segmentRecoveries;
    SourceDesc src = _currentSource;
    src.startPositionSec = _seekable && positionSec() > 0.5 ? positionSec() : 0;
    src.generation = _generation;
    _ready = false;
    setState(PlayState::Buffering);
    dec().post({DecoderCommand::Kind::Open, std::move(src), 0, _wantPlay});
}

void PlaybackCoordinator::openSource(SourceDesc source, const QString &title)
{
    if (_resumeEntryId != 0) {
        // One-shot: the restored resume point applies to the first open of
        // its entry only (any other entry, or a later open, starts normally).
        if (_resumeEntryId == currentEntryId() && source.startPositionSec == 0 && !_directSource
            && (source.durationSec <= 0 || _resumeSec < source.durationSec - 3)) {
            source.startPositionSec = _resumeSec;
            _clock.anchorSec = _resumeSec;
        }
        _resumeEntryId = 0;
        _resumeSec = 0;
    }
    _currentSource = source;
    _hasCurrentSource = true;
    _recoveryBudget = 1;
    source.generation = _generation;
    _mixer.setPrimary(_slot); // no fade is in flight here (retireSegment resolved it)
    if (_out)
        _out->setMediaName(title);
    if (!dec().post({DecoderCommand::Kind::Open, std::move(source), 0, _wantPlay})) {
        fail(QStringLiteral("decoder-unavailable"), QStringLiteral("The audio decoder is unavailable"));
        return;
    }
    setState(PlayState::Buffering);
}

void PlaybackCoordinator::loadCurrent(bool autoplay)
{
    ensureAudio();
    // Consume the one-shot retry kind before retireSegment clears it;
    // a consumed prepared descriptor simply discards it (no resolution
    // happens for this load, and it must not leak into the next one).
    const RetryKind pendingRetry = std::exchange(_pendingRetry, RetryKind::None);
    const bool contentConfirmed = pendingRetry == RetryKind::ContentConfirmed;
    const bool signedRetry = pendingRetry == RetryKind::Signed;
    std::optional<PreparedSource> prepared;
    if (const QueueEntry *cur = _queue.current()) {
        // Entry identity validates the descriptor (entry ids are unique
        // and immutable per track). Queue revision cannot be compared
        // here because advance itself bumps the revision before
        // loadCurrent runs. Stale preparations are fenced at store time
        // instead (revision + peekAdvance revalidation in maybePrepare)
        // and dropped by cancelPreparation on any queue mutation.
        if (_prepared && _prepared->entryId == cur->entryId
            && _prepared->source.startPositionSec == 0
            && preparedUsable(_prepared->source))
            prepared = _prepared;
    }
    retireSegment();
    _currentRetryKind = prepared ? RetryKind::None : pendingRetry;
    _directSource.reset();
    _errorCode.clear();
    _errorMessage.clear();
    _errorScope.clear();
    _errorRetryable = false;
    _clock.reset();
    _clock.anchorConsumed = _consumed.load(std::memory_order_relaxed);
    const QueueEntry *cur = _queue.current();
    _wantPlay = cur && autoplay;
    if (!cur) {
        setState(PlayState::Idle);
        return;
    }
    const Track track = cur->track;
    const quint64 gen = _generation;
    _clock.durationSec = track.durationSec;
    if (prepared) {
        // Consume the prepared descriptor: no second resolution.
        _wantPlay = autoplay;
        openSource(std::move(prepared->source), track.title);
        return;
    }
    setState(PlayState::Resolving);
    emit stateChanged();
    if (gen != _generation)
        return;

    auto cancel = _resolver(track, gen, contentConfirmed, signedRetry, true, [this, gen, title = track.title](
                                      std::optional<SourceDesc> source, const ProviderError &error) {
        if (gen != _generation)
            return;
        _cancelResolution = {};
        if (source && source->expires.hasExpired())
            // A descriptor is never opened past its provider-declared
            // lifetime. A fresh resolution cannot realistically be
            // expired already (YouTube grants ~6 h), so this is a guard,
            // not a recovery path: report it as retryable instead.
            fail(QStringLiteral("source-expired"),
                 QStringLiteral("The playback source expired before it could be opened"),
                 QStringLiteral("track"), true);
        else if (source)
            openSource(std::move(*source), title);
        else if (!error.isEmpty())
            fail(error.code, error.message, error.scope, error.retryable);
        else
            fail(QStringLiteral("resolve-failed"),
                 QStringLiteral("No playable source is available for this track"),
                 QStringLiteral("track"), false);
    });
    if (gen == _generation && _state == PlayState::Resolving)
        _cancelResolution = std::move(cancel);
}

void PlaybackCoordinator::playEntry(quint64 entryId)
{
    ensureAudio();
    if (!_queue.setCurrent(entryId))
        return;
    _wantPlay = true;
    beginManualSwitch([this](bool wantPlay) { loadCurrent(wantPlay); });
    emit queuePersistRequested();
}

quint64 PlaybackCoordinator::playTracks(const QList<Track> &tracks, int startIndex, PlaybackOrigin origin)
{
    if (tracks.isEmpty())
        return 0;
    ensureAudio();
    const quint64 id = _queue.replaceAll(tracks, startIndex);
    if (id == 0)
        return 0;
    _queuePlayback = {std::move(origin), _queue.entries().first().entryId, _queue.entries().last().entryId};
    _wantPlay = true;
    beginManualSwitch([this](bool wantPlay) { loadCurrent(wantPlay); });
    emit queuePersistRequested();
    return id;
}

quint64 PlaybackCoordinator::appendTrack(const Track &track)
{
    const quint64 id = _queue.append(track);
    if (id != 0) {
        emit queuePersistRequested();
        emit stateChanged();
        schedulePreparation();
    }
    return id;
}

quint64 PlaybackCoordinator::continueQueue(const QList<Track> &tracks)
{
    if (_state != PlayState::Ended || currentEntryId() == 0
        || _queue.repeat() != RepeatMode::Off || _queue.canAdvance())
        return 0;
    quint64 tail = 0;
    for (const Track &track : tracks) {
        const quint64 entryId = _queue.append(track, true);
        if (entryId == 0)
            break;
        tail = entryId;
    }
    if (_queue.advance(true) != 0) {
        loadCurrent(true);
        emit queuePersistRequested();
    }
    return tail;
}

QList<quint64> PlaybackCoordinator::appendContinuationTracks(const QList<Track> &tracks)
{
    QList<quint64> ids;
    if (_directSource || currentEntryId() == 0)
        return ids;
    for (const Track &track : tracks) {
        const quint64 id = _queue.append(track, true);
        if (id == 0)
            break;
        ids.append(id);
    }
    if (!ids.isEmpty()) {
        emit queuePersistRequested();
        emit stateChanged();
        schedulePreparation();
    }
    return ids;
}

quint64 PlaybackCoordinator::playNextTrack(const Track &track)
{
    const quint64 id = _queue.playNext(track);
    if (id != 0) {
        emit queuePersistRequested();
        emit stateChanged();
        schedulePreparation();
    }
    return id;
}

bool PlaybackCoordinator::removeEntry(quint64 entryId)
{
    const bool wasCurrent = currentEntryId() == entryId;
    if (!_queue.removeEntry(entryId))
        return false;
    if (wasCurrent) {
        stop();
        if (currentTrack())
            setState(PlayState::Paused);
    }
    emit queuePersistRequested();
    emit stateChanged();
    schedulePreparation();
    return true;
}

bool PlaybackCoordinator::moveEntry(quint64 entryId, int toIndex)
{
    if (!_queue.moveEntry(entryId, toIndex))
        return false;
    emit queuePersistRequested();
    emit stateChanged();
    schedulePreparation();
    return true;
}

void PlaybackCoordinator::clearQueue()
{
    _queuePlayback = {};
    _queue.clear();
    if (!_directSource)
        stop();
    emit queuePersistRequested();
    emit stateChanged();
}

void PlaybackCoordinator::updateTransport()
{
    if (!_ready || !_out)
        return;
    if (!_wantPlay) {
        _out->setActive(false);
        setState(PlayState::Paused);
    } else {
        _out->setActive(true);
        const bool progressing = _out->available() && (_drainPending || !_out->starved());
        setState(progressing ? PlayState::Playing : PlayState::Buffering);
    }
}

void PlaybackCoordinator::play()
{
    if (_wantPlay)
        return;
    ensureAudio();
    _wantPlay = true;
    if (_ready || _state == PlayState::Buffering || _state == PlayState::Seeking) {
        // Unpausing: fade back in from the current envelope gain. This
        // covers both a completed fade-out (resting gain 0, output
        // stopped) and a play that interrupts a fade-out in flight
        // (output still running, gain partway down).
        const bool unpausing = _pauseFadePending || _state == PlayState::Paused;
        _pauseFadeTimer.stop();
        _pauseFadePending = false;
        if (unpausing && _manualSwitch != ManualSwitch::Restart) {
            const qint64 now = _consumed.load(std::memory_order_relaxed);
            const float gain = _mixer.transportFadeGainAt(now);
            if (gain < 0.999f)
                _mixer.armTransportFade(now, gain, 1.0f, kTransportFadeFrames);
        }
        dec().post({DecoderCommand::Kind::Resume, {}, 0, true});
        updateTransport();
        if (_drainPending)
            _drainTimer.start();
    } else if (_state != PlayState::Resolving) {
        if (_directSource)
            playSource(*_directSource, _directTrack);
        else {
            if (!_queue.current() && _queue.advance(false) != 0)
                emit queuePersistRequested();
            loadCurrent(true);
        }
    }
    emit stateChanged();
}

bool PlaybackCoordinator::retryCurrent(bool contentConfirmed)
{
    if (_state != PlayState::Error || _directSource || !_queue.current())
        return false;
    ensureAudio();
    _pendingRetry = contentConfirmed ? RetryKind::ContentConfirmed : RetryKind::None;
    loadCurrent(true); // generation-fenced as usual; wantPlay set by autoplay
    return true;
}

bool PlaybackCoordinator::retryCurrentSigned()
{
    if (_state != PlayState::Error || _directSource || !_queue.current())
        return false;
    ensureAudio();
    _pendingRetry = RetryKind::Signed;
    loadCurrent(true);
    return true;
}

void PlaybackCoordinator::pause()
{
    if (!_wantPlay)
        return;
    _wantPlay = false;
    _drainTimer.stop();
    _drainDeadline.invalidate();
    if (_manualSwitch == ManualSwitch::Restart) {
        setState(PlayState::Paused);
        return; // the restart finishes the fade and seeks with the paused intent
    }
    // Fade the audible output out over 250 ms instead of cutting it:
    // the mixer ramps the gain while the decoder keeps filling the
    // ring; the decoder pause and output stop are deferred to
    // onPauseFadeDone (a play before then reverses the fade). With
    // nothing audible to fade (not ready, starved, no output), pause
    // immediately as before.
    const bool canFade = _ready && _out && _out->available()
        && (_state == PlayState::Playing || _state == PlayState::Buffering)
        && _mixer.availableFrames() > 0;
    if (canFade) {
        const qint64 now = _consumed.load(std::memory_order_relaxed);
        _mixer.armTransportFade(now, _mixer.transportFadeGainAt(now), 0.0f, kTransportFadeFrames);
        _pauseFadePending = true;
        _pauseFadeTimer.start(kTransportFadeMs + 50);
        setState(PlayState::Paused);
    } else {
        cancelPauseFade();
        dec().post({DecoderCommand::Kind::Pause, {}, 0, false});
        updateTransport();
    }
    emit stateChanged();
}

void PlaybackCoordinator::togglePlay()
{
    if (_wantPlay)
        pause();
    else
        play();
}

void PlaybackCoordinator::stop()
{
    retireSegment();
    _wantPlay = false;
    _errorCode.clear();
    _errorMessage.clear();
    _errorScope.clear();
    _errorRetryable = false;
    _clock.reset();
    _clock.anchorConsumed = _consumed.load(std::memory_order_relaxed);
    if (const auto *track = currentTrack())
        _clock.durationSec = track->durationSec;
    setState(PlayState::Idle);
    emit stateChanged();
}

void PlaybackCoordinator::next()
{
    ensureAudio();
    const quint64 id = _queue.advance(false);
    if (id == 0) {
        beginManualSwitch([this](bool) {
            retireSegment();
            _wantPlay = false;
            setState(PlayState::Ended);
            emit stateChanged();
        });
        return;
    }
    // An explicit skip is a play intent: unpause into the new track
    // even when the previous one was paused.
    _wantPlay = true;
    beginManualSwitch([this](bool wantPlay) { loadCurrent(wantPlay); });
    emit queuePersistRequested();
}

void PlaybackCoordinator::previous()
{
    // Same play intent as next: restarting or switching tracks via
    // previous unpauses.
    ensureAudio();
    _wantPlay = true;
    if (_manualSwitch == ManualSwitch::Restart)
        return;
    if (_seekable && (positionSec() > 3.0 || _directSource)) {
        restartCurrent();
        return;
    }
    if (_directSource)
        return;
    const quint64 before = _queue.currentEntryId();
    const quint64 id = _queue.previous();
    if (id != 0 && id != before) {
        beginManualSwitch([this](bool wantPlay) { loadCurrent(wantPlay); });
        emit queuePersistRequested();
    } else if (id != 0 && _seekable) {
        restartCurrent();
    }
}

void PlaybackCoordinator::restartCurrent()
{
    // A queued track change already starts its target at the beginning.
    if (_manualSwitch != ManualSwitch::None)
        return;
    resolveCrossfade();
    beginManualSwitch([this](bool) { postSeek(0); }, ManualSwitch::Restart);
}

bool PlaybackCoordinator::seek(double positionSec)
{
    if (!_seekable || !std::isfinite(positionSec) || _state == PlayState::Idle
        || _state == PlayState::Error || _state == PlayState::Ended)
        return false;
    if (_manualSwitch == ManualSwitch::Restart) {
        cancelManualSwitch();
        _switchFadeInPending = false;
    }
    postSeek(qBound(0.0, positionSec, _clock.durationSec > 0 ? _clock.durationSec : 1e9));
    return true;
}

void PlaybackCoordinator::dropRemotePreparation()
{
    if (_prepared && !_prepared->source.trustedLocal)
        _prepared.reset();
}

void PlaybackCoordinator::sourcePolicyChanged()
{
    cancelPreparation();
    _localUpgrade.reset();
    _localUpgradeEntry = 0;
    if (_state == PlayState::Resolving && !_directSource) {
        loadCurrent(_wantPlay);
        return;
    }
    schedulePreparation();
    scheduleCrossfade();
}

void PlaybackCoordinator::offerLocalSource(quint64 entryId, const SourceDesc &local)
{
    if (entryId == 0)
        return;
    // A prepared next-track descriptor for this entry is swapped for the
    // local file, so the advance needs no network at all.
    if (_prepared && _prepared->entryId == entryId) {
        SourceDesc swapped = local;
        swapped.startPositionSec = 0;
        _prepared->source = swapped;
    }
    if (entryId != currentEntryId() || _directSource || !_hasCurrentSource || _currentSource.trustedLocal)
        return;
    _localUpgrade = local;
    _localUpgradeEntry = entryId;
}

void PlaybackCoordinator::postSeek(double positionSec)
{
    resolveCrossfade();
    clearDrainPending();
    _ready = false;
    _generation = ++_genCounter;
    if (_out)
        _out->discard();
    cancelPauseFade(); // reset the envelope after discarding the outgoing audio
    if (_localUpgrade && _localUpgradeEntry == currentEntryId() && !_directSource) {
        // The whole track is on disk now: a seek already starts the
        // decoder over, so switching to the local file here is free, and
        // the rest of the track no longer depends on the network.
        SourceDesc local = *std::exchange(_localUpgrade, std::nullopt);
        _localUpgradeEntry = 0;
        local.startPositionSec = positionSec;
        local.generation = _generation;
        _currentSource = local;
        _hasCurrentSource = true;
        dec().post({DecoderCommand::Kind::Open, std::move(local), 0, _wantPlay});
    } else {
        dec().post({DecoderCommand::Kind::Seek, {}, positionSec, _wantPlay, _generation});
    }
    setState(PlayState::Seeking);
    emit stateChanged();
}

bool PlaybackCoordinator::setVolume(double level)
{
    if (!std::isfinite(level) || !_out)
        return false;
    if (!_out->setVolume(qBound(0.0, level, 1.0)))
        return false;
    emit stateChanged();
    return true;
}

bool PlaybackCoordinator::setMuted(bool muted)
{
    if (!_out || !_out->setMuted(muted))
        return false;
    emit stateChanged();
    return true;
}

void PlaybackCoordinator::setShuffle(bool on)
{
    if (on == _queue.shuffle())
        return;
    _queue.setShuffle(on);
    emit queuePersistRequested();
    emit stateChanged();
    schedulePreparation();
}

void PlaybackCoordinator::setRepeat(RepeatMode m)
{
    if (m == _queue.repeat())
        return;
    _queue.setRepeat(m);
    emit queuePersistRequested();
    emit stateChanged();
    schedulePreparation();
}

void PlaybackCoordinator::playSource(const SourceDesc &source, const Track &track)
{
    ensureAudio();
    // play can pass references to the retained direct source and track.
    const SourceDesc requestedSource = source;
    const Track requestedTrack = track;
    _queuePlayback = {};
    _wantPlay = true;
    beginManualSwitch([this, requestedSource, requestedTrack](bool) {
        retireSegment();
        _directTrack = requestedTrack;
        _directSource = requestedSource;
        _errorCode.clear();
        _errorMessage.clear();
        _errorScope.clear();
        _errorRetryable = false;
        _wantPlay = true;
        _clock.reset();
        _clock.anchorConsumed = _consumed.load(std::memory_order_relaxed);
        _clock.durationSec = requestedTrack.durationSec;
        openSource(requestedSource, requestedTrack.title);
        emit stateChanged();
    });
}

void PlaybackCoordinator::restoreQueue(Queue restored, double resumeSec)
{
    _queuePlayback = {};
    _queue = std::move(restored);
    _clock.anchorConsumed = _consumed.load(std::memory_order_relaxed);
    if (const QueueEntry *cur = _queue.current()) {
        _clock.durationSec = cur->track.durationSec;
        // Resume where the last session stopped, unless that was the very
        // start or the last seconds (then the track simply restarts).
        const double duration = cur->track.durationSec;
        if (resumeSec > 1 && (duration <= 0 || resumeSec < duration - 3)) {
            _resumeEntryId = cur->entryId;
            _resumeSec = resumeSec;
            _clock.anchorSec = resumeSec; // the snapshot shows the resume point while idle
        }
    }
    setState(PlayState::Idle); // restored sessions never auto-play
}

void PlaybackCoordinator::clearDrainPending()
{
    _drainPending = false;
    _drainRequested = false;
    _drainDeadline.invalidate();
    _drainTimer.stop();
}

void PlaybackCoordinator::checkDrain()
{
    if (!_wantPlay || _manualSwitch == ManualSwitch::Restart || !_out
        || !_out->available() || _mixer.ring(_slot)->availableFrames() > 0)
        return;
    if (!_backendIsPipeWire) {
        finishEnded();
        return;
    }
    if (!_drainDeadline.isValid())
        _drainDeadline.start();
    if (!_drainRequested)
        _drainRequested = _out->beginDrain();
    if ((_drainRequested && _out->drained()) || _drainDeadline.hasExpired(kDrainCapMs))
        finishEnded();
}

void PlaybackCoordinator::handleEnded()
{
    if (_incoming && !_tailActive) {
        if (_mixer.armed()) {
            // The fade carries the end of this track: no drain, no advance.
            noteCurrentEndedDuringFade();
            return;
        }
        abortIncoming(); // never anchored in time: plain end-of-track path
    }
    if (!_ready) {
        fail(QStringLiteral("no-pcm"), QStringLiteral("The media source ended without playable audio"));
        return;
    }
    _drainPending = true;
    if (_wantPlay) {
        _drainTimer.start();
        checkDrain();
    }
}

void PlaybackCoordinator::finishEnded()
{
    clearDrainPending();
    if (!_directSource && _queue.repeat() == RepeatMode::One && _queue.currentEntryId() != 0) {
        if (_seekable)
            postSeek(0);
        else
            loadCurrent(true);
        return;
    }
    if (!_directSource && _queue.advance(true) != 0) {
        loadCurrent(true);
        emit queuePersistRequested();
        return;
    }
    _ready = false;
    _seekable = false;
    _wantPlay = false;
    if (_out)
        _out->discard();
    dec().post({DecoderCommand::Kind::Stop, {}, 0, false});
    setState(PlayState::Ended);
    if (currentEntryId() != 0)
        emit queueExhausted();
}

void PlaybackCoordinator::onDecoderEvent(const DecoderEvent &ev)
{
    if (_incoming && ev.generation == _incoming->generation) {
        switch (ev.kind) {
        case DecoderEvent::Kind::Opened:
            _incoming->seekable = ev.seekable;
            if (ev.durationSec > 0)
                _incoming->durationSec = ev.durationSec;
            break;
        case DecoderEvent::Kind::Anchor:
            _incoming->anchored = true;
            _incoming->startSec = ev.positionSec;
            armCrossfade();
            break;
        case DecoderEvent::Kind::Ended:
            _incoming->ended = true; // shorter than its prebuffer; handled at promotion
            break;
        case DecoderEvent::Kind::Error:
            // Silent like a failed preparation: the normal advance opens
            // (and reports) the track itself.
            abortIncoming();
            break;
        }
        return;
    }
    if (_tailActive && ev.generation == _tailGeneration) {
        if (ev.kind == DecoderEvent::Kind::Ended)
            _mixer.noteOutgoingEnded();
        return; // a failing tail just goes quiet: the mixer zero-fills it
    }
    if (ev.generation != _generation)
        return;
    switch (ev.kind) {
    case DecoderEvent::Kind::Opened:
        _seekable = ev.seekable;
        if (ev.durationSec > 0) {
            _clock.durationSec = ev.durationSec;
            // Backfill the queue entry: tracks enqueued from
            // duration-less surfaces (tiles, artist-page rows) carry
            // durationSec 0, which would otherwise persist and make
            // a restored session show duration 0:00 forever.
            if (!_directSource) {
                if (const QueueEntry *cur = _queue.current()) {
                    if (_queue.setDuration(cur->entryId, ev.durationSec))
                        emit queuePersistRequested();
                }
            }
        }
        emit stateChanged();
        break;
    case DecoderEvent::Kind::Anchor: {
        const bool seek = _state == PlayState::Seeking;
        _clock.anchor(ev.positionSec, ev.playedAtConsumed);
        _ready = true;
        _recoveryBudget = 1; // successful start: fresh recovery episode
        schedulePreparation();
        scheduleCrossfade();
        if (_switchFadeInPending) {
            // A manual switch landed here: fade the new segment in
            // from silence (armed before updateTransport activates
            // the output, so the first frames already ramp).
            _switchFadeInPending = false;
            const qint64 now = _consumed.load(std::memory_order_relaxed);
            _mixer.armTransportFade(now, 0.0f, 1.0f, kTransportFadeFrames);
        }
        updateTransport();
        if (seek && ev.generation == _generation)
            emit seekCompleted(ev.positionSec);
        emit stateChanged();
        break;
    }
    case DecoderEvent::Kind::Ended:
        handleEnded();
        break;
    case DecoderEvent::Kind::Error:
        recoverFromFailure(ev);
        break;
    }
}

// --- Crossfade (ARCHITECTURE.md "Crossfade") --------------------------------

void PlaybackCoordinator::setCrossfade(double seconds)
{
    const int ms = std::isfinite(seconds)
        ? int(std::lround(qBound(0.0, seconds, kMaxCrossfadeSec) * 1000.0)) : 0;
    if (ms == _crossfadeMs)
        return;
    _crossfadeMs = ms;
    if (ms == 0)
        resolveCrossfade();
    else
        scheduleCrossfade();
}

QJsonObject PlaybackCoordinator::crossfadeDiagnostics() const
{
    return {{QStringLiteral("seconds"), _crossfadeMs / 1000.0},
            {QStringLiteral("crossfades"), double(_crossfades)},
            {QStringLiteral("aborted"), double(_crossfadeAborts)},
            {QStringLiteral("active"), _tailActive},
            {QStringLiteral("incoming"), _incoming.has_value()}};
}

// The fade never takes more than 40% of either track, so a short track is
// never mostly overlap.
qint64 PlaybackCoordinator::fadeLengthFrames(double outgoingSec, double incomingSec) const
{
    double sec = _crossfadeMs / 1000.0;
    if (outgoingSec > 0)
        sec = qMin(sec, outgoingSec * 0.4);
    if (incomingSec > 0)
        sec = qMin(sec, incomingSec * 0.4);
    return sec > 0 ? qint64(sec * kOutSampleRate) : 0;
}

// Plans when to open the next track: kIncomingLeadSec before its fade.
// Re-run on every anchor (start, seek, recovery) and when a prepared
// descriptor lands; a single timer, restarted, so plans never stack.
void PlaybackCoordinator::scheduleCrossfade()
{
    _xfadeTimer.stop();
    if (_crossfadeMs <= 0 || _directSource || _incoming || _tailActive || !_ready)
        return;
    const double duration = _clock.durationSec;
    if (duration <= 0)
        return;
    const double fade = double(fadeLengthFrames(duration, 0)) / kOutSampleRate;
    const double remain = duration - positionSec();
    _xfadeTimer.start(int(qMax(0.0, (remain - fade - kIncomingLeadSec) * 1000.0)));
}

// Opens the prepared next track on the idle slot. It decodes until its
// ring is full and waits there; the mixer does not read it before the fade.
void PlaybackCoordinator::beginIncoming()
{
    if (_crossfadeMs <= 0 || _directSource || _incoming || _tailActive || !_ready || !_hasCurrentSource)
        return;
    const quint64 target = _queue.peekAdvance();
    if (target == 0 || target == _queue.currentEntryId())
        return; // end of queue, or repeat-one
    // Only a descriptor already in hand: the prepare completion calls
    // scheduleCrossfade again, and a missing one means a plain advance.
    if (!_prepared || _prepared->entryId != target || !preparedUsable(_prepared->source))
        return;
    const QueueEntry *entry = _queue.byEntry(target);
    if (!entry)
        return;
    Incoming in;
    in.entryId = target;
    in.generation = ++_genCounter;
    in.slot = 1 - _slot;
    in.source = _prepared->source;
    in.source.startPositionSec = 0;
    in.title = entry->track.title;
    in.durationSec = entry->track.durationSec;
    SourceDesc source = in.source;
    source.generation = in.generation;
    if (!decoder(in.slot).post({DecoderCommand::Kind::Open, std::move(source), 0, true}))
        return;
    _incoming = std::move(in);
}

// The incoming track has PCM: plan the fade on the output timeline so it
// ends exactly where the outgoing track does.
void PlaybackCoordinator::armCrossfade()
{
    if (!_incoming || !_incoming->anchored || _tailActive || _mixer.armed())
        return;
    const double outgoingSec = _clock.durationSec;
    const qint64 length = fadeLengthFrames(outgoingSec, _incoming->durationSec);
    if (length <= 0 || outgoingSec <= 0) {
        abortIncoming();
        return;
    }
    const qint64 now = _consumed.load(std::memory_order_acquire);
    qint64 end = _clock.anchorConsumed + qint64((outgoingSec - _clock.anchorSec) * kOutSampleRate);
    if (_currentEnded) // the exact remainder is what is still in the ring
        end = qMin(end, now + _mixer.ring(_slot)->availableFrames());
    // Never in the past: a late plan starts a moment from now.
    const qint64 start = qMax(end - length, now + kOutSampleRate / 20);
    _mixer.arm(start, length);
    if (_currentEnded)
        _mixer.noteOutgoingEnded();
    _xfadePoll.start();
}

// The current decoder hit EOF with a fade planned: its true end is now
// known (the ring's backlog), so the fade can only move earlier.
void PlaybackCoordinator::noteCurrentEndedDuringFade()
{
    _currentEnded = true;
    _mixer.noteOutgoingEnded();
    const qint64 now = _consumed.load(std::memory_order_acquire);
    const qint64 end = now + _mixer.ring(_slot)->availableFrames();
    const qint64 length = _mixer.fadeLength();
    _mixer.advanceStart(qMax(now, end - length), length);
}

void PlaybackCoordinator::pollCrossfade()
{
    const qint64 now = _consumed.load(std::memory_order_acquire);
    if (_incoming && _mixer.armed() && !_tailActive && now >= _mixer.fadeStart())
        promoteIncoming();
    // The realtime side finished the fade (possibly within one poll of its
    // start, for a short fade): promote if not yet, then release the tail.
    if (_mixer.completedFades() != _fadesSeen) {
        if (_incoming && !_tailActive)
            promoteIncoming();
        releaseTail();
    }
    if (!_incoming && !_tailActive)
        _xfadePoll.stop();
}

// The fade has begun: the incoming track is now the current one. Queue,
// generation, clock and source follow it; the outgoing decoder keeps
// feeding the mixer as the tail until the fade completes.
void PlaybackCoordinator::promoteIncoming()
{
    if (!_incoming)
        return;
    Incoming in = std::move(*_incoming);
    _incoming.reset();
    if (_queue.peekAdvance() != in.entryId) {
        // The queue moved under a planned fade: keep the outgoing track.
        _mixer.cut(false);
        _mixer.setPrimary(_slot);
        decoder(in.slot).post({DecoderCommand::Kind::Stop, {}, 0, false});
        _fadesSeen = _mixer.completedFades();
        ++_crossfadeAborts;
        return;
    }
    const qint64 fadeStart = _mixer.fadeStart();
    _queue.advance(true);
    _tailGeneration = _generation;
    _tailActive = true;
    // The outgoing segment retires here, without stopping its decoder.
    cancelPreparation(); // _incoming is already reset: nothing to abort
    _openRetryTimer.stop();
    _openRetried = false;
    _pendingRetry = RetryKind::None;
    _currentRetryKind = RetryKind::None;
    if (_cancelResolution) {
        auto cancel = std::exchange(_cancelResolution, {});
        cancel();
    }
    clearDrainPending();
    _currentEnded = false;
    _slot = in.slot;
    _generation = in.generation;
    _currentSource = in.source;
    _hasCurrentSource = true;
    _recoveryBudget = 1;
    _segmentRecoveries = 0;
    _errorCode.clear();
    _errorMessage.clear();
    _errorScope.clear();
    _errorRetryable = false;
    _clock.reset();
    const QueueEntry *cur = _queue.current();
    _clock.durationSec = in.durationSec > 0 ? in.durationSec : (cur ? cur->track.durationSec : 0);
    _clock.anchor(in.startSec, fadeStart);
    if (cur && in.durationSec > 0 && _queue.setDuration(cur->entryId, in.durationSec))
        emit queuePersistRequested();
    _seekable = in.seekable;
    _ready = true;
    if (!_wantPlay)
        dec().post({DecoderCommand::Kind::Pause, {}, 0, false});
    if (_out)
        _out->setMediaName(in.title);
    ++_crossfades;
    updateTransport();
    schedulePreparation();
    emit queuePersistRequested();
    emit stateChanged();
    if (in.ended)
        handleEnded();
}

void PlaybackCoordinator::releaseTail()
{
    _fadesSeen = _mixer.completedFades();
    if (!_tailActive)
        return;
    _tailActive = false;
    // The mixer no longer reads the tail's ring: stopping flushes it.
    decoder(1 - _slot).post({DecoderCommand::Kind::Stop, {}, 0, false});
    scheduleCrossfade();
}

// Drops an incoming track that has not become current. The outgoing track
// stays primary, even if the realtime side already began or finished the fade.
void PlaybackCoordinator::abortIncoming()
{
    if (!_incoming)
        return;
    const int slot = _incoming->slot;
    _incoming.reset();
    _mixer.cut(false);
    _mixer.setPrimary(_slot);
    _fadesSeen = _mixer.completedFades();
    decoder(slot).post({DecoderCommand::Kind::Stop, {}, 0, false});
    _currentEnded = false;
    ++_crossfadeAborts;
    if (!_tailActive)
        _xfadePoll.stop();
}

// Every transport action calls this first: a fade in flight finishes now on
// the current track (tail cut), and an incoming track not yet current is
// dropped. Afterwards exactly one slot is live and the mixer reads it.
void PlaybackCoordinator::resolveCrossfade()
{
    _xfadeTimer.stop();
    if (_tailActive) {
        _mixer.cut(true);
        _mixer.setPrimary(_slot);
        _fadesSeen = _mixer.completedFades();
        _tailActive = false;
        decoder(1 - _slot).post({DecoderCommand::Kind::Stop, {}, 0, false});
    }
    abortIncoming();
    _currentEnded = false;
    _xfadePoll.stop();
}

} // namespace vb::ytmusic
