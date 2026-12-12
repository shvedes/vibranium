#pragma once

#include <QByteArray>
#include <QString>

// Lossless local path identity.
//
// A POSIX filename is an arbitrary non-NUL byte sequence. QString is display
// text: two distinct directory entries can decode to the same string, and a
// name with invalid UTF-8 cannot round-trip through it. Every local
// filesystem operation therefore addresses raw path bytes, and the protocol
// carries those bytes as an opaque base64url `pathKey`.
//
// A pathKey is a representation, not an authorization. Callers still clean
// and validate the decoded path, and a key never widens what the process can
// reach: the kernel enforces the same permissions on the same bytes.
QByteArray pathKeyOf(const QByteArray &rawPath);

// Strict decode: canonical base64url, absolute, no NUL, no "." or ".."
// components. Returns false for anything else instead of guessing.
bool decodePathKey(const QByteArray &key, QByteArray *rawPath);

// Display text for a raw path or name. Invalid sequences become U+FFFD; this
// value is for the window only and is never used as an operation target.
QString displayPathText(const QByteArray &rawPath);
QString displayNameText(const QByteArray &rawName);

// True when `text` encodes the same bytes unambiguously: the display string of
// a valid UTF-8 name. Such a component needs no directory scan to resolve.
bool isCanonicalNameText(const QByteArray &rawName);

// Lexical clean of an absolute raw path: collapses repeated separators and
// resolves "." and ".." without consulting the filesystem. Rejects relative
// paths and embedded NUL.
bool cleanRawPath(const QByteArray &raw, QByteArray *out);

// Join an already-clean raw folder and a child name.
QByteArray joinRawPath(const QByteArray &folder, const QByteArray &name);
QByteArray parentRawPath(const QByteArray &path);
QByteArray nameRawPath(const QByteArray &path);

// Percent-encode raw bytes for a trashinfo Path= record (RFC 2396 style,
// keeping the separator readable), and decode one back to bytes.
QByteArray encodeTrashPath(const QByteArray &raw);
bool decodeTrashPath(const QByteArray &encoded, QByteArray *raw);

// file:// URI for a raw path, percent-encoded so GIO receives the same bytes.
QByteArray fileUriOf(const QByteArray &rawPath);
