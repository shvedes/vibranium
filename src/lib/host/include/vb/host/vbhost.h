#pragma once

// Vibranium.Host singleton + screen info + the vb::host::run
// application entry helper.

#include <QGuiApplication>
#include <QHash>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QStringList>
#include <QVariant>
#include <QVariantList>
#include <QVariantMap>

#include <functional>
#include <unistd.h>

class QQmlApplicationEngine;
class QScreen;
class QUrl;

namespace vb::host {

// Emits one `VBTRACE <edge> <monotonic_ns>` line on stderr when
// VB_TRACE=1. Off by default and one branch when tracing is off.
void trace(const char *edge);

// One screen, mirroring QS ShellScreen's property set. Owned by
// VbHost; removed (and deleted) when QScreen goes away.
class VbScreenInfo : public QObject {
    Q_OBJECT
    Q_PROPERTY(QString name READ name CONSTANT)
    Q_PROPERTY(QString model READ model CONSTANT)
    Q_PROPERTY(QString serialNumber READ serialNumber CONSTANT)
    Q_PROPERTY(int x READ x NOTIFY geometryChanged)
    Q_PROPERTY(int y READ y NOTIFY geometryChanged)
    Q_PROPERTY(int width READ width NOTIFY geometryChanged)
    Q_PROPERTY(int height READ height NOTIFY geometryChanged)
    Q_PROPERTY(double devicePixelRatio READ devicePixelRatio NOTIFY physicalPixelDensityChanged)
    Q_PROPERTY(double physicalPixelDensity READ physicalPixelDensity
                   NOTIFY physicalPixelDensityChanged)
    Q_PROPERTY(double logicalPixelDensity READ logicalPixelDensity
                   NOTIFY logicalPixelDensityChanged)
    Q_PROPERTY(int orientation READ orientation NOTIFY orientationChanged)
    Q_PROPERTY(int primaryOrientation READ primaryOrientation NOTIFY primaryOrientationChanged)
    Q_PROPERTY(bool primary READ primary NOTIFY primaryChanged)

public:
    explicit VbScreenInfo(QScreen *screen, QObject *parent = nullptr);
    ~VbScreenInfo() override = default;

    QScreen *screen() const { return _screenGone ? nullptr : _screen; }
    QString name() const;
    QString model() const;
    QString serialNumber() const;
    int x() const;
    int y() const;
    int width() const;
    int height() const;
    double devicePixelRatio() const;
    double physicalPixelDensity() const;
    double logicalPixelDensity() const;
    int orientation() const;
    int primaryOrientation() const;
    bool primary() const;

Q_SIGNALS:
    void geometryChanged();
    void physicalPixelDensityChanged();
    void logicalPixelDensityChanged();
    void orientationChanged();
    void primaryOrientationChanged();
    void primaryChanged();
    void screenDestroyed();

private:
    QScreen *_screen = nullptr;
    bool _screenGone = false;
    bool _primary = false;
};

// The shipped icon set, indexed once per process from the staged
// assets/icons directory. The scan is asynchronous (scheduled on the
// next event-loop turn) so QML sees an empty index at construction and
// a ready index after the scan lands, matching the old process scan.
class VbIconIndex : public QObject {
    Q_OBJECT
    Q_PROPERTY(bool ready READ ready NOTIFY changed)
    Q_PROPERTY(int count READ count NOTIFY changed)
    Q_PROPERTY(QVariantMap raw READ raw NOTIFY changed)

public:
    explicit VbIconIndex(QObject *parent = nullptr);
    ~VbIconIndex() override = default;

    static VbIconIndex *instance();
    static VbIconIndex *createSingleton();

    bool ready() const { return _ready; }
    int count() const { return _raw.size(); }
    QVariantMap raw() const { return _raw; }

    // Clear and index *.svg files under directory on the next turn.
    // Emits changed() when the reset lands and again when the scan ends.
    Q_INVOKABLE void scan(const QString &directory);
    Q_INVOKABLE QString fileUrl(const QString &name) const;
    Q_INVOKABLE QStringList names() const;

Q_SIGNALS:
    void changed();

private:
    bool _ready = false;
    QVariantMap _raw;
    QHash<QString, QString> _urls;
    quint64 _generation = 0;
};

// The VbHost singleton. Registered as a QML singleton in
// Vibranium.Host; also usable from C++ through instance after
// the first QML creation (the engine owns that one instance).
class VbHost : public QObject {
    Q_OBJECT
    Q_PROPERTY(QList<QObject *> screens READ screens NOTIFY screensChanged)
    Q_PROPERTY(int processId READ processId CONSTANT)
    Q_PROPERTY(QString fontFamily READ fontFamily CONSTANT)
    Q_PROPERTY(QString clipboardText READ clipboardText WRITE setClipboardText
                   NOTIFY clipboardTextChanged)

public:
    explicit VbHost(QObject *parent = nullptr);
    ~VbHost() override = default;

    static VbHost *instance();
    static VbHost *createSingleton();

    QList<QObject *> screens() const { return _screens; }
    int processId() const { return int(::getpid()); }
    QString fontFamily() const;

    // QS Quickshell.env: the variable's value, or an invalid
    // QVariant (undefined in JS) when unset.
    Q_INVOKABLE QVariant env(const QString &name) const;

    // QML side of vb::host::trace (content-ready edges).
    Q_INVOKABLE void trace(const QString &edge) const;

    // Clipboard through QClipboard. Text is also available as the
    // clipboardText property; MIME helpers cover image and URI data.
    QString clipboardText() const;
    Q_INVOKABLE void setClipboardText(const QString &text);
    Q_INVOKABLE QStringList clipboardMimeTypes() const;
    Q_INVOKABLE QString clipboardTextForMime(const QString &mime) const;
    Q_INVOKABLE QVariantMap saveClipboardData(const QString &mime, const QString &path) const;
    Q_INVOKABLE QVariantMap copyImageFile(const QString &path) const;
    Q_INVOKABLE QVariantMap setClipboardUris(const QStringList &paths) const;

    // Desktop notification through org.freedesktop.Notifications.
    // Returns the notification id (0 when the call failed). Action
    // clicks arrive as actionInvoked(id, actionKey).
    Q_INVOKABLE uint notify(const QString &summary, const QString &body, const QString &icon,
                            const QString &urgency, const QVariantList &actions, int timeoutMs,
                            const QString &app, int replaceId);

    // File operations with explicit absolute paths. All return
    // {ok, error}; statPath also returns exists/isFile/isDir/isSymlink/
    // size/mtimeMs.
    Q_INVOKABLE QVariantMap removeFile(const QString &path) const;
    Q_INVOKABLE QVariantMap removeFiles(const QStringList &paths) const;
    Q_INVOKABLE QVariantMap makeDirectory(const QString &path) const;
    Q_INVOKABLE QVariantMap statPath(const QString &path) const;

    // Launches through GIO: the default handler for a URI/path, or a
    // desktop entry with URIs. The activated child is moved into its
    // own scope when the launch context reports a pid.
    Q_INVOKABLE bool launchDefault(const QString &uri, const QString &token) const;
    Q_INVOKABLE bool launchDesktopEntry(const QString &id, const QStringList &uris,
                                        const QString &token) const;

    // Set the wallpaper through the daemon's Transact method.
    Q_INVOKABLE bool setWallpaper(const QString &path) const;

    // Asynchronous libpulse query: resolves to the highest sink-input
    // index owned by this process, or -1 when none/unknown.
    Q_INVOKABLE void resolvePulseSinkInput(int requestId);

    // Freedesktop icon-theme lookup by name (the Quickshell.iconPath
    // equivalent for standalone hosts): the configured theme
    // (org.gnome.desktop.interface icon-theme through GIO GSettings),
    // its Inherits chain and hicolor, across the XDG icon roots.
    // Returns a file:// URL, or "" on a miss. Scalable (svg) matches
    // win over sized rasters; results are memoized per name.
    Q_INVOKABLE QString iconPath(const QString &name) const;

    // Detached exec: double-fork by QProcess::startDetached, then the
    // child pid moves into its own transient user scope through the
    // session bus (vb::session::scope::moveToOwnScope) so it survives
    // the launching unit. A failed move is logged once; the child
    // still runs. Empty argv is false.
    Q_INVOKABLE bool execDetached(const QStringList &argv) const;

Q_SIGNALS:
    void screensChanged();
    void clipboardTextChanged();
    void actionInvoked(uint id, const QString &actionKey);
    void pulseSinkInputResolved(int requestId, int index);

private Q_SLOTS:
    void onNotificationActionInvoked(uint id, const QString &actionKey);

private:
    void rebuildScreens();
    void adoptScreen(QScreen *screen);
    void adoptScreen(QScreen *screen, bool notify);
    void dropScreen(QScreen *screen);

    QList<QObject *> _screens;
};

struct AppSpec {
    // QGuiApplication::setDesktopFileName (bus name /.desktop id).
    QString desktopFileName;
    // Component protocol reported by the --probe ready handshake
    // (vb-native validation). Matches COMPONENT_PROTOCOL.
    int protocol = 1;
    bool quitOnLastWindowClosed = true;
    // When non-empty and pinImportPaths is true, becomes the
    // engine's ONLY import path list (bundle pinning). When empty,
    // the list derives from /proc/self/exe:
    // <exe-dir>/../qml.
    QStringList importPaths;
    bool pinImportPaths = true;
};

// Owns one QQmlApplicationEngine at a time for apps that release the
// QML engine while hidden. create() builds the engine with the same
// pinned import path list as run(); load() loads a root into it; release()
// deletes the engine and its root objects and leaves engine() null.
class QmlEngineHost {
public:
    explicit QmlEngineHost(const AppSpec &spec);
    ~QmlEngineHost();
    QmlEngineHost(const QmlEngineHost &) = delete;
    QmlEngineHost &operator=(const QmlEngineHost &) = delete;

    QQmlApplicationEngine *engine() const { return _engine; }
    QQmlApplicationEngine *create();
    QObject *load(const QUrl &url);
    void release();

private:
    AppSpec _spec;
    QQmlApplicationEngine *_engine = nullptr;
};

// Application entry helper (04 row 20): creates the
// QGuiApplication, applies desktop name + quit policy, registers
// Vibranium.Host types, pins engine import paths, installs the
// journald message handler, then calls body(engine). The body
// typically loads the root QML and returns app.exec's code.
int run(int argc, char **argv, const AppSpec &spec,
        const std::function<int(QQmlApplicationEngine &)> &body);

// The restartable-engine overload: the same setup and --vb-precompile
// handling, but the body receives a QmlEngineHost it may create, load
// and release as its UI lifecycle needs.
int run(int argc, char **argv, const AppSpec &spec,
        const std::function<int(QmlEngineHost &)> &body);

// The derived bundle QML directory for the running executable:
// canonical(<exe-dir>/../qml), or, for a generation-root exe
// (<gen>/bin/<name>), the qml/ of the <gen>/bundles/<program>/ that
// ships the same exe name. Empty when neither resolves.
QString bundleQmlDir();

// The user's interface font family: org.gnome.desktop.interface
// font-name through GIO GSettings, then the platform default font.
// The "<family> <size>" suffix is stripped. Cached after the first
// resolution; empty only when no application exists yet.
QString systemFontFamily();

// Registers every Vibranium.Host type at 1.0 under `uri`
// (default "Vibranium.Host"). Used by the plugin and by hosts
// that link the archives statically (unit tests, layershell
// precedent). Returns false on a registration failure.
bool registerModuleTypes(const char *uri = "Vibranium.Host");

// Static-link registration (no plugin): same types, callable
// before loading QML.
bool registerQmlTypes();

// Legacy process-spawning QML types (VbProcess/VbSplitParser/
// VbStdioCollector/VbDataStreamParser). App hosts do not call this:
// their module registration deliberately omits them. The shell plugin,
// the picker portal (for the shared backend client) and the host test
// driver register them explicitly until the in-process backends land.
bool registerProcessTypes(const char *uri = "Vibranium.Host");

} // namespace vb::host
