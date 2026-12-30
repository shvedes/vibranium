#include "vb/host/vfileview.h"

#include <QCryptographicHash>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJSValue>
#include <QJsonValue>
#include <QLoggingCategory>
#include <QtConcurrentRun>
#include <QThreadPool>
#include <QMetaProperty>
#include <QEventLoop>
#include <QPointer>
#include <cstdio>
#include <unistd.h>

Q_LOGGING_CATEGORY(lcVbFileView, "vb.fileview")

namespace vb::host {
namespace {

bool isAdapterMeta(const QMetaObject *meta)
{
    return meta == &VbAdapterBase::staticMetaObject
        || meta == &VbJsonAdapter::staticMetaObject
        || meta == &VbJsonObject::staticMetaObject
        || meta == &QObject::staticMetaObject;
}

// Properties declared by the QML subclass (or a C++ subclass),
// never the adapter bases' own. objectName is excluded by the
// QObject check.
QList<QMetaProperty> declaredProperties(const QObject *object)
{
    QList<QMetaProperty> out;
    const QMetaObject *meta = object->metaObject();
    for (int i = 0; i < meta->propertyCount(); ++i) {
        const QMetaProperty prop = meta->property(i);
        if (isAdapterMeta(prop.enclosingMetaObject()))
            continue;
        out.append(prop);
    }
    return out;
}

QVariant jsonToVariant(const QJsonValue &value)
{
    switch (value.type()) {
    case QJsonValue::Null:
    case QJsonValue::Undefined:
        return {};
    case QJsonValue::Bool:
        return value.toBool();
    case QJsonValue::Double:
        return value.toDouble();
    case QJsonValue::String:
        return value.toString();
    case QJsonValue::Array: {
        QVariantList list;
        for (const QJsonValue &entry : value.toArray())
            list.append(jsonToVariant(entry));
        return list;
    }
    case QJsonValue::Object: {
        QVariantMap map;
        const QJsonObject object = value.toObject();
        for (auto it = object.constBegin(); it != object.constEnd(); ++it)
            map.insert(it.key(), jsonToVariant(it.value()));
        return map;
    }
    }
    return {};
}

QJsonValue variantToJson(const QVariant &value)
{
    if (!value.isValid())
        return QJsonValue::Null;
    // A JS object assigned to a `var` adapter property arrives as a
    // QJSValue (or nested inside maps/lists); converting through
    // toVariant keeps it an object on write instead of null, which
    // is the regression this type exists to avoid.
    if (value.userType() == qMetaTypeId<QJSValue>()) {
        const QJSValue js = value.value<QJSValue>();
        if (js.isUndefined())
            return QJsonValue::Null;
        return variantToJson(js.toVariant());
    }
    if (value.userType() == QMetaType::QVariantMap) {
        QJsonObject object;
        const QVariantMap map = value.toMap();
        for (auto it = map.constBegin(); it != map.constEnd(); ++it)
            object.insert(it.key(), variantToJson(it.value()));
        return object;
    }
    if (value.userType() == QMetaType::QVariantList) {
        QJsonArray array;
        for (const QVariant &entry : value.toList())
            array.append(variantToJson(entry));
        return array;
    }
    return QJsonValue::fromVariant(value);
}

QByteArray hashOf(const QByteArray &bytes)
{
    return QCryptographicHash::hash(bytes, QCryptographicHash::Sha256);
}

int mapFileError(const QFileInfo &info, const QFile &file)
{
    if (info.isDir())
        return int(VbFileView::NotAFile);
    if (!info.exists())
        return int(VbFileView::FileNotFound);
    if (file.error() == QFileDevice::OpenError || file.error() == QFileDevice::ReadError) {
        // Permission is the common open failure for an existing
        // file; everything else stays Unknown rather than guessed.
        if (!info.isReadable())
            return int(VbFileView::PermissionDenied);
    }
    return int(VbFileView::Unknown);
}

VbFileLoadResult readJob(const QString &path)
{
    VbFileLoadResult result;
    const QFileInfo info(path);
    if (info.isDir()) {
        result.error = int(VbFileView::NotAFile);
        return result;
    }
    if (!info.exists()) {
        result.error = int(VbFileView::FileNotFound);
        return result;
    }
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) {
        result.error = mapFileError(info, file);
        return result;
    }
    result.bytes = file.readAll();
    if (file.error() != QFileDevice::NoError) {
        result.error = mapFileError(info, file);
        result.bytes.clear();
        return result;
    }
    result.error = int(VbFileView::Success);
    return result;
}

QString normalizedPath(const QString &path)
{
    if (path.startsWith(QStringLiteral("file://"))) {
        const QString rest = path.mid(7);
        // file:///abs and file://host/abs: only the empty-host and
        // localhost spellings are plain paths; anything else is
        // kept verbatim rather than mangled.
        if (rest.startsWith(QLatin1Char('/')))
            return rest;
        if (rest.startsWith(QStringLiteral("localhost/")))
            return rest.mid(9);
    }
    return path;
}

} // namespace

// --- VbAdapterBase -------------------------------------------------------

VbAdapterBase::VbAdapterBase(QObject *parent)
    : QObject(parent)
{
}

void VbAdapterBase::notePropertyChanged()
{
    if (!_applying)
        Q_EMIT updated();
}

void VbAdapterBase::armChild(VbAdapterBase *child)
{
    if (child == nullptr || child == this)
        return;
    connect(child, &VbAdapterBase::updated, this, &VbAdapterBase::notePropertyChanged,
            Qt::UniqueConnection);
    child->armNotifications();
}

void VbAdapterBase::armNotifications()
{
    if (_armed)
        return;
    _armed = true;
    for (const QMetaProperty &prop : declaredProperties(this)) {
        if (!prop.hasNotifySignal())
            continue;
        const QByteArray sig = QByteArrayLiteral("2") + prop.notifySignal().methodSignature();
        // No UniqueConnection here: it requires a member-pointer
        // slot, and _armed already ran this loop exactly once.
        connect(this, sig.constData(), this, SLOT(notePropertyChanged()));
    }
    // Nested adapters: connect their updates into ours and arm
    // them in turn.
    for (const QMetaProperty &prop : declaredProperties(this)) {
        if (!prop.isReadable())
            continue;
        const QVariant value = prop.read(this);
        if (auto *child = qobject_cast<VbAdapterBase *>(value.value<QObject *>()))
            armChild(child);
    }
}

void VbAdapterBase::captureUnknown(const QJsonObject &doc)
{
    clearUnknown();
    const auto declared = declaredProperties(this);
    QList<QString> names;
    names.reserve(declared.size());
    for (const QMetaProperty &prop : declared)
        names.append(QString::fromLatin1(prop.name()));
    const QList<QByteArray> dynamic = dynamicPropertyNames();
    for (auto it = doc.constBegin(); it != doc.constEnd(); ++it) {
        if (!names.contains(it.key()) && !dynamic.contains(it.key().toUtf8()))
            storeUnknown(it.key(), it.value());
    }
}

void VbAdapterBase::applyToDeclared(const QJsonObject &doc)
{
    captureUnknown(doc);
    beginApply();
    for (const QMetaProperty &prop : declaredProperties(this)) {
        const QString name = QString::fromLatin1(prop.name());
        if (!doc.contains(name))
            continue;
        const QJsonValue value = doc.value(name);
        // Nested adapter property: recurse instead of assigning.
        if (prop.isReadable()) {
            if (auto *child = qobject_cast<VbAdapterBase *>(prop.read(this).value<QObject *>())) {
                child->beginApply();
                child->applyJson(value.isObject() ? value.toObject() : QJsonObject{});
                child->endApply();
                armChild(child);
                continue;
            }
        }
        if (!prop.isWritable())
            continue;
        QVariant converted = jsonToVariant(value);
        const QMetaType target = prop.metaType();
        if (target.id() != QMetaType::QVariant && converted.metaType() != target) {
            if (!converted.convert(target)) {
                qCWarning(lcVbFileView) << "adapter property" << name
                                        << "cannot take the file value; keeping current";
                continue;
            }
        }
        prop.write(this, converted);
    }
    // Dynamic properties accept file values too (set from JS).
    for (const QByteArray &nameBytes : dynamicPropertyNames()) {
        const QString name = QString::fromUtf8(nameBytes);
        if (doc.contains(name))
            setProperty(nameBytes.constData(), jsonToVariant(doc.value(name)));
    }
    endApply();
}

QJsonObject VbAdapterBase::collectFromDeclared() const
{
    QJsonObject out = unknownKeys();
    // Keys are emitted in sorted order (the QS byte shape); the
    // unknown-key merge above only fills gaps declared values win.
    QStringList keys;
    const auto declared = declaredProperties(this);
    for (const QMetaProperty &prop : declared) {
        if (prop.isReadable())
            keys.append(QString::fromLatin1(prop.name()));
    }
    const QList<QByteArray> dynamic = dynamicPropertyNames();
    for (const QByteArray &name : dynamic) {
        const QString key = QString::fromUtf8(name);
        if (!keys.contains(key))
            keys.append(key);
    }
    keys.sort();
    for (const QString &key : keys) {
        const QMetaProperty prop = metaObject()->property(
            metaObject()->indexOfProperty(qPrintable(key)));
        QVariant value;
        if (prop.isValid() && prop.isReadable()) {
            value = prop.read(this);
        } else {
            value = property(qPrintable(key));
        }
        if (auto *child = qobject_cast<VbAdapterBase *>(value.value<QObject *>())) {
            out.insert(key, child->collectJson());
        } else {
            out.insert(key, variantToJson(value));
        }
    }
    return out;
}

// --- VbJsonAdapter / VbJsonObject ----------------------------------------

VbJsonAdapter::VbJsonAdapter(QObject *parent)
    : VbAdapterBase(parent)
{
}

void VbJsonAdapter::classBegin()
{
}

void VbJsonAdapter::componentComplete()
{
    armNotifications();
}

void VbJsonAdapter::applyJson(const QJsonObject &doc)
{
    applyToDeclared(doc);
}

QJsonObject VbJsonAdapter::collectJson() const
{
    return collectFromDeclared();
}

VbJsonObject::VbJsonObject(QObject *parent)
    : VbAdapterBase(parent)
{
}

void VbJsonObject::classBegin()
{
}

void VbJsonObject::componentComplete()
{
    armNotifications();
}

void VbJsonObject::applyJson(const QJsonObject &doc)
{
    applyToDeclared(doc);
}

QJsonObject VbJsonObject::collectJson() const
{
    return collectFromDeclared();
}

// --- VbFileView -----------------------------------------------------------

VbFileView::VbFileView(QObject *parent)
    : QObject(parent)
{
    connect(&_loadWatcher, &QFutureWatcher<VbFileLoadResult>::finished, this, [this] {
        applyLoadResult(_loadWatcher.result());
    });
    connect(&_watcher, &QFileSystemWatcher::directoryChanged, this,
            [this](const QString &) { checkWatchedChange(); });
    connect(&_watcher, &QFileSystemWatcher::fileChanged, this,
            [this](const QString &) { checkWatchedChange(); });
}

VbFileView::~VbFileView() = default;

void VbFileView::noteLoadedFlag(bool value)
{
    if (_loadedFlag == value)
        return;
    _loadedFlag = value;
    Q_EMIT loadedChanged();
    Q_EMIT loadedOrAsyncChanged();
}

QString VbFileView::normalizedPath(const QString &path) const
{
    return vb::host::normalizedPath(path);
}

void VbFileView::setPath(const QString &path)
{
    const QString clean = normalizedPath(path);
    if (_path == clean)
        return;
    _path = clean;
    _generation++;
    _loadAttempted = false;
    _loadPending = false;
    _lastLoadOk = false;
    _text.clear();
    _data.clear();
    _lastHash.clear();
    _hasPendingWrite = false;
    noteLoadedFlag(false);
    Q_EMIT textChanged();
    Q_EMIT pathChanged();
    updateWatches();
    if (_preload && !_path.isEmpty())
        startLoad();
}

void VbFileView::setPreload(bool preload)
{
    if (_preload == preload)
        return;
    _preload = preload;
    Q_EMIT preloadChanged();
    if (preload && !_path.isEmpty() && !_loadAttempted)
        startLoad();
}

void VbFileView::setBlockLoading(bool block)
{
    if (_blockLoading == block)
        return;
    _blockLoading = block;
    Q_EMIT blockLoadingChanged();
}

void VbFileView::setBlockWrites(bool block)
{
    if (_blockWrites == block)
        return;
    _blockWrites = block;
    Q_EMIT blockWritesChanged();
    if (!block && _hasPendingWrite) {
        const QByteArray pending = _pendingWrite;
        _hasPendingWrite = false;
        _pendingWrite.clear();
        writeBytes(pending);
    }
}

void VbFileView::setAtomicWrites(bool atomic)
{
    if (_atomicWrites == atomic)
        return;
    _atomicWrites = atomic;
    Q_EMIT atomicWritesChanged();
}

void VbFileView::setWatchChanges(bool watch)
{
    if (_watchChanges == watch)
        return;
    _watchChanges = watch;
    Q_EMIT watchChangesChanged();
    updateWatches();
}

void VbFileView::setPrintErrors(bool print)
{
    if (_printErrors == print)
        return;
    _printErrors = print;
    Q_EMIT printErrorsChanged();
}

void VbFileView::setAdapter(VbAdapterBase *adapter)
{
    if (_adapter == adapter)
        return;
    if (_adapter != nullptr)
        disconnect(_adapter, &VbAdapterBase::updated, this, &VbFileView::forwardAdapterUpdated);
    _adapter = adapter;
    _adapterAnnounce = false;
    Q_EMIT adapterChanged();
    armAdapter();
}

void VbFileView::armAdapter()
{
    if (_adapter == nullptr)
        return;
    if (_adapter->parent() == nullptr)
        _adapter->setParent(this);
    _adapter->armNotifications();
    connect(_adapter, &VbAdapterBase::updated, this, &VbFileView::forwardAdapterUpdated,
            Qt::UniqueConnection);
}

void VbFileView::forwardAdapterUpdated()
{
    if (_adapterAnnounce && _adapter != nullptr && !_adapter->applying())
        Q_EMIT adapterUpdated();
}

void VbFileView::updateWatches()
{
    if (!_watcher.files().isEmpty())
        _watcher.removePaths(_watcher.files());
    if (!_watcher.directories().isEmpty())
        _watcher.removePaths(_watcher.directories());
    if (!_watchChanges || _path.isEmpty())
        return;
    const QFileInfo info(_path);
    const QString dir = info.absolutePath();
    if (QFileInfo(dir).isDir())
        _watcher.addPath(dir);
    // A symlinked component in the parent chain (e.g. the theme
    // symlink swapped by the daemon on every theme commit) escapes
    // the directory watch above: inotify follows the link to the old
    // target inode and a swap in the real parent directory never
    // fires. Watch each symlink ancestor's real parent too, so the
    // swap lands as a directory change and checkWatchedChange
    // re-reads through the new link (then re-watches the new target).
    QString ancestor = dir;
    while (!ancestor.isEmpty()) {
        const QFileInfo ancestorInfo(ancestor);
        if (ancestorInfo.isSymLink())
            _watcher.addPath(ancestorInfo.absolutePath());
        const QString parent = ancestorInfo.absolutePath();
        if (parent == ancestor || parent.isEmpty())
            break;
        ancestor = parent;
    }
    if (info.exists())
        _watcher.addPath(_path);
}

void VbFileView::checkWatchedChange()
{
    // Parent-dir watch survives atomic rename by construction.
    // Reading the body here is deliberate: config files are small,
    // and the hash compare is the echo suppression (our own writes
    // recorded their hash before renaming, so they compare equal).
    VbFileLoadResult current = readJob(_path);
    QByteArray hash;
    if (current.error == int(Success))
        hash = hashOf(current.bytes);
    else
        hash = QByteArrayLiteral("<missing>");
    if (hash == _lastHash)
        return;
    _lastHash = hash;
    updateWatches();
    Q_EMIT fileChanged();
}

void VbFileView::startLoad()
{
    if (_path.isEmpty())
        return;
    _loadAttempted = true;
    _loadPending = true;
    noteLoadedFlag(true);
    if (_blockLoading) {
        loadNow();
        return;
    }
    _generation++;
    _loadFuture = QtConcurrent::run(&readJob, _path);
    _loadWatcher.setFuture(_loadFuture);
}

void VbFileView::loadNow()
{
    applyLoadResult(readJob(_path));
}

void VbFileView::reload()
{
    if (_path.isEmpty())
        return;
    _loadAttempted = true;
    noteLoadedFlag(true);
    if (_blockLoading) {
        loadNow();
        return;
    }
    startLoad();
}

void VbFileView::applyLoadResult(const VbFileLoadResult &result)
{
    _loadPending = false;
    _lastLoadOk = result.error == int(Success);
    if (result.error != int(Success)) {
        _data.clear();
        _text.clear();
        Q_EMIT textChanged();
        if (_printErrors)
            qCWarning(lcVbFileView) << "load failed for" << _path << "error" << result.error;
        Q_EMIT loadFailed(result.error);
        return;
    }
    _data = result.bytes;
    _text = QString::fromUtf8(result.bytes);
    _lastHash = hashOf(result.bytes);
    updateWatches();
    Q_EMIT textChanged();

    if (_adapter != nullptr) {
        const QJsonDocument doc = QJsonDocument::fromJson(result.bytes);
        if (!doc.isObject()) {
            if (_printErrors)
                qCWarning(lcVbFileView) << "adapter file is not a JSON object:" << _path;
            Q_EMIT loadFailed(int(Unknown));
            return;
        }
        _adapter->beginApply();
        _adapter->applyJson(doc.object());
        _adapter->endApply();
        _adapterAnnounce = true;
    }
    Q_EMIT loaded();
}

QString VbFileView::text()
{
    if (!_loadAttempted && !_path.isEmpty()) {
        _loadAttempted = true;
        if (_blockLoading) {
            noteLoadedFlag(true);
            loadNow();
        } else {
            startLoad();
        }
    } else if (_blockLoading && _loadFuture.isRunning()) {
        waitForJob();
    }
    return _text;
}

QByteArray VbFileView::data()
{
    (void)text();
    return _data;
}

bool VbFileView::waitForJob()
{
    // Wait for the engine's applyLoadResult for the current job, not merely
    // for the future to stop running: a fast (or still queued) pool job can
    // finish before the watcher's queued finished event is delivered, and
    // checking isRunning() then returned the stale failure flag instead of
    // waiting for the result.
    while (_loadPending) {
        // Nested loop until the watcher delivers; the job itself is
        // pure file IO on a pool thread, so no GUI dependency exists.
        QEventLoop loop;
        const QMetaObject::Connection done =
            connect(&_loadWatcher, &QFutureWatcher<VbFileLoadResult>::finished, &loop,
                    &QEventLoop::quit);
        // Re-check after connecting: applyLoadResult may have run while this
        // function was between the loop test and the connection.
        if (_loadPending)
            loop.exec();
        disconnect(done);
    }
    return _lastLoadOk;
}

void VbFileView::setText(const QString &text)
{
    setData(text.toUtf8());
}

void VbFileView::setData(const QByteArray &bytes)
{
    if (_blockWrites) {
        _pendingWrite = bytes;
        _hasPendingWrite = true;
        return;
    }
    writeBytes(bytes);
}

void VbFileView::writeAdapter()
{
    if (_adapter == nullptr) {
        Q_EMIT saveFailed(int(Unknown));
        return;
    }
    QByteArray bytes = QJsonDocument(_adapter->collectJson()).toJson(QJsonDocument::Indented);
    if (!bytes.endsWith('\n'))
        bytes += '\n';
    setData(bytes);
}

bool VbFileView::writeBytes(const QByteArray &bytes)
{
    if (_path.isEmpty()) {
        Q_EMIT saveFailed(int(Unknown));
        return false;
    }
    // Record the hash before the rename lands so the watcher
    // echo compares equal (own-write suppression by content).
    const QByteArray newHash = hashOf(bytes);
    const QString dir = QFileInfo(_path).absolutePath();
    bool ok = false;
    int error = int(Unknown);

    if (_atomicWrites) {
        static int counter = 0;
        const QString temp =
            dir + QLatin1Char('/') + QLatin1Char('.') + QFileInfo(_path).fileName()
            + QStringLiteral(".tmp-") + QString::number(qint64(::getpid())) + QLatin1Char('-')
            + QString::number(++counter);
        QFile file(temp);
        if (file.open(QIODevice::WriteOnly | QIODevice::Truncate)) {
            const qint64 written = file.write(bytes);
            file.flush();
            if (written == bytes.size()) {
#ifdef Q_OS_UNIX
                ::fsync(file.handle());
#endif
                file.close();
                // QFile::rename refuses an existing destination; the
                // atomic-write contract is temp + rename over it.
                if (::rename(temp.toUtf8().constData(), _path.toUtf8().constData()) == 0) {
                    ok = true;
                } else {
                    error = QFileInfo(_path).isWritable() ? int(Unknown) : int(PermissionDenied);
                    QFile::remove(temp);
                }
            } else {
                file.close();
                QFile::remove(temp);
            }
        } else {
            error = QDir(dir).exists() ? int(PermissionDenied) : int(Unknown);
        }
    } else {
        QFile file(_path);
        if (file.open(QIODevice::WriteOnly | QIODevice::Truncate)) {
            ok = file.write(bytes) == bytes.size();
            file.flush();
            file.close();
            if (!ok)
                error = int(Unknown);
        } else {
            error = QFileInfo(_path).exists() && !QFileInfo(_path).isWritable()
                ? int(PermissionDenied)
                : int(Unknown);
        }
    }

    if (!ok) {
        if (_printErrors)
            qCWarning(lcVbFileView) << "save failed for" << _path << "error" << error;
        Q_EMIT saveFailed(error);
        return false;
    }
    _data = bytes;
    _text = QString::fromUtf8(bytes);
    _lastHash = newHash;
    updateWatches();
    Q_EMIT textChanged();
    Q_EMIT saved();
    return true;
}

} // namespace vb::host
