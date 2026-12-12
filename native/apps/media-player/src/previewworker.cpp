// Preview worker child process (--preview-worker): one supervised decoder
// context, reused across consecutive jobs for the same file. Keeping the
// AVFormatContext/decoder alive saves the open+probe cost (measured
// 3.5 ms at 720p, 6 ms at 1080p, 16 ms at 4K) on every hover step, and a
// forward-continuation path avoids re-seeking when the next target is
// ahead of the last decoded frame. A different path (or a changed
// fingerprint) closes and reopens — deliberately no multi-file cache.

#include <vb/worker/supervisedchild.h>

#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#include <QJsonDocument>
#include <QJsonObject>
#include <QString>
#include <QtGlobal>

#include <algorithm>
#include <cstdio>
#include <memory>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
}

namespace {

constexpr qint64 maxSourcePixels = 36'000'000;
constexpr int maxPacketsPerGrab = 20000;

struct FrameDeleter {
    void operator()(AVFrame *frame) const { av_frame_free(&frame); }
};
using OwnedFrame = std::unique_ptr<AVFrame, FrameDeleter>;

OwnedFrame cloneFrame(const AVFrame *frame)
{
    OwnedFrame copy(av_frame_clone(frame));
    return copy;
}

// Reuse one allocation across discarded frames: av_frame_clone per
// frame allocs and copies side data every iteration of a seek discard
// loop; ref/unref into a scratch frame is just buffer refcounting.
void refFrame(OwnedFrame &dst, const AVFrame *src)
{
    if (!dst)
        dst.reset(av_frame_alloc());
    av_frame_unref(dst.get());
    av_frame_ref(dst.get(), src);
}

// Hardware decode device (VAAPI), created once per worker process, same
// idea as thumbz's hwdec=auto: discarded frames for exact seeks cost
// GPU time instead of full CPU decode. Null when no render node works —
// the decoder then opens in software exactly as before.
AVBufferRef *hwDevice()
{
    static AVBufferRef *device = [] {
        if (qEnvironmentVariableIsSet("VB_PREVIEW_NO_HW"))
            return static_cast<AVBufferRef *>(nullptr);
        const QStringList nodes = QDir(QStringLiteral("/dev/dri"))
                                      .entryList({QStringLiteral("renderD*")},
                                                 QDir::System | QDir::Files,
                                                 QDir::Name);
        if (nodes.isEmpty())
            return static_cast<AVBufferRef *>(nullptr);
        // VAAPI device creation reserves large GPU VA mappings; under
        // the worker's 768 MiB address-space cap (with Qt/vips mapped)
        // it fails — and a failed create poisons later avcodec_open2
        // calls in this process (observed EAGAIN on the software
        // fallback). Raise the soft cap for the worker's lifetime and
        // probe in a forked child first, so a failing machine/driver
        // never touches the parent's libav state.
        struct rlimit limit {};
        if (::getrlimit(RLIMIT_AS, &limit) == 0) {
            const rlim_t raised = 2ull * 1024 * 1024 * 1024;
            if (limit.rlim_cur < raised) {
                limit.rlim_cur = raised;
                ::setrlimit(RLIMIT_AS, &limit);
            }
        }
        const QString path = QStringLiteral("/dev/dri/") + nodes.first();
        const pid_t probe = ::fork();
        if (probe == 0) {
            AVBufferRef *created = nullptr;
            const int rc = av_hwdevice_ctx_create(&created, AV_HWDEVICE_TYPE_VAAPI,
                                                  path.toUtf8().constData(), nullptr, 0);
            if (qEnvironmentVariableIsSet("VB_PREVIEW_DEBUG")) {
                char errbuf[256];
                av_strerror(rc, errbuf, sizeof(errbuf));
                std::fprintf(stderr, "probe child create rc=%d %s dev=%p\n", rc, errbuf, (void*)created);
            }
            ::_exit(rc == 0 && created ? 0 : 1);
        }
        if (probe < 0)
            return static_cast<AVBufferRef *>(nullptr);
        int probeStatus = 0;
        if (::waitpid(probe, &probeStatus, 0) < 0
            || !WIFEXITED(probeStatus) || WEXITSTATUS(probeStatus) != 0) {
            if (qEnvironmentVariableIsSet("VB_PREVIEW_DEBUG"))
                std::fprintf(stderr, "preview: no VAAPI device, software decode\n");
            return static_cast<AVBufferRef *>(nullptr);
        }
        AVBufferRef *created = nullptr;
        if (av_hwdevice_ctx_create(&created, AV_HWDEVICE_TYPE_VAAPI,
                                   path.toUtf8().constData(), nullptr, 0) != 0
            || !created)
            return static_cast<AVBufferRef *>(nullptr);
        if (qEnvironmentVariableIsSet("VB_PREVIEW_DEBUG"))
            std::fprintf(stderr, "preview: VAAPI device %s\n",
                         path.toUtf8().constData());
        return created; // leaked for the worker's lifetime
    }();
    return device;
}

enum AVPixelFormat pickVaapiFormat(AVCodecContext *, const enum AVPixelFormat *formats)
{
    for (const enum AVPixelFormat *p = formats; *p != AV_PIX_FMT_NONE; ++p) {
        if (*p == AV_PIX_FMT_VAAPI)
            return AV_PIX_FMT_VAAPI;
    }
    return AV_PIX_FMT_NONE;
}

class PreviewDecoder {
public:
    ~PreviewDecoder() { close(); }

    void close()
    {
        if (_sws) { sws_freeContext(_sws); _sws = nullptr; }
        if (_dec) { avcodec_free_context(&_dec); _dec = nullptr; }
        if (_fmt) { avformat_close_input(&_fmt); _fmt = nullptr; }
        _videoStream = -1;
        _path.clear();
        _fingerprint.clear();
        _lastPts = -1;
    }

    const QString &path() const { return _path; }
    double durationSeconds() const
    {
        return _fmt && _fmt->duration > 0 ? _fmt->duration / double(AV_TIME_BASE) : 0;
    }
    int videoStream() const { return _videoStream; }
    AVFormatContext *format() const { return _fmt; }
    double lastPts() const { return _lastPts; }

    bool openFor(const QString &path, const QString &fingerprint, int threads)
    {
        if (_fmt && _path == path && _fingerprint == fingerprint)
            return true;
        close();

        AVDictionary *options = nullptr;
        av_dict_set(&options, "protocol_whitelist", "file", 0);
        av_dict_set(&options,
                    "format_whitelist",
                    "mov,matroska,avi,mpeg,mpegts,mpegvideo,flv,asf,ogg,rm,mxf,ivf,dv,"
                    "hevc,h264,av1,mp3,flac,wav,aiff,ape,wv,tta,aac,dsf,mpc,webm,"
                    "image2,jpeg_pipe,png_pipe,webp_pipe",
                    0);
        av_dict_set(&options, "probesize", "2097152", 0);
        const int status = avformat_open_input(&_fmt, path.toUtf8().constData(),
                                                nullptr, &options);
        av_dict_free(&options);
        if (status < 0 || !_fmt) { close(); return false; }
        if (avformat_find_stream_info(_fmt, nullptr) < 0) { close(); return false; }

        // Prefer a real video stream; attached pictures are artwork, not
        // timeline material.
        _videoStream = -1;
        for (unsigned i = 0; i < _fmt->nb_streams; ++i) {
            AVStream *stream = _fmt->streams[i];
            if (stream->codecpar->codec_type != AVMEDIA_TYPE_VIDEO)
                continue;
            if ((stream->disposition & AV_DISPOSITION_ATTACHED_PIC) != 0)
                continue;
            _videoStream = int(i);
            break;
        }
        if (_videoStream < 0) {
            for (unsigned i = 0; i < _fmt->nb_streams; ++i) {
                if (_fmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) {
                    _videoStream = int(i);
                    break;
                }
            }
        }
        if (_videoStream < 0) { close(); return false; }

        AVStream *stream = _fmt->streams[_videoStream];
        AVCodecParameters *params = stream->codecpar;
        if (qint64(params->width) * params->height > maxSourcePixels
            || params->width <= 0 || params->height <= 0) {
            close();
            return false;
        }
        const AVCodec *codec = avcodec_find_decoder(params->codec_id);
        if (!codec) { close(); return false; }
        const auto makeDecoder = [&](bool hw) {
            AVCodecContext *dec = avcodec_alloc_context3(codec);
            if (!dec || avcodec_parameters_to_context(dec, params) < 0) {
                if (dec) avcodec_free_context(&dec);
                return static_cast<AVCodecContext *>(nullptr);
            }
            dec->thread_count = qMax(1, threads);
            if (hw) {
                if (AVBufferRef *device = hwDevice()) {
                    dec->hw_device_ctx = av_buffer_ref(device);
                    dec->get_format = pickVaapiFormat;
                }
            }
            if (avcodec_open2(dec, codec, nullptr) < 0) {
                avcodec_free_context(&dec);
                return static_cast<AVCodecContext *>(nullptr);
            }
            return dec;
        };
        _dec = makeDecoder(true);
        if (!_dec)
            _dec = makeDecoder(false);
        if (!_dec) { close(); return false; }

        _path = path;
        _fingerprint = fingerprint;
        _lastPts = -1;
        return true;
    }

    void setSkipNonKey(bool skip)
    {
        if (!_dec)
            return;
        _dec->skip_frame = skip ? AVDISCARD_NONKEY : AVDISCARD_DEFAULT;
    }

    bool seekTo(double seconds)
    {
        if (!_fmt || _videoStream < 0)
            return false;
        const AVRational tb = _fmt->streams[_videoStream]->time_base;
        const int64_t target = av_rescale_q(int64_t(seconds * AV_TIME_BASE),
                                            AV_TIME_BASE_Q, tb);
        const int rc = avformat_seek_file(_fmt, _videoStream, 0, target, target,
                                          AVSEEK_FLAG_BACKWARD);
        if (_dec)
            avcodec_flush_buffers(_dec);
        _lastPts = -1;
        return rc >= 0;
    }

    // Decode until a frame at or after `target` (continuing forward from
    // the current position when the target is ahead of the last frame we
    // handed out; seeking backward otherwise). On EOF or budget exhaustion
    // the last decoded frame is returned if any.
    bool frameAtOrAfter(double target, OwnedFrame *out, double *ptsOut)
    {
        if (!_fmt || !_dec)
            return false;
        const bool forward = _lastPts >= 0 && target >= _lastPts - 0.05
            && target <= _lastPts + 60.0;
        if (!forward && !seekTo(target))
            return false;

        AVPacket *packet = av_packet_alloc();
        bool ok = false;
        int packets = 0;
        while (packets++ < maxPacketsPerGrab && av_read_frame(_fmt, packet) >= 0) {
            if (packet->stream_index != _videoStream) {
                av_packet_unref(packet);
                continue;
            }
            const int sendRc = avcodec_send_packet(_dec, packet);
            av_packet_unref(packet);
            if (sendRc < 0)
                continue;
            while (avcodec_receive_frame(_dec, _frame.get()) == 0) {
                const double pts = framePts(_frame.get());
                if (pts + 0.001 >= target) {
                    *out = cloneFrame(_frame.get());
                    *ptsOut = pts;
                    _lastPts = pts;
                    ok = true;
                    break;
                }
                _lastPts = pts;
                refFrame(_fallback, _frame.get());
                _fallbackPts = pts;
            }
            if (ok)
                break;
        }
        // Drain to EOF for a final frame chance, within the packet budget.
        if (!ok) {
            AVPacket *flush = av_packet_alloc();
            avcodec_send_packet(_dec, nullptr);
            while (avcodec_receive_frame(_dec, _frame.get()) == 0) {
                const double pts = framePts(_frame.get());
                refFrame(_fallback, _frame.get());
                _fallbackPts = pts;
                if (pts + 0.001 >= target) {
                    *out = cloneFrame(_frame.get());
                    *ptsOut = pts;
                    _lastPts = pts;
                    ok = true;
                    break;
                }
            }
            av_packet_free(&flush);
        }
        av_packet_free(&packet);
        if (!ok && _fallback) {
            *out = cloneFrame(_fallback.get());
            *ptsOut = _fallbackPts;
            _lastPts = _fallbackPts;
            ok = true;
        }
        return ok;
    }

    // The frame actually presented at `target`: greatest pts <= target
    // (seeking backward to the keyframe first, then decoding forward).
    // This is the frame-exact counterpart of frameAtOrAfter, used by the
    // hover preview's settled exact layer.
    bool frameCovering(double target, OwnedFrame *out, double *ptsOut)
    {
        if (!_fmt || !_dec)
            return false;
        // Forward hover movement continues from the last landed frame
        // instead of reseeking to the keyframe and re-discarding the
        // whole GOP span (the dominant cost on both decode paths).
        OwnedFrame prev;
        double prevPts = 0;
        const bool forward = _lastPts >= 0 && _fallback
            && target >= _lastPts - 0.05 && target <= _lastPts + 60.0;
        if (forward) {
            refFrame(prev, _fallback.get());
            prevPts = _fallbackPts;
        } else if (!seekTo(target)) {
            return false;
        }
        bool finished = false;
        auto consider = [&](AVFrame *frame) {
            const double pts = framePts(frame);
            if (pts > target + 0.0005) {
                if (prev) {
                    *out = cloneFrame(prev.get());
                    *ptsOut = prevPts;
                    _lastPts = prevPts;
                } else {
                    *out = cloneFrame(frame);
                    *ptsOut = pts;
                    _lastPts = pts;
                }
                finished = true;
                return;
            }
            refFrame(prev, frame);
            prevPts = pts;
            _lastPts = pts;
            refFrame(_fallback, frame);
            _fallbackPts = pts;
        };
        AVPacket *packet = av_packet_alloc();
        int packets = 0;
        while (!finished && packets++ < maxPacketsPerGrab
               && av_read_frame(_fmt, packet) >= 0) {
            if (packet->stream_index != _videoStream) {
                av_packet_unref(packet);
                continue;
            }
            const int sendRc = avcodec_send_packet(_dec, packet);
            av_packet_unref(packet);
            if (sendRc < 0)
                continue;
            while (!finished && avcodec_receive_frame(_dec, _frame.get()) == 0)
                consider(_frame.get());
        }
        if (!finished) {
            avcodec_send_packet(_dec, nullptr);
            while (!finished && avcodec_receive_frame(_dec, _frame.get()) == 0)
                consider(_frame.get());
        }
        av_packet_free(&packet);
        if (!finished && prev) {
            *out = std::move(prev);
            *ptsOut = prevPts;
            finished = true;
        }
        return finished;
    }

    // Decode the attached picture (or first video frame) for artwork.
    bool artworkFrame(OwnedFrame *out)
    {
        if (!_fmt)
            return false;
        for (unsigned i = 0; i < _fmt->nb_streams; ++i) {
            AVStream *stream = _fmt->streams[i];
            if (stream->codecpar->codec_type != AVMEDIA_TYPE_VIDEO)
                continue;
            if ((stream->disposition & AV_DISPOSITION_ATTACHED_PIC) == 0
                || stream->attached_pic.size <= 0)
                continue;
            const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
            if (!codec)
                continue;
            AVCodecContext *picDec = avcodec_alloc_context3(codec);
            if (!picDec || avcodec_parameters_to_context(picDec, stream->codecpar) < 0
                || avcodec_open2(picDec, codec, nullptr) < 0) {
                if (picDec) avcodec_free_context(&picDec);
                continue;
            }
            AVFrame *frame = av_frame_alloc();
            bool got = false;
            if (avcodec_send_packet(picDec, &stream->attached_pic) >= 0)
                got = avcodec_receive_frame(picDec, frame) == 0;
            avcodec_free_context(&picDec);
            if (got) {
                *out = OwnedFrame(frame);
                return true;
            }
            av_frame_free(&frame);
        }
        double pts = 0;
        seekTo(0);
        return frameAtOrAfter(0, out, &pts);
    }

    // Scale `frame` into an RGB24 buffer: letterboxed into boxW×boxH when
    // `letterbox`, else aspect-fit inside the box with even dimensions.
    bool scaleToRgb(const AVFrame *frameIn, int boxW, int boxH, bool letterbox,
                    QByteArray *rgb, int *outW, int *outH)
    {
        if (!frameIn || frameIn->width <= 0 || frameIn->height <= 0)
            return false;
        // Hardware frames stay on the GPU (including every discarded
        // frame in a seek); only frames actually scaled are copied back.
        OwnedFrame transferred;
        const AVFrame *frame = frameIn;
        if (frameIn->format == AV_PIX_FMT_VAAPI) {
            transferred.reset(av_frame_alloc());
            if (!transferred
                || av_hwframe_transfer_data(transferred.get(), frameIn, 0) != 0)
                return false;
            frame = transferred.get();
        }
        const double scale = std::min(boxW / double(frame->width),
                                      boxH / double(frame->height));
        int fitW = qMax(2, int(frame->width * scale));
        int fitH = qMax(2, int(frame->height * scale));
        if (!letterbox) {
            fitW = qMin(boxW, fitW & ~1);
            fitH = qMin(boxH, fitH & ~1);
        }
        const int dstW = letterbox ? boxW : fitW;
        const int dstH = letterbox ? boxH : fitH;
        uint8_t *data[4] = {nullptr, nullptr, nullptr, nullptr};
        int lines[4] = {0, 0, 0, 0};
        if (av_image_alloc(data, lines, dstW, dstH, AV_PIX_FMT_RGB24, 1) < 0)
            return false;
        SwsContext *sws = sws_getContext(frame->width, frame->height,
                                         AVPixelFormat(frame->format),
                                         fitW, fitH, AV_PIX_FMT_RGB24,
                                         SWS_BILINEAR, nullptr, nullptr, nullptr);
        if (!sws) { av_free(data[0]); return false; }
        if (letterbox) {
            std::memset(data[0], 0, size_t(lines[0]) * dstH);
            uint8_t *subData[4] = {data[0] + ((dstH - fitH) / 2) * lines[0]
                                       + ((dstW - fitW) / 2) * 3,
                                   nullptr, nullptr, nullptr};
            int subLines[4] = {lines[0], 0, 0, 0};
            sws_scale(sws, frame->data, frame->linesize, 0, frame->height,
                      subData, subLines);
        } else {
            sws_scale(sws, frame->data, frame->linesize, 0, frame->height,
                      data, lines);
        }
        sws_freeContext(sws);
        rgb->resize(size_t(lines[0]) * dstH);
        // av_image_alloc pads lines; copy row-wise into a tight buffer.
        char *dst = rgb->data();
        for (int y = 0; y < dstH; ++y)
            std::memcpy(dst + size_t(y) * dstW * 3, data[0] + size_t(y) * lines[0],
                        size_t(dstW) * 3);
        av_free(data[0]);
        *outW = dstW;
        *outH = dstH;
        return true;
    }

    double framePts(const AVFrame *frame) const
    {
        if (!_fmt || _videoStream < 0)
            return 0;
        const int64_t pts = frame->best_effort_timestamp != AV_NOPTS_VALUE
            ? frame->best_effort_timestamp
            : frame->pts;
        if (pts == AV_NOPTS_VALUE)
            return 0;
        return pts * av_q2d(_fmt->streams[_videoStream]->time_base);
    }

private:
    AVFormatContext *_fmt = nullptr;
    AVCodecContext *_dec = nullptr;
    SwsContext *_sws = nullptr;
    OwnedFrame _frame{av_frame_alloc()};
    OwnedFrame _fallback;
    double _fallbackPts = 0;
    double _lastPts = -1;
    int _videoStream = -1;
    QString _path;
    QString _fingerprint;
};

// Copy one tight tile buffer into a row-major sheet at (tileIndex, 0).
void copyTileIntoSheet(QByteArray &sheet, int sheetW, int boxW, int boxH,
                       int tileIndex, const QByteArray &tile)
{
    for (int y = 0; y < boxH; ++y) {
        char *dst = sheet.data() + (size_t(y) * sheetW + size_t(tileIndex) * boxW) * 3;
        const char *src = tile.constData() + size_t(y) * boxW * 3;
        std::memcpy(dst, src, size_t(boxW) * 3);
    }
}

bool encodeJpeg(const QByteArray &rgb, int width, int height, int quality,
                QByteArray *jpeg)
{
    const AVCodec *encoder = avcodec_find_encoder(AV_CODEC_ID_MJPEG);
    if (!encoder)
        return false;
    AVCodecContext *ctx = avcodec_alloc_context3(encoder);
    if (!ctx)
        return false;
    ctx->width = width;
    ctx->height = height;
    ctx->pix_fmt = AV_PIX_FMT_YUVJ420P;
    ctx->time_base = {1, 25};
    ctx->flags |= AV_CODEC_FLAG_QSCALE;
    ctx->global_quality = quality * FF_QP2LAMBDA;
    if (avcodec_open2(ctx, encoder, nullptr) < 0) {
        avcodec_free_context(&ctx);
        return false;
    }
    AVFrame *frame = av_frame_alloc();
    frame->format = AV_PIX_FMT_YUVJ420P;
    frame->width = width;
    frame->height = height;
    frame->pts = 0;
    bool ok = av_frame_get_buffer(frame, 0) >= 0
        && av_frame_make_writable(frame) >= 0;
    SwsContext *sws = ok ? sws_getContext(width, height, AV_PIX_FMT_RGB24,
                                          width, height, AV_PIX_FMT_YUVJ420P,
                                          SWS_BILINEAR, nullptr, nullptr, nullptr)
                         : nullptr;
    ok = ok && sws;
    if (ok) {
        const uint8_t *srcData[4] = {reinterpret_cast<const uint8_t *>(rgb.constData()),
                                     nullptr, nullptr, nullptr};
        const int srcLines[4] = {width * 3, 0, 0, 0};
        sws_scale(sws, srcData, srcLines, 0, height, frame->data, frame->linesize);
    }
    if (sws) sws_freeContext(sws);
    QByteArray out;
    if (ok && avcodec_send_frame(ctx, frame) >= 0) {
        AVPacket *packet = av_packet_alloc();
        while (avcodec_receive_packet(ctx, packet) == 0) {
            out.append(reinterpret_cast<const char *>(packet->data), packet->size);
            av_packet_unref(packet);
        }
        av_packet_free(&packet);
    }
    av_frame_free(&frame);
    avcodec_free_context(&ctx);
    if (out.isEmpty())
        return false;
    *jpeg = std::move(out);
    return true;
}

bool codecAvailable()
{
    avformat_network_init();
    av_log_set_level(AV_LOG_QUIET);
    av_max_alloc(128 * 1024 * 1024);
    return avcodec_find_encoder(AV_CODEC_ID_MJPEG) != nullptr
        && avcodec_find_decoder(AV_CODEC_ID_H264) != nullptr;
}

} // namespace

int runPreviewWorker(int argc, char **argv)
{
    const bool probe = argc > 2 && std::strcmp(argv[2], "--probe") == 0;
    // 2 GiB address space (not the thumbnail worker's 768 MiB): VAAPI
    // device creation reserves GPU VA mappings on top of this binary's
    // already-large Qt/vips mapping footprint, and fails outright
    // under the tighter cap — see hwDevice().
    if (!vb::worker::prepareWorkerProcess(2048ull * 1024 * 1024, 10))
        return 1;
    // Probe/create the hardware device now, before the application
    // object exists: hwDevice() forks to isolate a failing create from
    // this process's later software opens, and at startup the process
    // is still single-threaded, which is the only safe point to fork.
    (void)hwDevice();
    QCoreApplication app(argc, argv);

    PreviewDecoder decoder;
    const bool available = codecAvailable();
    return vb::worker::serveRequests(
        [&decoder](const QByteArray &line) -> QByteArray {
            const QJsonObject request = QJsonDocument::fromJson(line).object();
            const QString path = request.value(QStringLiteral("path")).toString();
            const QString fingerprint = request.value(QStringLiteral("fp")).toString();
            const QString kind = request.value(QStringLiteral("kind")).toString();
            const int boxW = request.value(QStringLiteral("w")).toInt();
            const int boxH = request.value(QStringLiteral("h")).toInt();
            const int tiles = request.value(QStringLiteral("tiles")).toInt(1);
            const double tSec = request.value(QStringLiteral("tSec")).toDouble(-1);
            const double durationSec = request.value(QStringLiteral("durationSec")).toDouble(0);
            const int quality = request.value(QStringLiteral("quality")).toInt(8);
            const int threads = request.value(QStringLiteral("threads")).toInt(2);
            if (path.isEmpty() || boxW <= 0 || boxH <= 0
                || !decoder.openFor(path, fingerprint, threads))
                return {};

            QByteArray jpeg;
            if (kind == QLatin1String("artwork")) {
                OwnedFrame frame;
                if (!decoder.artworkFrame(&frame))
                    return {};
                QByteArray rgb; int w = 0, h = 0;
                if (!decoder.scaleToRgb(frame.get(), boxW, boxH, false, &rgb, &w, &h))
                    return {};
                if (!encodeJpeg(rgb, w, h, 4, &jpeg))
                    return {};
                return jpeg;
            }
            if (kind == QLatin1String("overview")) {
                const double dur = durationSec > 0 ? durationSec
                                   : decoder.durationSeconds();
                if (dur <= 0)
                    return {};
                decoder.setSkipNonKey(true);
                bool gotAny = decoder.seekTo(0);
                QByteArray sheet(size_t(tiles * boxW) * boxH * 3, 0);
                QByteArray lastTile;
                int placed = 0;
                double next = 0;
                const double step = dur / qMax(1, tiles);
                int guard = 0;
                while (placed < tiles && guard++ < tiles * 4 + 64) {
                    OwnedFrame frame; double pts = 0;
                    if (!decoder.frameAtOrAfter(next, &frame, &pts)) {
                        if (!lastTile.isEmpty())
                            break;
                        break;
                    }
                    QByteArray tile; int tw = 0, th = 0;
                    if (!decoder.scaleToRgb(frame.get(), boxW, boxH, true, &tile, &tw, &th))
                        break;
                    // Fill every tile up to the one this frame answers.
                    int upto = qMin(tiles, int(pts / step) + 1);
                    if (upto <= placed)
                        upto = placed + 1;
                    for (; placed < upto; ++placed)
                        copyTileIntoSheet(sheet, tiles * boxW, boxW, boxH, placed, tile);
                    lastTile = tile;
                    next = placed * step;
                    (void)gotAny;
                }
                decoder.setSkipNonKey(false);
                if (placed == 0)
                    return {};
                for (; placed < tiles; ++placed)
                    copyTileIntoSheet(sheet, tiles * boxW, boxW, boxH, placed, lastTile);
                if (!encodeJpeg(sheet, tiles * boxW, boxH, 14, &jpeg))
                    return {};
                return jpeg;
            }
            if (kind == QLatin1String("strip")) {
                QByteArray sheet(size_t(tiles * boxW) * boxH * 3, 0);
                QByteArray lastTile;
                for (int i = 0; i < tiles; ++i) {
                    OwnedFrame frame; double pts = 0;
                    QByteArray tile;
                    if (decoder.frameAtOrAfter(tSec + i, &frame, &pts)) {
                        int tw = 0, th = 0;
                        if (decoder.scaleToRgb(frame.get(), boxW, boxH, true,
                                               &tile, &tw, &th))
                            lastTile = tile;
                    }
                    if (tile.isEmpty())
                        tile = lastTile;
                    if (tile.isEmpty())
                        return {};
                    copyTileIntoSheet(sheet, tiles * boxW, boxW, boxH, i, tile);
                }
                if (!encodeJpeg(sheet, tiles * boxW, boxH, 8, &jpeg))
                    return {};
                return jpeg;
            }
            if (kind == QLatin1String("exact")) {
                if (tSec < 0)
                    return {};
                OwnedFrame frame; double pts = 0;
                if (!decoder.frameCovering(tSec, &frame, &pts))
                    return {};
                QByteArray rgb; int w = 0, h = 0;
                if (!decoder.scaleToRgb(frame.get(), boxW, boxH, false, &rgb, &w, &h))
                    return {};
                if (!encodeJpeg(rgb, w, h, quality, &jpeg))
                    return {};
                return jpeg;
            }
            // still
            const double target = tSec >= 0 ? tSec
                : (durationSec > 0 ? durationSec * 0.1
                                   : decoder.durationSeconds() * 0.1);
            OwnedFrame frame; double pts = 0;
            if (!decoder.frameAtOrAfter(target, &frame, &pts))
                return {};
            QByteArray rgb; int w = 0, h = 0;
            if (!decoder.scaleToRgb(frame.get(), boxW, boxH, false, &rgb, &w, &h))
                return {};
            if (!encodeJpeg(rgb, w, h, quality, &jpeg))
                return {};
            return jpeg;
        },
        available, probe, 32 * 1024);
}
