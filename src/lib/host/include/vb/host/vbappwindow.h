#pragma once

// VbAppWindow: the per-app window base ( row 19,
// documented minimal equivalent). A QQuickWindow subclass carrying
// the three behaviours apps must not each reinvent:
//
// - appId: sets QGuiApplication::setDesktopFileName (the bus name
// and.desktop id the session library registers under).
// - Geometry: the window rect persisted through QSettings under
// ("vibranium", appId) when autoSaveGeometry is true (the
// default; QWindow has no saveGeometry, so the rect is stored
// explicitly). Saved on every close request, restored on QML
// completion.
// - Close routing: closeEvent emits closeRequested first. A handler
// that must keep the window (dirty/busy GracefulClose logic) calls
// vetoClose during the emission; the close is
// then ignored. With no veto the close proceeds.
//
// The loading fade is deliberately outside this type: apps fade
// their root item themselves, which keeps this type
// free of content assumptions.

#include <QQuickWindow>
#include <QQmlParserStatus>
#include <QString>

namespace vb::host {

class VbAppWindow : public QQuickWindow, public QQmlParserStatus {
    Q_OBJECT
    Q_INTERFACES(QQmlParserStatus)
    Q_PROPERTY(QString appId READ appId WRITE setAppId NOTIFY appIdChanged)
    Q_PROPERTY(bool autoSaveGeometry READ autoSaveGeometry WRITE setAutoSaveGeometry
                   NOTIFY autoSaveGeometryChanged)

public:
    explicit VbAppWindow(QWindow *parent = nullptr);
    ~VbAppWindow() override = default;

    void classBegin() override;
    void componentComplete() override;

    QString appId() const;
    void setAppId(const QString &appId);
    bool autoSaveGeometry() const { return _autoSaveGeometry; }
    void setAutoSaveGeometry(bool save);

    // During a closeRequested emission: keep the window open.
    Q_INVOKABLE void vetoClose();
    // Persist the current geometry now (apps that hide instead of
    // closing call this from their closeRequested handler).
    Q_INVOKABLE void saveGeometryNow();

Q_SIGNALS:
    void appIdChanged();
    void autoSaveGeometryChanged();
    void closeRequested();

protected:
    void closeEvent(QCloseEvent *event) override;

private:
    QString _appId;
    bool _autoSaveGeometry = true;
    bool _closeVetoed = false;
    bool _completed = false;
};

} // namespace vb::host
