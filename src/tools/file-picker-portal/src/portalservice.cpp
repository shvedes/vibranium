#include "portalservice.h"

#include "pickerparent.h"
#include "pickersession.h"

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QFile>
#include <QJsonObject>
#include <QLoggingCategory>
#include <QSet>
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
    QSet<QByteArray> assigned;
    for (const QByteArray &rawName : request->options.files) {
        const QString name = QFile::decodeName(rawName);
        // A caller-supplied name is a leaf by contract; never let it escape
        // the chosen folder.
        if (name.isEmpty() || name == QLatin1String(".") || name == QLatin1String("..")
            || name.contains('/'))
            return false;
        QByteArray candidate = folder.endsWith('/') ? folder + rawName : folder + '/' + rawName;
        if (statPath(candidate, &st) || assigned.contains(candidate)) {
            const int dot = name.lastIndexOf('.');
            const QString stem = dot > 0 ? name.left(dot) : name;
            const QString suffix = dot > 0 ? name.mid(dot) : QString();
            bool found = false;
            for (int n = 1; n < 1000; ++n) {
                const QString unique = QStringLiteral("%1 (%2)%3").arg(stem).arg(n).arg(suffix);
                candidate = folder.endsWith('/')
                    ? folder + QFile::encodeName(unique)
                    : folder + '/' + QFile::encodeName(unique);
                if (!statPath(candidate, &st) && !assigned.contains(candidate)) {
                    found = true;
                    break;
                }
            }
            if (!found)
                return false;
        }
        assigned.insert(candidate);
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

bool FileChooserAdaptor::Busy() const
{
    return _service != nullptr && _service->hasPending();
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

PortalService::PortalService(QObject *parent)
    : QObject(parent)
{
    const QString idle = qEnvironmentVariable("VB_FILE_PICKER_PORTAL_IDLE_MS");
    if (!idle.isEmpty()) {
        bool ok = false;
        const int parsed = idle.toInt(&ok);
        if (ok && parsed >= 0)
            _idleMs = parsed;
    }
    _session = new PickerSession(this);
    connect(_session, &PickerSession::settled, this, [this](const PickerResult &result) {
        onSessionSettled(result);
    });
    _pickerParent = new PickerParent(this);
    _idleTimer->setSingleShot(true);
    connect(_idleTimer, &QTimer::timeout, this, &PortalService::onIdleExpired);
    // Arm at startup: an activated instance that never serves a
    // request still exits after the idle interval. beginRequest
    // disarms on admission; complete re-arms via startIdleTimer.
    startIdleTimer();
}

void PortalService::setPickerWindow(QWindow *window)
{
    _pickerParent->setWindow(window);
}

void PortalService::presenterReady()
{
    _presenterReady = true;
    tryPresentNext();
}

void PortalService::startIdleTimer()
{
    if (_idleMs > 0 && !hasPending())
        _idleTimer->start(_idleMs);
    else
        _idleTimer->stop();
}

void PortalService::stopIdleTimer()
{
    _idleTimer->stop();
}

void PortalService::sendImmediateReply(const QDBusMessage &call)
{
    QDBusMessage reply = call.createReply();
    reply << uint(2) << QVariantMap();
    QDBusConnection::sessionBus().send(reply);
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

    stopIdleTimer();
    // Admission policy: 1 active + at most kMaxQueued
    // queued. Overflow is rejected before export: no Request object,
    // no Created, an immediate response 2.
    if (_presented != nullptr && _queue.size() >= kMaxQueued) {
        qWarning("file-picker portal: queue full, rejecting request");
        sendImmediateReply(request->call);
        delete request;
        startIdleTimer();
        return;
    }

    // Export the Request object at the frontend's handle path before
    // admission, so a Close that races presentation still lands. A
    // failed registration rejects pre-admission: reply 2, delete the
    // object and the request, consume no queue slot.
    auto *object = new PortalRequestObject(request->id, this);
    request->object = object;
    QDBusConnection bus = QDBusConnection::sessionBus();
    const QString path = handle.path().isEmpty() ? objectPath + QStringLiteral("/request") : handle.path();
    if (!bus.registerObject(path, object, QDBusConnection::ExportAdaptors)) {
        qWarning("file-picker portal: cannot export request at %s", qPrintable(path));
        sendImmediateReply(request->call);
        delete object;
        delete request;
        startIdleTimer();
        return;
    }
    if (auto *adaptor = object->findChild<PortalRequestAdaptor *>())
        emit adaptor->Created();

    if (_presented) {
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
    if (_presented->sent)
        return;
    if (!_presenterReady) {
        emit presenterNeeded();
        return;
    }
    _presented->sent = true;
    if (debugEnabled())
        qWarning("file-picker portal: presented request %llu (%s) in the window",
                 static_cast<unsigned long long>(_presented->id), qPrintable(_presented->method));
    _pickerParent->beginPresentation(_presented->parentWindow);
    _session->presentRequest(pickerRequestFrom(_presented));
}

void PortalService::cancelRequest(quint64 id)
{
    if (_presented != nullptr && _presented->id == id) {
        // The window dismisses synchronously and its settle(1) arrives
        // re-entrantly; suppress it so this Close owns the completion
        // with response 2.
        _presented->suppressSettle = true;
        _session->dismissRequest(int(id));
        // The frontend's Close contract (as in the GTK backend)
        // completes the held call with response 2. A late presenter
        // result for this id is dropped as stale.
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

void PortalService::onSessionSettled(const PickerResult &result)
{
    PortalRequest *request = _presented;
    if (request == nullptr)
        return; // stale: cancelled or superseded before the presenter answered
    if (request->suppressSettle)
        return; // a frontend Close owns this completion (response 2)
    uint out = 2;
    const QStringList uris = result.uris();
    const QStringList pathKeys = result.pathKeys();
    QList<QByteArray> rawPaths;
    for (int i = 0; i < uris.size(); ++i) {
        QJsonObject entry;
        entry.insert(QStringLiteral("path"), uris.at(i));
        if (i < pathKeys.size())
            entry.insert(QStringLiteral("pathKey"), pathKeys.at(i));
        rawPaths.append(rawPathFromJson(entry));
    }
    const QVariantMap results = resultsFromPayload(request, result.response(), rawPaths,
                                                   result.choices(), result.filterIndex(),
                                                   result.writable(), &out);
    complete(request, out, results);
}

void PortalService::onIdleExpired()
{
    // Idle exit: 10 s after the queue drains with nothing pending
    // (VB_FILE_PICKER_PORTAL_IDLE_MS overrides, 0 disables); the next
    // portal call re-activates the process.
    if (!hasPending())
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
    const bool wasPresented = _presented == request;
    if (wasPresented) {
        _presented = nullptr;
        _session->clearActive(request->id);
        _pickerParent->endPresentation();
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
    if (debugEnabled())
        qWarning("file-picker portal: completed request %llu response %u",
                 static_cast<unsigned long long>(request->id), response);
    delete request;
    tryPresentNext();
    startIdleTimer();
}

PickerRequest PortalService::pickerRequestFrom(const PortalRequest *request) const
{
    const PortalOptions &options = request->options;
    PickerRequest out;
    out.id = request->id;
    out.method = request->method;
    out.appId = request->appId;
    out.parentWindow = request->parentWindow;
    out.title = request->title;
    out.acceptLabel = options.acceptLabel;
    out.modal = options.modal;
    out.multiple = options.multiple;
    out.directory = options.directory;
    out.currentName = options.currentName;
    out.currentFolder = QString::fromUtf8(options.currentFolder);
    out.currentFile = QString::fromUtf8(options.currentFile);

    for (const PortalFilter &filter : options.filters) {
        PickerFilter each;
        each.name = filter.name;
        for (const PortalFilterPattern &pattern : filter.patterns) {
            PickerFilterPattern entry;
            entry.type = pattern.type;
            entry.pattern = pattern.pattern;
            each.patterns.append(entry);
        }
        out.filters.append(each);
    }
    int currentFilterIndex = options.currentFilterIndex;
    if (options.hasCurrentFilter) {
        out.currentFilter = options.currentFilter.name;
        if (currentFilterIndex < 0) {
            for (int i = 0; i < options.filters.size(); ++i) {
                if (options.filters.at(i).name == options.currentFilter.name) {
                    currentFilterIndex = i;
                    break;
                }
            }
        }
    }
    out.currentFilterIndex = currentFilterIndex;

    for (const PortalChoice &choice : options.choices) {
        PickerChoice each;
        each.id = choice.id;
        each.label = choice.label;
        each.selected = choice.selected;
        for (const PortalStringPair &option : choice.options) {
            PickerChoiceOption entry;
            entry.id = option.first;
            entry.label = option.second;
            each.options.append(entry);
        }
        out.choices.append(each);
    }

    for (const QByteArray &name : options.files)
        out.files.append(QString::fromUtf8(name));
    return out;
}

QVariantMap PortalService::resultsFromPayload(PortalRequest *request, int wire,
                                              const QList<QByteArray> &rawPaths,
                                              const QMap<QString, QString> &choiceValues,
                                              int filterIndex, bool writable,
                                              uint *response)
{
    QVariantMap results;
    *response = wire == 0 ? 0 : wire == 1 ? 1 : 2;
    if (*response != 0)
        return results;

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
        results.insert(QStringLiteral("writable"), writable);

    QList<PortalStringPair> choiceResults;
    for (const PortalChoice &choice : request->options.choices) {
        const QString selected = choiceValues.value(choice.id);
        if (!selected.isEmpty())
            choiceResults.append({choice.id, selected});
        else if (!choice.options.isEmpty())
            choiceResults.append({choice.id, choice.options.first().first});
        else
            choiceResults.append({choice.id, QStringLiteral("false")});
    }
    if (!choiceResults.isEmpty())
        results.insert(QStringLiteral("choices"), QVariant::fromValue(choiceResults));

    if (filterIndex >= 0 && filterIndex < request->options.filters.size()) {
        results.insert(QStringLiteral("current_filter"),
                       QVariant::fromValue(request->options.filters.at(filterIndex)));
    }
    return results;
}
