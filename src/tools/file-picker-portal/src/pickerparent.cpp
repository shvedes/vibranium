#include "pickerparent.h"

#include "xdg-foreign-unstable-v2-client-protocol.h"

#include <QEvent>
#include <QGuiApplication>
#include <QLoggingCategory>
#include <QWindow>
#include <QtGui/qguiapplication_platform.h>
#include <QtGui/qpa/qplatformwindow_p.h>
#include <wayland-client.h>

#include <algorithm>
#include <cstring>

Q_LOGGING_CATEGORY(lcPickerParent, "vibranium.filepicker.parent")

PickerParent::PickerParent(QObject *parent)
    : QObject(parent)
{
}

PickerParent::~PickerParent()
{
    endPresentation();
    if (_importer != nullptr) {
        zxdg_importer_v2_destroy(_importer);
        _importer = nullptr;
    }
    if (_registry != nullptr) {
        wl_registry_destroy(_registry);
        _registry = nullptr;
    }
    if (_display != nullptr)
        wl_display_flush(_display);
}

void PickerParent::setWindow(QWindow *window)
{
    if (_window == window)
        return;
    if (_window != nullptr)
        _window->removeEventFilter(this);
    _window = window;
    if (_window != nullptr) {
        _window->installEventFilter(this);
        if (_window->isExposed())
            applyParent();
    }
}

bool PickerParent::eventFilter(QObject *watched, QEvent *event)
{
    if (watched == _window
        && (event->type() == QEvent::Expose
            || event->type() == QEvent::PlatformSurface
            || event->type() == QEvent::Show)) {
        if (_window != nullptr && _window->isExposed())
            applyParent();
    }
    return QObject::eventFilter(watched, event);
}

void PickerParent::ensureImporter()
{
    if (_displayChecked)
        return;
    _displayChecked = true;
    if (qGuiApp == nullptr)
        return;
    auto *waylandApp = qGuiApp->nativeInterface<QNativeInterface::QWaylandApplication>();
    if (waylandApp == nullptr)
        return;
    _display = waylandApp->display();
    if (_display == nullptr)
        return;
    _registry = wl_display_get_registry(_display);
    if (_registry == nullptr) {
        qCDebug(lcPickerParent) << "could not create the Wayland registry";
        return;
    }
    static const wl_registry_listener registryListener = {
        &PickerParent::handleGlobal,
        &PickerParent::handleGlobalRemove,
    };
    wl_registry_add_listener(_registry, &registryListener, this);
    if (wl_display_roundtrip(_display) < 0) {
        qCDebug(lcPickerParent) << "Wayland registry roundtrip failed";
        return;
    }
    if (_importer == nullptr)
        qCDebug(lcPickerParent) << "compositor does not advertise zxdg_importer_v2";
    wl_display_flush(_display);
}

void PickerParent::beginPresentation(const QString &parentHandle)
{
    endPresentation();
    ensureImporter();
    if (parentHandle.isEmpty())
        return;
    if (parentHandle.startsWith(QLatin1String("x11:"))) {
        qCDebug(lcPickerParent) << "ignoring x11 parent window";
        return;
    }
    if (!parentHandle.startsWith(QLatin1String("wayland:"))) {
        qCDebug(lcPickerParent) << "ignoring unsupported parent window";
        return;
    }
    const QString handle = parentHandle.mid(int(qstrlen("wayland:")));
    if (handle.isEmpty()) {
        qCDebug(lcPickerParent) << "ignoring empty wayland parent handle";
        return;
    }
    _pendingHandle = handle;
    if (_window != nullptr && _window->isExposed())
        applyParent();
}

void PickerParent::applyParent()
{
    if (_pendingHandle.isEmpty() || _importer == nullptr || _imported != nullptr
        || _window == nullptr || !_window->isExposed())
        return;
    if (_display == nullptr)
        return;
    auto *waylandWindow = _window->nativeInterface<QNativeInterface::Private::QWaylandWindow>();
    if (waylandWindow == nullptr)
        return;
    wl_surface *surface = waylandWindow->surface();
    if (surface == nullptr)
        return;
    const QByteArray handle = _pendingHandle.toUtf8();
    _imported = zxdg_importer_v2_import_toplevel(_importer, handle.constData());
    if (_imported == nullptr)
        return;
    static const zxdg_imported_v2_listener importedListener = {
        &PickerParent::handleImportedDestroyed,
    };
    zxdg_imported_v2_add_listener(_imported, &importedListener, this);
    zxdg_imported_v2_set_parent_of(_imported, surface);
    wl_display_flush(_display);
}

void PickerParent::endPresentation()
{
    destroyImported();
    if (_display != nullptr && _importer != nullptr)
        wl_display_flush(_display);
}

void PickerParent::destroyImported()
{
    if (_imported != nullptr) {
        zxdg_imported_v2_destroy(_imported);
        _imported = nullptr;
    }
    _pendingHandle.clear();
}

void PickerParent::handleGlobal(void *data, wl_registry *registry, uint32_t name,
                                const char *interface, uint32_t version)
{
    auto *self = static_cast<PickerParent *>(data);
    if (self->_importer != nullptr || interface == nullptr || version == 0)
        return;
    if (std::strcmp(interface, zxdg_importer_v2_interface.name) != 0)
        return;
    self->_importer = static_cast<zxdg_importer_v2 *>(
        wl_registry_bind(registry, name, &zxdg_importer_v2_interface,
                         std::min<uint32_t>(version, 1)));
}

void PickerParent::handleGlobalRemove(void *, wl_registry *, uint32_t)
{
}

void PickerParent::handleImportedDestroyed(void *data, zxdg_imported_v2 *imported)
{
    auto *self = static_cast<PickerParent *>(data);
    if (self->_imported != imported)
        return;
    self->_imported = nullptr;
    self->_pendingHandle.clear();
    zxdg_imported_v2_destroy(imported);
    qCDebug(lcPickerParent) << "foreign parent handle unavailable; picker stays unparented";
}
