#include "local_library.h"

#include "actions.h"

extern "C" {
#include <libavformat/avformat.h>
}

#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QDirIterator>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QPointer>
#include <QSaveFile>
#include <QSet>
#include <QUrl>

#include <algorithm>

namespace vb::ytmusic {
namespace {

constexpr int kMaxFiles = 20000;
constexpr int kMaxDepth = 8;
constexpr int kDefaultLimit = 200;
constexpr int kMaxLimit = 1000;

const QSet<QString> kAudioExtensions{QStringLiteral("opus"), QStringLiteral("m4a"), QStringLiteral("mka"),
                                     QStringLiteral("mp3"),  QStringLiteral("flac"), QStringLiteral("ogg"),
                                     QStringLiteral("oga"),  QStringLiteral("wav"), QStringLiteral("aac"),
                                     QStringLiteral("webm"), QStringLiteral("mp4"), QStringLiteral("wma")};

QString hashId(const char *prefix, const QString &text)
{
    return QLatin1String(prefix)
        + QString::fromLatin1(QCryptographicHash::hash(text.toUtf8(), QCryptographicHash::Sha1).toHex().left(20));
}

QString primaryArtist(const LocalTrack &t)
{
    QString name;
    if (!t.artists.isEmpty())
        name = t.artists.first().toObject().value(QStringLiteral("name")).toString();
    else if (!t.albumArtist.isEmpty())
        name = t.albumArtist;
    else
        name = t.artist;
    // Featured-credit suffixes are not part of the primary identity
    // ("Juice WRLD feat. X" is still Juice WRLD).
    static const QRegularExpression feat(
        QStringLiteral("\\s+(feat\\.?|ft\\.?|featuring|with)\\s+.*$"),
        QRegularExpression::CaseInsensitiveOption);
    name = name.replace(feat, QString()).trimmed();
    // Tag-only bylines carry collaborators inline ("A & B",
    // "A, B & C"): the primary artist is the first segment, so one
    // artist does not splinter into a card per featured guest.
    // Parsed credits (app downloads) already split these above.
    if (t.artists.isEmpty()) {
        const int amp = name.indexOf(QLatin1String(" & "));
        const int comma = name.indexOf(QLatin1String(", "));
        const int at = amp < 0 ? comma : comma < 0 ? amp : qMin(amp, comma);
        if (at > 0)
            name = name.left(at).trimmed();
    }
    return name;
}

QString albumKey(const LocalTrack &t)
{
    return primaryArtist(t).toLower() + QLatin1Char('|') + t.album.toLower();
}

QString displayArtist(const QString &name)
{
    return name.isEmpty() ? QStringLiteral("Unknown artist") : name;
}

// Tags via FFmpeg (container metadata, then the first audio stream's, which
// is where Ogg keeps its Vorbis comments). No stream probing: the header
// read is enough for tags and, for Ogg/MP4/Matroska, the duration.
void readTags(const QString &absPath, LocalTrack &t)
{
    AVFormatContext *ctx = nullptr;
    AVDictionary *opts = nullptr;
    av_dict_set(&opts, "protocol_whitelist", "file", 0);
    const QByteArray url = "file:" + QFile::encodeName(absPath);
    const int err = avformat_open_input(&ctx, url.constData(), nullptr, &opts);
    av_dict_free(&opts);
    if (err < 0)
        return;
    const auto tag = [ctx](const char *key) {
        const AVDictionaryEntry *e = av_dict_get(ctx->metadata, key, nullptr, 0);
        if (!e) {
            for (unsigned i = 0; i < ctx->nb_streams && !e; ++i) {
                if (ctx->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO)
                    e = av_dict_get(ctx->streams[i]->metadata, key, nullptr, 0);
            }
        }
        return e ? QString::fromUtf8(e->value).trimmed().left(512) : QString();
    };
    t.title = tag("title");
    t.artist = tag("artist");
    t.album = tag("album");
    t.albumArtist = tag("album_artist");
    t.trackNo = tag("track").section(QLatin1Char('/'), 0, 0).toInt();
    t.year = tag("date").left(4).toInt();
    t.embeddedLyrics = !tag("lyrics").isEmpty();
    if (ctx->duration > 0)
        t.durationSec = double(ctx->duration) / AV_TIME_BASE;
    avformat_close_input(&ctx);
}

// The scan itself (worker thread): walks the root, reuses cached tags for
// unchanged files, reads tags for new/changed ones, joins app downloads.
QList<LocalTrack> scanRoot(const QString &root, const QHash<QString, LocalTrack> &previous, const DownloadJoin &join)
{
    QList<LocalTrack> out;
    const QDir rootDir(root);
    if (root.isEmpty() || !rootDir.exists())
        return out;
    QDirIterator it(root, QDir::Files | QDir::NoSymLinks | QDir::Readable, QDirIterator::Subdirectories);
    while (it.hasNext() && out.size() < kMaxFiles) {
        const QFileInfo info = it.nextFileInfo();
        if (!kAudioExtensions.contains(info.suffix().toLower()))
            continue;
        const QString rel = rootDir.relativeFilePath(info.absoluteFilePath());
        if (rel.startsWith(QLatin1String("..")) || rel.count(QLatin1Char('/')) > kMaxDepth)
            continue;
        LocalTrack t;
        const auto cached = previous.constFind(rel);
        if (cached != previous.cend() && cached->bytes == info.size()
            && cached->mtimeMs == info.lastModified().toMSecsSinceEpoch()) {
            t = *cached;
        } else {
            t.relPath = rel;
            t.bytes = info.size();
            t.mtimeMs = info.lastModified().toMSecsSinceEpoch();
            readTags(info.absoluteFilePath(), t);
        }
        // Join with the download index (it may have changed since the cache).
        t.fromDownload = false;
        if (const auto dl = join.constFind(info.absoluteFilePath()); dl != join.cend()) {
            t.fromDownload = true;
            t.id = dl->id;
            if (!dl->title.isEmpty())
                t.title = dl->title;
            if (!dl->artist.isEmpty())
                t.artist = dl->artist;
            if (!dl->album.isEmpty())
                t.album = dl->album;
            t.artworkUrl = dl->artworkUrl;
            t.artists = dl->artists;
            if (dl->durationSec > 0 && t.durationSec <= 0)
                t.durationSec = dl->durationSec;
        } else {
            t.id = hashId("local:", rel);
            t.artworkUrl.clear();
            t.artists = {};
        }
        if (t.title.isEmpty())
            t.title = info.completeBaseName();
        const QString base = info.absolutePath() + QLatin1Char('/') + info.completeBaseName();
        t.lyrics = t.embeddedLyrics || QFileInfo::exists(base + QStringLiteral(".lrc"))
            || QFileInfo::exists(base + QStringLiteral(".txt"))
            || QFileInfo::exists(info.absoluteFilePath() + QStringLiteral(".lrc"));
        out.append(t);
    }
    return out;
}

bool lessTrack(const LocalTrack &a, const LocalTrack &b)
{
    const int artist = QString::compare(primaryArtist(a), primaryArtist(b), Qt::CaseInsensitive);
    if (artist != 0)
        return artist < 0;
    const int album = QString::compare(a.album, b.album, Qt::CaseInsensitive);
    if (album != 0)
        return album < 0;
    if (a.trackNo != b.trackNo)
        return a.trackNo < b.trackNo;
    return QString::compare(a.title, b.title, Qt::CaseInsensitive) < 0;
}

} // namespace

QJsonObject LocalTrack::toJson() const
{
    return {{QStringLiteral("id"), id},          {QStringLiteral("path"), relPath},
            {QStringLiteral("title"), title},    {QStringLiteral("artist"), artist},
            {QStringLiteral("album"), album},    {QStringLiteral("albumArtist"), albumArtist},
            {QStringLiteral("trackNo"), trackNo}, {QStringLiteral("year"), year},
            {QStringLiteral("durationSec"), durationSec}, {QStringLiteral("bytes"), double(bytes)},
            {QStringLiteral("mtimeMs"), double(mtimeMs)},
            {QStringLiteral("embeddedLyrics"), embeddedLyrics}};
}

std::optional<LocalTrack> LocalTrack::fromJson(const QJsonObject &o)
{
    LocalTrack t;
    t.relPath = o.value(QStringLiteral("path")).toString();
    if (t.relPath.isEmpty() || t.relPath.startsWith(QLatin1Char('/')) || t.relPath.contains(QLatin1String("..")))
        return std::nullopt;
    t.id = o.value(QStringLiteral("id")).toString();
    t.title = o.value(QStringLiteral("title")).toString();
    t.artist = o.value(QStringLiteral("artist")).toString();
    t.album = o.value(QStringLiteral("album")).toString();
    t.albumArtist = o.value(QStringLiteral("albumArtist")).toString();
    t.trackNo = o.value(QStringLiteral("trackNo")).toInt();
    t.year = o.value(QStringLiteral("year")).toInt();
    t.durationSec = o.value(QStringLiteral("durationSec")).toDouble();
    t.bytes = qint64(o.value(QStringLiteral("bytes")).toDouble());
    t.mtimeMs = qint64(o.value(QStringLiteral("mtimeMs")).toDouble());
    t.embeddedLyrics = o.value(QStringLiteral("embeddedLyrics")).toBool();
    return t;
}

LocalLibrary::LocalLibrary(QString stateDir, QObject *parent) : QObject(parent), _stateDir(std::move(stateDir))
{
    _pool.setMaxThreadCount(1);
    loadCache();
    loadPlays();
}

LocalLibrary::~LocalLibrary()
{
    _pool.waitForDone();
}

void LocalLibrary::loadCache()
{
    QFile file(QDir(_stateDir).filePath(QStringLiteral("local-library.json")));
    if (!file.open(QIODevice::ReadOnly) || file.size() > 64 * 1024 * 1024)
        return;
    const QJsonObject root = QJsonDocument::fromJson(file.readAll()).object();
    if (root.value(QStringLiteral("version")).toInt() != 1)
        return;
    _root = root.value(QStringLiteral("root")).toString();
    for (const QJsonValue &v : root.value(QStringLiteral("tracks")).toArray()) {
        if (auto t = LocalTrack::fromJson(v.toObject()))
            _tracks.append(*t);
    }
    _byId.clear();
    for (int i = 0; i < _tracks.size(); ++i)
        _byId.insert(_tracks[i].id, i);
}

void LocalLibrary::saveCache() const
{
    QJsonArray tracks;
    for (const LocalTrack &t : _tracks)
        tracks.append(t.toJson());
    QSaveFile file(QDir(_stateDir).filePath(QStringLiteral("local-library.json")));
    if (!QDir().mkpath(_stateDir) || !file.open(QIODevice::WriteOnly))
        return;
    file.write(QJsonDocument(QJsonObject{{QStringLiteral("version"), 1},
                                         {QStringLiteral("root"), _root},
                                         {QStringLiteral("tracks"), tracks}})
                   .toJson(QJsonDocument::Compact));
    file.commit();
}

void LocalLibrary::loadPlays()
{
    QFile file(QDir(_stateDir).filePath(QStringLiteral("local-plays.json")));
    if (!file.open(QIODevice::ReadOnly) || file.size() > 2 * 1024 * 1024)
        return;
    const QJsonObject root = QJsonDocument::fromJson(file.readAll()).object();
    if (root.value(QStringLiteral("version")).toInt() != 1)
        return;
    for (const QJsonValue &v : root.value(QStringLiteral("plays")).toArray()) {
        const QJsonObject o = v.toObject();
        const QString id = o.value(QStringLiteral("id")).toString();
        if (id.isEmpty() || _plays.size() >= 500)
            continue;
        PlayRecord rec;
        rec.atMs = static_cast<qint64>(o.value(QStringLiteral("at")).toDouble());
        rec.positionSec = qMax(0.0, o.value(QStringLiteral("positionSec")).toDouble());
        rec.durationSec = qMax(0.0, o.value(QStringLiteral("durationSec")).toDouble());
        rec.savedMs = rec.atMs;
        _plays.insert(id, rec);
    }
}

void LocalLibrary::savePlays() const
{
    QList<QJsonObject> rows;
    rows.reserve(_plays.size());
    for (auto it = _plays.cbegin(); it != _plays.cend(); ++it) {
        rows.append(QJsonObject{{QStringLiteral("id"), it.key()},
                                {QStringLiteral("at"), double(it.value().atMs)},
                                {QStringLiteral("positionSec"), it.value().positionSec},
                                {QStringLiteral("durationSec"), it.value().durationSec}});
    }
    std::sort(rows.begin(), rows.end(), [](const QJsonObject &a, const QJsonObject &b) {
        return a.value(QStringLiteral("at")).toDouble()
            > b.value(QStringLiteral("at")).toDouble();
    });
    while (rows.size() > 500)
        rows.removeLast();
    QJsonArray plays;
    for (const QJsonObject &row : rows)
        plays.append(row);
    QSaveFile file(QDir(_stateDir).filePath(QStringLiteral("local-plays.json")));
    if (!QDir().mkpath(_stateDir) || !file.open(QIODevice::WriteOnly))
        return;
    file.write(QJsonDocument(QJsonObject{{QStringLiteral("version"), 1},
                                         {QStringLiteral("plays"), plays}})
                   .toJson(QJsonDocument::Compact));
    file.commit();
}

void LocalLibrary::notePlay(const QString &id, double positionSec, double durationSec,
                            bool playing)
{
    if (id.isEmpty() || !_byId.contains(id))
        return;
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    PlayRecord &rec = _plays[id];
    rec.positionSec = qMax(0.0, positionSec);
    rec.durationSec = qMax(0.0, durationSec);
    rec.atMs = now;
    // Persist at most every 20s while playing (pause/stop edges save
    // immediately, so Continue listening keeps the final position).
    if (playing && rec.savedMs > 0 && now - rec.savedMs < 20000)
        return;
    rec.savedMs = now;
    if (_plays.size() > 500) {
        QString oldestId;
        qint64 oldest = now;
        for (auto it = _plays.cbegin(); it != _plays.cend(); ++it) {
            if (it.value().atMs < oldest) {
                oldest = it.value().atMs;
                oldestId = it.key();
            }
        }
        if (!oldestId.isEmpty())
            _plays.remove(oldestId);
    }
    savePlays();
}

void LocalLibrary::setRoot(const QString &root, const DownloadJoin &join)
{
    if (root != _root) {
        _root = root;
        _tracks.clear();
        _byId.clear();
    }
    rescan(join);
}

void LocalLibrary::rescan(const DownloadJoin &join)
{
    if (_scanning) {
        // One scan at a time; the latest request runs right after.
        _rescanQueued = true;
        _pendingJoin = join;
        return;
    }
    _scanning = true;
    const quint64 serial = ++_serial;
    QHash<QString, LocalTrack> previous;
    for (const LocalTrack &t : std::as_const(_tracks))
        previous.insert(t.relPath, t);
    const QString root = _root;
    const QPointer<LocalLibrary> self(this);
    _pool.start([self, serial, root, previous, join]() {
        QList<LocalTrack> tracks = scanRoot(root, previous, join);
        std::sort(tracks.begin(), tracks.end(), lessTrack);
        if (!self)
            return;
        QMetaObject::invokeMethod(self.data(), [self, serial, tracks = std::move(tracks)]() mutable {
            if (self)
                self->applyScan(serial, std::move(tracks));
        }, Qt::QueuedConnection);
    });
}

void LocalLibrary::applyScan(quint64 serial, QList<LocalTrack> tracks)
{
    _scanning = false;
    if (serial == _serial) {
        _tracks = std::move(tracks);
        _byId.clear();
        for (int i = 0; i < _tracks.size(); ++i)
            _byId.insert(_tracks[i].id, i);
        saveCache();
        emit changed(summary());
    }
    if (_rescanQueued) {
        _rescanQueued = false;
        rescan(std::exchange(_pendingJoin, {}));
    }
}

QJsonObject LocalLibrary::summary() const
{
    QSet<QString> albums, artists;
    qint64 bytes = 0;
    double seconds = 0;
    for (const LocalTrack &t : _tracks) {
        if (!t.album.isEmpty())
            albums.insert(albumKey(t));
        artists.insert(primaryArtist(t).toLower());
        bytes += t.bytes;
        seconds += t.durationSec;
    }
    return {{QStringLiteral("tracks"), _tracks.size()}, {QStringLiteral("albums"), albums.size()},
            {QStringLiteral("artists"), artists.size()}, {QStringLiteral("bytes"), double(bytes)},
            {QStringLiteral("durationSec"), seconds},    {QStringLiteral("scanning"), _scanning},
            {QStringLiteral("root"), _root}};
}

QJsonObject LocalLibrary::trackItem(const LocalTrack &t) const
{
    Track track;
    track.id = t.id;
    track.title = t.title;
    track.artist = t.artist;
    track.album = t.album;
    track.durationSec = t.durationSec;
    track.artworkUrl = t.artworkUrl;
    track.artists = t.artists;
    QJsonObject item = track.toJson();
    item.insert(QStringLiteral("local"), true);
    item.insert(QStringLiteral("offline"), true);
    item.insert(QStringLiteral("path"), t.relPath);
    item.insert(QStringLiteral("bytes"), double(t.bytes));
    if (t.trackNo > 0)
        item.insert(QStringLiteral("trackNumber"), t.trackNo);
    if (t.year > 0)
        item.insert(QStringLiteral("year"), t.year);
    if (t.lyrics)
        item.insert(QStringLiteral("lyrics"), true);
    if (!t.album.isEmpty())
        item.insert(QStringLiteral("localAlbumId"), hashId("local-album:", albumKey(t)));
    item.insert(QStringLiteral("localArtistId"), hashId("local-artist:", primaryArtist(t).toLower()));
    // Actions: an app download keeps its online entries (like, add to
    // playlist, share; availability decides when offline) and is removed
    // as a download; any other file is deleted as a local file.
    QJsonArray acts;
    if (t.fromDownload) {
        actions::Context context;
        context.pageKind = QStringLiteral("local");
        acts = actions::itemActions(item, context, true);
    } else {
        for (const char *a : {"play", "playNext", "addToQueue"})
            acts.append(QLatin1String(a));
    }
    if (!t.album.isEmpty())
        acts.append(QStringLiteral("openLocalAlbum"));
    acts.append(QStringLiteral("openLocalArtist"));
    if (!t.fromDownload)
        acts.append(QStringLiteral("deleteLocal"));
    item.insert(QStringLiteral("actions"), acts);
    return item;
}

QJsonObject LocalLibrary::page(const QString &view, const QString &id, const QString &path, const QString &query,
                               int offset, int limit) const
{
    const int lim = limit <= 0 ? kDefaultLimit : qMin(limit, kMaxLimit);
    const int off = qMax(0, offset);
    QJsonObject page{{QStringLiteral("kind"), QStringLiteral("local")}, {QStringLiteral("view"), view}};
    QJsonArray sections;
    QJsonObject info = summary();
    const auto addSection = [&sections](const QString &title, const QJsonArray &items) {
        if (!items.isEmpty())
            sections.append(QJsonObject{{QStringLiteral("title"), title}, {QStringLiteral("items"), items}});
    };
    // Paginates one list of tracks into a "Tracks" section.
    const auto trackSection = [&](const QList<const LocalTrack *> &list, const QString &title) {
        QJsonArray items;
        for (int i = off; i < list.size() && items.size() < lim; ++i)
            items.append(trackItem(*list[i]));
        addSection(title, items);
        info.insert(QStringLiteral("total"), list.size());
        if (off + lim < list.size())
            info.insert(QStringLiteral("nextOffset"), off + lim);
    };
    struct Group {
        QString id, title, artist, artworkUrl;
        int count = 0;
        int year = 0;
        double seconds = 0;
    };
    const auto albumGroups = [&](const std::function<bool(const LocalTrack &)> &keep) {
        QHash<QString, Group> groups;
        QStringList order;
        for (const LocalTrack &t : _tracks) {
            if (t.album.isEmpty() || !keep(t))
                continue;
            const QString key = albumKey(t);
            if (!groups.contains(key)) {
                order.append(key);
                groups.insert(key, {hashId("local-album:", key), t.album,
                                    displayArtist(primaryArtist(t)), {}, 0, 0, 0});
            }
            Group &g = groups[key];
            ++g.count;
            g.year = qMax(g.year, t.year);
            g.seconds += t.durationSec;
            if (g.artworkUrl.isEmpty())
                g.artworkUrl = t.artworkUrl;
        }
        QJsonArray items;
        for (const QString &key : std::as_const(order)) {
            const Group &g = groups[key];
            QJsonObject item{{QStringLiteral("kind"), QStringLiteral("album")}, {QStringLiteral("id"), g.id},
                             {QStringLiteral("title"), g.title}, {QStringLiteral("artist"), g.artist},
                             {QStringLiteral("trackCount"), g.count}, {QStringLiteral("local"), true},
                             {QStringLiteral("actions"), QJsonArray{QStringLiteral("open"), QStringLiteral("play")}}};
            if (g.year > 0)
                item.insert(QStringLiteral("year"), g.year);
            if (!g.artworkUrl.isEmpty())
                item.insert(QStringLiteral("artworkUrl"), g.artworkUrl);
            items.append(item);
        }
        return items;
    };

    const auto artistGroups = [&](const std::function<bool(const LocalTrack &)> &keep) {
        QHash<QString, Group> groups;
        QStringList order;
        for (const LocalTrack &t : _tracks) {
            if (!keep(t))
                continue;
            const QString name = primaryArtist(t);
            const QString key = name.toLower();
            if (!groups.contains(key)) {
                order.append(key);
                groups.insert(key, {hashId("local-artist:", key), displayArtist(name), {}, {}, 0, 0, 0});
            }
            Group &g = groups[key];
            ++g.count;
            if (g.artworkUrl.isEmpty())
                g.artworkUrl = t.artworkUrl;
        }
        std::sort(order.begin(), order.end());
        QJsonArray items;
        for (const QString &key : std::as_const(order)) {
            const Group &g = groups[key];
            QJsonObject item{{QStringLiteral("kind"), QStringLiteral("artist")}, {QStringLiteral("id"), g.id},
                             {QStringLiteral("title"), g.title}, {QStringLiteral("artist"), g.title},
                             {QStringLiteral("trackCount"), g.count}, {QStringLiteral("local"), true},
                             {QStringLiteral("actions"), QJsonArray{QStringLiteral("open"), QStringLiteral("play")}}};
            if (!g.artworkUrl.isEmpty())
                item.insert(QStringLiteral("artworkUrl"), g.artworkUrl);
            items.append(item);
        }
        return items;
    };

    if (view == QLatin1String("home")) {
        page.insert(QStringLiteral("title"), QStringLiteral("Local"));
        // Continue listening / Recently played from the trivial play
        // tracking (newest first; resumable when the playhead stopped
        // strictly inside the track).
        QList<QPair<QString, PlayRecord>> recs;
        for (auto it = _plays.cbegin(); it != _plays.cend(); ++it)
            recs.append({it.key(), it.value()});
        std::sort(recs.begin(), recs.end(), [](const auto &a, const auto &b) {
            return a.second.atMs > b.second.atMs;
        });
        QJsonArray cont, recent;
        for (const auto &r : std::as_const(recs)) {
            const auto ti = _byId.constFind(r.first);
            if (ti == _byId.cend())
                continue;
            const LocalTrack &t = _tracks[ti.value()];
            const double dur = r.second.durationSec > 0 ? r.second.durationSec : t.durationSec;
            const double ratio = dur > 0 ? r.second.positionSec / dur : 0;
            const bool resumable = ratio > 0.03 && ratio < 0.97;
            if (recent.size() < 24) {
                QJsonObject item = trackItem(t);
                if (resumable)
                    item.insert(QStringLiteral("resumePositionSec"), r.second.positionSec);
                recent.append(item);
            }
            if (resumable && cont.size() < 12) {
                QJsonObject item = trackItem(t);
                item.insert(QStringLiteral("resumePositionSec"), r.second.positionSec);
                cont.append(item);
            }
            if (recent.size() >= 24 && cont.size() >= 12)
                break;
        }
        addSection(QStringLiteral("Continue listening"), cont);
        addSection(QStringLiteral("Recently played"), recent);
        QJsonArray albums = albumGroups([](const LocalTrack &) { return true; });
        while (albums.size() > 14)
            albums.removeLast();
        addSection(QStringLiteral("Albums"), albums);
        QJsonArray artists = artistGroups([](const LocalTrack &) { return true; });
        while (artists.size() > 14)
            artists.removeLast();
        addSection(QStringLiteral("Artists"), artists);
        QList<const LocalTrack *> list;
        for (const LocalTrack &t : _tracks)
            list.append(&t);
        trackSection(list, QStringLiteral("Songs"));
    } else if (view == QLatin1String("tracks")) {
        QList<const LocalTrack *> list;
        for (const LocalTrack &t : _tracks)
            list.append(&t);
        page.insert(QStringLiteral("title"), QStringLiteral("Songs"));
        trackSection(list, QStringLiteral("Songs"));
    } else if (view == QLatin1String("albums")) {
        page.insert(QStringLiteral("title"), QStringLiteral("Albums"));
        addSection(QStringLiteral("Albums"), albumGroups([](const LocalTrack &) { return true; }));
    } else if (view == QLatin1String("artists")) {
        page.insert(QStringLiteral("title"), QStringLiteral("Artists"));
        addSection(QStringLiteral("Artists"),
                   artistGroups([](const LocalTrack &) { return true; }));
    } else if (view == QLatin1String("album")) {
        QList<const LocalTrack *> list;
        for (const LocalTrack &t : _tracks) {
            if (!t.album.isEmpty() && hashId("local-album:", albumKey(t)) == id)
                list.append(&t);
        }
        std::sort(list.begin(), list.end(), [](const LocalTrack *a, const LocalTrack *b) {
            return a->trackNo != b->trackNo ? a->trackNo < b->trackNo
                                            : QString::compare(a->title, b->title, Qt::CaseInsensitive) < 0;
        });
        if (!list.isEmpty()) {
            page.insert(QStringLiteral("title"), list.first()->album);
            info.insert(QStringLiteral("artist"),
                        displayArtist(primaryArtist(*list.first())));
            info.insert(QStringLiteral("artworkUrl"), list.first()->artworkUrl);
            info.insert(QStringLiteral("actions"), QJsonArray{QStringLiteral("play")});
        }
        trackSection(list, QStringLiteral("Tracks"));
    } else if (view == QLatin1String("artist")) {
        QList<const LocalTrack *> list;
        QString name;
        for (const LocalTrack &t : _tracks) {
            if (hashId("local-artist:", primaryArtist(t).toLower()) == id) {
                list.append(&t);
                name = primaryArtist(t);
            }
        }
        page.insert(QStringLiteral("title"), displayArtist(name));
        addSection(QStringLiteral("Albums"), albumGroups([&](const LocalTrack &t) {
            return hashId("local-artist:", primaryArtist(t).toLower()) == id;
        }));
        info.insert(QStringLiteral("actions"), QJsonArray{QStringLiteral("play")});
        trackSection(list, QStringLiteral("Songs"));
    } else if (view == QLatin1String("folder")) {
        // Folder browsing over the indexed tree: immediate subfolders that
        // contain audio (with counts), then the tracks directly in it.
        QString folder = QDir::cleanPath(path);
        if (folder == QLatin1String(".") || folder == QLatin1String("/"))
            folder.clear();
        if (folder.startsWith(QLatin1Char('/')) || folder.startsWith(QLatin1String("..")))
            return {{QStringLiteral("error"), QStringLiteral("invalid-path")}};
        const QString prefix = folder.isEmpty() ? QString() : folder + QLatin1Char('/');
        QMap<QString, int> subfolders;
        QList<const LocalTrack *> here;
        for (const LocalTrack &t : _tracks) {
            if (!t.relPath.startsWith(prefix))
                continue;
            const QString rest = t.relPath.mid(prefix.size());
            const qsizetype slash = rest.indexOf(QLatin1Char('/'));
            if (slash < 0)
                here.append(&t);
            else
                subfolders[rest.left(slash)] += 1;
        }
        QJsonArray folders;
        for (auto it = subfolders.cbegin(); it != subfolders.cend(); ++it) {
            folders.append(QJsonObject{{QStringLiteral("kind"), QStringLiteral("folder")},
                                       {QStringLiteral("id"), prefix + it.key()},
                                       {QStringLiteral("title"), it.key()},
                                       {QStringLiteral("trackCount"), it.value()},
                                       {QStringLiteral("actions"), QJsonArray{QStringLiteral("open")}}});
        }
        page.insert(QStringLiteral("title"), folder.isEmpty() ? QStringLiteral("Downloads") : folder.section(QLatin1Char('/'), -1));
        info.insert(QStringLiteral("path"), folder);
        if (!folder.isEmpty())
            info.insert(QStringLiteral("parent"), folder.section(QLatin1Char('/'), 0, -2));
        addSection(QStringLiteral("Folders"), folders);
        trackSection(here, QStringLiteral("Songs"));
    } else if (view == QLatin1String("search")) {
        // Every word must match title, artist or album; title matches rank
        // first, then artist, then album.
        const QStringList words = query.toLower().split(QLatin1Char(' '), Qt::SkipEmptyParts).mid(0, 8);
        QList<QPair<int, const LocalTrack *>> ranked;
        for (const LocalTrack &t : _tracks) {
            const QString title = t.title.toLower(), artist = t.artist.toLower(), album = t.album.toLower();
            bool all = !words.isEmpty();
            int score = 0;
            for (const QString &w : words) {
                if (title.contains(w))
                    score += title.startsWith(w) ? 0 : 1;
                else if (artist.contains(w))
                    score += 3;
                else if (album.contains(w))
                    score += 5;
                else
                    all = false;
            }
            if (all)
                ranked.append({score, &t});
        }
        std::stable_sort(ranked.begin(), ranked.end(), [](const auto &a, const auto &b) { return a.first < b.first; });
        QList<const LocalTrack *> list;
        for (const auto &r : std::as_const(ranked))
            list.append(r.second);
        page.insert(QStringLiteral("title"), query);
        addSection(QStringLiteral("Albums"), albumGroups([&](const LocalTrack &t) {
            const QString album = t.album.toLower();
            return !words.isEmpty() && std::all_of(words.cbegin(), words.cend(),
                                                   [&](const QString &w) { return album.contains(w); });
        }));
        trackSection(list, QStringLiteral("Songs"));
    } else {
        return {{QStringLiteral("error"), QStringLiteral("invalid-view")}};
    }
    page.insert(QStringLiteral("sections"), sections);
    page.insert(QStringLiteral("info"), info);
    return page;
}

std::optional<QString> LocalLibrary::pathFor(const QString &id) const
{
    const auto it = _byId.constFind(id);
    if (it == _byId.cend() || _root.isEmpty())
        return std::nullopt;
    const QString abs = QDir(_root).absoluteFilePath(_tracks[*it].relPath);
    const QString canonical = QFileInfo(abs).canonicalFilePath();
    const QString canonicalRoot = QFileInfo(_root).canonicalFilePath();
    if (canonical.isEmpty() || canonicalRoot.isEmpty() || !canonical.startsWith(canonicalRoot + QLatin1Char('/')))
        return std::nullopt; // gone, or escaped the root (symlinked folder)
    return canonical;
}

std::optional<SourceDesc> LocalLibrary::sourceFor(const QString &id) const
{
    if (!id.startsWith(QLatin1String("local:")))
        return std::nullopt;
    const auto path = pathFor(id);
    if (!path)
        return std::nullopt;
    SourceDesc s;
    s.url = QUrl::fromLocalFile(*path).toString();
    s.trustedLocal = true;
    s.seekable = true;
    s.durationSec = _tracks[_byId.value(id)].durationSec;
    return s;
}

bool LocalLibrary::deleteLocal(const QString &id)
{
    if (!id.startsWith(QLatin1String("local:")))
        return false; // app downloads are removed through DownloadManager
    const auto path = pathFor(id);
    if (!path || !QFile::remove(*path))
        return false;
    const QFileInfo info(*path);
    const QString base = info.absolutePath() + QLatin1Char('/') + info.completeBaseName();
    for (const QString &sidecar : {base + QStringLiteral(".lrc"), base + QStringLiteral(".txt"), *path + QStringLiteral(".lrc")})
        QFile::remove(sidecar);
    const int index = _byId.value(id);
    _tracks.removeAt(index);
    _byId.clear();
    for (int i = 0; i < _tracks.size(); ++i)
        _byId.insert(_tracks[i].id, i);
    saveCache();
    emit changed(summary());
    return true;
}

} // namespace vb::ytmusic
