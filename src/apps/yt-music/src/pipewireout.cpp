#include "pipewireout.h"

#include "domain.h"

#include <QJsonArray>

#include <array>
#include <chrono>
#include <sched.h>
#include <cstring>

#if defined(VB_YT_HAVE_PIPEWIRE)
extern "C" {
#include <pipewire/pipewire.h>
#include <spa/param/audio/format-utils.h>
#include <spa/node/io.h>
#include <spa/param/buffers.h>
#include <spa/pod/builder.h>
}
#endif

namespace vb::ytmusic {
namespace {

constexpr qsizetype kNullChunkFrames = kOutSampleRate / 100;
constexpr uint32_t kFrameBytes = kOutChannels * sizeof(float);
constexpr qsizetype kMaxOutputFrames = 8192;
static_assert(std::atomic<bool>::is_always_lock_free);
static_assert(std::atomic<qint64>::is_always_lock_free);
static_assert(std::atomic<float>::is_always_lock_free);

} // namespace

PipeWireOut::PipeWireOut(PcmMixer *mixer, std::atomic<qint64> *consumedFrames, std::atomic<float> *gain)
    : _ring(mixer), _consumed(consumedFrames), _gain(gain)
{
}

PipeWireOut::~PipeWireOut()
{
    stop();
}

void PipeWireOut::scaleSamples(float *samples, qsizetype frames) const
{
    const float gain = _gain->load(std::memory_order_relaxed);
    if (gain != 1.0f) {
        for (qsizetype i = 0; i < frames * kOutChannels; ++i)
            samples[i] *= gain;
    }
}

void PipeWireOut::updateOutputState(int state)
{
    if (_outputState.exchange(state) != state && onOutputChanged)
        onOutputChanged();
}

void PipeWireOut::updateStarved(bool starved)
{
    if (_starved.exchange(starved) != starved && onOutputChanged)
        onOutputChanged();
}

void PipeWireOut::noteCallback(qsizetype frames)
{
    // RT-safe: clock read + atomics only. frames == 0 marks an idle
    // callback (inactive or nothing requested), which also resets the
    // interval so pauses are never counted as late callbacks.
    const qint64 now = std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
    const qint64 previous = _lastCallbackNs.exchange(frames > 0 ? now : 0, std::memory_order_relaxed);
    if (frames <= 0)
        return;
    _callbacks.fetch_add(1, std::memory_order_relaxed);
    _quantumFrames.store(frames, std::memory_order_relaxed);
    if (previous <= 0)
        return;
    const qint64 gap = now - previous;
    if (isLateCallback(gap, frames)) {
        _lateCallbacks.fetch_add(1, std::memory_order_relaxed);
        noteGlitch(Glitch::LateCallback, gap / 1000000);
    }
    qint64 worst = _worstGapNs.load(std::memory_order_relaxed);
    while (gap > worst && !_worstGapNs.compare_exchange_weak(worst, gap, std::memory_order_relaxed)) {
    }
}

const char *PipeWireOut::glitchName(Glitch kind)
{
    switch (kind) {
    case Glitch::NodeXrun: return "nodeXrun";
    case Glitch::GraphXrun: return "graphXrun";
    case Glitch::QuantumChange: return "quantumChange";
    case Glitch::PcmGap: return "pcmGap";
    case Glitch::RingUnderrun: return "ringUnderrun";
    case Glitch::LateCallback: return "lateCallback";
    }
    return "unknown";
}

void PipeWireOut::noteGlitch(Glitch kind, qint64 value)
{
    // RT-safe: atomics only. Counters first, then one journal slot whose
    // seq is published last so a concurrent reader can detect a torn slot.
    switch (kind) {
    case Glitch::NodeXrun: _nodeXruns.fetch_add(1, std::memory_order_relaxed); break;
    case Glitch::GraphXrun: _graphXrunFrames.fetch_add(value, std::memory_order_relaxed); break;
    case Glitch::QuantumChange: _quantumChanges.fetch_add(1, std::memory_order_relaxed); break;
    case Glitch::PcmGap: _pcmGaps.fetch_add(1, std::memory_order_relaxed); break;
    default: break;
    }
    const quint64 n = _journalNext.fetch_add(1, std::memory_order_relaxed);
    GlitchSlot &slot = _journal[n % _journal.size()];
    slot.seq.store(0, std::memory_order_relaxed);
    slot.kind.store(int(kind), std::memory_order_relaxed);
    slot.atNs.store(std::chrono::duration_cast<std::chrono::nanoseconds>(
                        std::chrono::steady_clock::now().time_since_epoch()).count(),
                    std::memory_order_relaxed);
    slot.value.store(value, std::memory_order_relaxed);
    slot.consumedFrames.store(_consumed->load(std::memory_order_relaxed), std::memory_order_relaxed);
    slot.seq.store(n + 1, std::memory_order_release);
}

QJsonObject PipeWireOut::diagnostics() const
{
    // Journal, newest first: {kind, agoSec, value, outputSec}. `value` is
    // frames for pcmGap/ringUnderrun/graphXrun (at the graph rate for
    // graphXrun), the new quantum for quantumChange, ms for lateCallback.
    const qint64 now = std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
    QJsonArray events;
    const quint64 next = _journalNext.load(std::memory_order_acquire);
    for (quint64 i = next; i > 0 && next - i < _journal.size(); --i) {
        const GlitchSlot &slot = _journal[(i - 1) % _journal.size()];
        const quint64 seq = slot.seq.load(std::memory_order_acquire);
        if (seq != i)
            continue; // overwritten or being written
        const int kind = slot.kind.load(std::memory_order_relaxed);
        events.append(QJsonObject{
            {QStringLiteral("kind"), QString::fromLatin1(glitchName(Glitch(kind)))},
            {QStringLiteral("agoSec"), double(now - slot.atNs.load(std::memory_order_relaxed)) / 1e9},
            {QStringLiteral("value"), double(slot.value.load(std::memory_order_relaxed))},
            {QStringLiteral("outputSec"), double(slot.consumedFrames.load(std::memory_order_relaxed)) / kOutSampleRate}});
    }
    return {{QStringLiteral("callbacks"), double(_callbacks.load())},
            {QStringLiteral("nodeXruns"), double(_nodeXruns.load())},
            {QStringLiteral("graphXrunFrames"), double(_graphXrunFrames.load())},
            {QStringLiteral("graphRate"), double(_graphRate.load())},
            {QStringLiteral("quantumChanges"), double(_quantumChanges.load())},
            {QStringLiteral("pcmGaps"), double(_pcmGaps.load())},
            {QStringLiteral("realtimeThread"), _rtPolicy.load() == SCHED_FIFO || _rtPolicy.load() == SCHED_RR},
            {QStringLiteral("realtimePriority"), _rtPriority.load()},
            {QStringLiteral("events"), events},
            {QStringLiteral("lateCallbacks"), double(_lateCallbacks.load())},
            {QStringLiteral("ringUnderruns"), double(_underruns.load())},
            {QStringLiteral("worstCallbackGapMs"), double(_worstGapNs.load()) / 1e6},
            {QStringLiteral("quantumFrames"), double(_quantumFrames.load())},
            {QStringLiteral("rtProcess"), _backend == QLatin1String("pipewire")},
            {QStringLiteral("nodeLatency"), QStringLiteral("2048/48000")}};
}

void PipeWireOut::requestReconnect()
{
    {
        std::lock_guard lock(_waitMutex);
        _reconnect = true;
    }
    _wake.notify_one();
}

#if defined(VB_YT_HAVE_PIPEWIRE)
struct PipeWireOut::Impl {
    explicit Impl(PipeWireOut *out) : owner(out) {}
    PipeWireOut *owner;
    pw_thread_loop *loop = nullptr;
    pw_context *context = nullptr;
    pw_core *core = nullptr;
    pw_stream *stream = nullptr;
    spa_hook streamHook{};
    pw_stream_events streamEvents{};
    bool started = false;
    // Read by process on PipeWire's realtime data thread, written under
    // the thread-loop lock on the loop thread: must be atomic.
    std::atomic<bool> draining{false};
    // Graph position/clock, handed to us by io_changed (SPA_IO_Position).
    std::atomic<spa_io_position *> position{nullptr};

    static void ioChanged(void *data, uint32_t id, void *area, uint32_t size)
    {
        auto *self = static_cast<Impl *>(data);
        if (id == SPA_IO_Position)
            self->position.store(size >= sizeof(spa_io_position) ? static_cast<spa_io_position *>(area) : nullptr,
                                 std::memory_order_release);
    }

    // Reads the graph clock once per cycle (RT-safe: plain loads).
    static void observeClock(Impl *self, PipeWireOut *owner)
    {
        const spa_io_position *pos = self->position.load(std::memory_order_acquire);
        if (!pos)
            return;
        const spa_io_clock &clock = pos->clock;
        if (clock.flags & SPA_IO_CLOCK_FLAG_XRUN_RECOVER)
            owner->noteGlitch(Glitch::NodeXrun, 0);
        if (clock.rate.denom > 0)
            owner->_graphRate.store(clock.rate.denom, std::memory_order_relaxed);
        if (owner->_lastGraphXrun != 0 && clock.xrun > owner->_lastGraphXrun)
            owner->noteGlitch(Glitch::GraphXrun, qint64(clock.xrun - owner->_lastGraphXrun));
        owner->_lastGraphXrun = clock.xrun > 0 ? clock.xrun : 1; // 1 marks "seen"
        if (owner->_lastDuration != 0 && clock.duration != owner->_lastDuration)
            owner->noteGlitch(Glitch::QuantumChange, qint64(clock.duration));
        owner->_lastDuration = clock.duration;
    }

    static void stateChanged(void *data, pw_stream_state, pw_stream_state state, const char *)
    {
        auto *self = static_cast<Impl *>(data);
        switch (state) {
        case PW_STREAM_STATE_PAUSED:
        case PW_STREAM_STATE_STREAMING:
            self->owner->updateOutputState(1);
            break;
        case PW_STREAM_STATE_ERROR:
        case PW_STREAM_STATE_UNCONNECTED:
            self->owner->updateOutputState(0);
            self->owner->requestReconnect();
            break;
        case PW_STREAM_STATE_CONNECTING:
            break;
        }
    }

    static void paramChanged(void *data, uint32_t id, const spa_pod *param)
    {
        if (id != SPA_PARAM_Format || !param)
            return;
        auto *self = static_cast<Impl *>(data);
        spa_audio_info_raw info{};
        if (spa_format_audio_raw_parse(param, &info) < 0 || info.format != SPA_AUDIO_FORMAT_F32_LE
            || info.rate != kOutSampleRate || info.channels != kOutChannels) {
            self->owner->updateOutputState(0);
            self->owner->requestReconnect();
            return;
        }
        alignas(8) uint8_t storage[512];
        spa_pod_builder builder = SPA_POD_BUILDER_INIT(storage, sizeof(storage));
        const auto *buffers = static_cast<const spa_pod *>(spa_pod_builder_add_object(
            &builder, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
            SPA_PARAM_BUFFERS_stride, SPA_POD_Int(kFrameBytes),
            SPA_PARAM_BUFFERS_blocks, SPA_POD_Int(1)));
        pw_stream_update_params(self->stream, &buffers, 1);
    }

    static void onDrained(void *data)
    {
        auto *self = static_cast<Impl *>(data);
        if (self->draining)
            self->owner->_drained.store(true);
    }

    // Runs on PipeWire's realtime data thread (PW_STREAM_FLAG_RT_PROCESS):
    // no locks, allocation, logging or Qt. Only the lock-free ring (its
    // flush gate is tried once), atomics and pw_stream buffer calls.
    //
    // Deadline accounting (diagnostics.audio): a callback arriving more
    // than 1.5 quanta after the previous one means we were not scheduled
    // in time and the graph played silence for us. That is the
    // "milliseconds of silence" failure mode, and it is distinct from
    // ring starvation (_underruns: the ring had no PCM to give).
    static void process(void *data)
    {
        auto *self = static_cast<Impl *>(data);
        auto *owner = self->owner;
        if (self->draining.load(std::memory_order_relaxed)) {
            owner->_lastCallbackNs.store(0, std::memory_order_relaxed);
            return;
        }
        pw_buffer *buffer = pw_stream_dequeue_buffer(self->stream);
        if (!buffer)
            return;
        buffer->size = 0;
        spa_buffer *spa = buffer->buffer;
        if (!spa || !spa->n_datas || !spa->datas || !spa->datas[0].data || !spa->datas[0].chunk) {
            pw_stream_queue_buffer(self->stream, buffer);
            return;
        }

        spa_data &plane = spa->datas[0];
        auto *dest = static_cast<float *>(plane.data);
        qsizetype want = qMin<qsizetype>(plane.maxsize / kFrameBytes, kMaxOutputFrames);
        if (buffer->requested > 0)
            want = qsizetype(qMin<uint64_t>(uint64_t(want), buffer->requested));
        const bool active = want > 0 && owner->_active.load(std::memory_order_relaxed);
        owner->noteCallback(active ? want : 0);
        observeClock(self, owner);
        if (owner->_rtPolicy.load(std::memory_order_relaxed) < 0) {
            // One syscall on the first callback: did PipeWire's module-rt
            // actually give our data thread realtime scheduling?
            sched_param param{};
            // PipeWire sets SCHED_FIFO | SCHED_RESET_ON_FORK: mask the flag.
            const int policy = sched_getscheduler(0) & ~SCHED_RESET_ON_FORK;
            if (policy >= 0 && sched_getparam(0, &param) == 0)
                owner->_rtPriority.store(param.sched_priority, std::memory_order_relaxed);
            owner->_rtPolicy.store(policy < 0 ? 0 : policy, std::memory_order_relaxed);
        }
        plane.chunk->offset = 0;
        plane.chunk->stride = kFrameBytes;
        plane.chunk->size = 0;
        qsizetype mediaFrames = 0;
        if (active) {
            mediaFrames = owner->_ring->read(dest, want);
            // Silence inside the PCM we produced (before gain, which
            // cannot create zeros): evidence for a decoder/source gap.
            owner->_gaps.feed(dest, mediaFrames,
                              [owner](qsizetype frames) { owner->noteGlitch(Glitch::PcmGap, frames); });
            owner->scaleSamples(dest, mediaFrames);
            if (mediaFrames < want) {
                owner->_gaps.reset();
                owner->noteGlitch(Glitch::RingUnderrun, want - mediaFrames);
                std::memset(dest + mediaFrames * kOutChannels, 0,
                            size_t(want - mediaFrames) * kFrameBytes);
                owner->_underruns.fetch_add(1, std::memory_order_relaxed);
            }
            plane.chunk->size = uint32_t(want * kFrameBytes);
            buffer->size = uint64_t(want);
        }
        if (pw_stream_queue_buffer(self->stream, buffer) >= 0 && mediaFrames > 0)
            owner->_consumed->fetch_add(mediaFrames, std::memory_order_relaxed);
    }
};

std::unique_ptr<PipeWireOut::Impl> PipeWireOut::setupPipeWire()
{
    auto connection = std::make_unique<Impl>(this);
    connection->loop = pw_thread_loop_new("vb-app-yt-music", nullptr);
    if (!connection->loop)
        return connection;
    connection->context = pw_context_new(pw_thread_loop_get_loop(connection->loop), nullptr, 0);
    if (!connection->context)
        return connection;
    connection->core = pw_context_connect(connection->context, nullptr, 0);
    if (!connection->core)
        return connection;

    QByteArray name;
    {
        std::lock_guard lock(_streamMutex);
        name = _mediaName.toUtf8();
    }
    auto *properties = pw_properties_new(
        PW_KEY_MEDIA_TYPE, "Audio",
        PW_KEY_MEDIA_CATEGORY, "Playback",
        PW_KEY_MEDIA_ROLE, "Music",
        PW_KEY_APP_NAME, "YouTube Music",
        PW_KEY_MEDIA_NAME, name.constData(),
        // A music player, not a low-latency instrument: ask for a ~43 ms
        // quantum when we are the only client (fewer wakeups, more slack).
        // The graph still runs smaller quanta when another client needs
        // them; this is a request, not a lock.
        PW_KEY_NODE_LATENCY, "2048/48000",
        nullptr);
    connection->stream = pw_stream_new(connection->core, "vb-app-yt-music", properties);
    if (!connection->stream)
        return connection;
    connection->streamEvents.version = PW_VERSION_STREAM_EVENTS;
    connection->streamEvents.state_changed = Impl::stateChanged;
    connection->streamEvents.param_changed = Impl::paramChanged;
    connection->streamEvents.process = Impl::process;
    connection->streamEvents.io_changed = Impl::ioChanged;
    connection->streamEvents.drained = Impl::onDrained;
    pw_stream_add_listener(connection->stream, &connection->streamHook,
                           &connection->streamEvents, connection.get());

    alignas(8) uint8_t podStorage[1024];
    spa_pod_builder b = SPA_POD_BUILDER_INIT(podStorage, sizeof(podStorage));
    spa_audio_info_raw audio{};
    audio.format = SPA_AUDIO_FORMAT_F32_LE;
    audio.rate = kOutSampleRate;
    audio.channels = kOutChannels;
    audio.position[0] = SPA_AUDIO_CHANNEL_FL;
    audio.position[1] = SPA_AUDIO_CHANNEL_FR;
    const auto *format = spa_format_audio_raw_build(&b, SPA_PARAM_EnumFormat, &audio);
    // RT_PROCESS: process runs on PipeWire's realtime data thread, not
    // on the normal-priority thread loop, so a busy desktop cannot make us
    // miss graph deadlines (each miss is a quantum of audible silence).
    const auto flags = static_cast<pw_stream_flags>(PW_STREAM_FLAG_AUTOCONNECT
        | PW_STREAM_FLAG_MAP_BUFFERS | PW_STREAM_FLAG_INACTIVE | PW_STREAM_FLAG_RT_PROCESS);
    if (pw_stream_connect(connection->stream, PW_DIRECTION_OUTPUT, PW_ID_ANY, flags,
                          &format, 1) < 0)
        return connection;
    connection->started = pw_thread_loop_start(connection->loop) == 0;
    return connection;
}

void PipeWireOut::teardownPipeWire(std::unique_ptr<Impl> connection)
{
    if (connection->started)
        pw_thread_loop_stop(connection->loop);
    if (connection->stream)
        pw_stream_destroy(connection->stream);
    if (connection->core)
        pw_core_disconnect(connection->core);
    if (connection->context)
        pw_context_destroy(connection->context);
    if (connection->loop)
        pw_thread_loop_destroy(connection->loop);
}

void PipeWireOut::runPipeWire()
{
    using Clock = std::chrono::steady_clock;
    using namespace std::chrono_literals;
    pw_init(nullptr, nullptr);
    while (_running.load()) {
        {
            std::lock_guard lock(_waitMutex);
            _reconnect = false;
        }
        auto connection = setupPipeWire();
        if (connection->started) {
            {
                std::lock_guard lock(_streamMutex);
                _stream = connection.get();
                pw_thread_loop_lock(_stream->loop);
                pw_stream_set_active(_stream->stream, _active.load());
                const auto name = _mediaName.toUtf8();
                const spa_dict_item items[] = {{PW_KEY_MEDIA_NAME, name.constData()}};
                const spa_dict properties = SPA_DICT_INIT(items, 1);
                pw_stream_update_properties(_stream->stream, &properties);
                pw_thread_loop_unlock(_stream->loop);
            }
            auto lastProgress = Clock::now();
            qint64 lastConsumed = _consumed->load(std::memory_order_relaxed);
            {
                std::unique_lock lock(_waitMutex);
                while (_running.load() && !_reconnect) {
                    if (!_active.load()) {
                        _wake.wait(lock);
                        lastProgress = Clock::now();
                        continue;
                    }
                    // State/error callbacks handle ordinary disconnects.
                    // A watchdog is armed only when expecting audio output.
                    _wake.wait_for(lock, 250ms);
                    const auto consumed = _consumed->load(std::memory_order_relaxed);
                    const bool active = _active.load();
                    const bool empty = _ring->availableFrames() == 0;
                    updateStarved(active && empty && consumed == lastConsumed);
                    if (!active || empty || consumed != lastConsumed) {
                        lastProgress = Clock::now();
                        lastConsumed = consumed;
                    } else if (Clock::now() - lastProgress >= 3s) {
                        break;
                    }
                }
            }
            {
                std::lock_guard lock(_streamMutex);
                _stream = nullptr;
            }
        }
        teardownPipeWire(std::move(connection));
        updateOutputState(0);
        updateStarved(false);
        std::unique_lock lock(_waitMutex);
        _wake.wait_for(lock, 2s, [this] { return !_running.load(); });
    }
    pw_deinit();
}
#endif

void PipeWireOut::start(const QString &mode, const QString &mediaName)
{
    stop();
    _mediaName = mediaName;
    _active.store(false);
    _drained.store(false);
    if (mode == QLatin1String("null") || mode == QLatin1String("null-fast")) {
        _backend = mode;
        _running.store(true);
        updateOutputState(2);
        const bool fast = mode == QLatin1String("null-fast");
        _thread = std::thread([this, fast] { runNull(fast); });
        return;
    }
    _backend = QStringLiteral("pipewire");
#if defined(VB_YT_HAVE_PIPEWIRE)
    _running.store(true);
    _thread = std::thread([this] { runPipeWire(); });
#else
    _backend = QStringLiteral("unavailable(not-compiled)");
#endif
}

void PipeWireOut::stop()
{
    if (!_thread.joinable())
        return;
    {
        std::lock_guard lock(_waitMutex);
        _running.store(false);
    }
    _wake.notify_one();
    _thread.join();
    updateOutputState(0);
}

void PipeWireOut::setMediaName(const QString &name)
{
#if defined(VB_YT_HAVE_PIPEWIRE)
    std::lock_guard lock(_streamMutex);
    _mediaName = name;
    if (_stream) {
        const QByteArray utf8 = name.toUtf8();
        const spa_dict_item items[] = {{PW_KEY_MEDIA_NAME, utf8.constData()}};
        const spa_dict properties = SPA_DICT_INIT(items, 1);
        pw_thread_loop_lock(_stream->loop);
        pw_stream_update_properties(_stream->stream, &properties);
        pw_thread_loop_unlock(_stream->loop);
    }
#else
    Q_UNUSED(name)
#endif
}

void PipeWireOut::setIntent(bool active)
{
    {
        std::lock_guard lock(_waitMutex);
        _active.store(active);
        if (!active)
            updateStarved(false);
    }
    _wake.notify_one();
}

void PipeWireOut::setActive(bool active)
{
    if (_active.load() == active)
        return;
    setIntent(active);
#if defined(VB_YT_HAVE_PIPEWIRE)
    std::lock_guard lock(_streamMutex);
    if (_stream) {
        pw_thread_loop_lock(_stream->loop);
        pw_stream_set_active(_stream->stream, active);
        pw_thread_loop_unlock(_stream->loop);
    }
#endif
}

void PipeWireOut::discard()
{
    setIntent(false);
    _drained.store(false);
#if defined(VB_YT_HAVE_PIPEWIRE)
    std::lock_guard lock(_streamMutex);
    if (_stream) {
        pw_thread_loop_lock(_stream->loop);
        _stream->draining.store(false);
        pw_stream_set_active(_stream->stream, false);
        pw_stream_flush(_stream->stream, false);
        pw_thread_loop_unlock(_stream->loop);
    }
#endif
}

bool PipeWireOut::beginDrain()
{
#if defined(VB_YT_HAVE_PIPEWIRE)
    std::lock_guard lock(_streamMutex);
    if (_stream && _outputState.load() == 1) {
        pw_thread_loop_lock(_stream->loop);
        if (!_stream->draining.load()) {
            _drained.store(false);
            _stream->draining.store(true);
            if (pw_stream_flush(_stream->stream, true) < 0)
                _stream->draining.store(false);
        }
        const bool draining = _stream->draining.load();
        pw_thread_loop_unlock(_stream->loop);
        return draining;
    }
#endif
    return false;
}

void PipeWireOut::runNull(bool fast)
{
    using namespace std::chrono_literals;
    std::array<float, kMaxOutputFrames * kOutChannels> samples;
    std::unique_lock lock(_waitMutex);
    while (_running.load()) {
        _wake.wait(lock, [this] { return !_running.load() || _active.load(); });
        if (!_running.load())
            break;
        // Hold the diagnostic-only lock across read and counter updates
        // so discard synchronizes with an already-started null read.
        const qsizetype n = _ring->read(samples.data(), fast ? kMaxOutputFrames : kNullChunkFrames);
        _consumed->fetch_add(n, std::memory_order_relaxed);
        if (!fast || n == 0)
            _wake.wait_for(lock, fast ? 1ms : 10ms);
    }
}

} // namespace vb::ytmusic
