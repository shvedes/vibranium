#pragma once

#include "cancel.h"
#include "reply.h"
#include "thumbnailwire.h"

#include <QCache>
#include <QDeadlineTimer>
#include <QJsonObject>
#include <QString>

#include <mutex>
#include <optional>

class ThumbnailService {
public:
    static bool available(bool video, const CancelToken &cancel);
    Reply thumbnail(const QJsonObject &request, const CancelToken &cancel);
    Reply info();
    Reply clear();
    // Drops every cached variant rendered from `path` (or, for a folder, from
    // any path below it). Called after a permanent delete: the cache key is a
    // fingerprint of the source's stat data, which no longer exists by then,
    // so the file's provenance comes from what this service recorded while
    // rendering it. Missing entries are ignored; a failed unlink keeps the
    // record so a later retry can still clean it.
    void forget(const QByteArray &path);

private:
    // `path` is raw filesystem bytes for a local source. It is never converted
    // to display text on its way to the decoder: the worker receives the same
    // bytes the kernel will open.
    std::optional<QString> render(const QByteArray &path, int edge,
                                  ThumbnailWire::Kind kind, quint64 generation,
                                  const CancelToken &cancel);
    QString rootPath() const;
    void scanCache(const QString &root, quint64 generation, bool trim);
    void trimRemote(const QString &root, quint64 generation);
    void remember(const QByteArray &path, const QString &relative);

    std::mutex _mutex;
    quint64 _generation = 0;
    qint64 _bytes = 0;
    qsizetype _files = 0;
    bool _counted = false;
    bool _scanning = false;
    bool _countDirty = false;
    QCache<QByteArray, QDeadlineTimer> _failed{1024};
    QHash<QString, int> _remoteReaders;
    // Source path -> cache-relative files. Bounded: a path only keeps a
    // handful of zoom/edge variants, and the whole index is cleared when it
    // outgrows a session-plausible directory count instead of growing without
    // limit. Nothing here is needed for correctness of a lookup, only cleanup.
    QHash<QByteArray, QSet<QString>> _cacheFilesByPath;
};
