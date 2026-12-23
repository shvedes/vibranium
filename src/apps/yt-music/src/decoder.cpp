#include "decoder.h"

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/log.h>
#include <libswresample/swresample.h>
}

#include <QFile>
#include <QUrl>

#include <cmath>
#include <memory>

namespace vb::ytmusic {
namespace {

struct FrameDeleter { void operator()(AVFrame *f) const { av_frame_free(&f); } };
using FramePtr = std::unique_ptr<AVFrame, FrameDeleter>;
struct PacketDeleter { void operator()(AVPacket *p) const { av_packet_free(&p); } };
using PacketPtr = std::unique_ptr<AVPacket, PacketDeleter>;

constexpr qint64 kIoDeadlineMs = 10000;
constexpr int kMaxConvertFrames = 2 * kOutSampleRate;
constexpr int kMaxConsecutiveCodecErrors = 32;
constexpr int kMaxPacketsWithoutPcm = 32768;

int interruptCb(void *opaque)
{
    return static_cast<Decoder *>(opaque)->interruptRequested() ? 1 : 0;
}

qint64 nowMs()
{
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

QString avErr(int err)
{
    char buf[AV_ERROR_MAX_STRING_SIZE] = {};
    av_strerror(err, buf, sizeof(buf));
    return QString::fromUtf8(buf);
}

// Structured classification from FFmpeg's own error codes only.
struct Classified { FailKind kind; int httpStatus; };
Classified classifyIoError(int err)
{
    switch (err) {
    case AVERROR_HTTP_FORBIDDEN: return {FailKind::AccessDenied, 403};
    case AVERROR_HTTP_UNAUTHORIZED: return {FailKind::AccessDenied, 401};
    case AVERROR_HTTP_NOT_FOUND: return {FailKind::AccessDenied, 404};
    case AVERROR_HTTP_BAD_REQUEST: return {FailKind::AccessDenied, 400};
    case AVERROR_HTTP_TOO_MANY_REQUESTS: return {FailKind::Transport, 429};
    case AVERROR_HTTP_OTHER_4XX: return {FailKind::AccessDenied, 0};
    case AVERROR_HTTP_SERVER_ERROR: return {FailKind::Transport, 500};
    default: return {FailKind::Transport, 0};
    }
}

bool validSource(const SourceDesc &source)
{
    const QUrl url(source.url);
    if (!url.isValid() || source.url.contains(QChar::Null)
        || source.url.contains(QLatin1Char('\r')) || source.url.contains(QLatin1Char('\n')))
        return false;
    if (url.isLocalFile())
        return source.trustedLocal && url.host().isEmpty()
            && url.toLocalFile().startsWith(QLatin1Char('/'));
    return (url.scheme() == QLatin1String("http") || url.scheme() == QLatin1String("https"))
        && !url.host().isEmpty() && url.userInfo().isEmpty();
}

} // namespace

bool Decoder::interruptRequested() const
{
    return _interrupted.load(std::memory_order_relaxed)
        || (_deadlineMs > 0 && nowMs() >= _deadlineMs);
}

qint64 Decoder::compressedAheadMs() const
{
    const qint64 bitrate = _aheadBitrate.load(std::memory_order_relaxed);
    const qint64 bytes = _aheadBytes.load(std::memory_order_relaxed);
    return bitrate > 0 ? bytes * 8000 / bitrate : 0;
}

void Decoder::start()
{
    if (_thread.joinable())
        return;
    // FFmpeg's protocol logs can contain credential-bearing source URLs.
    // The dedicated daemon publishes structured errors instead.
    static std::once_flag logging;
    std::call_once(logging, [] { av_log_set_level(AV_LOG_QUIET); });
    _onEvent = onEvent;
    _thread = std::thread([this] { loop(); });
}

void Decoder::shutdown()
{
    if (!_thread.joinable())
        return;
    post({DecoderCommand::Kind::Shutdown, {}, 0, false});
    _thread.join();
}

bool Decoder::post(DecoderCommand cmd)
{
    if (!_thread.joinable())
        return false;
    {
        std::lock_guard lock(_mutex);
        switch (cmd.kind) {
        case DecoderCommand::Kind::Pause:
            _paused = true;
            break;
        case DecoderCommand::Kind::Resume:
            _paused = false;
            break;
        case DecoderCommand::Kind::Open:
            _paused = !cmd.wantPlay;
            [[fallthrough]];
        case DecoderCommand::Kind::Seek:
        case DecoderCommand::Kind::Stop:
        case DecoderCommand::Kind::Shutdown:
            _next = std::move(cmd);
            _interrupted.store(true, std::memory_order_relaxed);
            break;
        }
    }
    _cv.notify_one();
    return true;
}

void Decoder::fire(const DecoderEvent &ev)
{
    if (_onEvent && !_interrupted.load(std::memory_order_relaxed))
        _onEvent(ev);
}

void Decoder::fail(const QString &code, const QString &message, FailKind kind, int httpStatus)
{
    DecoderEvent ev;
    ev.kind = DecoderEvent::Kind::Error;
    ev.generation = _generation;
    ev.code = code;
    ev.message = message;
    ev.failKind = kind;
    ev.httpStatus = httpStatus;
    fire(ev);
}

void Decoder::closeFormat()
{
    swr_free(&_swr);
    avcodec_free_context(&_codec);
    avformat_close_input(&_fmt);
    // After the demuxer: it reads through the read-ahead's AVIO context.
    _readAhead.reset();
    _aheadBitrate.store(0, std::memory_order_relaxed);
    _streamIndex = -1;
    _opened = false;
}

void Decoder::loop()
{
    for (;;) {
        DecoderCommand cmd;
        {
            std::unique_lock lock(_mutex);
            _cv.wait(lock, [this] { return _next.has_value(); });
            cmd = std::move(*_next);
            _next.reset();
            _interrupted.store(false, std::memory_order_relaxed);
        }
        _deadlineMs = 0;
        switch (cmd.kind) {
        case DecoderCommand::Kind::Shutdown:
            closeFormat();
            return;
        case DecoderCommand::Kind::Open:
            closeFormat();
            _ring->flush();
            _generation = cmd.source.generation;
            _seekTarget = -1;
            _anchored = false;
            handleOpen(cmd.source);
            if (_opened)
                decodePump();
            break;
        case DecoderCommand::Kind::Seek:
            _generation = cmd.generation;
            handleSeek(cmd.positionSec);
            break;
        case DecoderCommand::Kind::Stop:
            closeFormat();
            _ring->flush();
            break;
        case DecoderCommand::Kind::Pause:
        case DecoderCommand::Kind::Resume:
            break;
        }
    }
}

void Decoder::handleOpen(const SourceDesc &source)
{
    if (!validSource(source)) {
        fail(QStringLiteral("invalid-source"), QStringLiteral("Invalid media source"), FailKind::Unsupported);
        return;
    }
    auto *format = avformat_alloc_context();
    if (!format) {
        fail(QStringLiteral("nomem"), QStringLiteral("Could not allocate format context"), FailKind::Unknown);
        return;
    }
    format->interrupt_callback = {interruptCb, this};
    format->max_streams = 32;
    AVDictionary *opts = nullptr;
    av_dict_set(&opts, "rw_timeout", "10000000", 0);
    av_dict_set(&opts, "timeout", "10000000", 0);
    const QUrl url(source.url);
    const bool local = url.isLocalFile();
    const char *protocols = local ? "file"
        : url.scheme() == QLatin1String("https") ? "https,tcp,tls" : "http,https,tcp,tls";
    av_dict_set(&opts, "protocol_whitelist", protocols, 0);
    if (!source.headers.isEmpty()) {
        QByteArray headers;
        for (const QString &header : source.headers) {
            if (header.indexOf(QLatin1Char(':')) < 1
                || header.contains(QLatin1Char('\r')) || header.contains(QLatin1Char('\n'))
                || header.contains(QChar::Null)) {
                av_dict_free(&opts);
                avformat_free_context(format);
                fail(QStringLiteral("invalid-source"), QStringLiteral("Invalid media request headers"), FailKind::Unsupported);
                return;
            }
            headers += header.toUtf8() + "\r\n";
        }
        av_dict_set(&opts, "headers", headers.constData(), 0);
    }

    _deadlineMs = nowMs() + kIoDeadlineMs;
    const QByteArray input = local ? "file:" + QFile::encodeName(url.toLocalFile())
                                   : url.toEncoded();
    int err = 0;
    if (!local) {
        // Network: the demuxer reads from a compressed read-ahead that
        // owns the connection (protocol options apply there).
        err = ReadAhead::open(input.constData(), opts, &interruptCb, this,
                              readAheadBudget(source.bitrate), &_aheadBytes, _readAhead);
        av_dict_free(&opts);
        if (err < 0) {
            avformat_free_context(format);
            const Classified oc = classifyIoError(err);
            fail(QStringLiteral("open-failed"),
                 QStringLiteral("Could not open media source: ") + avErr(err), oc.kind,
                 oc.httpStatus);
            _readAhead.reset();
            return;
        }
        format->pb = _readAhead->avio();
        format->flags |= AVFMT_FLAG_CUSTOM_IO;
    }
    av_dict_set(&opts, "format_whitelist", "aac,matroska,mp3,mov,ogg,wav,webm", 0);
    err = avformat_open_input(&format, input.constData(), nullptr, &opts);
    av_dict_free(&opts);
    _fmt = format; // null on failure: avformat_open_input freed it
    if (err < 0) {
        const Classified oc = classifyIoError(err);
        fail(QStringLiteral("open-failed"),
             QStringLiteral("Could not open media source: ") + avErr(err), oc.kind,
             oc.httpStatus);
        closeFormat();
        return;
    }
    for (unsigned int i = 0; i < format->nb_streams; ++i) {
        if (format->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_VIDEO)
            format->streams[i]->discard = AVDISCARD_ALL;
    }
    err = avformat_find_stream_info(format, nullptr);
    _deadlineMs = 0;
    if (err < 0) {
        const Classified pc = classifyIoError(err);
        fail(QStringLiteral("probe-failed"),
             QStringLiteral("Could not read media stream information: ") + avErr(err), pc.kind,
             pc.httpStatus);
        closeFormat();
        return;
    }

    const AVCodec *decoder = nullptr;
    _streamIndex = av_find_best_stream(format, AVMEDIA_TYPE_AUDIO, -1, -1, &decoder, 0);
    if (_streamIndex < 0) {
        fail(QStringLiteral("no-audio"), QStringLiteral("No decodable audio stream"), FailKind::Unsupported);
        closeFormat();
        return;
    }
    for (unsigned int i = 0; i < format->nb_streams; ++i) {
        if (int(i) != _streamIndex)
            format->streams[i]->discard = AVDISCARD_ALL;
    }
    const AVStream *stream = format->streams[_streamIndex];
    if (stream->time_base.num <= 0 || stream->time_base.den <= 0) {
        fail(QStringLiteral("invalid-audio"), QStringLiteral("Invalid media time base"), FailKind::Unsupported);
        closeFormat();
        return;
    }
    _codec = avcodec_alloc_context3(decoder);
    if (!_codec || avcodec_parameters_to_context(_codec, stream->codecpar) < 0) {
        fail(QStringLiteral("codec-open"), QStringLiteral("Could not allocate the audio decoder"), FailKind::Decode);
        closeFormat();
        return;
    }
    constexpr int kMaxInputSamples = 32 * kMaxConvertFrames;
    _codec->max_samples = kMaxInputSamples;
    _codec->thread_count = 1;
    _codec->pkt_timebase = stream->time_base;
    if (avcodec_open2(_codec, decoder, nullptr) < 0) {
        fail(QStringLiteral("codec-open"), QStringLiteral("Could not initialize the audio decoder"), FailKind::Decode);
        closeFormat();
        return;
    }

    _startSec = stream->start_time != AV_NOPTS_VALUE
        ? double(stream->start_time) * av_q2d(stream->time_base)
        : (format->start_time != AV_NOPTS_VALUE
               ? double(format->start_time) / AV_TIME_BASE : 0);
    _durationSec = stream->duration != AV_NOPTS_VALUE
        ? double(stream->duration) * av_q2d(stream->time_base)
        : (format->duration != AV_NOPTS_VALUE ? double(format->duration) / AV_TIME_BASE : 0);
    if (_durationSec <= 0)
        _durationSec = source.durationSec;
    if (_readAhead) {
        const qint64 bitrate = format->bit_rate > 0 ? format->bit_rate
            : stream->codecpar->bit_rate > 0 ? stream->codecpar->bit_rate
                                             : source.bitrate;
        _aheadBitrate.store(bitrate, std::memory_order_relaxed);
    }
    const bool seekable = source.seekable && format->pb
        && (format->pb->seekable & AVIO_SEEKABLE_NORMAL);

    if (source.startPositionSec > 0 && seekable) {
        // Recovery/resume entry point: land at the requested position
        // before the first packet so the existing seek-trim and
        // anchor logic applies unchanged (generation preserved).
        const double pts = (source.startPositionSec + _startSec) / av_q2d(stream->time_base);
        _deadlineMs = nowMs() + kIoDeadlineMs;
        const int serr = avformat_seek_file(format, _streamIndex, INT64_MIN, int64_t(pts),
                                            int64_t(pts), 0);
        _deadlineMs = 0;
        if (serr < 0) {
            const Classified sc = classifyIoError(serr);
            fail(QStringLiteral("seek-failed"),
                 QStringLiteral("The media source could not be seeked: ") + avErr(serr), sc.kind,
                 sc.httpStatus);
            closeFormat();
            return;
        }
        _seekTarget = source.startPositionSec;
    }
    _opened = true;
    fire({DecoderEvent::Kind::Opened, _generation, 0, 0, {}, {}, FailKind::None, 0, _durationSec, seekable});
}

void Decoder::handleSeek(double positionSec)
{
    if (!_opened) {
        fail(QStringLiteral("seek-failed"), QStringLiteral("The media source is closed"), FailKind::Transport);
        return;
    }
    const AVStream *stream = _fmt->streams[_streamIndex];
    const double pts = (positionSec + _startSec) / av_q2d(stream->time_base);
    if (!std::isfinite(pts) || pts <= double(INT64_MIN) || pts >= double(INT64_MAX)) {
        fail(QStringLiteral("seek-failed"), QStringLiteral("Media seek position is out of range"), FailKind::Unsupported);
        return;
    }
    const int64_t target = int64_t(pts);
    _deadlineMs = nowMs() + kIoDeadlineMs;
    const int err = avformat_seek_file(_fmt, _streamIndex, INT64_MIN, target, target, 0);
    _deadlineMs = 0;
    if (_interrupted.load(std::memory_order_relaxed))
        return;
    if (err < 0) {
        const Classified sc = classifyIoError(err);
        fail(QStringLiteral("seek-failed"),
             QStringLiteral("The media source could not be seeked: ") + avErr(err), sc.kind,
             sc.httpStatus);
        return;
    }
    avcodec_flush_buffers(_codec);
    swr_free(&_swr);
    _ring->flush();
    _seekTarget = positionSec;
    _anchored = false;
    decodePump();
}

bool Decoder::waitForDecode(bool allowWhilePaused)
{
    std::unique_lock lock(_mutex);
    // While paused the pump still fills the ring to the high-water
    // mark (then waits), so a resume/seek starts with buffer
    // ahead instead of an empty ring.
    _cv.wait(lock, [this, allowWhilePaused] {
        return _next || !_paused || allowWhilePaused
            || _ring->availableFrames() < kPcmHighFrames;
    });
    return !_next;
}

bool Decoder::pushSamples(const float *samples, qsizetype frames, double positionSec)
{
    const qint64 consumed = _consumed->load(std::memory_order_relaxed);
    while (frames > 0) {
        qsizetype room = kPcmHighFrames - _ring->availableFrames();
        if (room <= 0) {
            std::unique_lock lock(_mutex);
            // The RT consumer never signals, waits or enters Qt. Leave
            // enough headroom for one coarse refill window and interrupt
            // the wait immediately on transport commands.
            _cv.wait_for(lock, std::chrono::milliseconds(25),
                         [this] { return _next.has_value() || _paused; });
            room = kPcmHighFrames - _ring->availableFrames();
        }
        if (!waitForDecode(!_anchored))
            return false;
        if (room <= 0)
            continue;
        const qsizetype n = _ring->write(samples, qMin(room, frames));
        if (n <= 0)
            continue;
        if (!_anchored) {
            _anchored = true;
            fire({DecoderEvent::Kind::Anchor, _generation, positionSec,
                  consumed, {}, {}, FailKind::None, 0, _durationSec});
        }
        frames -= n;
        samples += n * kOutChannels;
    }
    return true;
}

void Decoder::decodePump()
{
    FramePtr frame(av_frame_alloc());
    PacketPtr packet(av_packet_alloc());
    if (!frame || !packet) {
        fail(QStringLiteral("nomem"), QStringLiteral("Could not allocate decoder buffers"), FailKind::Unknown);
        return;
    }
    // The format the resampler was last set up for. Streams can change format
    // midway, so each frame is compared with it.
    struct InputFormat {
        AVChannelLayout layout{};
        int sampleFormat = AV_SAMPLE_FMT_NONE;
        int rate = 0;
        ~InputFormat() { av_channel_layout_uninit(&layout); }
    } input;
    const AVRational timeBase = _fmt->streams[_streamIndex]->time_base;
    const AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
    bool pendingPacket = false;
    bool inputEnded = false;
    bool draining = false;
    int codecErrors = 0;
    int packetsWithoutPcm = 0;
    qint64 lastProgress = nowMs();

    auto convert = [&](const AVFrame *f, int outFrames) {
        const size_t count = size_t(outFrames) * kOutChannels;
        if (_conversion.size() < count)
            _conversion.resize(count);
        auto *out = reinterpret_cast<uint8_t *>(_conversion.data());
        return swr_convert(_swr, &out, outFrames,
                           f ? const_cast<const uint8_t **>(f->extended_data) : nullptr,
                           f ? f->nb_samples : 0);
    };

    auto drainResampler = [&] {
        if (!_swr)
            return true;
        for (;;) {
            if (_interrupted.load(std::memory_order_relaxed))
                return false;
            const int got = convert(nullptr, 4096);
            if (got < 0 || !pushSamples(_conversion.data(), got, qMax(0.0, _seekTarget)))
                return false;
            if (got == 0)
                return true;
        }
    };

    while (waitForDecode(!_anchored)) {
        const int received = avcodec_receive_frame(_codec, frame.get());
        if (received == AVERROR_EOF && draining) {
            if (!drainResampler()) {
                fail(QStringLiteral("resampler"), QStringLiteral("Could not drain audio conversion"), FailKind::Decode);
                return;
            }
            if (!_anchored && _seekTarget >= 0)
                fire({DecoderEvent::Kind::Anchor, _generation, _seekTarget, _consumed->load(), {}, {}, FailKind::None, 0, _durationSec});
            fire({DecoderEvent::Kind::Ended, _generation, 0, 0, {}, {}, FailKind::None, 0, _durationSec});
            return;
        }
        if (received == 0) {
            codecErrors = 0;
            const AVChannelLayout &layout = frame->ch_layout;
            if (frame->sample_rate < 8000 || frame->sample_rate > 384000
                || frame->nb_samples <= 0 || layout.nb_channels < 1 || layout.nb_channels > 32) {
                fail(QStringLiteral("invalid-audio"), QStringLiteral("Unsupported audio frame parameters"), FailKind::Unsupported);
                return;
            }
            if (input.rate != frame->sample_rate || input.sampleFormat != frame->format
                || av_channel_layout_compare(&input.layout, &layout) != 0) {
                if (!drainResampler()) {
                    fail(QStringLiteral("resampler"), QStringLiteral("Could not drain prior audio format"), FailKind::Decode);
                    return;
                }
                swr_free(&_swr);
                av_channel_layout_uninit(&input.layout);
                if (av_channel_layout_copy(&input.layout, &layout) < 0) {
                    fail(QStringLiteral("nomem"), QStringLiteral("Could not retain audio channel layout"), FailKind::Unknown);
                    return;
                }
                input.rate = frame->sample_rate;
                input.sampleFormat = frame->format;
                if (input.rate != kOutSampleRate || input.sampleFormat != AV_SAMPLE_FMT_FLT
                    || av_channel_layout_compare(&input.layout, &stereo) != 0) {
                    if (swr_alloc_set_opts2(&_swr, &stereo, AV_SAMPLE_FMT_FLT, kOutSampleRate,
                                           &input.layout, AVSampleFormat(input.sampleFormat),
                                           input.rate, 0, nullptr) < 0 || swr_init(_swr) < 0) {
                        fail(QStringLiteral("resampler"), QStringLiteral("Could not initialize audio conversion"), FailKind::Decode);
                        return;
                    }
                }
            }

            const int outFrames = _swr ? swr_get_out_samples(_swr, frame->nb_samples)
                                       : frame->nb_samples;
            if (outFrames < 0 || outFrames > kMaxConvertFrames) {
                fail(QStringLiteral("invalid-audio"), QStringLiteral("Audio frame exceeds conversion limits"), FailKind::Unsupported);
                return;
            }
            const double delaySec = _swr ? double(swr_get_delay(_swr, kOutSampleRate)) / kOutSampleRate : 0;
            const float *samples = reinterpret_cast<const float *>(frame->extended_data[0]);
            int count = frame->nb_samples;
            if (_swr) {
                count = convert(frame.get(), outFrames);
                samples = _conversion.data();
            }
            if (count < 0) {
                fail(QStringLiteral("resampler"), QStringLiteral("Audio frame conversion failed"), FailKind::Decode);
                return;
            }
            double position = frame->best_effort_timestamp == AV_NOPTS_VALUE
                ? qMax(0.0, _seekTarget)
                : double(frame->best_effort_timestamp) * av_q2d(timeBase) - _startSec - delaySec;
            const double skip = !_anchored && _seekTarget > position
                ? std::ceil((_seekTarget - position) * kOutSampleRate) : 0;
            if (skip < count) {
                const int trim = int(skip);
                position = qMax(0.0, position + double(trim) / kOutSampleRate);
                if (!pushSamples(samples + trim * kOutChannels, count - trim, position))
                    return;
                lastProgress = nowMs();
                packetsWithoutPcm = 0;
            }
            av_frame_unref(frame.get());
            continue;
        }

        if (draining || received == AVERROR_EOF) {
            fail(QStringLiteral("decode-failed"), QStringLiteral("Audio decoder did not complete draining"), FailKind::Decode);
            return;
        }
        if (received != AVERROR(EAGAIN) && ++codecErrors > kMaxConsecutiveCodecErrors) {
            fail(QStringLiteral("decode-failed"), QStringLiteral("Too many invalid audio frames"), FailKind::Decode);
            return;
        }
        if (!pendingPacket && !inputEnded) {
            if (++packetsWithoutPcm > kMaxPacketsWithoutPcm) {
                fail(QStringLiteral("decode-failed"), QStringLiteral("No playable audio in the media segment"), FailKind::Decode);
                return;
            }
            // Opening and seeking must produce PCM before this deadline,
            // even if the input delivers a steady stream of small packets.
            if (!_anchored && nowMs() >= lastProgress + kIoDeadlineMs) {
                fail(QStringLiteral("read-failed"), QStringLiteral("Media did not produce audio before the deadline"), FailKind::Transport);
                return;
            }
            _deadlineMs = _anchored ? nowMs() + kIoDeadlineMs : lastProgress + kIoDeadlineMs;
            const int read = av_read_frame(_fmt, packet.get());
            _deadlineMs = 0;
            if (read == AVERROR_EOF) {
                inputEnded = true;
            } else if (read < 0) {
                const Classified rc = classifyIoError(read);
                fail(QStringLiteral("read-failed"), QStringLiteral("Reading the media source failed: ") + avErr(read), rc.kind, rc.httpStatus);
                return;
            } else if (packet->stream_index != _streamIndex) {
                av_packet_unref(packet.get());
                continue;
            } else {
                pendingPacket = true;
            }
        }

        const int sent = avcodec_send_packet(_codec, inputEnded ? nullptr : packet.get());
        if (sent == AVERROR(EAGAIN)) {
            if (received == AVERROR(EAGAIN)) {
                fail(QStringLiteral("decode-failed"), QStringLiteral("Audio decoder could not make progress"), FailKind::Decode);
                return;
            }
            continue; // Keep the packet until the decoder accepts it.
        }
        if (pendingPacket) {
            av_packet_unref(packet.get());
            pendingPacket = false;
        }
        if (inputEnded) {
            if (sent < 0 && sent != AVERROR_EOF) {
                fail(QStringLiteral("decode-failed"), QStringLiteral("Could not drain the audio decoder"), FailKind::Decode);
                return;
            }
            draining = true;
        } else if (sent < 0 && ++codecErrors > kMaxConsecutiveCodecErrors) {
            fail(QStringLiteral("decode-failed"), QStringLiteral("Too many invalid audio packets"), FailKind::Decode);
            return;
        }
    }
}

} // namespace vb::ytmusic
