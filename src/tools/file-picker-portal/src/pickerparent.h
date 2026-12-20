#pragma once

// xdg-foreign-unstable-v2 parent import for the picker toplevel.
//
// On the first presentation the importer binds zxdg_importer_v2 from the
// registry of Qt's existing wl_display. For each presentation with a
// "wayland:<handle>" parent it waits until the picker QWindow is exposed,
// imports the foreign toplevel, parents our wl_surface to it and flushes.
// The imported object is destroyed when the compositor sends its
// destroyed event (invalid handle: the picker stays unparented, with one
// debug line) and at the end of the presentation. x11: handles are
// ignored with one debug line; no warning is emitted for any parent.

#include <QObject>
#include <QPointer>
#include <QString>

struct wl_display;
struct wl_registry;
struct zxdg_importer_v2;
struct zxdg_imported_v2;
class QWindow;

class PickerParent final : public QObject {
public:
    explicit PickerParent(QObject *parent = nullptr);
    ~PickerParent() override;

    void setWindow(QWindow *window);
    void beginPresentation(const QString &parentHandle);
    void endPresentation();

protected:
    bool eventFilter(QObject *watched, QEvent *event) override;

private:
    void ensureImporter();
    void applyParent();
    void destroyImported();

    static void handleGlobal(void *data, wl_registry *registry, uint32_t name,
                             const char *interface, uint32_t version);
    static void handleGlobalRemove(void *data, wl_registry *registry, uint32_t name);
    static void handleImportedDestroyed(void *data, zxdg_imported_v2 *imported);

    QPointer<QWindow> _window;
    wl_display *_display = nullptr;
    wl_registry *_registry = nullptr;
    zxdg_importer_v2 *_importer = nullptr;
    zxdg_imported_v2 *_imported = nullptr;
    QString _pendingHandle;
    bool _displayChecked = false;
};
