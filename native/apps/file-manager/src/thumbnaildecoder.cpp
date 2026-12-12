#include "thumbnaildecoder.h"
#include "pathkey.h"
#include "thumbnailwire.h"

#include <QByteArray>
#include <QFile>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLibrary>
#include <QtEndian>

#include <csignal>
#include <cstring>
#include <exception>
#include <functional>
#include <memory>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(VB_VIPS_SONAME) && defined(__GLIBC__)
#include <malloc.h>
#endif

#ifdef VB_VIPS_SONAME
#undef signals
#include <vips/vips.h>
#endif

#ifdef VB_THUMBNAILER_SONAME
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

bool prepareWorker(bool media)
{
    const pid_t parent = getppid();
    if (prctl(PR_SET_PDEATHSIG, SIGKILL) != 0 || getppid() != parent)
        return false;

    // Codec allocations, including allocations outside libvips/FFmpeg's
    // accounting, live in this process and are subject to this ceiling.
    // Shared codec mappings and progressive JPEG coefficient buffers both
    // count against RLIMIT_AS, even when the output thumbnail is small.
    const rlim_t addressSpace = media ? ThumbnailWire::mediaAddressSpace
                                     : ThumbnailWire::imageAddressSpace;
    const rlimit limit{addressSpace, addressSpace};
    if (setrlimit(RLIMIT_AS, &limit) != 0)
        return false;
    setpriority(PRIO_PROCESS, 0, 5);
#if defined(VB_VIPS_SONAME) && defined(__GLIBC__)
    // Per-thread arenas reserve address space even when nearly empty.
    // Leave that space available for progressive JPEG coefficient buffers.
    if (!media)
        mallopt(M_ARENA_MAX, 1);
#endif
    return true;
}

#if defined(VB_VIPS_SONAME) || defined(VB_THUMBNAILER_SONAME)
class CodecLibrary {
public:
    explicit CodecLibrary(const char *soname) : _library(QString::fromLatin1(soname))
    {
        _library.setLoadHints(QLibrary::ResolveAllSymbolsHint | QLibrary::PreventUnloadHint);
        _complete = _loaded = _library.load();
    }

    template<typename Function>
    Function resolve(const char *name)
    {
        const auto symbol = _loaded ? _library.resolve(name) : nullptr;
        if (!symbol)
            _complete = false;
        return reinterpret_cast<Function>(symbol);
    }

    bool complete() const { return _complete; }

private:
    QLibrary _library;
    bool _loaded;
    bool _complete;
};

#define CODEC_SYMBOL(name) decltype(&::name) name = library.resolve<decltype(&::name)>(#name)
#endif

#ifdef VB_VIPS_SONAME
class ImageDecoder {
public:
    bool initialise();
    QByteArray decode(const QByteArray &path, int edge, Kind kind);
    void shutdown() { vips_shutdown(); }

private:
    QByteArray generate(const QByteArray &path, int edge);

    CodecLibrary library{VB_VIPS_SONAME};
    CODEC_SYMBOL(vips_version);
    CODEC_SYMBOL(vips_init);
    CODEC_SYMBOL(vips_shutdown);
    CODEC_SYMBOL(vips_concurrency_set);
    CODEC_SYMBOL(vips_cache_set_max);
    CODEC_SYMBOL(vips_source_new_from_file);
    CODEC_SYMBOL(vips_foreign_find_load_source);
    CODEC_SYMBOL(vips_image_new_from_source);
    CODEC_SYMBOL(vips_image_get_width);
    CODEC_SYMBOL(vips_image_get_height);
    CODEC_SYMBOL(vips_source_rewind);
    CODEC_SYMBOL(vips_thumbnail_source);
    CODEC_SYMBOL(vips_pngsave_buffer);
    CODEC_SYMBOL(vips_error_clear);
    CODEC_SYMBOL(g_object_unref);
    CODEC_SYMBOL(g_free);
};

bool ImageDecoder::initialise()
{
    // Same ABI check as VIPS_INIT, using the loaded library's symbols.
    constexpr int expectedAbi = VIPS_LIBRARY_CURRENT - VIPS_LIBRARY_AGE;
    if (!library.complete() || vips_version(3) - vips_version(5) != expectedAbi
        || vips_init("vb-file-manager") != 0)
        return false;
    vips_concurrency_set(1);
    vips_cache_set_max(0);
    return true;
}

QByteArray ImageDecoder::decode(const QByteArray &path, int edge, Kind kind)
{
    if (kind != Kind::Image)
        return {};
    const QByteArray output = generate(path, edge);
    vips_error_clear();
    return output;
}

QByteArray ImageDecoder::generate(const QByteArray &path, int edge)
{
    using Image = std::unique_ptr<VipsImage, decltype(g_object_unref)>;
    const std::unique_ptr<VipsSource, decltype(g_object_unref)> input(
        vips_source_new_from_file(path.constData()), g_object_unref);
    if (!input)
        return {};
    const char *loader = vips_foreign_find_load_source(input.get());
    if (!loader)
        return {};
    // Use native raster loaders. Document, vector, and generic ImageMagick
    // loaders can expand external resources and have different page semantics.
    if (strstr(loader, "Svg") || strstr(loader, "Pdf") || strstr(loader, "Magick"))
        return {};

    Image header(vips_image_new_from_source(input.get(), "", "access",
                                           VIPS_ACCESS_SEQUENTIAL, nullptr), g_object_unref);
    if (!header)
        return {};
    const int width = vips_image_get_width(header.get());
    const int height = vips_image_get_height(header.get());
    if (qint64(width) * height > 96'000'000 || width > 32'768 || height > 32'768)
        return {};
    header.reset();

    VipsImage *result = nullptr;
    if (vips_source_rewind(input.get()) != 0
        || vips_thumbnail_source(input.get(), &result, edge, "height", edge,
                                 "size", VIPS_SIZE_DOWN, "fail_on", VIPS_FAIL_ON_ERROR, nullptr) != 0)
        return {};
    const Image thumbnail(result, g_object_unref);
    void *encoded = nullptr;
    size_t bytes = 0;
    if (vips_pngsave_buffer(thumbnail.get(), &encoded, &bytes, "compression", 3,
                            "strip", TRUE, nullptr) != 0)
        return {};
    const std::unique_ptr<void, decltype(g_free)> data(encoded, g_free);
    return bytes <= ThumbnailWire::maxImage
        ? QByteArray(static_cast<const char *>(data.get()), qsizetype(bytes)) : QByteArray();
}
#endif

#ifdef VB_THUMBNAILER_SONAME
class MediaDecoder {
public:
    bool initialise();
    QByteArray decode(const QByteArray &path, int edge, Kind kind);

private:
    // Resolve FFmpeg through the thumbnailer's dependencies so both sides
    // operate on AVFormatContexts from the same library instance.
    CodecLibrary library{VB_THUMBNAILER_SONAME};
    CODEC_SYMBOL(avformat_version);
    CODEC_SYMBOL(avutil_version);
    CODEC_SYMBOL(av_cpu_force_count);
    CODEC_SYMBOL(av_log_set_level);
    CODEC_SYMBOL(av_max_alloc);
    CODEC_SYMBOL(av_dict_set);
    CODEC_SYMBOL(av_dict_free);
    CODEC_SYMBOL(avformat_open_input);
    CODEC_SYMBOL(avformat_close_input);
    CODEC_SYMBOL(video_thumbnailer_create);
    CODEC_SYMBOL(video_thumbnailer_destroy);
    CODEC_SYMBOL(video_thumbnailer_create_image_data);
    CODEC_SYMBOL(video_thumbnailer_destroy_image_data);
    CODEC_SYMBOL(video_thumbnailer_set_size);
    CODEC_SYMBOL(video_thumbnailer_generate_thumbnail_to_buffer);
};

bool MediaDecoder::initialise()
{
    if (!library.complete()
        || (avformat_version() >> 16) != LIBAVFORMAT_VERSION_MAJOR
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

    const std::unique_ptr<video_thumbnailer, decltype(video_thumbnailer_destroy)> thumbnailer(
        video_thumbnailer_create(), video_thumbnailer_destroy);
    const std::unique_ptr<image_data, decltype(video_thumbnailer_destroy_image_data)> image(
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

int serve(Kind defaultKind, bool probe, const Decode &decode)
{
    if (probe)
        return decode ? 0 : 1;

    QFile input;
    QFile output;
    if (!input.open(stdin, QIODevice::ReadOnly) || !output.open(stdout, QIODevice::WriteOnly))
        return 1;
    while (true) {
        const QByteArray line = input.readLine(ThumbnailWire::maxMessage);
        if (!line.endsWith('\n'))
            break;
        QByteArray image;
        if (decode) {
            try {
                image = thumbnail(line, defaultKind, decode);
            } catch (const std::exception &) {
                // Allocation failures and invalid input affect only this thumbnail.
            }
        }
        const quint32 size = qToBigEndian(decode ? quint32(image.size()) : ThumbnailWire::unavailable);
        if (output.write(reinterpret_cast<const char *>(&size), sizeof(size)) != sizeof(size)
            || output.write(image) != image.size() || !output.flush())
            return 1;
        if (!decode)
            break;
    }
    return 0;
}

} // namespace

int runThumbnailWorker(int argc, char **argv)
{
    if (argc != 3 && argc != 4)
        return 1;
    const bool media = std::strcmp(argv[2], "media") == 0;
    if (!media && std::strcmp(argv[2], "image") != 0)
        return 1;
    const bool probe = argc == 4;
    if ((probe && std::strcmp(argv[3], "--probe") != 0) || !prepareWorker(media))
        return 1;

    if (media) {
#ifdef VB_THUMBNAILER_SONAME
        MediaDecoder decoder;
        if (decoder.initialise())
            return serve(Kind::Video, probe, [&decoder](const QByteArray &path, int edge, Kind kind) {
                return decoder.decode(path, edge, kind);
            });
#endif
    } else {
#ifdef VB_VIPS_SONAME
        ImageDecoder decoder;
        if (decoder.initialise()) {
            const int result = serve(Kind::Image, probe, [&decoder](const QByteArray &path, int edge, Kind kind) {
                return decoder.decode(path, edge, kind);
            });
            decoder.shutdown();
            return result;
        }
#endif
    }
    return serve(media ? Kind::Video : Kind::Image, probe, {});
}
