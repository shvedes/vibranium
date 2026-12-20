#pragma once

#include <QJsonObject>

// `exact` is false when an operation could not derive one of the counters
// without a traversal it deliberately does not perform (a rename of a folder,
// for example). The visible numbers are then lower bounds; the window can say
// so instead of presenting them as a complete measurement.
inline QJsonObject operationSummary(qint64 files, qint64 folders = 0, qint64 bytes = 0,
                                    qint64 durationMs = 0, bool exact = true)
{
    return {
        {QStringLiteral("files"), files},
        {QStringLiteral("folders"), folders},
        {QStringLiteral("bytes"), bytes},
        {QStringLiteral("exact"), exact},
        {QStringLiteral("durationMs"), durationMs},
        {QStringLiteral("averageBytesPerSecond"),
         durationMs > 0 ? double(bytes) * 1000 / double(durationMs) : 0.0},
    };
}
