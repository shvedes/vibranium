#include "vb/host/vbappwindow.h"

#include <QCloseEvent>
#include <QGuiApplication>
#include <QSettings>

namespace vb::host {

VbAppWindow::VbAppWindow(QWindow *parent)
    : QQuickWindow(parent)
{
}

void VbAppWindow::classBegin()
{
}

void VbAppWindow::componentComplete()
{
    _completed = true;
    if (!_autoSaveGeometry)
        return;
    const QString app = _appId.isEmpty() ? QGuiApplication::applicationName() : _appId;
    if (app.isEmpty())
        return;
    const QSettings store(QStringLiteral("vibranium"), app);
    if (store.contains(QStringLiteral("geometry_width"))) {
        setGeometry(store.value(QStringLiteral("geometry_x"), x()).toInt(),
                    store.value(QStringLiteral("geometry_y"), y()).toInt(),
                    store.value(QStringLiteral("geometry_width"), width()).toInt(),
                    store.value(QStringLiteral("geometry_height"), height()).toInt());
    }
}

QString VbAppWindow::appId() const
{
    return _appId;
}

void VbAppWindow::setAppId(const QString &appId)
{
    if (_appId == appId)
        return;
    _appId = appId;
    if (!appId.isEmpty())
        QGuiApplication::setDesktopFileName(appId);
    Q_EMIT appIdChanged();
}

void VbAppWindow::setAutoSaveGeometry(bool save)
{
    if (_autoSaveGeometry == save)
        return;
    _autoSaveGeometry = save;
    Q_EMIT autoSaveGeometryChanged();
}

void VbAppWindow::vetoClose()
{
    _closeVetoed = true;
}

void VbAppWindow::saveGeometryNow()
{
    if (!_autoSaveGeometry)
        return;
    const QString app = _appId.isEmpty() ? QGuiApplication::applicationName() : _appId;
    if (app.isEmpty())
        return;
    QSettings store(QStringLiteral("vibranium"), app);
    store.setValue(QStringLiteral("geometry_x"), x());
    store.setValue(QStringLiteral("geometry_y"), y());
    store.setValue(QStringLiteral("geometry_width"), width());
    store.setValue(QStringLiteral("geometry_height"), height());
}

void VbAppWindow::closeEvent(QCloseEvent *event)
{
    saveGeometryNow();
    _closeVetoed = false;
    Q_EMIT closeRequested();
    if (_closeVetoed) {
        event->ignore();
        return;
    }
    event->accept();
    QQuickWindow::closeEvent(event);
}

} // namespace vb::host
