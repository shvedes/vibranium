#pragma once

// PipeWire transport and optional diagnostic null sinks. The process callback
// makes a bounded PCM copy and never takes the stream-lifetime mutex.
// Samples leave at unity gain: PipeWire/WirePlumber own the stream volume and
// mute through the graph props (the stream adapter applies them). The slider
// reads and writes that live stream node; there is no software level here.

#include "domain.h"
#include "mixer.h"

#include <QJsonObject>
#include <QString>

#include <array>
#include <atomic>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <thread>

namespace vb::ytmusic {

class PipeWireOut {
public:
    PipeWireOut(PcmMixer *mixer, std::atomic<qint64> *consumedFrames);
    ~PipeWireOut();

    PipeWireOut(const PipeWireOut &) = delete;
    PipeWireOut &operator=(const PipeWireOut &) = delete;

    void start(const QString &mode, const QString &mediaName);
    void stop();
    void setMediaName(const QString &name);
    void setActive(bool active);
    void discard(); // stop consumption and clear already submitted buffers

    bool beginDrain();
    bool running() const { return _running.load(); }
    bool drained() const { return _drained.load(); }
    bool available() const { return _outputState.load() != 0; }
    bool starved() const { return _starved.load(); }
    // Live stream-node Props mirror: UI level 0..1 (cubic scale).
    double volume() const { return double(_volume01.load()); }
    bool muted() const { return _muted.load(); }
    // Writes the live PipeWire stream node. False when no ready stream node
    // exists; the app never keeps a software level of its own.
    bool setVolume(double level);
    bool setMuted(bool muted);
    // WirePlumber's cubic UI scale: UI v -> linear channelVolumes v^3.
    static float linearFromLevel(double level);
    static double levelFromLinear(double linear);
    QString outputState() const
    {
        switch (_outputState.load()) {
        case 1: return QStringLiteral("ok");
        case 2: return QStringLiteral("diagnostic-null");
        default: return QStringLiteral("unavailable");
        }
    }
    QString backendName() const { return _backend; }
    qint64 underruns() const { return _underruns.load(); }
    // Output deadline evidence (see process): {callbacks, lateCallbacks,
    // ringUnderruns, worstCallbackGapMs, quantumFrames, rtProcess, nodeLatency}.
    QJsonObject diagnostics() const;
    // Pure rule, unit-tested: a callback interval above 1.5 quanta
    // (frames at 48 kHz) means the graph had to fill our slot with silence.
    static bool isLateCallback(qint64 gapNs, qsizetype frames)
    {
        return frames > 0 && gapNs * 2 > frames * 3LL * 1'000'000'000LL / kOutSampleRate;
    }
    // Called from control threads only. Set once before start.
    std::function<void()> onOutputChanged;

private:
#if defined(VB_YT_HAVE_PIPEWIRE)
    struct Impl;
    std::unique_ptr<Impl> setupPipeWire();
    static void teardownPipeWire(std::unique_ptr<Impl> impl);
    void runPipeWire();
    mutable std::mutex _streamMutex;
    Impl *_stream = nullptr; // protected by _streamMutex; worker owns connection
#endif
    void runNull(bool fast);
    void updateOutputState(int state);
    void updateStarved(bool starved);
    void updateVolumeState(float level, bool muted);
    void requestReconnect();
    void setIntent(bool active);

    PcmMixer *_ring; // the crossfade mixer over both decoder rings (mixer.h)
    std::atomic<qint64> *_consumed;
    std::thread _thread;
    std::mutex _waitMutex;
    std::condition_variable _wake;
    std::atomic<bool> _running{false};
    std::atomic<bool> _active{false};
    std::atomic<bool> _drained{false};
    std::atomic<bool> _starved{false};
    std::atomic<qint64> _underruns{0};
    void noteCallback(qsizetype frames);
    std::atomic<qint64> _lastCallbackNs{0};
    std::atomic<qint64> _callbacks{0};
    std::atomic<qint64> _lateCallbacks{0};
    std::atomic<qint64> _worstGapNs{0};
    std::atomic<qint64> _quantumFrames{0};

    // --- Glitch evidence ---------------------------------------
    // Written only by the RT process callback (atomics, no locks), read by
    // diagnostics. Each kind answers a different "where did the gap
    // come from" question:
    // nodeXrun PipeWire says OUR process missed the last deadline
    // (SPA_IO_CLOCK_FLAG_XRUN_RECOVER): scheduling on our side
    // graphXrun the graph's accumulated xrun time grew (spa_io_clock.xrun):
    // the driver/another node glitched, every stream heard it
    // quantumChange the graph quantum (cycle duration) changed, typically
    // when another app starts or stops audio
    // pcmGap a short (1-50 ms) run of digital silence between audible
    // samples inside the PCM WE produced: decoder/source side
    // ringUnderrun the ring had no PCM for this cycle (producer starvation)
    // lateCallback our own interval measurement (isLateCallback)
public:
    enum class Glitch : int { NodeXrun = 1, GraphXrun, QuantumChange, PcmGap, RingUnderrun, LateCallback };
    static const char *glitchName(Glitch kind);
    // Pure, unit-tested: feeds interleaved stereo frames to a zero-run
    // detector carried across calls; returns the length (frames) of each
    // completed short silent run that sat between audible samples.
    struct GapDetector {
        qsizetype zeroRun = 0;
        bool audibleBefore = false;
        template <typename OnGap>
        void feed(const float *samples, qsizetype frames, OnGap onGap)
        {
            for (qsizetype i = 0; i < frames; ++i) {
                const bool zero = samples[2 * i] == 0.0f && samples[2 * i + 1] == 0.0f;
                if (zero) {
                    ++zeroRun;
                    continue;
                }
                if (audibleBefore && zeroRun >= kMinGapFrames && zeroRun <= kMaxGapFrames)
                    onGap(zeroRun);
                zeroRun = 0;
                audibleBefore = true;
            }
        }
        void reset() { zeroRun = 0; audibleBefore = false; }
        static constexpr qsizetype kMinGapFrames = kOutSampleRate / 1000; // 1 ms
        static constexpr qsizetype kMaxGapFrames = kOutSampleRate / 20; // 50 ms
    };
private:
    void noteGlitch(Glitch kind, qint64 value);
    struct GlitchSlot {
        std::atomic<quint64> seq{0};
        std::atomic<int> kind{0};
        std::atomic<qint64> atNs{0};
        std::atomic<qint64> value{0};
        std::atomic<qint64> consumedFrames{0};
    };
    std::array<GlitchSlot, 32> _journal;
    std::atomic<quint64> _journalNext{0};
    std::atomic<qint64> _nodeXruns{0};
    std::atomic<qint64> _graphXrunFrames{0};
    std::atomic<qint64> _quantumChanges{0};
    std::atomic<qint64> _pcmGaps{0};
    std::atomic<qint64> _graphRate{0};
    // Scheduling of the thread that runs process: -1 unknown, else the
    // SCHED_* policy; and its priority. Sampled once per stream.
    std::atomic<int> _rtPolicy{-1};
    std::atomic<int> _rtPriority{0};
    // RT-thread-only state (never touched elsewhere while streaming).
    quint64 _lastGraphXrun = 0;
    quint64 _lastDuration = 0;
    GapDetector _gaps;
    std::atomic<int> _outputState{0};
    std::atomic<float> _volume01{1.0f};
    std::atomic<bool> _muted{false};
    bool _reconnect = false; // under _waitMutex
    QString _backend;
    QString _mediaName;
};

} // namespace vb::ytmusic
