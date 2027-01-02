#pragma once

// Local library (docs/design/yt-music.md): everything playable in the download
// folder, browsable and searchable offline.
//
// What it indexes: every audio file under the download folder (including
// files the user put there themselves), with tags read by FFmpeg (title,
// artist, album, album artist, track number, year, length). Files the app
// downloaded are joined with their download-index entry, so they keep
// their YouTube id, artist credits and artwork URL (served from the
// artwork disk cache when offline).
//
// Threads: the manager lives on the main thread and owns the in-memory
// index (the only writer). Scans run on a private one-thread pool; the
// result is posted back and swapped in whole. Tags are cached on disk
// (<stateDir>/local-library.json) keyed by path + size + mtime, so a
// rescan after restart only stats files and reads tags of new or changed
// ones. Queries (`page`) run on the main thread over the in-memory list:
// a few thousand tracks filter and sort in well under a millisecond.
//
// Identity: an app download keeps its YouTube id; any other file gets
// `local:<hash of its relative path>`. Albums and artists get
// `local-album:` / `local-artist:` ids derived from their names. Paths in
// replies are relative to the root; a resolved file is always checked to
// be inside the root before it is opened or deleted.

#include "domain.h"

#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QObject>
#include <QThreadPool>

#include <optional>

namespace vb::ytmusic {

struct LocalTrack {
    QString id; // YouTube id (app download) or local:<hash>
    QString relPath; // relative to the root, '/'-separated
    QString title, artist, album, albumArtist, artworkUrl;
    QJsonArray artists; // credits when known (app downloads)
    int trackNo = 0;
    int year = 0;
    double durationSec = 0;
    qint64 bytes = 0;
    qint64 mtimeMs = 0;
    bool fromDownload = false; // joined with the download index
    bool lyrics = false; // lyrics available: a.lrc/.txt sidecar or embedded
    bool embeddedLyrics = false; // a `lyrics` tag in the file (from the tag read)

    QJsonObject toJson() const; // persistence (tag cache)
    static std::optional<LocalTrack> fromJson(const QJsonObject &o);
};

// Download-index facts the scan joins on (absolute path -> track).
using DownloadJoin = QHash<QString, Track>;

class LocalLibrary : public QObject {
    Q_OBJECT
public:
    LocalLibrary(QString stateDir, QObject *parent = nullptr);
    ~LocalLibrary() override;

    // Root folder (the download directory). Changing it rescans.
    void setRoot(const QString &root, const DownloadJoin &join);
    // Rescan (debounced by the caller); `join` is the current index.
    void rescan(const DownloadJoin &join);

    // One page in the browse page shape: {kind:"local", view, title,
    // sections:[{title, items}], info, continuation?}.
    // view: home | tracks | albums | artists | album | artist | folder | search
    // id: album/artist id (IPC `target`); path: folder (relative); query: search text
    QJsonObject page(const QString &view, const QString &id, const QString &path, const QString &query,
                     int offset, int limit) const;
    QJsonObject summary() const;
    int workerCount() const { return _pool.activeThreadCount(); }

    // A playable source for a local:<hash> id (nullopt if unknown or gone).
    std::optional<SourceDesc> sourceFor(const QString &id) const;
    // Absolute path of any indexed track id (local: or YouTube id).
    std::optional<QString> pathFor(const QString &id) const;
    // Deletes a local-only file (+ lyrics sidecars) inside the root.
    bool deleteLocal(const QString &id);

    // Trivial play tracking for the home view's Continue listening /
    // Recently played shelves: the service reports the playing track
    // (throttled inside), we persist {id, at, position, duration}.
    void notePlay(const QString &id, double positionSec, double durationSec,
                  bool playing);

signals:
    void changed(const QJsonObject &summary);

private:
    void applyScan(quint64 serial, QList<LocalTrack> tracks);
    void loadCache();
    void saveCache() const;
    void loadPlays();
    void savePlays() const;

    struct PlayRecord {
        qint64 atMs = 0; // last play-progress report time
        qint64 savedMs = 0; // last persisted report (throttle edge)
        double positionSec = 0;
        double durationSec = 0;
    };
    QHash<QString, PlayRecord> _plays;
    QJsonObject trackItem(const LocalTrack &t) const;

    QString _stateDir;
    QString _root;
    QList<LocalTrack> _tracks;
    QHash<QString, int> _byId;
    bool _scanning = false;
    bool _rescanQueued = false;
    DownloadJoin _pendingJoin;
    quint64 _serial = 0;
    QThreadPool _pool; // declared last: drained first
};

} // namespace vb::ytmusic
