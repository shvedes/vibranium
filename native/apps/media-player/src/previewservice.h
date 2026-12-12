#pragma once

#include "job.h"
#include "lane.h"

#include <QMutex>
#include <QString>
#include <QTimer>

#include <vb/worker/supervisedchild.h>

#include <atomic>
#include <memory>
#include <list>

// The File Manager's thumbnail cache location for this source+edge,
// computed with its exact fingerprint formula (path bytes, then stat
// fields, edge, kind — thumbnails.cpp in file-manager). Sharing is
// read-only cross-reference: each app keeps its own namespace and
// eviction; a hit is a file the other app already decoded at the
// same bucket for the same source version. Kind: 0 image, 1 video.
QString fmThumbCachePath(const QString &path, int bucket, int kind,
                         const QString &suffix);
bool fmCacheFileUsable(const QString &path);

// Byte-accounted preview cache shared by both preview lanes. Files are
// published atomically (QSaveFile) under fingerprint keys, counted as
// they land, and trimmed oldest-first when the byte/file budget is
// exceeded — the File Manager thumbnail cache's policy, reimplemented
// for sheet geometries (still/strip/overview/artwork). Eviction unlinks
// files the frontend may still be about to decode; on Linux an opened
// file survives unlink, and an unopened one is re-requested on the next
// hover/visit, so the worst case is a re-decode, never wrong pixels.
class PreviewCache {
public:
    struct Lookup {
        QString fingerprint;
        QString path; // cache file, valid when hit
        bool hit = false;
    };

    explicit PreviewCache(QString root, QString suffix = QStringLiteral("jpg"));

    // Statistics + fingerprint for `source` rendered at `paramsKey`.
    Lookup lookup(const QString &source, const QString &paramsKey);

    // Publish JPEG bytes; returns the cache path or {} on failure.
    QString publish(const Lookup &lookup, const QByteArray &jpeg);

    void clear();
    qint64 bytes() const { return _bytes.load(); }
    qsizetype files() const { return _files.load(); }
    QString rootPath() const { return _root; }

private:
    void scan();       // adopt on-disk counts (caller holds _mutex or init)
    void trimLocked(); // caller holds _mutex

    QString _root;
    QString _suffix;
    QMutex _mutex;
    std::atomic<qint64> _bytes{0};
    std::atomic<qsizetype> _files{0};
    bool _scanned = false;
};

// One preview lane: interactive (still/strip/artwork) or background
// (overview). Each owns a supervised preview-worker child; the lanes'
// separation is what keeps a 64-tile overview scan from delaying the
// strip under the user's pointer.
class PreviewLane : public Lane {
public:
    PreviewLane(PreviewCache *cache, bool background, QObject *parent = nullptr);

    bool background() const { return _background; }
    void clearCache();

protected:
    vb::ipc::Reply execute(const JobPtr &job) override;

private:
    PreviewCache *_cache;
    bool _background;
    // Created lazily on the lane thread (first execute): QProcess/QTimer
    // children must live on the thread that uses them — constructing
    // them on the dispatcher's event thread then moving the lane made
    // every timer start warn and the idle-stop timer never fire.
    std::unique_ptr<vb::worker::SupervisedChild> _child;
    QStringList _childArgs;
    vb::worker::SupervisedChild &child();
};
