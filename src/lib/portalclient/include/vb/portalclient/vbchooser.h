#pragma once

// QML face of the FileChooser portal client, registered as
// VbChooser in the Vibranium.Host plugin. This is the exact API
// the Io tier Chooser is coded against; see
// src/lib/host/ARCHITECTURE.md for the full contract.
//
// VbChooser {
// id: chooser
// parentWindowHandle: windowHandleString // "" = unparented
// onFinished: (requestId, result) => {... }
// }
// const rid = chooser.open({ mode: "save", title: "Save",
// currentName: "x.png" })
// chooser.cancel(rid)
//
// One live request per instance: open while busy returns 0.
// Result map keys: response (0 success, 1 cancelled, 2 error),
// uris, paths, writable, filter ({name, patterns:[{type,pattern}]}
// or {}), choices (map), error (string, "" on success). The
// portal-unavailable error string is the fallback trigger for the
// Io tier's local FileDialog.

#include <QObject>
#include <QString>
#include <QVariantMap>

#include "vb/portalclient/portalclient.h"

class QWindow;

namespace vb::portalclient {

// The parent handle for portal calls from `window`: the window's
// "vbForeignHandle" dynamic property when the host exported an
// xdg-foreign handle onto it, else empty (unparented). Real handle
// export stays in the app host, which owns the Wayland surface.
QString parentHandleFor(QWindow *window);

class VbChooser : public QObject {
    Q_OBJECT
    Q_PROPERTY(bool busy READ busy NOTIFY busyChanged)
    Q_PROPERTY(bool available READ available NOTIFY availableChanged)
    Q_PROPERTY(QString parentWindowHandle READ parentWindowHandle WRITE setParentWindowHandle
                   NOTIFY parentWindowHandleChanged)
    // Convenience: takes a QWindow (via QObject*) and derives the
    // handle through parentHandleFor. Setting the string property
    // directly always wins when non-empty.
    Q_PROPERTY(QObject *parentWindow READ parentWindow WRITE setParentWindow
                   NOTIFY parentWindowChanged)

public:
    explicit VbChooser(QObject *parent = nullptr);
    ~VbChooser() override = default;

    bool busy() const { return _client.busy(); }
    bool available() const { return _client.available(); }
    QString parentWindowHandle() const { return _handle; }
    void setParentWindowHandle(const QString &handle);
    QObject *parentWindow() const { return _window; }
    void setParentWindow(QObject *window);

    // optionsMap keys (all optional except mode):
    // mode: "open" | "openMultiple" | "folder" | "save" |
    // "saveFiles" (also "OpenFile"/"SaveFile"/"SaveFiles")
    // title, acceptLabel: strings
    // filters: [{name, patterns: [{type:0|1, pattern}] |
    // globs: [glob], mimes: [mime] | [globString]}]
    // currentFolder, currentFile: path strings
    // currentName: string
    // multiple, directory, modal: bools (mode implies the first two)
    // choices: [{id, label, options: [{id,label}|[id,label]] |
    // {id: label}, selected}]
    // parentWindowHandle: per-call override
    Q_INVOKABLE quint64 open(const QVariantMap &optionsMap);
    Q_INVOKABLE void cancel(quint64 requestId);
    Q_INVOKABLE void refreshAvailability();

Q_SIGNALS:
    void busyChanged();
    void availableChanged();
    void parentWindowHandleChanged();
    void parentWindowChanged();
    void finished(quint64 requestId, const QVariantMap &result);

private:
    Options parseOptions(const QVariantMap &optionsMap) const;
    QVariantMap resultToMap(const Result &result) const;

    FileChooserClient _client;
    QString _handle;
    QObject *_window = nullptr;
};

} // namespace vb::portalclient
