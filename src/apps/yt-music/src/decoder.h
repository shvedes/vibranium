#pragma once

// One worker owns FFmpeg state. Urgent commands replace the pending
// command and interrupt blocking demux operations. Pause changes intent
// without interrupting or discarding a partially decoded packet.

#include "domain.h"
#include "readahead.h"
#include "ring.h"

#include <atomic>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <optional>
#include <thread>
#include <vector>

struct AVFormatContext;
struct AVCodecContext;
struct SwrContext;

namespace vb::ytmusic {

// Structured playback-failure classification, consumed by the
// coordinator's source recovery. Derived only from FFmpeg's own error
// codes (AVERROR_HTTP_* constants), never by parsing message strings, so
// the HTTP status is exact when FFmpeg knows it (403/401/404/400/429/5xx;
// other 4xx arrive with httpStatus 0). The decoder never reports
// `Expired`: expiry is the coordinator's judgment from the descriptor
// deadline, not something a socket can tell.
enum class FailKind { None, Expired, AccessDenied, Transport, Decode, Unsupported, Unknown };

struct DecoderEvent {
    enum class Kind { Opened, Anchor, Ended, Error } kind;
    quint64 generation = 0;
    double positionSec = 0; // Anchor
    qint64 playedAtConsumed = 0; // output frame count at the anchor
    QString code;
    QString message;
    FailKind failKind = FailKind::None; // Error
    int httpStatus = 0; // Error: exact HTTP status when FFmpeg exposed it
    double durationSec = 0; // Opened
    bool seekable = false;
};

struct DecoderCommand {
    enum class Kind { Open, Pause, Resume, Seek, Stop, Shutdown } kind;
    SourceDesc source;
    double positionSec = 0;
    bool wantPlay = true;
    quint64 generation = 0; // Seek
};

class Decoder {
public:
    Decoder(PcmRing *ring, std::atomic<qint64> *consumedFrames)
        : _ring(ring), _consumed(consumedFrames)
    {
    }
    ~Decoder() { shutdown(); }

    Decoder(const Decoder &) = delete;
    Decoder &operator=(const Decoder &) = delete;

    std::function<void(const DecoderEvent &)> onEvent;

    void start();
    void shutdown();
    bool running() const { return _thread.joinable(); }
    bool post(DecoderCommand cmd);
    bool interruptRequested() const;
    // Encoded audio buffered ahead of the demuxer, as playback time.
    // Any thread. 0 for local sources (the page cache is their buffer).
    qint64 compressedAheadMs() const;

private:
    void loop();
    void handleOpen(const SourceDesc &src);
    void handleSeek(double positionSec);
    void decodePump();
    void closeFormat();
    void fire(const DecoderEvent &ev);
    void fail(const QString &code, const QString &message,
              FailKind kind = FailKind::Unknown, int httpStatus = 0);
    bool waitForDecode(bool allowWhilePaused);
    bool pushSamples(const float *samples, qsizetype frames, double positionSec);

    PcmRing *_ring;
    std::atomic<qint64> *_consumed;
    std::function<void(const DecoderEvent &)> _onEvent;

    std::thread _thread;
    std::mutex _mutex;
    std::condition_variable _cv;
    std::optional<DecoderCommand> _next;
    std::atomic<bool> _interrupted{false};
    std::atomic<qint64> _aheadBytes{0};
    std::atomic<qint64> _aheadBitrate{0};
    bool _paused = false; // protected by _mutex

    // Worker-only, including interruptRequested, which FFmpeg calls
    // synchronously from the demux operation on this worker.
    qint64 _deadlineMs = 0;
    AVFormatContext *_fmt = nullptr;
    std::unique_ptr<ReadAhead> _readAhead; // network sources; outlives _fmt
    AVCodecContext *_codec = nullptr;
    SwrContext *_swr = nullptr;
    int _streamIndex = -1;
    quint64 _generation = 0;
    double _durationSec = 0;
    double _startSec = 0;
    double _seekTarget = -1;
    bool _anchored = false;
    bool _opened = false;
    std::vector<float> _conversion;
};

} // namespace vb::ytmusic
