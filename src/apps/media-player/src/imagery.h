#pragma once

#include "job.h"
#include "lane.h"
#include "previewservice.h"

#include <vb/ipc/result.h>

#include <QHash>
#include <QString>

#include <optional>

struct ImageWorkerImageRequest;

// Imagery lane: imageInfo probes, shrink-on-load thumbnails, display
// previews and region tiles, all run in-process through the image worker
// on the bounded pool (libvips). Instances run side by side by role,
// mirroring the preview lanes: interactive (probes, previews — what the
// open picture is waiting on), thumbnails (speculative strip/homepage
// rasters), and tiles (two lanes round-robin, so a viewport of tiles
// decodes in parallel instead of strictly serially behind the preview).
// A folder full of huge neighbours can never starve the open picture's
// tiles behind their thumbnails.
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
        ImageInfoResult info;
    };

    // Probe via worker (cached by fingerprint); returns nullopt on failure.
    std::optional<ImageInfoResult> probeInfo(const QString &path, const JobPtr &job);
    vb::Result<ImageFileResult> serveFromWorker(const JobPtr &job, PreviewCache *cache,
                                                 const QString &paramsKey,
                                                 const ImageWorkerImageRequest &request,
                                                 int deadlineMs);

    PreviewCache *_thumbs;
    PreviewCache *_tiles;
    const Mode _mode;
    QHash<QString, InfoEntry> _infoCache;
};
