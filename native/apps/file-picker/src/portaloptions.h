#pragma once

#include "portaltypes.h"

#include <QByteArray>
#include <QList>
#include <QString>
#include <QVariantMap>

struct PortalChoice {
    QString id;
    QString label;
    QList<PortalStringPair> options; // empty means a boolean choice
    QString selected;                // initial selection, "" = portal decides
};

struct PortalOptions {
    // Set when a byte-string option carries an interior NUL: the value is
    // malformed, not a shorter path, and the request is rejected whole
    // rather than silently reinterpreted as a different destination.
    bool malformed = false;
    QString acceptLabel;
    bool modal = true;
    bool multiple = false;
    bool directory = false;
    QList<PortalFilter> filters;
    int currentFilterIndex = -1; // index into filters, -1 = none requested
    PortalFilter currentFilter;  // as requested (may not be in filters)
    bool hasCurrentFilter = false;
    QList<PortalChoice> choices;
    QByteArray currentFolder; // raw filesystem bytes, no trailing NUL
    QString currentName;
    QByteArray currentFile;   // raw filesystem bytes, no trailing NUL
    QList<QByteArray> files;  // SaveFiles names, raw bytes, no trailing NUL
};

// Parse the OpenFile/SaveFile/SaveFiles options vardict. Malformed entries are
// dropped rather than failing the whole call: the portal specification treats
// every option as advisory, and a chooser that refuses to open over one bad
// filter is worse than one that shows All files.
PortalOptions parsePortalOptions(const QVariantMap &options, const QString &method);

// Percent-encoded file:// URI for a raw filesystem path. Bytes are encoded
// per RFC 3986 with "/" preserved, so a non-UTF-8 name still produces a URI
// the document portal can resolve back to the same bytes.
QString fileUriForPath(const QByteArray &rawPath);
