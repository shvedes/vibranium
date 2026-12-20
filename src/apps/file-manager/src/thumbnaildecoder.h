#pragma once

#include <QByteArray>

// In-process thumbnail codecs. Image decoding goes through vb::image and
// video decoding uses the build-linked media libraries; decode runs on the
// bounded thumbnail pool. Codec failure/crash is not isolated by a worker
// process.
bool thumbnailWorkerAvailable(bool media);
QByteArray thumbnailWorkerHandle(const QByteArray &line, bool media);
