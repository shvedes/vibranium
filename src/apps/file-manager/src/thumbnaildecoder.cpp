#include "thumbnaildecoder.h"
#include "pathkey.h"
#include "thumbnailwire.h"
#include <vb/image/image.h>

#include <QByteArray>
#include <QFile>
#include <QJsonDocument>
#include <QJsonObject>
#include <QtEndian>

#include <cstring>
#include <functional>
#include <memory>
#include <sys/stat.h>

#ifdef VB_HAVE_MEDIA_THUMBNAILER
#include <libffmpegthumbnailer/videothumbnailerc.h>
extern "C" {
#include <libavformat/avformat.h>
#include <libavutil/cpu.h>
#include <libavutil/log.h>
#include <libavutil/mem.h>
}
#endif

namespace {

using ThumbnailWire::Kind;
using Decode = std::function<QByteArray(const QByteArray &, int, Kind)>;

#ifdef VB_HAVE_MEDIA_THUMBNAILER
class MediaDecoder {
public:
    bool initialise();
    QByteArray decode(const QByteArray &path, int edge, Kind kind);
};

bool MediaDecoder::initialise()
{
    if ((avformat_version() >> 16) != LIBAVFORMAT_VERSION_MAJOR
        || (avutil_version() >> 16) != LIBAVUTIL_VERSION_MAJOR)
        return false;
    av_cpu_force_count(1);
    av_log_set_level(AV_LOG_QUIET);
    av_max_alloc(128 * 1024 * 1024);
    return true;
}

QByteArray MediaDecoder::decode(const QByteArray &path, int edge, Kind kind)
{
    if (kind == Kind::Image)
        return {};
    // Reject playlist and manifest demuxers that can open other files.
    const char *formats = "mov,matroska,avi,mpeg,mpegts,mpegvideo,flv,asf,ogg,rm,mxf,ivf,dv,hevc,h264,av1";
    if (kind == Kind::Audio)
        formats = "flac,mp3,mov,ogg,matroska,asf,wav,aiff,ape,wv,tta,aac,dsf,mpc,mpc8";
    else if (kind == Kind::Cover)
        formats = "image2,jpeg_pipe,png_pipe,webp_pipe";
    AVDictionary *options = nullptr;
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    av_dict_set(&options, "format_whitelist", formats, 0);
    av_dict_set(&options, "probesize", "2097152", 0);
    if (kind == Kind::Cover)
        av_dict_set(&options, "pattern_type", "none", 0);
    AVFormatContext *opened = nullptr;
    const int status = avformat_open_input(&opened, path.constData(), nullptr, &options);
    av_dict_free(&options);
    if (status < 0)
        return {};
    const auto closeFormat = [this](AVFormatContext *ctx) { avformat_close_input(&ctx); };
    const std::unique_ptr<AVFormatContext, decltype(closeFormat)> format(opened, closeFormat);
    bool attached = false;
    for (unsigned i = 0; i < format->nb_streams; ++i) {
        const auto *stream = format->streams[i];
        const auto *params = stream->codecpar;
        if (params->codec_type == AVMEDIA_TYPE_VIDEO
            && qint64(params->width) * params->height > 36'000'000)
            return {};
        attached |= (stream->disposition & AV_DISPOSITION_ATTACHED_PIC) != 0
            && stream->attached_pic.size > 0;
    }
    if (kind == Kind::Audio && !attached)
        return {};

    const std::unique_ptr<video_thumbnailer, decltype(&video_thumbnailer_destroy)> thumbnailer(
        video_thumbnailer_create(), video_thumbnailer_destroy);
    const std::unique_ptr<image_data, decltype(&video_thumbnailer_destroy_image_data)> image(
        video_thumbnailer_create_image_data(), video_thumbnailer_destroy_image_data);
    if (!thumbnailer || !image)
        return {};
    thumbnailer->av_format_context = format.get();
    thumbnailer->thumbnail_image_type = Jpeg;
    thumbnailer->prefer_embedded_metadata = kind == Kind::Audio;
    if (kind != Kind::Video)
        thumbnailer->seek_percentage = 0;
    video_thumbnailer_set_size(thumbnailer.get(), edge, edge);
    if (video_thumbnailer_generate_thumbnail_to_buffer(thumbnailer.get(), path.constData(),
                                                       image.get()) != 0
        || image->image_data_size <= 0 || image->image_data_size > ThumbnailWire::maxImage)
        return {};
    return QByteArray(reinterpret_cast<const char *>(image->image_data_ptr), image->image_data_size);
}
#endif

QByteArray thumbnail(const QByteArray &line, Kind defaultKind, const Decode &decode)
{
    const QJsonObject request = QJsonDocument::fromJson(line).object();
    // The parent resolves the entry once and sends the base64url of its raw
    // path. Decoding a QString here would collapse distinct byte sequences and
    // could open a different file than the one the window showed.
    QByteArray path;
    if (!decodePathKey(request.value(QStringLiteral("pathKey")).toString().toLatin1(), &path))
        return {};
    const int edge = request.value(QStringLiteral("edge")).toInt();
    const int kind = request.value(QStringLiteral("kind")).toInt(int(defaultKind));
    struct stat source;
    if (!path.startsWith('/') || path.contains('\0')
        || edge < ThumbnailWire::minEdge || edge > ThumbnailWire::maxEdge
        || kind < int(Kind::Image) || kind > int(Kind::Cover)
        || ::stat(path.constData(), &source) != 0 || !S_ISREG(source.st_mode))
        return {};
    return decode(path, edge, Kind(kind));
}

#ifdef VB_HAVE_MEDIA_THUMBNAILER
MediaDecoder *mediaDecoder()
{
    static MediaDecoder decoder;
    static const bool ready = decoder.initialise();
    return ready ? &decoder : nullptr;
}
#endif

bool imageDecoderAvailable()
{
    static const bool ready = [] {
        vb::image::configure(1, 0);
        return vb::image::available();
    }();
    return ready;
}

} // namespace

bool thumbnailWorkerAvailable(bool media)
{
    if (media) {
#ifdef VB_HAVE_MEDIA_THUMBNAILER
        return mediaDecoder() != nullptr;
#else
        return false;
#endif
    }
    return imageDecoderAvailable();
}

QByteArray thumbnailWorkerHandle(const QByteArray &line, bool media)
{
    Decode decode;
    if (media) {
#ifdef VB_HAVE_MEDIA_THUMBNAILER
        if (MediaDecoder *decoder = mediaDecoder()) {
            decode = [decoder](const QByteArray &path, int edge, Kind kind) {
                return decoder->decode(path, edge, kind);
            };
        }
#endif
    } else {
        if (imageDecoderAvailable()) {
            decode = [](const QByteArray &path, int edge, Kind kind) {
                if (kind != Kind::Image)
                    return QByteArray();
                QByteArray out;
                QString error;
                if (!vb::image::thumbnailPng(path, edge, ThumbnailWire::maxImage,
                                             &out, &error))
                    return QByteArray();
                return out;
            };
        }
    }
    if (!decode)
        return {};
    return thumbnail(line, media ? Kind::Video : Kind::Image, decode);
}
