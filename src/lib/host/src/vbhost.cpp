// GIO first: GLib headers use `signals` as a field name, which Qt's
// `signals` macro would otherwise rewrite.
#include <gio/gio.h>
#include <gio/gdesktopappinfo.h>
#include <pulse/pulseaudio.h>

#include "vb/host/vbhost.h"

#include "vb/host/hostplugin.h"
#include "vb/host/vbappwindow.h"
#include "vb/host/vbpaths.h"
#include "vb/host/velapsedtimer.h"
#include "vb/host/vfileview.h"
#include "vb/host/vprocess.h"
#include "vb/host/vsocket.h"
#include "vb/daemonclient/vbdaemonclient.h"
#include "vb/portalclient/vbchooser.h"
#include "vb/session/scope.h"

#include <QBuffer>
#include <QClipboard>
#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusMessage>
#include <QDir>
#include <QDirIterator>
#include <QFile>
#include <QFileInfo>
#include <QFont>
#include <QFutureWatcher>
#include <QImage>
#include <QImageReader>
#include <QImageWriter>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QMap>
#include <QMimeData>
#include <QProcess>
#include <QSaveFile>
#include <QSet>
#include <QTimer>
#include <QUrl>
#include <QRegularExpression>
#include <QQmlApplicationEngine>
#include <QQmlComponent>
#include <QQmlContext>
#include <QQmlEngine>
#include <QQmlPropertyMap>
#include <QScreen>
#include <QStandardPaths>
#include <QtConcurrent>
#include <QtGlobal>
#include <cerrno>
#include <cstring>
#include <ctime>
#include <sys/stat.h>
#include <sys/time.h>
#include <cstdio>
#include <cstdlib>
#include <unistd.h>

#ifdef Q_OS_UNIX
#include <sys/uio.h>
#include <systemd/sd-journal.h>
#endif

namespace vb::host {
namespace {

QPointer<VbHost> g_instance;

#ifdef Q_OS_UNIX
void (*g_previousHandler)(QtMsgType, const QMessageLogContext &, const QString &) = nullptr;

void journalMessageHandler(QtMsgType type, const QMessageLogContext &context,
                           const QString &message)
{
    const int priority = type == QtDebugMsg ? 7
        : type == QtInfoMsg ? 6
        : type == QtWarningMsg ? 4
        : type == QtCriticalMsg ? 3
        : 2;
    const QByteArray messageField = "MESSAGE=" + message.toUtf8();
    const QByteArray priorityField = "PRIORITY=" + QByteArray::number(priority);
    const QString app = QCoreApplication::applicationName().isEmpty()
        ? QStringLiteral("vibranium")
        : QCoreApplication::applicationName();
    const QByteArray appField = "SYSLOG_IDENTIFIER=" + app.toUtf8();
    const QByteArray fileField = context.file != nullptr
        ? QByteArray("CODE_FILE=") + context.file
        : QByteArray();
    const QByteArray lineField = context.line > 0
        ? "CODE_LINE=" + QByteArray::number(context.line)
        : QByteArray();
    const iovec fields[] = {
        {const_cast<char *>(messageField.constData()), size_t(messageField.size())},
        {const_cast<char *>(priorityField.constData()), size_t(priorityField.size())},
        {const_cast<char *>(appField.constData()), size_t(appField.size())},
        {const_cast<char *>(fileField.constData()), size_t(fileField.size())},
        {const_cast<char *>(lineField.constData()), size_t(lineField.size())},
    };
    sd_journal_sendv(fields, 5);
    if (g_previousHandler != nullptr)
        g_previousHandler(type, context, message);
}

#endif

} // namespace

void trace(const char *edge)
{
    static const bool enabled = [] {
        const char *value = std::getenv("VB_TRACE");
        return value != nullptr && value[0] == '1' && value[1] == '\0';
    }();
    if (!enabled)
        return;
    struct timespec ts {};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    const long long ns = static_cast<long long>(ts.tv_sec) * 1000000000LL + ts.tv_nsec;
    std::fprintf(stderr, "VBTRACE %s %lld\n", edge != nullptr ? edge : "", ns);
    std::fflush(stderr);
}

// --- VbScreenInfo --------------------------------------------------------

VbScreenInfo::VbScreenInfo(QScreen *screen, QObject *parent)
    : QObject(parent)
    , _screen(screen)
{
    if (screen == nullptr)
        return;
    connect(screen, &QScreen::geometryChanged, this, [this](const QRect &) {
        Q_EMIT geometryChanged();
    });
    connect(screen, &QScreen::orientationChanged, this,
            [this](Qt::ScreenOrientation) { Q_EMIT orientationChanged(); });
    connect(screen, &QScreen::primaryOrientationChanged, this,
            [this](Qt::ScreenOrientation) { Q_EMIT primaryOrientationChanged(); });
    connect(screen, &QScreen::destroyed, this, [this] {
        _screenGone = true;
        Q_EMIT screenDestroyed();
        deleteLater();
    });
}

QString VbScreenInfo::name() const
{
    return screen() != nullptr ? screen()->name() : QString();
}

QString VbScreenInfo::model() const
{
    return screen() != nullptr ? screen()->manufacturer() : QString();
}

QString VbScreenInfo::serialNumber() const
{
    return screen() != nullptr ? screen()->serialNumber() : QString();
}

int VbScreenInfo::x() const
{
    return screen() != nullptr ? screen()->geometry().x() : 0;
}

int VbScreenInfo::y() const
{
    return screen() != nullptr ? screen()->geometry().y() : 0;
}

int VbScreenInfo::width() const
{
    return screen() != nullptr ? screen()->geometry().width() : 0;
}

int VbScreenInfo::height() const
{
    return screen() != nullptr ? screen()->geometry().height() : 0;
}

double VbScreenInfo::devicePixelRatio() const
{
    return screen() != nullptr ? screen()->devicePixelRatio() : 1.0;
}

double VbScreenInfo::physicalPixelDensity() const
{
    // QS reports px-per-mm style density; Qt exposes dots per inch.
    return screen() != nullptr ? screen()->physicalDotsPerInchX() / 25.4 : 0.0;
}

double VbScreenInfo::logicalPixelDensity() const
{
    return screen() != nullptr ? screen()->logicalDotsPerInchX() / 25.4 : 0.0;
}

int VbScreenInfo::orientation() const
{
    return _screen != nullptr ? int(_screen->orientation()) : 0;
}

int VbScreenInfo::primaryOrientation() const
{
    return _screen != nullptr ? int(_screen->primaryOrientation()) : 0;
}

bool VbScreenInfo::primary() const
{
    return _screen != nullptr && QGuiApplication::primaryScreen() == _screen;
}

// --- VbIconIndex -----------------------------------------------------------

namespace {
QPointer<VbIconIndex> g_iconIndex;
}

VbIconIndex::VbIconIndex(QObject *parent)
    : QObject(parent)
{
    if (g_iconIndex == nullptr)
        g_iconIndex = this;
}

VbIconIndex *VbIconIndex::instance()
{
    if (g_iconIndex != nullptr)
        return g_iconIndex;
    g_iconIndex = new VbIconIndex(QCoreApplication::instance());
    return g_iconIndex;
}

VbIconIndex *VbIconIndex::createSingleton()
{
    return new VbIconIndex;
}

void VbIconIndex::scan(const QString &directory)
{
    const quint64 token = ++_generation;
    _raw.clear();
    _urls.clear();
    _ready = false;
    Q_EMIT changed();
    if (directory.isEmpty())
        return;
    QTimer::singleShot(0, this, [this, token, directory] {
        if (token != _generation)
            return;
        if (!QFileInfo(directory).isDir()) {
            Q_EMIT changed();
            return;
        }
        QStringList files;
        QDirIterator it(directory, QDir::Files | QDir::Hidden | QDir::NoDotAndDotDot,
                        QDirIterator::Subdirectories);
        while (it.hasNext()) {
            const QString path = it.next();
            if (path.endsWith(QStringLiteral(".svg"), Qt::CaseSensitive))
                files.append(path);
        }
        files.sort();
        QVariantMap raw;
        QHash<QString, QString> urls;
        for (const QString &path : files) {
            const QFileInfo info(path);
            if (!info.isFile())
                continue;
            QFile file(path);
            if (!file.open(QIODevice::ReadOnly))
                continue;
            QString text = QString::fromUtf8(file.readAll());
            text.replace(QLatin1Char('\n'), QLatin1Char(' '));
            text.replace(QLatin1Char('\r'), QLatin1Char(' '));
            const QString fileName = info.fileName();
            const QString name = fileName.left(fileName.size() - 4);
            raw.insert(name, text);
            urls.insert(name, QUrl::fromLocalFile(info.absoluteFilePath()).toString());
        }
        _raw = raw;
        _urls = urls;
        _ready = true;
        Q_EMIT changed();
    });
}

QString VbIconIndex::fileUrl(const QString &name) const
{
    return _urls.value(name);
}

QStringList VbIconIndex::names() const
{
    return _raw.keys();
}

// --- launch / pulse / path helpers ----------------------------------------

namespace {

QVariantMap pathResult(bool ok, const QString &error = QString())
{
    return QVariantMap{{QStringLiteral("ok"), ok}, {QStringLiteral("error"), error}};
}

bool validAbsolutePath(const QString &path)
{
    return !path.isEmpty() && path.startsWith(QLatin1Char('/')) && !path.contains(QChar(0));
}

void onAppLaunched(GAppLaunchContext *, GAppInfo *, GVariant *platformData, gpointer)
{
    if (platformData == nullptr)
        return;
    GVariant *dict = nullptr;
    if (g_variant_is_of_type(platformData, G_VARIANT_TYPE("(a{sv})"))) {
        dict = g_variant_get_child_value(platformData, 0);
    } else {
        dict = g_variant_ref(platformData);
    }
    gint64 pid = 0;
    if (g_variant_is_of_type(dict, G_VARIANT_TYPE("a{sv}"))) {
        if (!g_variant_lookup(dict, "pid", "x", &pid)
            && !g_variant_lookup(dict, "pid", "i", &pid)
            && !g_variant_lookup(dict, "pid", "u", &pid)) {
            pid = 0;
        }
    }
    g_variant_unref(dict);
    if (pid <= 0)
        return;
    vb::session::moveToOwnScope(static_cast<pid_t>(pid), [](const QString &error) {
        if (error.isEmpty())
            return;
        static bool warned = false;
        if (!warned) {
            warned = true;
            qWarning("launch: could not move child into its own scope: %s", qPrintable(error));
        }
    });
}

GAppLaunchContext *newLaunchContext(const QString &token)
{
    GAppLaunchContext *ctx = g_app_launch_context_new();
    if (ctx == nullptr)
        return nullptr;
    if (!token.isEmpty()) {
        const QByteArray value = token.toUtf8();
        g_app_launch_context_setenv(ctx, "XDG_ACTIVATION_TOKEN", value.constData());
        g_app_launch_context_setenv(ctx, "DESKTOP_STARTUP_ID", value.constData());
    }
    g_signal_connect(ctx, "launched", G_CALLBACK(onAppLaunched), nullptr);
    return ctx;
}

QByteArray targetUri(const QString &target)
{
    if (target.startsWith(QLatin1Char('/'))) {
        gchar *uri = g_filename_to_uri(QFile::encodeName(target).constData(), nullptr, nullptr);
        if (uri == nullptr)
            return {};
        const QByteArray out(uri);
        g_free(uri);
        return out;
    }
    return target.toUtf8();
}

struct PulseQuery {
    pa_mainloop *loop = nullptr;
    pa_context *context = nullptr;
    pa_mainloop_api *api = nullptr;
    pa_time_event *timer = nullptr;
    QByteArray pid;
    QSet<uint32_t> clientIndices;
    int best = -1;
    bool done = false;
    bool failed = false;
};

void pulseQuit(PulseQuery *q, bool failed)
{
    q->failed = q->failed || failed;
    q->done = true;
    if (q->api != nullptr)
        q->api->quit(q->api, 0);
}

void pulseTimeout(pa_mainloop_api *, pa_time_event *e, const struct timeval *, void *userdata)
{
    auto *q = static_cast<PulseQuery *>(userdata);
    if (q->timer == e)
        q->timer = nullptr;
    pulseQuit(q, false);
}

void pulseSinkInputInfo(pa_context *, const pa_sink_input_info *info, int eol, void *userdata)
{
    auto *q = static_cast<PulseQuery *>(userdata);
    if (eol < 0) {
        pulseQuit(q, true);
        return;
    }
    if (eol > 0) {
        pulseQuit(q, false);
        return;
    }
    if (info != nullptr && q->clientIndices.contains(info->client) && int(info->index) > q->best)
        q->best = int(info->index);
}

void pulseClientInfo(pa_context *c, const pa_client_info *info, int eol, void *userdata)
{
    auto *q = static_cast<PulseQuery *>(userdata);
    if (eol < 0) {
        pulseQuit(q, true);
        return;
    }
    if (eol > 0) {
        pa_operation *op = pa_context_get_sink_input_info_list(c, pulseSinkInputInfo, q);
        if (op != nullptr)
            pa_operation_unref(op);
        else
            pulseQuit(q, true);
        return;
    }
    if (info == nullptr)
        return;
    const char *pid = info->proplist != nullptr ? pa_proplist_gets(info->proplist, PA_PROP_APPLICATION_PROCESS_ID)
                                                : nullptr;
    if (pid != nullptr && q->pid == pid)
        q->clientIndices.insert(info->index);
}

void pulseContextState(pa_context *c, void *userdata)
{
    auto *q = static_cast<PulseQuery *>(userdata);
    switch (pa_context_get_state(c)) {
    case PA_CONTEXT_READY: {
        pa_operation *op = pa_context_get_client_info_list(c, pulseClientInfo, q);
        if (op != nullptr)
            pa_operation_unref(op);
        else
            pulseQuit(q, true);
        break;
    }
    case PA_CONTEXT_FAILED:
    case PA_CONTEXT_TERMINATED:
        pulseQuit(q, true);
        break;
    default:
        break;
    }
}

int queryPulseSinkInput()
{
    PulseQuery q;
    q.pid = QByteArray::number(::getpid());
    q.loop = pa_mainloop_new();
    if (q.loop == nullptr)
        return -1;
    q.api = pa_mainloop_get_api(q.loop);
    q.context = pa_context_new(q.api, "vibranium");
    if (q.context == nullptr) {
        pa_mainloop_free(q.loop);
        return -1;
    }
    pa_context_set_state_callback(q.context, pulseContextState, &q);
    if (pa_context_connect(q.context, nullptr, PA_CONTEXT_NOFLAGS, nullptr) < 0) {
        pa_context_unref(q.context);
        pa_mainloop_free(q.loop);
        return -1;
    }
    struct timeval deadline;
    gettimeofday(&deadline, nullptr);
    deadline.tv_sec += 3;
    q.timer = q.api->time_new(q.api, &deadline, pulseTimeout, &q);
    while (!q.done && pa_mainloop_iterate(q.loop, 1, nullptr) >= 0) {
    }
    if (q.timer != nullptr)
        q.api->time_free(q.timer);
    pa_context_disconnect(q.context);
    pa_context_unref(q.context);
    pa_mainloop_free(q.loop);
    return q.failed ? -1 : q.best;
}

} // namespace

// --- VbHost ---------------------------------------------------------------

VbHost::VbHost(QObject *parent)
    : QObject(parent)
{
    if (g_instance == nullptr)
        g_instance = this;
    rebuildScreens();
    if (auto *app = qobject_cast<QGuiApplication *>(QCoreApplication::instance())) {
        connect(app, &QGuiApplication::screenAdded, this,
                [this](QScreen *screen) { adoptScreen(screen); });
        connect(app, &QGuiApplication::screenRemoved, this,
                [this](QScreen *screen) { dropScreen(screen); });
    }
    if (auto *clipboard = QGuiApplication::clipboard()) {
        connect(clipboard, &QClipboard::dataChanged, this, &VbHost::clipboardTextChanged);
    }
    QDBusConnection::sessionBus().connect(
        QString(), QStringLiteral("/org/freedesktop/Notifications"),
        QStringLiteral("org.freedesktop.Notifications"), QStringLiteral("ActionInvoked"), this,
        SLOT(onNotificationActionInvoked(uint,QString)));
}

VbHost *VbHost::instance()
{
    if (g_instance != nullptr)
        return g_instance;
    g_instance = new VbHost(QCoreApplication::instance());
    return g_instance;
}

VbHost *VbHost::createSingleton()
{
    return new VbHost;
}

void VbHost::rebuildScreens()
{
    _screens.clear();
    for (QScreen *screen : QGuiApplication::screens())
        adoptScreen(screen, false);
}

void VbHost::adoptScreen(QScreen *screen)
{
    adoptScreen(screen, true);
}

void VbHost::adoptScreen(QScreen *screen, bool notify)
{
    Q_UNUSED(notify);
    for (QObject *existing : _screens) {
        if (auto *info = qobject_cast<VbScreenInfo *>(existing)) {
            if (info->screen() == screen)
                return;
        }
    }
    auto *info = new VbScreenInfo(screen, this);
    _screens.append(info);
    connect(info, &VbScreenInfo::screenDestroyed, this, [this, info] {
        _screens.removeAll(info);
        Q_EMIT screensChanged();
    });
    Q_EMIT screensChanged();
}

void VbHost::dropScreen(QScreen *screen)
{
    for (int i = _screens.size() - 1; i >= 0; --i) {
        auto *info = qobject_cast<VbScreenInfo *>(_screens.at(i));
        if (info != nullptr && info->screen() == screen) {
            _screens.removeAt(i);
            info->deleteLater();
        }
    }
    Q_EMIT screensChanged();
}

QVariant VbHost::env(const QString &name) const
{
    const QByteArray key = name.toUtf8();
    const char *value = std::getenv(key.constData());
    if (value == nullptr)
        return {};
    return QString::fromUtf8(value);
}

void VbHost::trace(const QString &edge) const
{
    const QByteArray utf8 = edge.toUtf8();
    vb::host::trace(utf8.constData());
}

bool VbHost::execDetached(const QStringList &argv) const
{
    if (argv.isEmpty())
        return false;
    qint64 pid = 0;
    if (!QProcess::startDetached(argv.first(), argv.mid(1), QString(), &pid))
        return false;
    if (pid > 0) {
        vb::session::moveToOwnScope(
            static_cast<pid_t>(pid), [](const QString &error) {
                if (error.isEmpty())
                    return;
                static bool warned = false;
                if (!warned) {
                    warned = true;
                    qWarning("execDetached: could not move child into its own scope: %s",
                             qPrintable(error));
                }
            });
    }
    return true;
}

QString VbHost::clipboardText() const
{
    if (auto *clipboard = QGuiApplication::clipboard())
        return clipboard->text(QClipboard::Clipboard);
    return {};
}

void VbHost::setClipboardText(const QString &text)
{
    if (auto *clipboard = QGuiApplication::clipboard()) {
        clipboard->setText(text, QClipboard::Clipboard);
        Q_EMIT clipboardTextChanged();
    }
}

QStringList VbHost::clipboardMimeTypes() const
{
    auto *clipboard = QGuiApplication::clipboard();
    if (clipboard == nullptr || clipboard->mimeData(QClipboard::Clipboard) == nullptr)
        return {};
    return clipboard->mimeData(QClipboard::Clipboard)->formats();
}

QString VbHost::clipboardTextForMime(const QString &mime) const
{
    auto *clipboard = QGuiApplication::clipboard();
    if (clipboard == nullptr)
        return {};
    const QMimeData *data = clipboard->mimeData(QClipboard::Clipboard);
    if (data == nullptr || mime.isEmpty() || !data->hasFormat(mime))
        return {};
    const QByteArray bytes = data->data(mime);
    const QString text = QString::fromUtf8(bytes);
    if (mime == QLatin1String("text/plain") || mime == QLatin1String("text/plain;charset=utf-8")) {
        // Match wl-paste: a trailing newline is not part of the path.
        return text.endsWith(QLatin1Char('\n')) ? text.chopped(1) : text;
    }
    return text;
}

QVariantMap VbHost::saveClipboardData(const QString &mime, const QString &path) const
{
    if (!validAbsolutePath(path))
        return pathResult(false, QStringLiteral("path must be absolute"));
    auto *clipboard = QGuiApplication::clipboard();
    const QMimeData *data = clipboard != nullptr ? clipboard->mimeData(QClipboard::Clipboard) : nullptr;
    if (data == nullptr || mime.isEmpty() || !data->hasFormat(mime))
        return pathResult(false, QStringLiteral("clipboard has no %1").arg(mime));
    const QByteArray bytes = data->data(mime);
    QSaveFile out(path);
    if (!out.open(QIODevice::WriteOnly))
        return pathResult(false, out.errorString());
    if (out.write(bytes) != bytes.size()) {
        const QString error = out.errorString();
        out.cancelWriting();
        return pathResult(false, error);
    }
    if (!out.commit())
        return pathResult(false, out.errorString());
    return pathResult(true);
}

QVariantMap VbHost::copyImageFile(const QString &path) const
{
    if (!validAbsolutePath(path))
        return pathResult(false, QStringLiteral("path must be absolute"));
    const QFileInfo info(path);
    if (!info.isFile())
        return pathResult(false, QStringLiteral("not a regular file"));
    QByteArray png;
    if (info.suffix().compare(QStringLiteral("png"), Qt::CaseInsensitive) == 0) {
        QFile file(path);
        if (!file.open(QIODevice::ReadOnly))
            return pathResult(false, file.errorString());
        png = file.readAll();
    } else {
        QImageReader reader(path);
        reader.setAutoTransform(true);
        const QImage image = reader.read();
        if (image.isNull())
            return pathResult(false, reader.errorString());
        QBuffer buffer;
        if (!buffer.open(QIODevice::WriteOnly))
            return pathResult(false, buffer.errorString());
        QImageWriter writer(&buffer, "png");
        if (!writer.write(image))
            return pathResult(false, writer.errorString());
        png = buffer.data();
    }
    if (png.isEmpty())
        return pathResult(false, QStringLiteral("empty image"));
    auto *clipboard = QGuiApplication::clipboard();
    if (clipboard == nullptr)
        return pathResult(false, QStringLiteral("no clipboard"));
    auto *mime = new QMimeData;
    mime->setData(QStringLiteral("image/png"), png);
    clipboard->setMimeData(mime, QClipboard::Clipboard);
    return pathResult(true);
}

QVariantMap VbHost::setClipboardUris(const QStringList &paths) const
{
    auto *clipboard = QGuiApplication::clipboard();
    if (clipboard == nullptr)
        return pathResult(false, QStringLiteral("no clipboard"));
    QList<QUrl> urls;
    QStringList encoded;
    for (const QString &path : paths) {
        if (path.isEmpty() || path.contains(QChar(0)))
            continue;
        QUrl url;
        if (path.startsWith(QStringLiteral("file://"))) {
            url = QUrl(path);
        } else if (path.startsWith(QLatin1Char('/'))) {
            url = QUrl::fromLocalFile(path);
        } else {
            continue;
        }
        if (!url.isValid())
            continue;
        urls.append(url);
        encoded.append(url.toString(QUrl::FullyEncoded));
    }
    if (urls.isEmpty())
        return pathResult(false, QStringLiteral("no valid paths"));
    auto *mime = new QMimeData;
    mime->setUrls(urls);
    mime->setData(QStringLiteral("text/uri-list"), (encoded.join(QStringLiteral("\r\n")) + QStringLiteral("\r\n")).toUtf8());
    clipboard->setMimeData(mime, QClipboard::Clipboard);
    return pathResult(true);
}

QVariantMap VbHost::removeFile(const QString &path) const
{
    if (!validAbsolutePath(path))
        return pathResult(false, QStringLiteral("path must be absolute"));
    const QFileInfo info(path);
    if (!info.exists() && !info.isSymLink())
        return pathResult(true);
    QFile file(path);
    if (!file.remove() && file.exists())
        return pathResult(false, file.errorString());
    return pathResult(true);
}

QVariantMap VbHost::removeFiles(const QStringList &paths) const
{
    for (const QString &path : paths) {
        const QVariantMap result = removeFile(path);
        if (!result.value(QStringLiteral("ok")).toBool())
            return result;
    }
    return pathResult(true);
}

QVariantMap VbHost::makeDirectory(const QString &path) const
{
    if (!validAbsolutePath(path))
        return pathResult(false, QStringLiteral("path must be absolute"));
    QDir dir;
    if (!dir.mkpath(path))
        return pathResult(false, QStringLiteral("could not create %1").arg(path));
    return pathResult(true);
}

QVariantMap VbHost::statPath(const QString &path) const
{
    QVariantMap result = pathResult(false, QStringLiteral("path must be absolute"));
    if (!validAbsolutePath(path))
        return result;
    struct stat st {};
    const QByteArray encoded = QFile::encodeName(path);
    if (::stat(encoded.constData(), &st) != 0) {
        const int err = errno;
        if (err == ENOENT || err == ENOTDIR) {
            result = pathResult(true);
            result.insert(QStringLiteral("exists"), false);
            result.insert(QStringLiteral("isFile"), false);
            result.insert(QStringLiteral("isDir"), false);
            result.insert(QStringLiteral("isSymlink"), false);
            return result;
        }
        return pathResult(false, QString::fromLocal8Bit(std::strerror(err)));
    }
    struct stat lst {};
    const bool isSymlink = ::lstat(encoded.constData(), &lst) == 0 && S_ISLNK(lst.st_mode);
    result = pathResult(true);
    result.insert(QStringLiteral("exists"), true);
    result.insert(QStringLiteral("isFile"), S_ISREG(st.st_mode));
    result.insert(QStringLiteral("isDir"), S_ISDIR(st.st_mode));
    result.insert(QStringLiteral("isSymlink"), isSymlink);
    result.insert(QStringLiteral("size"), static_cast<qlonglong>(st.st_size));
    result.insert(QStringLiteral("mtimeMs"), static_cast<qlonglong>(st.st_mtime) * 1000);
    return result;
}

uint VbHost::notify(const QString &summary, const QString &body, const QString &icon,
                    const QString &urgency, const QVariantList &actions, int timeoutMs,
                    const QString &app, int replaceId)
{
    QStringList actionList;
    for (const QVariant &entry : actions) {
        if (entry.typeId() == QMetaType::QVariantMap) {
            const QVariantMap map = entry.toMap();
            const QString id = map.value(QStringLiteral("id")).toString();
            if (!id.isEmpty())
                actionList << id << map.value(QStringLiteral("label")).toString();
        } else {
            const QString key = entry.toString();
            if (!key.isEmpty())
                actionList << key;
        }
    }
    QVariantMap hints;
    if (!urgency.isEmpty()) {
        uchar level = 1;
        if (urgency == QLatin1String("low"))
            level = 0;
        else if (urgency == QLatin1String("critical"))
            level = 2;
        hints.insert(QStringLiteral("urgency"), QVariant::fromValue(level));
    }
    const QString appName = app.isEmpty()
        ? (QCoreApplication::applicationName().isEmpty() ? QStringLiteral("Vibranium")
                                                          : QCoreApplication::applicationName())
        : app;
    QDBusMessage message = QDBusMessage::createMethodCall(
        QStringLiteral("org.freedesktop.Notifications"),
        QStringLiteral("/org/freedesktop/Notifications"),
        QStringLiteral("org.freedesktop.Notifications"), QStringLiteral("Notify"));
    message << appName << uint(replaceId < 0 ? 0 : replaceId) << icon << summary << body << actionList
            << hints << int(timeoutMs < -1 ? -1 : timeoutMs);
    const QDBusMessage reply = QDBusConnection::sessionBus().call(message, QDBus::Block, 2000);
    if (reply.type() != QDBusMessage::ReplyMessage || reply.arguments().isEmpty())
        return 0;
    return reply.arguments().constFirst().toUInt();
}

void VbHost::onNotificationActionInvoked(uint id, const QString &actionKey)
{
    Q_EMIT actionInvoked(id, actionKey);
}

bool VbHost::launchDefault(const QString &uri, const QString &token) const
{
    const QByteArray target = targetUri(uri);
    if (target.isEmpty())
        return false;
    GAppLaunchContext *ctx = newLaunchContext(token);
    if (ctx == nullptr)
        return false;
    GError *error = nullptr;
    const gboolean ok = g_app_info_launch_default_for_uri(target.constData(), ctx, &error);
    if (error != nullptr) {
        qWarning("launchDefault: %s", error->message);
        g_error_free(error);
    }
    g_object_unref(ctx);
    return ok == TRUE;
}

bool VbHost::launchDesktopEntry(const QString &id, const QStringList &uris,
                                const QString &token) const
{
    if (id.isEmpty())
        return false;
    GDesktopAppInfo *info = g_desktop_app_info_new(id.toUtf8().constData());
    if (info == nullptr && id.startsWith(QLatin1Char('/')))
        info = g_desktop_app_info_new_from_filename(id.toUtf8().constData());
    if (info == nullptr)
        return false;
    GList *list = nullptr;
    for (const QString &uri : uris) {
        const QByteArray target = targetUri(uri);
        if (!target.isEmpty())
            list = g_list_append(list, g_strdup(target.constData()));
    }
    GAppLaunchContext *ctx = newLaunchContext(token);
    if (ctx == nullptr) {
        g_list_free_full(list, g_free);
        g_object_unref(info);
        return false;
    }
    GError *error = nullptr;
    const gboolean ok = list == nullptr
        ? g_app_info_launch(G_APP_INFO(info), nullptr, ctx, &error)
        : g_app_info_launch_uris(G_APP_INFO(info), list, ctx, &error);
    if (error != nullptr) {
        qWarning("launchDesktopEntry: %s", error->message);
        g_error_free(error);
    }
    g_list_free_full(list, g_free);
    g_object_unref(ctx);
    g_object_unref(info);
    return ok == TRUE;
}

bool VbHost::setWallpaper(const QString &path) const
{
    if (!validAbsolutePath(path) || !QFileInfo(path).isFile())
        return false;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return false;
    const QDBusMessage snapshot = bus.call(
        QDBusMessage::createMethodCall(QStringLiteral("org.vibranium.Daemon"),
                                       QStringLiteral("/org/vibranium/Daemon1"),
                                       QStringLiteral("org.vibranium.Daemon1"),
                                       QStringLiteral("Snapshot")),
        QDBus::Block, 10000);
    if (snapshot.type() != QDBusMessage::ReplyMessage || snapshot.arguments().isEmpty())
        return false;
    const quint64 revision = snapshot.arguments().constFirst().toULongLong();
    const QJsonArray ops{QJsonObject{{QStringLiteral("op"), QStringLiteral("set")},
                                     {QStringLiteral("path"), path}}};
    const QByteArray opsJson = QJsonDocument(ops).toJson(QJsonDocument::Compact);
    QDBusMessage message = QDBusMessage::createMethodCall(
        QStringLiteral("org.vibranium.Daemon"), QStringLiteral("/org/vibranium/Daemon1"),
        QStringLiteral("org.vibranium.Daemon1"), QStringLiteral("Transact"));
    message << revision << QStringLiteral("wallpaper") << QString::fromUtf8(opsJson);
    const QDBusMessage reply = bus.call(message, QDBus::Block, 10000);
    if (reply.type() != QDBusMessage::ReplyMessage) {
        qWarning("setWallpaper: %s", qPrintable(reply.errorMessage()));
        return false;
    }
    return true;
}

void VbHost::resolvePulseSinkInput(int requestId)
{
    auto *watcher = new QFutureWatcher<int>(this);
    connect(watcher, &QFutureWatcher<int>::finished, this, [this, watcher, requestId] {
        const int index = watcher->result();
        watcher->deleteLater();
        Q_EMIT pulseSinkInputResolved(requestId, index);
    });
    watcher->setFuture(QtConcurrent::run(&queryPulseSinkInput));
}

namespace {

// Strip one layer of surrounding quotes and a trailing "<size>" token
// (the shell's SystemFont parse: family may contain spaces).
QString fontFamilyOf(const QString &raw)
{
    QString s = raw.trimmed();
    if (s.size() >= 2 && s.at(0) == QLatin1Char('\'') && s.at(s.size() - 1) == QLatin1Char('\''))
        s = s.mid(1, s.size() - 2).trimmed();
    else if (s.size() >= 2 && s.at(0) == QLatin1Char('"') && s.at(s.size() - 1) == QLatin1Char('"'))
        s = s.mid(1, s.size() - 2).trimmed();
    static const QRegularExpression sizeSuffix(QStringLiteral("^(.+)\\s+\\d+(?:\\.\\d+)?$"));
    const QRegularExpressionMatch match = sizeSuffix.match(s);
    if (match.hasMatch())
        return match.captured(1).trimmed();
    return s;
}

// Reads one string key from org.gnome.desktop.interface through GIO
// GSettings (in process, no subprocess). A missing schema or key is
// reported once and yields an empty string.
QString interfaceSetting(const char *key)
{
    static GSettingsSchema *schema = [] {
        GSettingsSchemaSource *source = g_settings_schema_source_get_default();
        if (source == nullptr)
            return static_cast<GSettingsSchema *>(nullptr);
        return g_settings_schema_source_lookup(source, "org.gnome.desktop.interface", TRUE);
    }();
    if (schema == nullptr || !g_settings_schema_has_key(schema, key)) {
        static bool warned = false;
        if (!warned) {
            warned = true;
            qWarning("org.gnome.desktop.interface schema is unavailable; using defaults");
        }
        return {};
    }
    GSettings *settings = g_settings_new_full(schema, nullptr, nullptr);
    gchar *value = g_settings_get_string(settings, key);
    const QString result = QString::fromUtf8(value != nullptr ? value : "");
    g_free(value);
    g_object_unref(settings);
    return result;
}

} // namespace

QString systemFontFamily()
{
    static QString cached;
    static bool resolved = false;
    if (resolved)
        return cached;
    resolved = true;

    QString family = fontFamilyOf(interfaceSetting("font-name"));
    if (family.isEmpty()) {
        if (auto *app = qobject_cast<QGuiApplication *>(QCoreApplication::instance()))
            family = app->font().family();
    }
    cached = family;
    return cached;
}

QString VbHost::fontFamily() const
{
    return systemFontFamily();
}

namespace {

QString iconThemeName()
{
    static QString cached;
    static bool resolved = false;
    if (resolved)
        return cached;
    resolved = true;

    QString theme = interfaceSetting("icon-theme").trimmed();
    if (theme.size() >= 2 && theme.at(0) == QLatin1Char('\'')
        && theme.at(theme.size() - 1) == QLatin1Char('\''))
        theme = theme.mid(1, theme.size() - 2).trimmed();
    cached = theme.isEmpty() ? QStringLiteral("hicolor") : theme;
    return cached;
}

QStringList iconSearchRoots()
{
    QStringList roots;
    const QString home = QDir::homePath();
    const QString dataHome = qEnvironmentVariableIsEmpty("XDG_DATA_HOME")
        ? home + QStringLiteral("/.local/share")
        : qEnvironmentVariable("XDG_DATA_HOME");
    roots << dataHome + QStringLiteral("/icons");
    for (const QString &loc : QStandardPaths::standardLocations(
             QStandardPaths::GenericDataLocation))
        roots << loc + QStringLiteral("/icons");
    roots << home + QStringLiteral("/.icons");
    roots.removeDuplicates();
    return roots;
}

struct IconThemeData {
    QStringList inherits;
    struct Subdir {
        QString name;
        int size = 0;
        bool scalable = false;
    };
    QList<Subdir> dirs;
    bool parsed = false;
};

IconThemeData parseIconTheme(const QString &themeDir)
{
    IconThemeData data;
    QFile file(themeDir + QStringLiteral("/index.theme"));
    if (!file.open(QIODevice::ReadOnly))
        return data;
    data.parsed = true;
    const QStringList lines = QString::fromUtf8(file.readAll()).split(QLatin1Char('\n'));
    QString section;
    QMap<QString, IconThemeData::Subdir> byName;
    IconThemeData::Subdir *current = nullptr;
    for (const QString &rawLine : lines) {
        const QString line = rawLine.trimmed();
        if (line.startsWith(QLatin1Char('[')) && line.endsWith(QLatin1Char(']'))) {
            section = line.mid(1, line.size() - 2);
            if (section == QLatin1String("Icon Theme")) {
                current = nullptr;
            } else {
                auto &slot = byName[section];
                slot.name = section;
                current = &slot;
            }
            continue;
        }
        const int eq = line.indexOf(QLatin1Char('='));
        if (eq < 0)
            continue;
        const QString key = line.left(eq).trimmed();
        const QString value = line.mid(eq + 1).trimmed();
        if (section == QLatin1String("Icon Theme") && key == QLatin1String("Inherits")) {
            data.inherits = value.split(QLatin1Char(','), Qt::SkipEmptyParts);
        } else if (section == QLatin1String("Icon Theme") && key == QLatin1String("Directories")) {
            for (const QString &dir : value.split(QLatin1Char(','), Qt::SkipEmptyParts)) {
                auto &slot = byName[dir.trimmed()];
                slot.name = dir.trimmed();
            }
        } else if (current != nullptr && key == QLatin1String("Size")) {
            current->size = value.toInt();
        } else if (current != nullptr && key == QLatin1String("Scalable")) {
            current->scalable = value == QLatin1String("true");
        }
    }
    for (const QString &dirName : byName.keys()) {
        if (!dirName.isEmpty())
            data.dirs.append(byName[dirName]);
    }
    return data;
}

} // namespace

QString VbHost::iconPath(const QString &name) const
{
    const QString trimmed = name.trimmed();
    if (trimmed.isEmpty())
        return {};
    static QMap<QString, QString> cache;
    const auto cachedIt = cache.constFind(trimmed);
    if (cachedIt != cache.constEnd())
        return cachedIt.value();
    if (cache.size() > 256)
        cache.clear();

    QString result;
    // Breadth-first over the theme and its Inherits chain, hicolor last.
    QStringList queue{iconThemeName()};
    QSet<QString> visited;
    const QStringList roots = iconSearchRoots();
    while (!queue.isEmpty() && result.isEmpty()) {
        const QString theme = queue.takeFirst();
        if (theme.isEmpty() || visited.contains(theme))
            continue;
        visited.insert(theme);
        QString bestPath;
        int bestScore = -1;
        for (const QString &root : roots) {
            const QString themeDir = root + QLatin1Char('/') + theme;
            if (!QFileInfo(themeDir).isDir())
                continue;
            static QMap<QString, IconThemeData> parsedCache;
            auto parsedIt = parsedCache.constFind(themeDir);
            if (parsedIt == parsedCache.constEnd()) {
                parsedIt = parsedCache.insert(themeDir, parseIconTheme(themeDir));
                for (const QString &parent : parsedIt.value().inherits) {
                    if (!visited.contains(parent) && !queue.contains(parent))
                        queue.append(parent);
                }
            }
            const IconThemeData &data = parsedIt.value();
            QList<IconThemeData::Subdir> dirs = data.dirs;
            if (dirs.isEmpty()) {
                // No usable index.theme: fall back to conventional subdirs.
                for (const QString &fallback :
                     {QStringLiteral("scalable/apps"), QStringLiteral("256x256/apps"),
                      QStringLiteral("128x128/apps"), QStringLiteral("96x96/apps"),
                      QStringLiteral("64x64/apps"), QStringLiteral("48x48/apps"),
                      QStringLiteral("32x32/apps"), QStringLiteral("24x24/apps"),
                      QStringLiteral("16x16/apps"), QStringLiteral("scalable/actions"),
                      QStringLiteral("48x48/actions"), QStringLiteral("32x32/actions"),
                      QStringLiteral("24x24/actions"), QStringLiteral("16x16/actions")})
                    dirs.append({fallback, 0, fallback.startsWith(QLatin1String("scalable"))});
            }
            for (const IconThemeData::Subdir &sub : dirs) {
                for (const QString &ext :
                     {QStringLiteral("svg"), QStringLiteral("png"), QStringLiteral("xpm")}) {
                    const QString candidate =
                        themeDir + QLatin1Char('/') + sub.name + QLatin1Char('/')
                        + trimmed + QLatin1Char('.') + ext;
                    if (!QFileInfo::exists(candidate))
                        continue;
                    int score = sub.size;
                    if (ext == QLatin1String("svg"))
                        score += 100000;
                    if (sub.scalable)
                        score += 50000;
                    if (score > bestScore) {
                        bestScore = score;
                        bestPath = candidate;
                    }
                }
            }
            if (!bestPath.isEmpty())
                break;
        }
        if (!bestPath.isEmpty())
            result = QStringLiteral("file://") + bestPath;
        else if (theme != QLatin1String("hicolor") && !queue.contains(QStringLiteral("hicolor")))
            queue.append(QStringLiteral("hicolor"));
    }
    cache.insert(trimmed, result);
    return result;
}

// --- module registration ---------------------------------------------------

bool registerModuleTypes(const char *uri)
{
    bool ok = true;
    ok &= qmlRegisterSingletonType<VbHost>(
              uri, 1, 0, "VbHost",
              [](QQmlEngine *, QJSEngine *) -> QObject * { return VbHost::createSingleton(); })
        >= 0;
    ok &= qmlRegisterSingletonType<VbPaths>(
              uri, 1, 0, "VbPaths",
              [](QQmlEngine *, QJSEngine *) -> QObject * { return VbPaths::createSingleton(); })
        >= 0;
    ok &= qmlRegisterType<VbElapsedTimer>(uri, 1, 0, "VbElapsedTimer") >= 0;
    ok &= qmlRegisterSingletonType<VbIconIndex>(
              uri, 1, 0, "IconIndex",
              [](QQmlEngine *, QJSEngine *) -> QObject * { return VbIconIndex::createSingleton(); })
        >= 0;
    ok &= qmlRegisterType<VbSocket>(uri, 1, 0, "VbSocket") >= 0;
    ok &= qmlRegisterType<VbAppWindow>(uri, 1, 0, "VbAppWindow") >= 0;
    ok &= qmlRegisterType<VbFileView>(uri, 1, 0, "VbFileView") >= 0;
    ok &= qmlRegisterType<VbJsonAdapter>(uri, 1, 0, "VbJsonAdapter") >= 0;
    ok &= qmlRegisterType<VbJsonObject>(uri, 1, 0, "VbJsonObject") >= 0;
    ok &= qmlRegisterUncreatableType<VbAdapterBase>(
              uri, 1, 0, "VbFileViewAdapter", "abstract adapter base") >= 0;
    ok &= qmlRegisterUncreatableType<VbScreenInfo>(uri, 1, 0, "VbScreenInfo",
                                                   "owned by VbHost") >= 0;
    ok &= qmlRegisterType<vb::portalclient::VbChooser>(uri, 1, 0, "VbChooser") >= 0;
    ok &= qmlRegisterType<vb::daemonclient::VbDaemonClient>(uri, 1, 0, "VbDaemonClient") >= 0;
    return ok;
}

bool registerQmlTypes()
{
    return registerModuleTypes("Vibranium.Host");
}

bool registerProcessTypes(const char *uri)
{
    bool ok = true;
    ok &= qmlRegisterType<VbProcess>(uri, 1, 0, "VbProcess") >= 0;
    ok &= qmlRegisterType<VbSplitParser>(uri, 1, 0, "VbSplitParser") >= 0;
    ok &= qmlRegisterType<VbStdioCollector>(uri, 1, 0, "VbStdioCollector") >= 0;
    ok &= qmlRegisterUncreatableType<VbDataStreamParser>(
              uri, 1, 0, "VbDataStreamParser", "abstract parser base") >= 0;
    return ok;
}

// --- vb::host::run ----------------------------------------------------------

QString bundleQmlDir()
{
    const QString exe = QFileInfo(QStringLiteral("/proc/self/exe")).canonicalFilePath();
    if (exe.isEmpty())
        return {};
    const QFileInfo exeInfo(exe);
    const QString exeDir = exeInfo.absolutePath();
    for (const QString &relative : {QStringLiteral("/../qml"), QStringLiteral("/../lib/vibranium/qml")}) {
        if (QFileInfo(QDir::cleanPath(exeDir + relative)).isDir()) return QDir::cleanPath(exeDir + relative);
    }
    // Generation-root layout: vb-native also stages flat copies under
    // <gen>/bin/, whose sibling../qml does not exist. The bundle that
    // ships this executable under <gen>/bundles/<program>/bin/ carries
    // the QML under its own qml/ instead.
    const QString bundlesDir =
        QDir::cleanPath(exeDir + QStringLiteral("/../bundles"));
    const QDir bundles(bundlesDir);
    const QStringList programs =
        bundles.entryList(QStringList(), QDir::Dirs | QDir::NoDotAndDotDot, QDir::Name);
    for (const QString &program : programs) {
        const QString bundleRoot = bundlesDir + QLatin1Char('/') + program;
        if (!QFileInfo::exists(bundleRoot + QStringLiteral("/bin/") + exeInfo.fileName()))
            continue;
        const QString candidate = QDir::cleanPath(bundleRoot + QStringLiteral("/qml"));
        if (QFileInfo(candidate).isDir())
            return candidate;
    }
    return {};
}

// The installed generation's compiled-QML cache: <exe-dir>/../qmlcache.
// `vb-native install` fills it once per generation (--vb-precompile below)
// and seals it read-only, so a cold start never compiles QML. Qt keys its
// disk cache by source path, so a per-user ~/.cache cache misses on every
// new generation path and grows forever; a cache inside the generation is
// always valid for exactly the files beside it and dies with them. An
// explicit QML_DISK_CACHE_PATH or QML_DISABLE_DISK_CACHE still wins, and
// development builds (no qmlcache/ beside bin/) keep Qt's default.
static void selectGenerationQmlCache()
{
    if (qEnvironmentVariableIsSet("QML_DISK_CACHE_PATH")
        || qEnvironmentVariableIsSet("QML_DISABLE_DISK_CACHE"))
        return;
    const QString exe = QFileInfo(QStringLiteral("/proc/self/exe")).canonicalFilePath();
    if (exe.isEmpty())
        return;
    const QString cache =
        QDir::cleanPath(QFileInfo(exe).absolutePath() + QStringLiteral("/../qmlcache"));
    if (QFileInfo(cache).isDir())
        qputenv("QML_DISK_CACHE_PATH", QFile::encodeName(cache));
}

// --vb-precompile <file-or-dir>...: compile (never instantiate) every .qml
// under the given roots with this binary's registered types and import
// paths, so Qt writes the compilation units into QML_DISK_CACHE_PATH.
// Prints one KV line; compile errors are reported, never fatal (a file
// can depend on another program's C++ types and is compiled by it).
static int precompileQml(QQmlEngine &engine, const QStringList &roots)
{
    QStringList files;
    for (const QString &root : roots) {
        const QFileInfo info(root);
        if (info.isFile() && root.endsWith(QStringLiteral(".qml"))) {
            files.append(info.absoluteFilePath());
            continue;
        }
        if (!info.isDir())
            continue;
        QDirIterator it(root, QStringList{QStringLiteral("*.qml")}, QDir::Files,
                        QDirIterator::Subdirectories);
        while (it.hasNext())
            files.append(it.next());
    }
    files.sort();
    int ok = 0;
    int failed = 0;
    for (const QString &file : files) {
        QQmlComponent component(&engine, QUrl::fromLocalFile(file),
                                QQmlComponent::PreferSynchronous);
        if (component.isReady()) {
            ok++;
        } else {
            failed++;
            if (qEnvironmentVariableIsSet("VB_PRECOMPILE_VERBOSE"))
                std::fprintf(stderr, "precompile: %s: %s\n", qPrintable(file),
                             qPrintable(component.errorString().trimmed()));
        }
    }
    std::printf("KV precompiled=%d failed=%d cache=%s\n", ok, failed,
                qgetenv("QML_DISK_CACHE_PATH").constData());
    std::fflush(stdout);
    return 0;
}

QmlEngineHost::QmlEngineHost(const AppSpec &spec)
    : _spec(spec)
{
}

QmlEngineHost::~QmlEngineHost()
{
    release();
}

static void bindMotionSettings(QQmlEngine *engine)
{
    const QString enabledKey = QStringLiteral("animationsEnabled");
    const QString speedKey = QStringLiteral("animationSpeed");
#if QT_VERSION >= QT_VERSION_CHECK(6, 11, 0)
    auto *motion = QQmlPropertyMap::create(engine);
#else
    auto *motion = new QQmlPropertyMap(engine);
#endif
    // Keep entrance animations off until the daemon answers.
    motion->insert(enabledKey, false);
    motion->insert(speedKey, QStringLiteral("default"));
    engine->rootContext()->setContextProperty(QStringLiteral("vbStandaloneMotionSettings"), motion);

    auto *client = new vb::daemonclient::DaemonClient(motion);
    QObject::connect(client, &vb::daemonclient::DaemonClient::hyprChanged, motion,
                     [client, motion, enabledKey] {
                         const auto pub = QJsonDocument::fromJson(client->hypr().toUtf8()).object();
                         const auto observed = pub.value(QStringLiteral("observed"));
                         const auto revision = pub.value(QStringLiteral("revision"));
                         const bool useObserved = observed.isObject() && revision.isDouble()
                             && pub.value(QStringLiteral("observedRevision")) == revision;
                         const auto values = useObserved ? observed.toObject()
                             : pub.value(QStringLiteral("desired")).toObject();
                         motion->insert(enabledKey,
                                        values.value(QStringLiteral("hypr.animations.enabled")).toBool(true));
                     });
    QObject::connect(client, &vb::daemonclient::DaemonClient::readyChanged, motion,
                     [client, motion, enabledKey] {
                         if (client->ready() && client->hypr().isEmpty())
                             motion->insert(enabledKey, true);
                     });
    QObject::connect(client, &vb::daemonclient::DaemonClient::settingsChanged, motion,
                     [client, motion, speedKey] {
                         const auto pub = QJsonDocument::fromJson(client->settings().toUtf8()).object();
                         const auto values = pub.value(QStringLiteral("values")).toObject();
                         motion->insert(speedKey, values.value(QStringLiteral("shell.menu.animationSpeed"))
                                                      .toString(QStringLiteral("default")));
                     });
    auto *manifest = new VbFileView(motion);
    manifest->setPreload(false);
    const QString publicationDir = client->publicationDir();
    if (!publicationDir.isEmpty())
        manifest->setPath(publicationDir + QStringLiteral("/manifest.json"));
    QObject::connect(manifest, &VbFileView::fileChanged, client,
                     &vb::daemonclient::DaemonClient::refresh);
    QObject::connect(client, &vb::daemonclient::DaemonClient::availableChanged, manifest,
                     [client, manifest] { manifest->setWatchChanges(!client->available()); });
    QTimer::singleShot(0, client, [client, manifest, motion, enabledKey] {
        client->start();
        manifest->setWatchChanges(!client->available());
        if (!client->available() && !client->ready())
            motion->insert(enabledKey, true);
    });
}

QQmlApplicationEngine *QmlEngineHost::create()
{
    if (_engine != nullptr)
        return _engine;
    _engine = new QQmlApplicationEngine;
    if (_spec.pinImportPaths) {
        QStringList paths = _spec.importPaths;
        if (paths.isEmpty()) {
            const QString bundle = bundleQmlDir();
            if (!bundle.isEmpty())
                paths.append(bundle);
        }
        if (!paths.isEmpty())
            _engine->setImportPathList(paths);
    }
    bindMotionSettings(_engine);
    return _engine;
}

QObject *QmlEngineHost::load(const QUrl &url)
{
    QQmlApplicationEngine *e = create();
    e->load(url);
    const QList<QObject *> roots = e->rootObjects();
    return roots.isEmpty() ? nullptr : roots.first();
}

void QmlEngineHost::release()
{
    if (_engine == nullptr)
        return;
    delete _engine;
    _engine = nullptr;
}

static int runHost(int argc, char **argv, const AppSpec &spec,
                   const std::function<int(QmlEngineHost &)> &body)
{
    QStringList precompileRoots;
    bool precompile = false;
    for (int i = 1; i < argc; i++) {
        if (QString::fromLocal8Bit(argv[i]) == QStringLiteral("--vb-precompile")) {
            precompile = true;
            for (int j = i + 1; j < argc; j++)
                precompileRoots.append(QString::fromLocal8Bit(argv[j]));
            break;
        }
    }
    selectGenerationQmlCache();

    // Component probe (vb-native validation): answer before creating
    // any QGuiApplication, so the check needs no display.
    for (int i = 1; i < argc; i++) {
        if (QString::fromLocal8Bit(argv[i]) == QStringLiteral("--probe")) {
            std::printf("{\"event\": \"ready\", \"protocol\": %d}\n", spec.protocol);
            std::fflush(stdout);
            return 0;
        }
    }

    if (qEnvironmentVariableIsEmpty("QT_QUICK_CONTROLS_STYLE"))
        qputenv("QT_QUICK_CONTROLS_STYLE", "Basic");

    // The platform theme stays inherited (qt6ct in the session
    // environment): it supplies the default font and icon theme. Its
    // synchronous portal probe at QGuiApplication creation cannot
    // deadlock at session start because the FileChooser impl pins the
    // generic theme itself (its main sets QT_QPA_PLATFORMTHEME=generic
    // before run), so the frontend answers probes within a second.

    QGuiApplication app(argc, argv);
    if (!spec.desktopFileName.isEmpty())
        QGuiApplication::setDesktopFileName(spec.desktopFileName);
    app.setQuitOnLastWindowClosed(spec.quitOnLastWindowClosed);
    registerQmlTypes();

#ifdef Q_OS_UNIX
    if (!qEnvironmentVariableIsSet("VB_HOST_NO_JOURNAL")) {
        g_previousHandler = qInstallMessageHandler(journalMessageHandler);
    }
#endif

    QmlEngineHost host(spec);
    if (precompile) {
        QQmlApplicationEngine *engine = host.create();
        return precompileQml(*engine, precompileRoots);
    }
    return body(host);
}

int run(int argc, char **argv, const AppSpec &spec,
        const std::function<int(QQmlApplicationEngine &)> &body)
{
    return runHost(argc, argv, spec, [&](QmlEngineHost &host) {
        return body(*host.create());
    });
}

int run(int argc, char **argv, const AppSpec &spec,
        const std::function<int(QmlEngineHost &)> &body)
{
    return runHost(argc, argv, spec, body);
}

} // namespace vb::host
