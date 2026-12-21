#pragma once

#include "backendtypes.h"
#include "cancel.h"
#include "reply.h"

#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QString>

#include <functional>

class QSaveFile;

// Network locations are addressed by their GIO URI (sftp://, smb://,...).
// The local POSIX helpers must not see these strings: a URI is not an absolute
// filesystem path, and GVfs may expose it through a FUSE path only after a
// mount. These functions use GFile/GFileEnumerator directly so the window can
// keep the URI the user typed in its path bar, tabs and history.
namespace RemoteService {

// The settings UI presents whole MiB and treats zero as unlimited. Anything
// above this ceiling is normalized to unlimited in the backend as well, so a
// stale or hand-written request cannot exceed the stated maximum.
inline constexpr qint64 remoteThumbnailCeilingBytes = 100 * 1024 * 1024;

using ChunkSink = std::function<void(QVector<EntryFacts>)>;
// Network mutations report processed sources and live file bytes through the
// same policy channel as local operations. The backend owns eligibility.
using Report = std::function<void(const QString &path, qint64 done, qint64 total,
    qint64 bytesDone, qint64 bytesTotal, qint64 filesDone, qint64 filesTotal,
    qint64 foldersDone, qint64 foldersTotal)>;

bool isRemoteUri(const QString &value);

// The URI's parent, or an empty string at the authority root.
QString parentUri(const QString &uri);

// Last path segment, percent-decoded for display, or the authority when the
// URI has no path.
QString displayName(const QString &uri);

// Browsing and opening. `username` and `password` are only used when GIO asks
// to mount an unmounted location; an empty password is reported as
// "auth-required" instead of guessing credentials. GVfs keeps handling SSH
// keys and the session ssh-agent itself.
vb::Result<ListingResult> list(const ListingRequest &request, const CancelToken &cancel,
                               const ListingChunkSink &stream);

// Recursive name/path search beneath an already-mounted network location. It
// uses the same GIO enumeration as list, honors the same limit semantics as
// the local walk and streams matches as they are found; it never copies the
// tree to local disk.
Reply search(const QString &uri, const QString &query, bool showHidden, int limit,
             const CancelToken &cancel, const ChunkSink &stream);
vb::Result<StatResult> stat(const QString &uri, bool countChildren, const QString &username,
                            const QString &password, const CancelToken &cancel);
// Operation-specific capabilities of one network location, from the same
// GIO facts a listing carries: the filesystem's read-only flag wins, then
// the directory's access::can-write. Removing an entry asks its parent.
vb::Result<CapabilitiesResult> capabilities(const QString &uri, const CancelToken &cancel);
Reply open(const QString &uri, const QString &username, const QString &password,
           const CancelToken &cancel);

// Filesystem capacity of already mounted locations. A backend that does not
// report a usable size/free pair is omitted instead of contributing a
// fabricated zero.
Reply networkUsage(const QJsonArray &uris, const CancelToken &cancel);

// The executable bit. Backends without POSIX modes answer "unsupported" and
// a write the server refuses answers with that server's error.
vb::Result<SetExecutableResult> setExecutable(const QString &uri, bool executable,
                                              const CancelToken &cancel);

// A local copy of a remote regular file for the thumbnail decoder, under
// `root`. The copy is keyed by the remote size and modification time, so an
// unchanged file reuses one download; the copy stops at `maxBytes`. Returns an
// empty string with `errorCode` set when the file is too large, unsupported or
// unreadable.
using PublishDownload = std::function<bool(QSaveFile &)>;
QString thumbnailSource(const QString &uri, const QString &root, qint64 maxBytes,
                        const CancelToken &cancel, const PublishDownload &publish,
                        QString *errorCode);

// Mutations. GIO performs them through the same mount the window browses, so
// the credentials GVfs accepted for the connection never return to the UI.
// A backend that does not implement a particular operation (for example a
// server that refuses writes) answers with its own error instead of a
// generic read-only refusal.
vb::Result<EntryOperationResult> mkdir(const QString &uri, const CancelToken &cancel);
vb::Result<EntryOperationResult> newFile(const QString &uri, const CancelToken &cancel);
vb::Result<EntryOperationResult> rename(const QString &uri, const QString &name,
                                        const CancelToken &cancel);
vb::Result<ConflictsResult> conflicts(const QStringList &sources, const QString &destination,
                                      const CancelToken &cancel);
vb::Result<TransferResult> copy(const QStringList &sources, const QString &destination, bool cut,
                                bool overwrite, const QStringList &overwritePaths,
                                const QStringList &skipPaths,
                                const QHash<QString, QString> &renames,
                                const CancelToken &cancel, const Report &report = {});
vb::Result<TrashResult> trash(const QStringList &paths, const CancelToken &cancel,
                              const Report &report = {});
vb::Result<DeleteResult> remove(const QStringList &paths, const CancelToken &cancel,
                                const Report &report = {});

} // namespace RemoteService
