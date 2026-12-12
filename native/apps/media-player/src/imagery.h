#pragma once

#include "job.h"
#include "lane.h"
#include "previewservice.h"

#include <QHash>
#include <QProcessEnvironment>
#include <QJsonObject>
#include <QString>

#include <vb/worker/supervisedchild.h>

// Imagery lane: imageInfo probes, shrink-on-load thumbnails, display
// previews and region tiles, all executed by the supervised
// --image-worker child (libvips). Instances run side by side by
// role, mirroring the preview lanes: interactive (probes, previews —
// what the open picture is waiting on), thumbnails (speculative
// strip/homepage rasters), and tiles (two lanes round-robin, so a
// viewport of tiles decodes in parallel workers instead of strictly
// serially behind the preview). A folder full of huge neighbours can
// never starve the open picture's tiles behind their thumbnails.
class ImageryLane : public Lane {
public:
    enum class Mode { Interactive, Thumbs, Tiles };

    ImageryLane(PreviewCache *thumbsCache, PreviewCache *tilesCache,
                Mode mode, QObject *parent = nullptr);

    PreviewCache *thumbsCache() const { return _thumbs; }
    PreviewCache *tilesCache() const { return _tiles; }
    void clearCaches();

protected:
    vb::ipc::Reply execute(const JobPtr &job) override;

private:
    struct InfoEntry {
        QString fingerprint;
        QJsonObject info;
    };

    // Probe via worker (cached by fingerprint); returns {} on failure.
    QJsonObject probeInfo(const QString &path, const JobPtr &job);
    vb::ipc::Reply serveFromWorker(const JobPtr &job, const QString &kind,
                                   PreviewCache *cache, const QString &paramsKey,
                                   const QJsonObject &extra, int deadlineMs,
                                   bool allowEmpty);

    PreviewCache *_thumbs;
    PreviewCache *_tiles;
    const Mode _mode;
    // Created lazily on the lane thread (first execute): QProcess/QTimer
    // children must live on the thread that uses them — constructing
    // them on the dispatcher's event thread then moving the lane made
    // every timer start warn and the idle-stop timer never fire.
    std::unique_ptr<vb::worker::SupervisedChild> _child;
    QProcessEnvironment _childEnv;
    vb::worker::SupervisedChild &child();
    QHash<QString, InfoEntry> _infoCache;
};
