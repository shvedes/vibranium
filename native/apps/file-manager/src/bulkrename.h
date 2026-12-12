#pragma once

#include "cancel.h"
#include "reply.h"

#include <QByteArray>
#include <QJsonObject>
#include <QString>
#include <QVector>

#include <functional>

// Native bulk rename.
//
// Preview and execution run the same transformation engine and the same
// directory enumeration. Execution never trusts the names a client echoed
// back: it recomputes the plan, compares a digest of it with the preview the
// window is acting on, revalidates every source's identity (device, inode,
// size and modification time), and then moves entries through collision-safe
// temporary names with RENAME_NOREPLACE.
//
// The service lives on the Files lane, which serializes every ordinary
// mutation in this process. Its undo journals therefore need no lock; they
// are bounded and exist only for the lifetime of the backend process.
class BulkRenameService {
public:
    using Emitter = std::function<void(const QJsonObject &)>;

    explicit BulkRenameService(Emitter emitter) : _emitter(std::move(emitter)) {}

    Reply preview(const QJsonObject &request, const CancelToken &cancel);
    Reply execute(const QJsonObject &request, const CancelToken &cancel);
    Reply undo(const QJsonObject &request, const CancelToken &cancel);

private:
    struct JournalEntry {
        QByteArray fromName;
        QByteArray toName;
        quint64 dev = 0;
        quint64 inode = 0;
        bool directory = false;
    };
    struct Journal {
        QString token;
        QByteArray root;
        // The directory inode captured when the batch was applied. Undo may
        // only run against that same directory, even if the path now names a
        // replacement.
        quint64 rootDevice = 0;
        quint64 rootInode = 0;
        QVector<JournalEntry> entries;
    };

    Emitter _emitter;
    QVector<Journal> _journals;
};
