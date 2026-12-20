#pragma once

// org.vibranium.AppControl1 server skeleton. Status is side-effect free
// and constructible without UI; Toggle and GracefulClose dispatch to
// handlers the application registers. Handlers run on the main
// thread inside the D-Bus call, so Toggle calls serialize naturally:
// a second Toggle cannot interleave with the first.
//
// Outcomes: Toggle -> "shown" | "hidden" | "created";
// GracefulClose -> "closed" | "refused-dirty" | "refused-busy" |
// "prompted". With no handler registered, Toggle answers "hidden"
// and GracefulClose answers "refused-busy": the skeleton never
// claims an action happened when no application logic ran.

#include <QDBusAbstractAdaptor>
#include <QObject>
#include <QString>

#include <functional>

namespace vb::session {

struct AppControlStatus {
    QString id;
    QString version;
    int windows = 0;
    bool visible = false;
    bool busy = false;
    bool dirty = false;
    QString detail;
    QString intent;
};

class AppControlServer;

class AppControlAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.vibranium.AppControl1")

public:
    AppControlAdaptor(QObject *parent, AppControlServer *server);
    ~AppControlAdaptor() override = default;

public Q_SLOTS:
    QString Status();
    QString Toggle();
    QString GracefulClose();

private:
    AppControlServer *_server = nullptr;
};

// Handlers and status only. The exported object constructs its
// AppControlAdaptor as a direct child (SessionService does this), so
// it never needs to reparent an adaptor.
class AppControlServer : public QObject {
    Q_OBJECT

public:
    explicit AppControlServer(QObject *parent = nullptr);
    ~AppControlServer() override = default;

    void setIdentity(const QString &id, const QString &version);
    void setStatusProvider(std::function<AppControlStatus()> provider);
    void setToggleHandler(std::function<QString()> handler);
    void setGracefulCloseHandler(std::function<QString()> handler);

    // The Status body without any D-Bus involvement (unit tests,
    // diagnostics). Side-effect free by construction.
    AppControlStatus status() const;

Q_SIGNALS:
    // Observability only: emitted when the corresponding method is
    // called, before the handler runs. Return values come from the
    // handlers, never from signal receivers.
    void toggleRequested();
    void gracefulCloseRequested();

private:
    friend class AppControlAdaptor;

    QString _id;
    QString _version;
    std::function<AppControlStatus()> _statusProvider;
    std::function<QString()> _toggleHandler;
    std::function<QString()> _gracefulCloseHandler;
};

// Serializes an AppControlStatus to the JSON string Status returns.
// Keys keep a fixed order; consumers parse, never string-match.
QString statusToJson(const AppControlStatus &status);

} // namespace vb::session
