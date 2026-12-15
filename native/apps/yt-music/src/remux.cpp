#include "remux.h"

#include "readahead.h"

extern "C" {
#include <libavformat/avformat.h>
#include <libavutil/error.h>
}

#include <QFile>
#include <QPair>
#include <QRegularExpression>
#include <QUrl>

#include <chrono>
#include <cstring>
#include <cmath>

namespace vb::ytmusic {
namespace {

qint64 nowMs()
{
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

QString avError(int err)
{
    char buf[AV_ERROR_MAX_STRING_SIZE] = {};
    av_strerror(err, buf, sizeof(buf));
    return QString::fromUtf8(buf);
}

// Interrupt policy, polled by FFmpeg during every blocking operation:
// stop on cancellation, when no data has arrived for kStallMs (a hung
// connection), or past the overall deadline.
struct Guard {
    const std::atomic<bool> *cancel = nullptr;
    qint64 lastProgressMs = 0;
    qint64 deadlineMs = 0;
    bool stalled = false;
    static constexpr qint64 kStallMs = 30000;
};

int interrupt(void *opaque)
{
    auto *g = static_cast<Guard *>(opaque);
    const qint64 now = nowMs();
    if (g->cancel->load(std::memory_order_relaxed))
        return 1;
    if (now - g->lastProgressMs > Guard::kStallMs || now > g->deadlineMs) {
        g->stalled = true;
        return 1;
    }
    return 0;
}

RemuxResult failure(const char *code, QString message, int httpStatus = 0)
{
    RemuxResult r;
    r.code = QString::fromLatin1(code);
    r.message = std::move(message);
    r.httpStatus = httpStatus;
    return r;
}

// Same input classification as the decoder (FFmpeg error codes only):
// an explicit 4xx is a refusal to respect, everything else transport.
RemuxResult inputFailure(int err, const Guard &guard, const std::atomic<bool> &cancel, const char *stage)
{
    if (cancel.load())
        return failure("download-cancelled", QStringLiteral("The download was cancelled."));
    if (guard.stalled)
        return failure("transport-interrupted", QStringLiteral("The download stalled and was stopped."));
    switch (err) {
    case AVERROR_HTTP_FORBIDDEN:
        return failure("source-access-denied", QStringLiteral("The media source refused access (HTTP 403)."), 403);
    case AVERROR_HTTP_UNAUTHORIZED:
        return failure("source-access-denied", QStringLiteral("The media source refused access (HTTP 401)."), 401);
    case AVERROR_HTTP_NOT_FOUND:
        return failure("source-access-denied", QStringLiteral("The media source was not found (HTTP 404)."), 404);
    case AVERROR_HTTP_BAD_REQUEST:
    case AVERROR_HTTP_OTHER_4XX:
        return failure("source-access-denied", QStringLiteral("The media source rejected the request (HTTP 4xx)."));
    default:
        return failure("transport-interrupted",
                       QStringLiteral("Reading the media failed while %1: %2")
                           .arg(QString::fromLatin1(stage), avError(err)));
    }
}

void setTag(AVDictionary **dict, const char *key, const QString &value)
{
    if (!value.trimmed().isEmpty())
        av_dict_set(dict, key, value.trimmed().toUtf8().constData(), 0);
}

// Re-open the written file and check it is real audio of about the
// expected length: a transfer cut short must never pass as complete.
RemuxResult verify(const QString &path, double expectedDurationSec)
{
    AVFormatContext *in = nullptr;
    const QByteArray url = "file:" + QFile::encodeName(path);
    AVDictionary *opts = nullptr;
    av_dict_set(&opts, "protocol_whitelist", "file", 0);
    int err = avformat_open_input(&in, url.constData(), nullptr, &opts);
    av_dict_free(&opts);
    if (err < 0)
        return failure("verify-failed", QStringLiteral("The written file cannot be read back: ") + avError(err));
    err = avformat_find_stream_info(in, nullptr);
    const int stream = err < 0 ? -1 : av_find_best_stream(in, AVMEDIA_TYPE_AUDIO, -1, -1, nullptr, 0);
    double duration = in->duration > 0 ? double(in->duration) / AV_TIME_BASE : 0;
    if (stream >= 0 && duration <= 0 && in->streams[stream]->duration > 0)
        duration = in->streams[stream]->duration * av_q2d(in->streams[stream]->time_base);
    avformat_close_input(&in);
    if (stream < 0)
        return failure("verify-failed", QStringLiteral("The written file has no audio stream."));
    // Tolerance: containers round differently and providers' declared
    // lengths are approximate; a real truncation is far larger than this.
    const double tolerance = qMax(3.0, expectedDurationSec * 0.03);
    if (duration <= 0 || (expectedDurationSec > 0 && std::fabs(duration - expectedDurationSec) > tolerance))
        return failure("verify-failed",
                       QStringLiteral("The written file is %1 s long, expected about %2 s.")
                           .arg(duration, 0, 'f', 1).arg(expectedDurationSec, 0, 'f', 1));
    RemuxResult r;
    r.ok = true;
    r.durationSec = duration;
    return r;
}

} // namespace

namespace {

// Pixel size from a JPEG's SOF marker (0x0 when not found).
QPair<int, int> jpegSize(const QByteArray &jpeg)
{
    const auto *d = reinterpret_cast<const uchar *>(jpeg.constData());
    qsizetype i = 2;
    while (i + 9 < jpeg.size()) {
        if (d[i] != 0xFF)
            return {0, 0};
        const uchar marker = d[i + 1];
        const int length = (d[i + 2] << 8) | d[i + 3];
        if (marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC)
            return {(d[i + 7] << 8) | d[i + 8], (d[i + 5] << 8) | d[i + 6]};
        i += 2 + length;
    }
    return {0, 0};
}

void appendBe32(QByteArray &out, quint32 v)
{
    out.append(char(v >> 24)).append(char(v >> 16)).append(char(v >> 8)).append(char(v));
}

} // namespace

QByteArray pictureBlockBase64(const QByteArray &jpeg)
{
    const auto [width, height] = jpegSize(jpeg);
    QByteArray block;
    appendBe32(block, 3); // front cover
    const QByteArray mime = "image/jpeg";
    appendBe32(block, quint32(mime.size()));
    block += mime;
    appendBe32(block, 0); // empty description
    appendBe32(block, quint32(width));
    appendBe32(block, quint32(height));
    appendBe32(block, 24); // colour depth
    appendBe32(block, 0); // not indexed
    appendBe32(block, quint32(jpeg.size()));
    block += jpeg;
    return block.toBase64();
}

QString readEmbeddedLyrics(const QString &path)
{
    AVFormatContext *ctx = nullptr;
    AVDictionary *opts = nullptr;
    av_dict_set(&opts, "protocol_whitelist", "file", 0);
    const QByteArray url = "file:" + QFile::encodeName(path);
    const int err = avformat_open_input(&ctx, url.constData(), nullptr, &opts);
    av_dict_free(&opts);
    if (err < 0)
        return {};
    // MP4 ©lyr surfaces as "lyrics"; Vorbis comments may carry a language
    // suffix ("LYRICS-eng"), so prefix-match without case.
    const auto find = [](AVDictionary *dict) {
        const AVDictionaryEntry *e = av_dict_get(dict, "lyrics", nullptr, AV_DICT_IGNORE_SUFFIX);
        return e ? QString::fromUtf8(e->value) : QString();
    };
    QString text = find(ctx->metadata);
    for (unsigned i = 0; i < ctx->nb_streams && text.isEmpty(); ++i) {
        if (ctx->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO)
            text = find(ctx->streams[i]->metadata);
    }
    avformat_close_input(&ctx);
    return text.left(512 * 1024);
}

RemuxContainer containerForCodec(const QString &codec)
{
    const QString c = codec.toLower();
    if (c == QLatin1String("opus"))
        return {"ogg", "opus"};
    if (c.startsWith(QLatin1String("mp4a")) || c == QLatin1String("aac"))
        return {"ipod", "m4a"};
    if (c == QLatin1String("vorbis"))
        return {"ogg", "ogg"};
    if (c == QLatin1String("mp3"))
        return {"mp3", "mp3"};
    return {"matroska", "mka"};
}

RemuxResult remuxToFile(const SourceDesc &source, const QString &outputPath, const RemuxContainer &container,
                        const RemuxTags &tags, double expectedDurationSec, const std::atomic<bool> &cancel,
                        const std::function<void(double)> &progress)
{
    Guard guard;
    guard.cancel = &cancel;
    guard.lastProgressMs = nowMs();
    guard.deadlineMs = guard.lastProgressMs + 20 * 60 * 1000; // generous: hours-long mixes on slow links

    // --- input: same protocol and format whitelists as the decoder -------
    const QUrl url(source.url);
    const bool local = url.isLocalFile() && source.trustedLocal;
    if (!local && url.scheme() != QLatin1String("https") && url.scheme() != QLatin1String("http"))
        return failure("remux-failed", QStringLiteral("Unsupported media source."));
    AVFormatContext *in = avformat_alloc_context();
    if (!in)
        return failure("remux-failed", QStringLiteral("Out of memory."));
    in->interrupt_callback = {interrupt, &guard};
    AVDictionary *opts = nullptr;
    av_dict_set(&opts, "rw_timeout", "15000000", 0);
    av_dict_set(&opts, "protocol_whitelist",
                local ? "file" : url.scheme() == QLatin1String("https") ? "https,tcp,tls" : "http,https,tcp,tls", 0);
    av_dict_set(&opts, "format_whitelist", "aac,matroska,mp3,mov,ogg,wav,webm", 0);
    QByteArray headers;
    for (const QString &header : source.headers) {
        if (header.indexOf(QLatin1Char(':')) < 1 || header.contains(QLatin1Char('\r'))
            || header.contains(QLatin1Char('\n')) || header.contains(QChar::Null)) {
            av_dict_free(&opts);
            avformat_free_context(in);
            return failure("remux-failed", QStringLiteral("Invalid media request headers."));
        }
        headers += header.toUtf8() + "\r\n";
    }
    if (!headers.isEmpty())
        av_dict_set(&opts, "headers", headers.constData(), 0);
    const QByteArray input = local ? "file:" + QFile::encodeName(url.toLocalFile()) : url.toEncoded();
    // Network input goes through the same read-ahead as playback, so it
    // uses the Qt network stack instead of loading GnuTLS (mediahttp.h).
    // Declared before the input closer: it must outlive the demuxer.
    std::unique_ptr<ReadAhead> readAhead;
    int err = 0;
    if (!local) {
        err = ReadAhead::open(input.constData(), opts, &interrupt, &guard, kReadAheadMinBytes,
                              nullptr, readAhead);
        if (err < 0) {
            av_dict_free(&opts);
            avformat_free_context(in);
            return inputFailure(err, guard, cancel, "opening");
        }
        in->pb = readAhead->avio();
        in->flags |= AVFMT_FLAG_CUSTOM_IO;
    }
    err = avformat_open_input(&in, input.constData(), nullptr, &opts);
    av_dict_free(&opts);
    if (err < 0)
        return inputFailure(err, guard, cancel, "opening");
    struct InputCloser {
        AVFormatContext **ctx;
        ~InputCloser() { avformat_close_input(ctx); }
    } inputCloser{&in};
    if ((err = avformat_find_stream_info(in, nullptr)) < 0)
        return inputFailure(err, guard, cancel, "probing");
    const int audio = av_find_best_stream(in, AVMEDIA_TYPE_AUDIO, -1, -1, nullptr, 0);
    if (audio < 0)
        return failure("remux-failed", QStringLiteral("The media has no audio stream."));
    AVStream *inStream = in->streams[audio];
    const double total = expectedDurationSec > 0 ? expectedDurationSec
        : in->duration > 0                     ? double(in->duration) / AV_TIME_BASE
                                               : 0;

    // --- output ----------------------------------------------------------
    AVFormatContext *out = nullptr;
    const QByteArray outPath = QFile::encodeName(outputPath);
    if ((err = avformat_alloc_output_context2(&out, nullptr, container.muxer, outPath.constData())) < 0 || !out)
        return failure("remux-failed", QStringLiteral("Cannot create the output container: ") + avError(err));
    struct OutputCloser {
        AVFormatContext *ctx;
        ~OutputCloser()
        {
            if (ctx->pb)
                avio_closep(&ctx->pb);
            avformat_free_context(ctx);
        }
    } outputCloser{out};
    AVStream *outStream = avformat_new_stream(out, nullptr);
    if (!outStream || avcodec_parameters_copy(outStream->codecpar, inStream->codecpar) < 0)
        return failure("remux-failed", QStringLiteral("Cannot create the output stream."));
    outStream->codecpar->codec_tag = 0;
    outStream->time_base = inStream->time_base;
    // Tags go on both levels: MP4 reads container metadata, Ogg writes the
    // stream's Vorbis comment block.
    for (AVDictionary **dict : {&out->metadata, &outStream->metadata}) {
        setTag(dict, "title", tags.title);
        setTag(dict, "artist", tags.artist);
        setTag(dict, "album", tags.album);
        setTag(dict, "album_artist", tags.albumArtist);
        setTag(dict, "date", tags.date);
        setTag(dict, "track", tags.trackNumber);
        setTag(dict, "disc", tags.discNumber);
        setTag(dict, "comment", tags.comment);
        setTag(dict, "lyrics", tags.lyrics);
    }
    // Cover art. Ogg/Opus: the standard picture comment on the audio stream.
    // MP4: an attached-picture stream whose single packet becomes `covr`.
    const bool ogg = qstrcmp(container.muxer, "ogg") == 0;
    const bool mp4 = qstrcmp(container.muxer, "ipod") == 0;
    AVStream *coverStream = nullptr;
    if (!tags.coverJpeg.isEmpty() && tags.coverJpeg.size() <= 4 * 1024 * 1024) {
        if (ogg) {
            av_dict_set(&outStream->metadata, "METADATA_BLOCK_PICTURE",
                        pictureBlockBase64(tags.coverJpeg).constData(), 0);
        } else if (mp4) {
            coverStream = avformat_new_stream(out, nullptr);
            if (coverStream) {
                const auto [width, height] = jpegSize(tags.coverJpeg);
                coverStream->codecpar->codec_type = AVMEDIA_TYPE_VIDEO;
                coverStream->codecpar->codec_id = AV_CODEC_ID_MJPEG;
                coverStream->codecpar->width = width;
                coverStream->codecpar->height = height;
                coverStream->disposition = AV_DISPOSITION_ATTACHED_PIC;
                coverStream->time_base = AVRational{1, 90000};
            }
        }
    }
    out->interrupt_callback = {interrupt, &guard};
    if ((err = avio_open2(&out->pb, outPath.constData(), AVIO_FLAG_WRITE, &out->interrupt_callback, nullptr)) < 0)
        return failure("remux-failed", QStringLiteral("Cannot write the download file: ") + avError(err));
    AVDictionary *muxOpts = nullptr;
    if (qstrcmp(container.muxer, "ipod") == 0)
        av_dict_set(&muxOpts, "movflags", "+faststart", 0);
    err = avformat_write_header(out, &muxOpts);
    av_dict_free(&muxOpts);
    if (err < 0)
        return failure("remux-failed", QStringLiteral("Cannot start the output container: ") + avError(err));

    AVPacket *packet = av_packet_alloc();
    if (!packet)
        return failure("remux-failed", QStringLiteral("Out of memory."));
    if (coverStream) {
        // The cover is the attached-picture stream's only packet.
        if (av_new_packet(packet, int(tags.coverJpeg.size())) == 0) {
            memcpy(packet->data, tags.coverJpeg.constData(), size_t(tags.coverJpeg.size()));
            packet->stream_index = coverStream->index;
            packet->flags |= AV_PKT_FLAG_KEY;
            packet->pts = packet->dts = 0;
            av_interleaved_write_frame(out, packet); // best effort: audio matters more
        }
        av_packet_unref(packet);
    }
    double lastReported = -1;
    while (true) {
        err = av_read_frame(in, packet);
        if (err == AVERROR_EOF)
            break;
        if (err < 0) {
            av_packet_free(&packet);
            return inputFailure(err, guard, cancel, "downloading");
        }
        guard.lastProgressMs = nowMs();
        if (packet->stream_index != audio) {
            av_packet_unref(packet);
            continue;
        }
        if (total > 0 && packet->pts != AV_NOPTS_VALUE && progress) {
            const double done = qBound(0.0, packet->pts * av_q2d(inStream->time_base) / total, 1.0);
            if (done - lastReported >= 0.01) {
                lastReported = done;
                progress(done);
            }
        }
        packet->stream_index = outStream->index;
        av_packet_rescale_ts(packet, inStream->time_base, outStream->time_base);
        packet->pos = -1;
        err = av_interleaved_write_frame(out, packet);
        if (err < 0) {
            av_packet_free(&packet);
            return failure("remux-failed", QStringLiteral("Writing the download failed: ") + avError(err));
        }
    }
    av_packet_free(&packet);
    if ((err = av_write_trailer(out)) < 0)
        return failure("remux-failed", QStringLiteral("Finishing the download failed: ") + avError(err));
    avio_closep(&out->pb);
    if (cancel.load())
        return failure("download-cancelled", QStringLiteral("The download was cancelled."));

    RemuxResult verified = verify(outputPath, total);
    if (verified.ok)
        verified.bytes = QFile(outputPath).size();
    if (progress)
        progress(1.0);
    return verified;
}

} // namespace vb::ytmusic
