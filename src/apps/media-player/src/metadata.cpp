#include "metadata.h"

#include <vb/mediainfo/mediainfo.h>

extern "C" {
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/dict.h>
}

#include <QCryptographicHash>
#include <QFileInfo>
#include <QJsonValue>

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

QString metaRequestPath(const MetaRequest &request)
{
    if (const auto *probe = std::get_if<ProbeRequest>(&request))
        return probe->path;
    return std::get<StatRequest>(request).path;
}

vb::Result<ProbeResult> probeWithAvformat(const QString &path)
{
    ProbeResult result;
    AVDictionary *options = nullptr;
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    AVFormatContext *format = nullptr;
    const int status = avformat_open_input(&format, path.toUtf8().constData(),
                                            nullptr, &options);
    av_dict_free(&options);
    if (status < 0 || format == nullptr)
        return vb::Result<ProbeResult>::fail(QStringLiteral("unavailable"),
                                              QStringLiteral("The file cannot be read."));
    // Without stream info the duration stays AV_NOPTS and attached-pic
    // parameters (dimensions) are unset — both are load-bearing below.
    if (avformat_find_stream_info(format, nullptr) < 0) {
        avformat_close_input(&format);
        return vb::Result<ProbeResult>::fail(QStringLiteral("unavailable"),
                                              QStringLiteral("The file cannot be read."));
    }

    result.durationMs = format->duration > 0 ? double(format->duration / 1000) : 0.0;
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
    result.hasVideo = hasVideo;
    result.hasAudio = hasAudio;
    result.hasArtwork = hasArtwork;
    result.frameRate = frameRate;
    result.width = videoWidth;
    result.height = videoHeight;

    const QString title = tag(format->metadata, "title");
    const QString artist = tag(format->metadata, "artist");
    const QString album = tag(format->metadata, "album");
    QString lyrics = tag(format->metadata, "lyrics");
    if (lyrics.isEmpty())
        lyrics = tag(format->metadata, "USLT");
    if (!title.isEmpty())
        result.title = title;
    if (!artist.isEmpty())
        result.artist = artist;
    if (!album.isEmpty())
        result.album = album;
    if (!lyrics.isEmpty())
        result.lyrics = lyrics.trimmed();

    avformat_close_input(&format);
    return result;
}

} // namespace

std::optional<MetaRequest> fromJson(const QString &cmd, const QJsonObject &request)
{
    const QString path = request.value(QStringLiteral("path")).toString();
    if (cmd == QLatin1String("statPath"))
        return MetaRequest{StatRequest{path}};
    if (cmd == QLatin1String("probe"))
        return MetaRequest{ProbeRequest{path, false}};
    if (cmd == QLatin1String("probeFull"))
        return MetaRequest{ProbeRequest{path, true}};
    return std::nullopt;
}

std::optional<MetaRequest> fromVariant(const QString &cmd, const QVariantMap &args)
{
    // Match the JSON boundary's type rules: only a string path converts;
    // non-string values read as empty and are rejected by the lane.
    const QString path = QJsonValue::fromVariant(args.value(QStringLiteral("path"))).toString();
    if (cmd == QLatin1String("statPath"))
        return MetaRequest{StatRequest{path}};
    if (cmd == QLatin1String("probe"))
        return MetaRequest{ProbeRequest{path, false}};
    if (cmd == QLatin1String("probeFull"))
        return MetaRequest{ProbeRequest{path, true}};
    return std::nullopt;
}

QJsonObject metaResultToJsonObject(const MetaResult &result)
{
    if (const auto *probe = std::get_if<ProbeResult>(&result)) {
        QJsonObject object;
        object.insert(QStringLiteral("durationMs"), probe->durationMs);
        object.insert(QStringLiteral("hasVideo"), probe->hasVideo);
        object.insert(QStringLiteral("hasAudio"), probe->hasAudio);
        object.insert(QStringLiteral("hasArtwork"), probe->hasArtwork);
        object.insert(QStringLiteral("frameRate"), probe->frameRate);
        object.insert(QStringLiteral("width"), probe->width);
        object.insert(QStringLiteral("height"), probe->height);
        if (probe->title.has_value())
            object.insert(QStringLiteral("title"), *probe->title);
        if (probe->artist.has_value())
            object.insert(QStringLiteral("artist"), *probe->artist);
        if (probe->album.has_value())
            object.insert(QStringLiteral("album"), *probe->album);
        if (probe->lyrics.has_value())
            object.insert(QStringLiteral("lyrics"), *probe->lyrics);
        object.insert(QStringLiteral("path"), probe->path);
        object.insert(QStringLiteral("cached"), probe->cached);
        return object;
    }
    if (const auto *full = std::get_if<ProbeFullResult>(&result)) {
        return QJsonObject{{QStringLiteral("path"), full->path},
                           {QStringLiteral("json"), full->json}};
    }
    if (const auto *stat = std::get_if<StatResult>(&result)) {
        return QJsonObject{{QStringLiteral("path"), stat->path},
                           {QStringLiteral("exists"), stat->exists},
                           {QStringLiteral("isDir"), stat->isDir},
                           {QStringLiteral("isFile"), stat->isFile},
                           {QStringLiteral("size"), double(stat->size)}};
    }
    return {};
}

vb::Result<ProbeResult> MetadataLane::probeFile(const QString &path)
{
    const QString fingerprint = fingerprintOf(path);
    if (fingerprint.isEmpty())
        return vb::Result<ProbeResult>::fail(QStringLiteral("unavailable"),
                                              QStringLiteral("The file cannot be read."));
    const auto cached = _cache.find(path);
    if (cached != _cache.end() && cached->fingerprint == fingerprint) {
        ProbeResult hit = cached->result;
        hit.path = path;
        hit.cached = true;
        return hit;
    }
    vb::Result<ProbeResult> probed = probeWithAvformat(path);
    if (!probed.ok())
        return probed;
    if (_cache.size() >= 128)
        _cache.clear();
    ProbeResult value = probed.take();
    _cache.insert(path, {fingerprint, value});
    value.path = path;
    value.cached = false;
    return value;
}

vb::Result<ProbeFullResult> MetadataLane::probeFullFile(const QString &path)
{
    QByteArray json;
    if (!vb::mediainfo::available())
        return vb::Result<ProbeFullResult>::fail(
            QStringLiteral("unavailable"),
            QStringLiteral("MediaInfo is not installed"));
    if (!vb::mediainfo::mediaInfoFullJson(path, &json))
        return vb::Result<ProbeFullResult>::fail(
            QStringLiteral("unavailable"),
            QStringLiteral("No readable metadata"));
    return ProbeFullResult{path, QString::fromUtf8(json)};
}

vb::Result<StatResult> MetadataLane::statFile(const QString &path)
{
    const QFileInfo info(path);
    return StatResult{path, info.exists(), info.isDir(), info.isFile(), info.size()};
}

vb::ipc::Reply MetadataLane::execute(const JobPtr &job)
{
    auto *meta = std::get_if<MetaRequest>(&job->metaRequest);
    if (meta == nullptr) {
        job->metaResult = BackendError{QStringLiteral("invalid-argument"),
                                       QStringLiteral("A local absolute path is required.")};
        return {};
    }
    const QString path = metaRequestPath(*meta);
    if (path.isEmpty() || !path.startsWith(QLatin1Char('/'))) {
        job->metaResult = BackendError{QStringLiteral("invalid-argument"),
                                       QStringLiteral("A local absolute path is required.")};
        return {};
    }
    if (job->cancelled()) {
        job->metaResult = BackendError{QStringLiteral("cancelled"),
                                       QStringLiteral("The probe was cancelled.")};
        return {};
    }

    const auto store = [&job](auto result) {
        if (result.ok())
            job->metaResult = result.take();
        else
            job->metaResult = BackendError{result.errorCode(), result.errorMessage()};
    };
    if (std::holds_alternative<StatRequest>(*meta)) {
        store(statFile(path));
        return {};
    }
    const ProbeRequest &request = std::get<ProbeRequest>(*meta);
    if (request.full)
        store(probeFullFile(request.path));
    else
        store(probeFile(request.path));
    return {};
}
