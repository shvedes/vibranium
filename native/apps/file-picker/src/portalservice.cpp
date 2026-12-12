#include "portalservice.h"

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLoggingCategory>
#include <sys/stat.h>

namespace {

const QString busName = QStringLiteral("org.freedesktop.impl.portal.desktop.vibranium");
const QString objectPath = QStringLiteral("/org/freedesktop/portal/desktop");

bool debugEnabled()
{
    static const bool enabled = !qEnvironmentVariableIsEmpty("VB_FILE_PICKER_PORTAL_DEBUG");
    return enabled;
}

QByteArray rawPathFromJson(const QJsonValue &value)
{
    // The shell sends display paths plus, for non-UTF-8 names, the backend's
    // pathKey (unpadded base64url of the raw bytes). Prefer the key: it is
    // the only spelling that survives a name the display string cannot hold.
    const QString key = value.toObject().value(QStringLiteral("pathKey")).toString();
    if (!key.isEmpty()) {
        const auto decoded = QByteArray::fromBase64Encoding(
            key.toLatin1(), QByteArray::Base64UrlEncoding | QByteArray::OmitTrailingEquals);
        if (decoded && !decoded.decoded.isEmpty())
            return decoded.decoded;
    }
    return QFile::encodeName(value.toObject().value(QStringLiteral("path")).toString());
}

bool statPath(const QByteArray &path, struct stat *st)
{
    return ::stat(path.constData(), st) == 0;
}

bool lstatPath(const QByteArray &path, struct stat *st)
{
    return ::lstat(path.constData(), st) == 0;
}

// Portal-specific final validation. The shell has already chosen; this is
// the cheap recheck against current filesystem state the specification
// sections assign to the backend (the shell's own stat gate ran inside the
// dialog). A SaveFile target need not exist, and is never created here.
bool validateSelection(const PortalRequest *request, const QList<QByteArray> &paths,
                       QList<QByteArray> *validated)
{
    struct stat st;
    if (request->method == QLatin1String("OpenFile")) {
        for (const QByteArray &path : paths) {
            if (path.isEmpty())
                return false;
            const bool followed = statPath(path, &st);
            if (request->options.directory) {
                if (!followed || !S_ISDIR(st.st_mode))
                    return false;
            } else if (followed) {
                if (S_ISDIR(st.st_mode))
                    return false;
            } else {
                // Broken symlink: the link itself exists and is a
                // selectable leaf (the caller gets the same ENOENT the
                // chooser would produce). A vanished path has no lstat.
                struct stat linkSt;
                if (!lstatPath(path, &linkSt) || S_ISDIR(linkSt.st_mode))
                    return false;
            }
            validated->append(path);
        }
        return !validated->isEmpty();
    }
    if (request->method == QLatin1String("SaveFile")) {
        if (paths.size() != 1)
            return false;
        const QByteArray target = paths.first();
        const int slash = target.lastIndexOf('/');
        const QByteArray parent = slash <= 0 ? QByteArray("/") : target.left(slash);
        if (!statPath(parent, &st) || !S_ISDIR(st.st_mode))
            return false;
        if (statPath(target, &st) && S_ISDIR(st.st_mode))
            return false;
        validated->append(target);
        return true;
    }
    // SaveFiles: paths carries the one chosen folder; expand the caller's
    // file names under it, uniquifying any that already exist.
    if (paths.size() != 1 || request->options.files.isEmpty())
        return false;
    const QByteArray folder = paths.first();
    if (!statPath(folder, &st) || !S_ISDIR(st.st_mode))
        return false;
    for (const QByteArray &rawName : request->options.files) {
        const QString name = QFile::decodeName(rawName);
        // A caller-supplied name is a leaf by contract; never let it escape
        // the chosen folder.
        if (name.isEmpty() || name == QLatin1String(".") || name == QLatin1String("..")
            || name.contains('/'))
            return false;
        QByteArray candidate = folder.endsWith('/') ? folder + rawName : folder + '/' + rawName;
        if (statPath(candidate, &st)) {
            const int dot = name.lastIndexOf('.');
            const QString stem = dot > 0 ? name.left(dot) : name;
            const QString suffix = dot > 0 ? name.mid(dot) : QString();
            for (int n = 1; n < 1000; ++n) {
                const QString unique = QStringLiteral("%1 (%2)%3").arg(stem).arg(n).arg(suffix);
                candidate = folder.endsWith('/')
                    ? folder + QFile::encodeName(unique)
                    : folder + '/' + QFile::encodeName(unique);
                if (!statPath(candidate, &st))
                    break;
            }
        }
        validated->append(candidate);
    }
    return !validated->isEmpty();
}

} // namespace

// ------------------------------------------------------------------ requests

PortalRequestObject::PortalRequestObject(quint64 id, PortalService *service, QObject *parent)
    : QObject(parent)
    , _id(id)
    , _service(service)
{
    new PortalRequestAdaptor(this);
    connect(this, &PortalRequestObject::closeRequested, service, &PortalService::cancelRequest);
}

PortalRequestAdaptor::PortalRequestAdaptor(PortalRequestObject *object)
    : QDBusAbstractAdaptor(object)
{
}

void PortalRequestAdaptor::Close()
{
    PortalRequestObject *object = qobject_cast<PortalRequestObject *>(parent());
    if (object != nullptr)
        emit object->closeRequested(object->id());
}

// ---------------------------------------------------------------- adaptor

FileChooserAdaptor::FileChooserAdaptor(PortalService *service)
    : QDBusAbstractAdaptor(service)
    , _service(service)
{
}

void FileChooserAdaptor::OpenFile(const QDBusObjectPath &handle, const QString &app_id,
                                  const QString &parent_window, const QString &title,
                                  const QVariantMap &options)
{
    _service->beginRequest(QStringLiteral("OpenFile"), handle, app_id, parent_window, title, options);
}

void FileChooserAdaptor::SaveFile(const QDBusObjectPath &handle, const QString &app_id,
                                  const QString &parent_window, const QString &title,
                                  const QVariantMap &options)
{
    _service->beginRequest(QStringLiteral("SaveFile"), handle, app_id, parent_window, title, options);
}

void FileChooserAdaptor::SaveFiles(const QDBusObjectPath &handle, const QString &app_id,
                                   const QString &parent_window, const QString &title,
                                   const QVariantMap &options)
{
    _service->beginRequest(QStringLiteral("SaveFiles"), handle, app_id, parent_window, title, options);
}

// ---------------------------------------------------------------- service

PortalService::PortalService(ShellBridge *bridge, QObject *parent)
    : QObject(parent)
    , _bridge(bridge)
{
    const QString wait = qEnvironmentVariable("VB_FILE_PICKER_PORTAL_SHELL_WAIT_MS");
    if (!wait.isEmpty()) {
        bool ok = false;
        const int parsed = wait.toInt(&ok);
        if (ok && parsed > 0)
            _shellWaitMs = parsed;
    }
    _bridge->setPendingQuery([this] { return hasPending(); });
    _shellWaitTimer->setSingleShot(true);
    connect(_shellWaitTimer, &QTimer::timeout, this, &PortalService::onShellWaitTimeout);
    connect(_bridge, &ShellBridge::messageReceived, this, &PortalService::onShellMessage);
    connect(_bridge, &ShellBridge::shellReadyChanged, this, &PortalService::onShellReadyChanged);
    connect(_bridge, &ShellBridge::shellDisconnected, this, &PortalService::onShellDisconnected);
    connect(_bridge, &ShellBridge::idleExpired, this, &PortalService::onIdleExpired);
}

PortalService::~PortalService()
{
    failAllPending(2);
}

bool PortalService::registerOnBus()
{
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) {
        qWarning("file-picker portal: no session bus");
        return false;
    }
    _chooser = new FileChooserAdaptor(this);
    // The adaptor hangs off this service object; exporting the service with
    // its adaptor publishes org.freedesktop.impl.portal.FileChooser.
    if (!bus.registerObject(objectPath, this, QDBusConnection::ExportAdaptors)) {
        qWarning("file-picker portal: cannot export %s", qPrintable(objectPath));
        return false;
    }
    if (!bus.registerService(busName)) {
        qWarning("file-picker portal: cannot own %s", qPrintable(busName));
        return false;
    }
    return true;
}

void PortalService::beginRequest(const QString &method, const QDBusObjectPath &handle,
                                 const QString &appId, const QString &parentWindow,
                                 const QString &title, const QVariantMap &options)
{
    setDelayedReply(true);
    _bridge->noteActivity();
    auto *request = new PortalRequest();
    request->id = _nextId++;
    request->method = method;
    request->handle = handle;
    request->appId = appId;
    request->parentWindow = parentWindow;
    request->title = title;
    request->call = message();
    request->options = parsePortalOptions(options, method);
    if (request->options.malformed) {
        // Deterministic rejection: never reinterpret a malformed path as
        // a shorter (different) destination.
        QDBusMessage reply = request->call.createReply();
        reply << uint(2) << QVariantMap();
        QDBusConnection::sessionBus().send(reply);
        delete request;
        return;
    }

    // Export the Request object at the frontend's handle path before doing
    // anything else, so a Close that races presentation still lands.
    auto *object = new PortalRequestObject(request->id, this);
    request->object = object;
    QDBusConnection bus = QDBusConnection::sessionBus();
    const QString path = handle.path().isEmpty() ? objectPath + QStringLiteral("/request") : handle.path();
    if (!bus.registerObject(path, object, QDBusConnection::ExportAdaptors)) {
        qWarning("file-picker portal: cannot export request at %s", qPrintable(path));
    } else if (auto *adaptor = object->findChild<PortalRequestAdaptor *>()) {
        emit adaptor->Created();
    }

    if (_presented != nullptr || _queue.size() >= 31) {
        // One dialog at a time; further callers wait their turn in order.
        _queue.append(request);
    } else {
        _presented = request;
        tryPresentNext();
    }
}

void PortalService::tryPresentNext()
{
    if (_presented == nullptr && !_queue.isEmpty()) {
        _presented = _queue.takeFirst();
    }
    if (_presented == nullptr)
        return;
    _bridge->noteActivity();
    if (!_bridge->shellReady()) {
        _shellWaitTimer->start(_shellWaitMs);
        return;
    }
    _shellWaitTimer->stop();
    if (_presented->sentToShell)
        return;
    _presented->sentToShell = true;
    _bridge->sendLine(requestJson(_presented));
    if (debugEnabled())
        qWarning("file-picker portal: presented request %llu (%s)",
                 static_cast<unsigned long long>(_presented->id), qPrintable(_presented->method));
}

void PortalService::cancelRequest(quint64 id)
{
    _bridge->noteActivity();
    if (_presented != nullptr && _presented->id == id) {
        QJsonObject cancel;
        cancel.insert(QStringLiteral("type"), QStringLiteral("cancel"));
        cancel.insert(QStringLiteral("id"), double(id));
        _bridge->sendLine(cancel);
        // The frontend's Close contract (as in the GTK backend) completes
        // the held call with response 2; the shell is told separately and
        // its late result for this id is ignored.
        complete(_presented, 2, {});
        return;
    }
    for (PortalRequest *queued : _queue) {
        if (queued->id == id) {
            _queue.removeOne(queued);
            complete(queued, 2, {});
            return;
        }
    }
}

void PortalService::onShellMessage(const QJsonObject &message)
{
    _bridge->noteActivity();
    if (message.value(QStringLiteral("type")).toString() != QLatin1String("result"))
        return;
    const quint64 id = quint64(message.value(QStringLiteral("id")).toDouble());
    if (_presented == nullptr || _presented->id != id)
        return; // stale: cancelled or superseded before the shell answered
    uint response = 2;
    const QVariantMap results = resultsFromShell(_presented, message, &response);
    complete(_presented, response, results);
}

void PortalService::onShellReadyChanged()
{
    if (!_bridge->shellReady())
        return;
    // Tell the (possibly restarted) shell which request is actually
    // presented, so it can retire a stale visit this side already
    // completed while it was away, then (re-)present the live one.
    QJsonObject sync;
    sync.insert(QStringLiteral("type"), QStringLiteral("sync"));
    sync.insert(QStringLiteral("presented"), _presented != nullptr ? double(_presented->id) : 0);
    _bridge->sendLine(sync);
    tryPresentNext();
}

void PortalService::onShellDisconnected()
{
    // The shell connection dropped (reload, transient socket error,
    // replacement by a restarted shell). The dialog may well still exist
    // in a reconnecting shell, so do not complete the presented request
    // yet: arm the handshake budget, clear the sent flag, and re-present
    // on the next hello. Only the budget expiring (onShellWaitTimeout)
    // fails it deterministically. A restarted shell reconciles via the
    // sync line in onShellReadyChanged and drops any visit for a request
    // that already died here.
    if (_presented != nullptr) {
        _presented->sentToShell = false;
        _shellWaitTimer->start(_shellWaitMs);
    }
}

void PortalService::onShellWaitTimeout()
{
    if (_presented != nullptr && !_bridge->shellReady())
        complete(_presented, 2, {});
}

void PortalService::onIdleExpired()
{
    // Stay resident while the shell is connected: it is already speaking
    // to us, the process costs one idle event loop, and exiting under it
    // would only trade that for reconnect churn and activation races at
    // the idle boundary. Shell loss re-arms this timer (see the bridge),
    // so a shell-less service still exits promptly.
    if (!hasPending() && !_bridge->hasShell())
        emit finished();
}

void PortalService::failAllPending(uint response)
{
    if (_presented != nullptr) {
        PortalRequest *request = _presented;
        _presented = nullptr;
        complete(request, response, {});
    }
    while (!_queue.isEmpty())
        complete(_queue.takeFirst(), response, {});
}

void PortalService::complete(PortalRequest *request, uint response, const QVariantMap &results)
{
    if (request->completed)
        return;
    request->completed = true;
    if (_presented == request) {
        _presented = nullptr;
        _shellWaitTimer->stop();
    } else {
        _queue.removeOne(request);
    }
    QDBusMessage reply = request->call.createReply();
    reply << response << results;
    QDBusConnection::sessionBus().send(reply);
    if (request->object != nullptr) {
        QDBusConnection::sessionBus().unregisterObject(request->handle.path());
        request->object->deleteLater();
        request->object = nullptr;
    }
    _bridge->noteActivity();
    if (debugEnabled())
        qWarning("file-picker portal: completed request %llu response %u",
                 static_cast<unsigned long long>(request->id), response);
    delete request;
    tryPresentNext();
}

QJsonObject PortalService::requestJson(const PortalRequest *request) const
{
    const PortalOptions &options = request->options;
    QJsonObject out;
    out.insert(QStringLiteral("type"), QStringLiteral("request"));
    out.insert(QStringLiteral("id"), double(request->id));
    out.insert(QStringLiteral("method"), request->method);
    out.insert(QStringLiteral("appId"), request->appId);
    out.insert(QStringLiteral("parentWindow"), request->parentWindow);
    out.insert(QStringLiteral("title"), request->title);
    out.insert(QStringLiteral("acceptLabel"), options.acceptLabel);
    out.insert(QStringLiteral("modal"), options.modal);
    out.insert(QStringLiteral("multiple"), options.multiple);
    out.insert(QStringLiteral("directory"), options.directory);
    out.insert(QStringLiteral("currentName"), options.currentName);
    out.insert(QStringLiteral("currentFolder"),
               QString::fromUtf8(options.currentFolder));
    out.insert(QStringLiteral("currentFile"),
               QString::fromUtf8(options.currentFile));

    QJsonArray filters;
    for (const PortalFilter &filter : options.filters) {
        QJsonArray patterns;
        for (const PortalFilterPattern &pattern : filter.patterns) {
            QJsonObject entry;
            entry.insert(QStringLiteral("type"), double(pattern.type));
            entry.insert(QStringLiteral("pattern"), pattern.pattern);
            patterns.append(entry);
        }
        QJsonObject each;
        each.insert(QStringLiteral("name"), filter.name);
        each.insert(QStringLiteral("patterns"), patterns);
        filters.append(each);
    }
    out.insert(QStringLiteral("filters"), filters);
    out.insert(QStringLiteral("currentFilterIndex"), options.currentFilterIndex);

    QJsonArray choices;
    for (const PortalChoice &choice : options.choices) {
        QJsonArray entries;
        for (const PortalStringPair &option : choice.options) {
            QJsonObject each;
            each.insert(QStringLiteral("id"), option.first);
            each.insert(QStringLiteral("label"), option.second);
            entries.append(each);
        }
        QJsonObject each;
        each.insert(QStringLiteral("id"), choice.id);
        each.insert(QStringLiteral("label"), choice.label);
        each.insert(QStringLiteral("options"), entries);
        each.insert(QStringLiteral("selected"), choice.selected);
        choices.append(each);
    }
    out.insert(QStringLiteral("choices"), choices);

    QJsonArray files;
    for (const QByteArray &name : options.files)
        files.append(QString::fromUtf8(name));
    out.insert(QStringLiteral("files"), files);
    return out;
}

QVariantMap PortalService::resultsFromShell(PortalRequest *request, const QJsonObject &payload,
                                            uint *response)
{
    QVariantMap results;
    const int wire = payload.value(QStringLiteral("response")).toInt(2);
    *response = wire == 0 ? 0 : wire == 1 ? 1 : 2;
    if (*response != 0)
        return results;

    QList<QByteArray> rawPaths;
    const QJsonArray uris = payload.value(QStringLiteral("uris")).toArray();
    const QJsonArray keys = payload.value(QStringLiteral("pathKeys")).toArray();
    for (int i = 0; i < uris.size(); ++i) {
        QJsonObject entry;
        entry.insert(QStringLiteral("path"), uris.at(i).toString());
        if (i < keys.size())
            entry.insert(QStringLiteral("pathKey"), keys.at(i).toString());
        rawPaths.append(rawPathFromJson(entry));
    }

    QList<QByteArray> validated;
    if (!validateSelection(request, rawPaths, &validated)) {
        *response = 2;
        return results;
    }

    QStringList uriList;
    for (const QByteArray &path : validated)
        uriList.append(fileUriForPath(path));
    results.insert(QStringLiteral("uris"), uriList);

    if (request->method == QLatin1String("OpenFile"))
        results.insert(QStringLiteral("writable"),
                       payload.value(QStringLiteral("writable")).toBool(true));

    const QJsonObject choices = payload.value(QStringLiteral("choices")).toObject();
    QList<PortalStringPair> choiceResults;
    for (const PortalChoice &choice : request->options.choices) {
        const QString selected = choices.value(choice.id).toString();
        if (!selected.isEmpty())
            choiceResults.append({choice.id, selected});
        else if (!choice.options.isEmpty())
            choiceResults.append({choice.id, choice.options.first().first});
        else
            choiceResults.append({choice.id, QStringLiteral("false")});
    }
    if (!choiceResults.isEmpty())
        results.insert(QStringLiteral("choices"), QVariant::fromValue(choiceResults));

    const QJsonObject filterJson = payload.value(QStringLiteral("currentFilter")).toObject();
    const int index = payload.value(QStringLiteral("currentFilterIndex")).toInt(-1);
    if (index >= 0 && index < request->options.filters.size()) {
        results.insert(QStringLiteral("current_filter"),
                       QVariant::fromValue(request->options.filters.at(index)));
    } else if (!filterJson.isEmpty()) {
        PortalFilter filter;
        filter.name = filterJson.value(QStringLiteral("name")).toString();
        for (const QJsonValue &entry : filterJson.value(QStringLiteral("patterns")).toArray()) {
            const QJsonObject pattern = entry.toObject();
            filter.patterns.append({quint32(pattern.value(QStringLiteral("type")).toInt()),
                                    pattern.value(QStringLiteral("pattern")).toString()});
        }
        if (!filter.name.isEmpty() || !filter.patterns.isEmpty())
            results.insert(QStringLiteral("current_filter"), QVariant::fromValue(filter));
    }
    return results;
}
