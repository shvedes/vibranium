#pragma once

#include "backendtypes.h"
#include "lane.h"

#include <vb/ipc/result.h>

#include <QHash>
#include <QString>

// Metadata lane: one avformat open answers duration, frame rate, tags
// (including lyrics) and attached-picture presence for a file; the shared
// MediaInfo library answers the detailed Info-panel dump. Results are
// cached by source fingerprint (device, inode, size, mtime); a changed
// file re-probes. The cache is lane-owned and bounded — a clear-on-full
// policy, mirroring the other native caches in this tree.
class MetadataLane : public Lane {
public:
    explicit MetadataLane(QObject *parent = nullptr) : Lane(parent) {}

protected:
    vb::ipc::Reply execute(const JobPtr &job) override;

private:
    struct CacheEntry {
        QString fingerprint;
        ProbeResult result;
    };

    vb::Result<ProbeResult> probeFile(const QString &path);
    vb::Result<ProbeFullResult> probeFullFile(const QString &path);
    vb::Result<StatResult> statFile(const QString &path);

    QHash<QString, CacheEntry> _cache;
};
