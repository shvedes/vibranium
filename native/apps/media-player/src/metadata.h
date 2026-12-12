#pragma once

#include "lane.h"

#include <QHash>
#include <QJsonObject>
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
        QJsonObject result;
    };

    QHash<QString, CacheEntry> _cache;
};
