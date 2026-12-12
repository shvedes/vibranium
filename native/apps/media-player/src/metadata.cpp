#include "metadata.h"

#include <vb/mediainfo/mediainfo.h>

extern "C" {
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/dict.h>
}

#include <QCryptographicHash>
#include <QFileInfo>

#include <sys/stat.h>

namespace {

QString fingerprintOf(const QString &path)
{
    struct stat st {};
    if (::stat(path.toUtf8().constData(), &st) != 0 || !S_ISREG(st.st_mode))
        return {};
    QCryptographicHash hash(QCryptographicHash::Sha256);
    hash.addData(path.toUtf8());
    for (const qint64 value : {qint64(st.st_dev), qint64(st.st_ino),
                               qint64(st.st_size), qint64(st.st_mtim.tv_sec),
                               qint64(st.st_mtim.tv_nsec), qint64(st.st_ctim.tv_sec),
                               qint64(st.st_ctim.tv_nsec)})
        hash.addData(QByteArrayView(reinterpret_cast<const char *>(&value),
                                     sizeof(value)));
    return QString::fromLatin1(hash.result().toHex());
}

QString tag(AVDictionary *dict, const char *key)
{
    const AVDictionaryEntry *entry = av_dict_get(dict, key, nullptr, 0);
    return entry ? QString::fromUtf8(entry->value) : QString();
}

QJsonObject probeWithAvformat(const QString &path)
{
    QJsonObject result;
    AVDictionary *options = nullptr;
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    AVFormatContext *format = nullptr;
    const int status = avformat_open_input(&format, path.toUtf8().constData(),
                                            nullptr, &options);
    av_dict_free(&options);
    if (status < 0 || format == nullptr)
        return result;
    // Without stream info the duration stays AV_NOPTS and attached-pic
    // parameters (dimensions) are unset — both are load-bearing below.
    if (avformat_find_stream_info(format, nullptr) < 0) {
        avformat_close_input(&format);
        return result;
    }

    result.insert(QStringLiteral("durationMs"),
                  format->duration > 0 ? double(format->duration / 1000) : 0.0);
    bool hasVideo = false;
    bool hasAudio = false;
    bool hasArtwork = false;
    double frameRate = 0;
    int videoWidth = 0;
    int videoHeight = 0;
    for (unsigned i = 0; i < format->nb_streams; ++i) {
        const AVStream *stream = format->streams[i];
        const AVCodecParameters *params = stream->codecpar;
        if (params->codec_type == AVMEDIA_TYPE_VIDEO) {
            hasVideo = true;
            if ((stream->disposition & AV_DISPOSITION_ATTACHED_PIC) != 0
                && params->width > 0)
                hasArtwork = true;
            if (frameRate == 0 && stream->avg_frame_rate.num > 0
                && stream->avg_frame_rate.den > 0)
                frameRate = av_q2d(stream->avg_frame_rate);
            if (videoWidth == 0 && params->width > 0) {
                videoWidth = params->width;
                videoHeight = params->height;
            }
        } else if (params->codec_type == AVMEDIA_TYPE_AUDIO) {
            hasAudio = true;
        }
    }
    result.insert(QStringLiteral("hasVideo"), hasVideo);
    result.insert(QStringLiteral("hasAudio"), hasAudio);
    result.insert(QStringLiteral("hasArtwork"), hasArtwork);
    result.insert(QStringLiteral("frameRate"), frameRate);
    result.insert(QStringLiteral("width"), videoWidth);
    result.insert(QStringLiteral("height"), videoHeight);

    const QString title = tag(format->metadata, "title");
    const QString artist = tag(format->metadata, "artist");
    const QString album = tag(format->metadata, "album");
    QString lyrics = tag(format->metadata, "lyrics");
    if (lyrics.isEmpty())
        lyrics = tag(format->metadata, "USLT");
    if (!title.isEmpty())
        result.insert(QStringLiteral("title"), title);
    if (!artist.isEmpty())
        result.insert(QStringLiteral("artist"), artist);
    if (!album.isEmpty())
        result.insert(QStringLiteral("album"), album);
    if (!lyrics.isEmpty())
        result.insert(QStringLiteral("lyrics"), lyrics.trimmed());

    avformat_close_input(&format);
    return result;
}

} // namespace

vb::ipc::Reply MetadataLane::execute(const JobPtr &job)
{
    const QString path = job->request.value(QStringLiteral("path")).toString();
    if (path.isEmpty() || !path.startsWith(QLatin1Char('/')))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A local absolute path is required."));
    if (job->cancelled())
        return vb::ipc::Reply::fail(QStringLiteral("cancelled"),
                                     QStringLiteral("The probe was cancelled."));

    if (job->cmd == QLatin1String("statPath")) {
        const QFileInfo info(path);
        return vb::ipc::Reply::ok(
            {{QStringLiteral("path"), path},
             {QStringLiteral("exists"), info.exists()},
             {QStringLiteral("isDir"), info.isDir()},
             {QStringLiteral("isFile"), info.isFile()},
             {QStringLiteral("size"), double(info.size())}});
    }
    if (job->cmd == QLatin1String("probeFull")) {
        QByteArray json;
        if (!vb::mediainfo::available())
            return vb::ipc::Reply::fail(
                QStringLiteral("unavailable"),
                QStringLiteral("MediaInfo is not installed"));
        if (!vb::mediainfo::mediaInfoFullJson(path, &json))
            return vb::ipc::Reply::fail(
                QStringLiteral("unavailable"),
                QStringLiteral("No readable metadata"));
        return vb::ipc::Reply::ok(
            {{QStringLiteral("path"), path},
             {QStringLiteral("json"), QString::fromUtf8(json)}});
    }

    // probe
    const QString fingerprint = fingerprintOf(path);
    if (fingerprint.isEmpty())
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("The file cannot be read."));
    const auto cached = _cache.find(path);
    if (cached != _cache.end() && cached->fingerprint == fingerprint) {
        QJsonObject hit = cached->result;
        hit.insert(QStringLiteral("path"), path);
        hit.insert(QStringLiteral("cached"), true);
        return vb::ipc::Reply::ok(hit);
    }
    QJsonObject result = probeWithAvformat(path);
    if (result.isEmpty())
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("The file cannot be read."));
    if (_cache.size() >= 128)
        _cache.clear();
    _cache.insert(path, {fingerprint, result});
    result.insert(QStringLiteral("path"), path);
    result.insert(QStringLiteral("cached"), false);
    return vb::ipc::Reply::ok(result);
}
