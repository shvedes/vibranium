#pragma once

#include "document.h"

#include <QByteArray>
#include <QString>
#include <QVector>

// On-disk file format ownership for the text editor service (protocol 2).
//
// The service owns every document's authoritative state; this unit owns the
// byte-level boundary around that state: file identity (device, inode, mtime,
// size), BOM/encoding detection, strict UTF-8 and UTF-16 validation,
// newline-style tracking, MD5 fingerprints of block snapshots, and atomic
// writes through QSaveFile with pre-commit identity verification. Both read
// and write paths operate on immutable block snapshots (or a freshly built
// Document on a worker thread), never on live service state, so callers can
// run them off the event thread.
//
// Rejected alternatives: decoding whole files into one QString before
// splitting into blocks (doubles peak memory on large files) and writing
// directly to the target path (loses the previous file on a failed write).
namespace tefileio {

constexpr qint64 FileReadLimit = qint64(1) << 30;

struct FileIdentity {
    bool valid = false;
    quint64 device = 0;
    quint64 inode = 0;
    qint64 mtimeSec = 0;
    qint64 mtimeNsec = 0;
    qint64 size = -1;
    bool operator==(const FileIdentity &) const = default;
};

// On-disk representation of a document, captured at open. The engine
// works on LF-normalized text; this is what lets a save reproduce
// the file's own BOM, encoding and per-line newline spellings.
struct FileFormat {
    QString encoding = QStringLiteral("utf-8"); // utf-8 | utf-16le | utf-16be
    bool bom = false;
    bool valid = true; // decodable losslessly; invalid refuses in-place saves
    QString dominantNewline = QStringLiteral("\n");
    bool mixedNewlines = false;
    // Separator after each line but the last, captured at open and
    // reconciled on every mutation. One byte per separator. Empty
    // for uniform files and frontend-originated documents.
    QByteArray endings;
    bool tracked = false;
};

struct ReadOutcome {
    bool ok = false;
    QString error;
    Document document;
    QString md5;
    FileIdentity identity;
    FileFormat format;
};

struct SaveOutcome {
    bool ok = false;
    bool external = false;
    QString error;
    qint64 bytes = 0;
    QString md5;
    FileIdentity identity;
    FileIdentity observed;
};

FileIdentity statIdentity(const QString &path);

// Streaming MD5 over block strings, holding a trailing high surrogate back
// so surrogate pairs spanning a block boundary hash as one UTF-8 sequence.
QString md5HexOfBlocks(const QVector<QString> &blocks);

// Code for a newline spelling: 'L' = LF, 'W' = CRLF, 'R' = CR.
char newlineCode(QStringView newline);
QLatin1String newlineText(char code);

// Decode a file on the calling (worker) thread, preserving its BOM,
// encoding and per-line newline spellings in `outcome.format`. A lossily
// decoded file still opens with `ok = true` but `format.valid = false`.
ReadOutcome readWholeFile(const QString &path);

// Atomically write `blocks` in `format`, re-stating `path` against
// `verifyBaseline` just before commit when `verify` is set. On a mismatch
// `external = true` and the target is left untouched.
SaveOutcome writeSnapshotFile(const QString &path, const QVector<QString> &blocks,
                              const FileIdentity &verifyBaseline, bool verify,
                              const FileFormat &format);

} // namespace tefileio
