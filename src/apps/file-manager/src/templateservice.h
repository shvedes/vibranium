#pragma once

#include "reply.h"

#include <QByteArray>
#include <QJsonObject>
#include <QString>
#include <QStringList>

#include <functional>
#include <memory>

// Dynamic file template discovery and template-backed creation.
//
// Templates come from the XDG user template directory (XDG_TEMPLATES_DIR,
// usually ~/Templates) and from KDE's templates convention in
// $XDG_DATA_HOME/templates and each $XDG_DATA_DIRS/templates. Raw files and
// KDE .desktop descriptors are supported, including nested directories,
// localized names/comments, icons and local source references. All paths,
// directory enumeration, desktop entry parsing and directory monitoring use
// GLib/GIO; no KDE library is involved.
//
// The discovery scan and copy run on backend lanes. A single lightweight
// monitor thread watches the template directories (and their nearest existing
// ancestors for directories not created yet) with GFileMonitor and emits a
// templatesChanged event after a short debounce when anything changes.
class TemplateService {
public:
    using Emitter = std::function<void(const QJsonObject &)>;

    explicit TemplateService(Emitter emitter);
    ~TemplateService();

    TemplateService(const TemplateService &) = delete;
    TemplateService &operator=(const TemplateService &) = delete;

    // {"templates": [{name, comment, icon, source, group, suggestedName, isDir}]}
    QJsonObject list();

    // Copies the template source (file bytes or a directory tree) to the new
    // destination path, refusing to overwrite an existing entry. On failure,
    // errorCode/errorMessage carry the usual backend error contract.
    static bool createFromTemplate(const QByteArray &destination,
                                   const QString &templateSource,
                                   QString *errorCode,
                                   QString *errorMessage);

    static QStringList templateRootPaths();

    struct Impl;

private:
    std::unique_ptr<Impl> _impl;
};
