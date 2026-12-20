#pragma once

#include <vb/image/image.h>

#include <QByteArray>
#include <QString>

// In-process image worker. The imagery family (probe, thumb, preview,
// tile) uses the typed entry points below; annotate/compose still arrive
// over the JSON request line while the export family keeps its protocol.
// Stateless apart from libvips' own process-wide caches, so any pool
// thread may run a call.
bool imageWorkerAvailable();

bool imageWorkerProbe(const QString &path, vb::image::Info *info, QString *error);

struct ImageWorkerImageRequest {
    QString kind; // "thumb", "preview" or "tile"
    QString path;
    bool needsStretch = false;
    double displayLo = 0.0;
    double displayHi = 0.0;
    int width = 0;
    int height = 0;
    int edge = 256;
    int boxW = 1280;
    int boxH = 1280;
    double scale = 1.0;
    int x = 0;
    int y = 0;
    int w = 0;
    int h = 0;
};

// Returns encoded image bytes on success; on failure stores the same
// detail string the worker used to return in its "ERR:" line and returns
// an empty array.
QByteArray imageWorkerRender(const ImageWorkerImageRequest &request, QString *error);

// Export annotate/compose request line (unchanged JSON protocol).
QByteArray imageWorkerHandle(const QByteArray &line);
