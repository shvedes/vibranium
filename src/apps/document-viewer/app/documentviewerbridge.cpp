#include "documentviewerbridge.h"

#include <QClipboard>
#include <QCoreApplication>
#include <QDir>
#include <QGuiApplication>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QJsonObject>
#include <QMetaObject>
#include <QMutexLocker>
#include <QSaveFile>
#include <QTimer>

#include <iterator>
#include <unistd.h>

namespace vb::documentviewer {

// ---------------------------------------------------------------------------
// DocumentViewerImageCache

void DocumentViewerImageCache::put(const QString &key, const QImage &image, const QVariantMap &overlays)
{
    if (image.isNull())
        return;
    QMutexLocker locker(&mutex_);
    auto it = entries_.find(key);
    if (it != entries_.end()) {
        bytes_ -= qint64(it->data.image.sizeInBytes());
        it->data.image = image;
        it->data.overlays = overlays;
        bytes_ += qint64(image.sizeInBytes());
        order_.splice(order_.end(), order_, it->node);
    } else {
        order_.push_back(key);
        Entry entry;
        entry.data.image = image;
        entry.data.overlays = overlays;
        entry.node = std::prev(order_.end());
        bytes_ += qint64(image.sizeInBytes());
        entries_.insert(key, entry);
    }
    trimLocked();
}

void DocumentViewerImageCache::trimLocked()
{
    while (bytes_ > kMaxBytes && order_.size() > 1) {
        const QString oldest = order_.front();
        order_.pop_front();
        auto it = entries_.find(oldest);
        if (it == entries_.end())
            continue;
        bytes_ -= qint64(it->data.image.sizeInBytes());
        entries_.erase(it);
    }
}

bool DocumentViewerImageCache::get(const QString &key, QImage *image, QVariantMap *overlays) const
{
    QMutexLocker locker(&mutex_);
    auto it = entries_.constFind(key);
    if (it == entries_.constEnd())
        return false;
    if (image)
        *image = it->data.image;
    if (overlays)
        *overlays = it->data.overlays;
    // Refresh recency so trimming evicts the least recently used image.
    order_.splice(order_.end(), order_, it->node);
    return true;
}

bool DocumentViewerImageCache::contains(const QString &key) const
{
    QMutexLocker locker(&mutex_);
    return entries_.contains(key);
}

void DocumentViewerImageCache::clear()
{
    QMutexLocker locker(&mutex_);
    entries_.clear();
    order_.clear();
    bytes_ = 0;
}

qint64 DocumentViewerImageCache::bytes() const
{
    QMutexLocker locker(&mutex_);
    return bytes_;
}

// ---------------------------------------------------------------------------
// DocumentViewerImageProvider

DocumentViewerImageProvider::DocumentViewerImageProvider(const DocumentViewerImageCachePtr &cache)
    : QQuickImageProvider(QQuickImageProvider::Image)
    , cache_(cache)
{
}

QImage DocumentViewerImageProvider::requestImage(const QString &id, QSize *size, const QSize &requestedSize)
{
    QImage image;
    if (cache_ && cache_->get(id, &image, nullptr) && !image.isNull()) {
        if (requestedSize.isValid() && requestedSize.width() > 0 && requestedSize.height() > 0
            && (requestedSize.width() < image.width()
                || requestedSize.height() < image.height())) {
            image = image.scaled(requestedSize, Qt::KeepAspectRatio, Qt::SmoothTransformation);
        }
        if (size)
            *size = image.size();
        return image;
    }
    QImage placeholder(1, 1, QImage::Format_ARGB32_Premultiplied);
    placeholder.fill(Qt::transparent);
    if (size)
        *size = placeholder.size();
    return placeholder;
}

// ---------------------------------------------------------------------------
// DocumentViewerWorker

DocumentViewerWorker::DocumentViewerWorker(QObject *parent)
    : QObject(parent)
{
}

DocumentViewerWorker::~DocumentViewerWorker()
{
    closeDocument();
}

void DocumentViewerWorker::closeDocument()
{
    doc_.close();
    password_.clear();
}

QVariantMap DocumentViewerWorker::result(bool ok, const QString &error) const
{
    QVariantMap m;
    m.insert(QStringLiteral("ok"), ok);
    if (!error.isEmpty())
        m.insert(QStringLiteral("error"), error);
    return m;
}

QVariantMap DocumentViewerWorker::annotationResult(bool ok, const QString &error, int page) const
{
    QVariantMap m = result(ok, error);
    if (ok)
        m.insert(QStringLiteral("index"), doc_.annotationCount(page) - 1);
    return m;
}

QVariantMap DocumentViewerWorker::openDocument(const QString &path, const QString &password)
{
    bool needsPassword = false;
    QString error;
    const bool ok = doc_.openFile(path, password, &needsPassword, &error);
    QVariantMap m = result(ok, error);
    m.insert(QStringLiteral("needsPassword"), needsPassword);
    if (ok) {
        password_ = password;
        QVariantMap info = documentInfo();
        info.remove(QStringLiteral("ok"));
        m.insert(QStringLiteral("info"), info);
    }
    return m;
}

QVariantMap DocumentViewerWorker::createBlankDocument()
{
    QString error;
    const bool ok = doc_.createBlankDocument(&error);
    QVariantMap m = result(ok, error);
    if (ok) {
        password_.clear();
        QVariantMap info = documentInfo();
        info.remove(QStringLiteral("ok"));
        m.insert(QStringLiteral("info"), info);
    }
    return m;
}

QVariantMap DocumentViewerWorker::documentInfo()
{
    QVariantMap m;
    if (!doc_.isOpen()) {
        m.insert(QStringLiteral("ok"), false);
        m.insert(QStringLiteral("error"), QStringLiteral("No document open"));
        return m;
    }
    m.insert(QStringLiteral("ok"), true);
    m.insert(QStringLiteral("path"), doc_.filePath());
    m.insert(QStringLiteral("pageCount"), doc_.pageCount());
    QVariantList sizes;
    const QVector<DocumentViewerPageSize> pageSizes = doc_.pageSizes();
    sizes.reserve(pageSizes.size());
    for (const DocumentViewerPageSize &s : pageSizes) {
        QVariantMap sm;
        sm.insert(QStringLiteral("width"), s.width);
        sm.insert(QStringLiteral("height"), s.height);
        sizes.append(sm);
    }
    m.insert(QStringLiteral("sizes"), sizes);
    m.insert(QStringLiteral("metadata"), doc_.metadata());
    QString outlineError;
    m.insert(QStringLiteral("outline"), doc_.outline(&outlineError));
    return m;
}

QVariantMap DocumentViewerWorker::selectText(int page, double ax, double ay, double bx, double by)
{
    if (!doc_.isOpen())
        return result(false, QStringLiteral("No document open"));
    QString error;
    QVariantMap m = doc_.selectText(page, ax, ay, bx, by, &error);
    if (!error.isEmpty()) {
        QVariantMap e = result(false, error);
        return e;
    }
    m.insert(QStringLiteral("ok"), true);
    return m;
}

QVariantMap DocumentViewerWorker::selectWord(int page, double x, double y)
{
    if (!doc_.isOpen())
        return result(false, QStringLiteral("No document open"));
    QString error;
    QVariantMap m = doc_.selectWord(page, x, y, &error);
    if (!error.isEmpty())
        return result(false, error);
    m.insert(QStringLiteral("ok"), true);
    return m;
}

void DocumentViewerWorker::selectJob(const QString &requestId, int page, double ax, double ay, double bx,
                          double by, bool word)
{
    const QVariantMap m = word ? selectWord(page, ax, ay) : selectText(page, ax, ay, bx, by);
    emit selectionDone(requestId, m);
}

QByteArray DocumentViewerWorker::snapshotState()
{
    QString error;
    return doc_.snapshot(&error);
}

QVariantMap DocumentViewerWorker::restoreState(const QByteArray &bytes)
{
    QString error;
    const bool ok = doc_.restoreSnapshot(bytes, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::saveDocument(const QString &path)
{
    QString error;
    const bool ok = doc_.saveTo(path, &error);
    QVariantMap m = result(ok, error);
    if (ok) {
        m.insert(QStringLiteral("path"), path);
        m.insert(QStringLiteral("pageCount"), doc_.pageCount());
    }
    return m;
}

QVariantMap DocumentViewerWorker::addMarkup(int page, const QString &type, const QVariantList &quads,
                                 const QColor &color, double opacity)
{
    QString error;
    const bool ok = doc_.addMarkup(page, type, quads, color, opacity, &error);
    QVariantMap m = annotationResult(ok, error, page);
    if (ok && doc_.lastMutationSkipped())
        m.insert(QStringLiteral("unchanged"), true);
    return m;
}

QVariantMap DocumentViewerWorker::addInk(int page, const QVariantList &strokes, const QColor &color,
                              double width, double opacity)
{
    QString error;
    const bool ok = doc_.addInk(page, strokes, color, width, opacity, &error);
    return annotationResult(ok, error, page);
}

QVariantMap DocumentViewerWorker::addSignatureInk(int page, const QVariantList &strokes,
                                       const QColor &color, double width, double opacity)
{
    QString error;
    const bool ok = doc_.addInk(page, strokes, color, width, opacity, &error, true);
    return annotationResult(ok, error, page);
}

QVariantMap DocumentViewerWorker::addFreeText(int page, double x, double y, double w, double h,
                                   const QString &text, double fontSize, const QColor &color)
{
    QString error;
    const bool ok = doc_.addFreeText(page, x, y, w, h, text, fontSize, color, &error);
    return annotationResult(ok, error, page);
}

QVariantMap DocumentViewerWorker::addNote(int page, double x, double y, const QString &text,
                               const QColor &color)
{
    QString error;
    const bool ok = doc_.addNote(page, x, y, text, color, &error);
    return annotationResult(ok, error, page);
}

QVariantMap DocumentViewerWorker::addNoteWithAuthor(int page, double x, double y, const QString &text,
                                         const QColor &color, const QString &author)
{
    QString error;
    const bool ok = doc_.addNote(page, x, y, text, color, author, &error);
    return annotationResult(ok, error, page);
}

QVariantMap DocumentViewerWorker::addShape(int page, const QString &shape, double x0, double y0,
                                double x1, double y1, const QColor &stroke,
                                double lineWidth, double opacity, bool fill)
{
    QString error;
    const bool ok = doc_.addShape(page, shape, x0, y0, x1, y1, stroke, 0.0, lineWidth,
                                  opacity, fill, &error);
    return annotationResult(ok, error, page);
}

QVariantMap DocumentViewerWorker::addTypedSignature(int page, double x, double y, double w, double h,
                                         const QString &text, const QString &fontStyle,
                                         const QColor &color)
{
    QString error;
    const bool ok = doc_.addTypedSignature(page, x, y, w, h, text, fontStyle, color, &error);
    return annotationResult(ok, error, page);
}

QVariantMap DocumentViewerWorker::validateSigningKey(const QString &certPath, const QString &keyPath,
                                          const QString &password)
{
    QString subject;
    QString error;
    const bool ok = doc_.validateSigningKey(certPath, keyPath, password, &subject, &error);
    QVariantMap m = result(ok, error);
    if (ok)
        m.insert(QStringLiteral("subject"), subject);
    return m;
}

QVariantMap DocumentViewerWorker::addDigitalSignature(int page, double x, double y, double w, double h,
                                           const QString &certPath, const QString &keyPath,
                                           const QString &password, const QString &reason,
                                           const QString &location)
{
    QString error;
    const bool ok = doc_.addDigitalSignature(page, x, y, w, h, certPath, keyPath,
                                             password, reason, location, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::documentSignatures()
{
    QString error;
    QVariantList list = doc_.signatures(&error);
    QVariantMap m = result(error.isEmpty(), error);
    m.insert(QStringLiteral("signatures"), list);
    return m;
}

QVariantMap DocumentViewerWorker::addImageStamp(int page, double x, double y, double w, double h,
                                     const QString &imagePath)
{
    QString error;
    const bool ok = doc_.addImageStamp(page, x, y, w, h, imagePath, &error);
    return annotationResult(ok, error, page);
}

QVariantMap DocumentViewerWorker::addRedaction(int page, double x0, double y0, double x1, double y1)
{
    QString error;
    const bool ok = doc_.addRedaction(page, x0, y0, x1, y1, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::applyRedactions(int page)
{
    QString error;
    const bool ok = doc_.applyRedactions(page, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::discardRedactions()
{
    QString error;
    const bool ok = doc_.discardRedactions(&error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::ocrPage(int page, const QString &language)
{
    QString error;
    const bool ok = doc_.ocrPage(page, language, &error);
    QVariantMap m = result(ok, error);
    if (ok)
        m.insert(QStringLiteral("page"), page);
    return m;
}

QVariantMap DocumentViewerWorker::moveAnnotation(int page, int index, double dx, double dy)
{
    QString error;
    const bool ok = doc_.moveAnnotation(page, index, dx, dy, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::moveAnnotationToPage(int page, int index, int toPage, double x, double y)
{
    QString error;
    const bool ok = doc_.moveAnnotationToPage(page, index, toPage, x, y, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::deleteAnnotation(int page, int index)
{
    QString error;
    const bool ok = doc_.deleteAnnotation(page, index, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::setAnnotationContents(int page, int index, const QString &text)
{
    QString error;
    const bool ok = doc_.setAnnotationContents(page, index, text, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::setAnnotationDetails(int page, int index, const QString &text,
                                            const QString &author)
{
    QString error;
    const bool ok = doc_.setAnnotationDetails(page, index, text, author, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::setAnnotationColor(int page, int index, const QColor &color)
{
    QString error;
    const bool ok = doc_.setAnnotationColor(page, index, color, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::resizeAnnotation(int page, int index, double x0, double y0,
                                        double x1, double y1, bool proportional)
{
    QString error;
    const bool ok = doc_.resizeAnnotation(page, index, x0, y0, x1, y1, proportional, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::setImageStampMode(int page, int index, bool stretch)
{
    QString error;
    const bool ok = doc_.setImageStampMode(page, index, stretch, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::setImageShadow(int page, int index, bool shadow)
{
    QString error;
    const bool ok = doc_.setImageShadow(page, index, shadow, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::setMetadata(const QVariantMap &fields)
{
    QString error;
    const bool ok = doc_.setMetadata(fields, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::rotatePage(int page, int delta)
{
    QString error;
    const bool ok = doc_.rotatePage(page, delta, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::insertBlankPage(int at)
{
    QString error;
    const bool ok = doc_.insertBlankPage(at, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::deletePage(int page)
{
    QString error;
    const bool ok = doc_.deletePage(page, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::movePage(int page, int to)
{
    QString error;
    const bool ok = doc_.movePage(page, to, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::setWidgetValue(int page, int index, const QString &value)
{
    QString error;
    const bool ok = doc_.setWidgetValue(page, index, value, &error);
    return result(ok, error);
}

QVariantMap DocumentViewerWorker::exportPageImage(int page, const QString &path, double zoom, int rotation,
                                       bool invert, const QString &format)
{
    QString error;
    const bool ok = doc_.exportPageImage(page, path, zoom, rotation, invert, format, &error);
    return result(ok, error);
}

void DocumentViewerWorker::renderJob(const QString &key, int page, int width, int rotation, bool invert)
{
    if (!doc_.isOpen()) {
        emit renderDone(key, QImage(), QVariantMap(), QStringLiteral("No document open"));
        return;
    }
    QVariantMap overlays;
    QString error;
    const QImage image = doc_.renderPage(page, width, rotation, invert, &overlays, &error);
    emit renderDone(key, image, overlays, error);
}

void DocumentViewerWorker::setSearchEpoch(int epoch)
{
    searchEpoch_.storeRelaxed(epoch);
}

void DocumentViewerWorker::searchJob(const QString &requestId, const QString &query, int epoch)
{
    if (!doc_.isOpen()) {
        emit searchDone(requestId, QVariantList(), 0, false, QStringLiteral("No document open"));
        return;
    }
    int count = 0;
    bool truncated = false;
    QString error;
    doc_.search(query, &count, &truncated, [this, epoch] {
        return searchEpoch_.loadRelaxed() != epoch;
    }, &error, [this, requestId](const QVariantList &batch, int total) {
        emit searchBatch(requestId, batch, total, false);
    });
    emit searchDone(requestId, QVariantList(), count, truncated, error);
}

void DocumentViewerWorker::ocrJob(const QString &requestId, int page, const QString &language)
{
    const QVariantMap m = ocrPage(page, language);
    emit ocrDone(requestId, page, m.value(QStringLiteral("ok")).toBool(),
                 m.value(QStringLiteral("error")).toString());
}

// ---------------------------------------------------------------------------
// DocumentViewerBridge

DocumentViewerBridge::DocumentViewerBridge(QObject *parent)
    : QObject(parent)
    , cache_(DocumentViewerImageCachePtr::create())
{
    worker_ = new DocumentViewerWorker();
    worker_->moveToThread(&thread_);
    connect(worker_, &DocumentViewerWorker::renderDone, this, &DocumentViewerBridge::handleRenderDone,
            Qt::QueuedConnection);
    connect(worker_, &DocumentViewerWorker::searchDone, this, &DocumentViewerBridge::handleSearchDone,
            Qt::QueuedConnection);
    connect(worker_, &DocumentViewerWorker::searchBatch, this, &DocumentViewerBridge::handleSearchBatch,
            Qt::QueuedConnection);
    connect(worker_, &DocumentViewerWorker::selectionDone, this, &DocumentViewerBridge::handleSelectionDone,
            Qt::QueuedConnection);
    connect(worker_, &DocumentViewerWorker::ocrDone, this, &DocumentViewerBridge::handleOcrDone,
            Qt::QueuedConnection);
    thread_.start();
    if (QCoreApplication::instance()) {
        connect(QCoreApplication::instance(), &QCoreApplication::aboutToQuit, this,
                &DocumentViewerBridge::stopWorker, Qt::DirectConnection);
    }
}

DocumentViewerBridge::~DocumentViewerBridge()
{
    stopWorker();
}

void DocumentViewerBridge::setPaths(const QString &statePath, const QString &sessionPath)
{
    _statePath = statePath;
    _sessionPath = sessionPath;
}

void DocumentViewerBridge::quitNow()
{
    _quitRequested = true;
    QCoreApplication::quit();
    QTimer::singleShot(200, qApp, []() { QCoreApplication::quit(); });
    QTimer::singleShot(1500, qApp, []() { ::_exit(0); });
}

void DocumentViewerBridge::stopWorker()
{
    if (workerStopped_)
        return;
    workerStopped_ = true;
    highQueue_.clear();
    lowQueue_.clear();
    renderBusy_ = false;
    inFlightKey_.clear();
    activeSearchId_.clear();
    activeSelectionId_.clear();
    activeOcrId_.clear();
    if (worker_ != nullptr) {
        DocumentViewerWorker *w = worker_;
        if (thread_.isRunning()) {
            w->setSearchEpoch(-1);
            QMetaObject::invokeMethod(w, [w]() { w->closeDocument(); },
                                      Qt::BlockingQueuedConnection);
            thread_.quit();
            thread_.wait();
            delete w;
        } else {
            delete w;
        }
        worker_ = nullptr;
    }
}

QVariantMap DocumentViewerBridge::runSync(const std::function<QVariantMap(DocumentViewerWorker *)> &fn)
{
    if (worker_ == nullptr || workerStopped_) {
        QVariantMap m;
        m.insert(QStringLiteral("ok"), false);
        m.insert(QStringLiteral("error"), QStringLiteral("Document engine unavailable"));
        return m;
    }
    if (QThread::currentThread() == worker_->thread())
        return fn(worker_);
    QVariantMap result;
    QMetaObject::invokeMethod(
        worker_, [&]() { result = fn(worker_); }, Qt::BlockingQueuedConnection);
    return result;
}

QByteArray DocumentViewerBridge::workerSnapshot()
{
    if (worker_ == nullptr || workerStopped_)
        return QByteArray();
    if (QThread::currentThread() == worker_->thread())
        return worker_->snapshotState();
    QByteArray result;
    QMetaObject::invokeMethod(
        worker_, [&]() { result = worker_->snapshotState(); }, Qt::BlockingQueuedConnection);
    return result;
}

void DocumentViewerBridge::resetDocumentState(const QString &path)
{
    documentPath_ = path;
    hasDocument_ = true;
    revision_ = 1;
    cleanRevision_ = 1;
    dirty_ = false;
    liveResizeActive_ = false;
    liveResizeChanged_ = false;
    liveResizePage_ = -1;
    liveResizeBefore_.clear();
    liveMoveActive_ = false;
    liveMoveChanged_ = false;
    liveMovePage_ = -1;
    liveMoveBefore_.clear();
    undoStack_.clear();
    redoStack_.clear();
    undoBytes_ = 0;
    activeSearchId_.clear();
    activeSelectionId_.clear();
    activeOcrId_.clear();
    sessionSnapshotRevision_ = 0;
    sessionSnapshotTabId_ = 0;
    if (worker_ != nullptr)
        worker_->setSearchEpoch(-1);
    invalidateRenders();
}

void DocumentViewerBridge::pushUndo(const QByteArray &snapshot, quint64 revision, bool clearRedo)
{
    if (snapshot.isEmpty())
        return;
    if (snapshot.size() > 64 * 1024 * 1024)
        return;
    if (clearRedo)
        redoStack_.clear();
    undoStack_.append(HistoryEntry{snapshot, revision});
    undoBytes_ += snapshot.size();
    trimUndo();
}

void DocumentViewerBridge::trimUndo()
{
    while (undoStack_.size() > 32 || (undoBytes_ > 96LL * 1024 * 1024 && undoStack_.size() > 1)) {
        if (undoStack_.isEmpty())
            break;
        const HistoryEntry removed = undoStack_.takeFirst();
        undoBytes_ -= removed.bytes.size();
    }
}

void DocumentViewerBridge::invalidateRenders()
{
    ++renderGeneration_;
    cache_->clear();
    highQueue_.clear();
    lowQueue_.clear();
    pageEpochs_.clear();
    nextPageEpoch_ = 1;
}

void DocumentViewerBridge::invalidatePage(int page)
{
    pageEpochs_.insert(page, nextPageEpoch_++);
    auto filterQueue = [page](QQueue<RenderJob> &queue) {
        QQueue<RenderJob> filtered;
        for (const RenderJob &job : queue) {
            if (job.page != page)
                filtered.enqueue(job);
        }
        queue = filtered;
    };
    filterQueue(highQueue_);
    filterQueue(lowQueue_);
    emit pageContentChanged(page);
}

int DocumentViewerBridge::findTabIndex(int id) const
{
    for (int i = 0; i < tabs_.size(); ++i) {
        if (tabs_[i].id == id)
            return i;
    }
    return -1;
}

QVariantList DocumentViewerBridge::tabs() const
{
    QVariantList list;
    list.reserve(tabs_.size());
    for (const DocumentViewerTabRecord &t : tabs_) {
        QVariantMap m;
        m.insert(QStringLiteral("id"), t.id);
        m.insert(QStringLiteral("title"), t.path.isEmpty()
            ? QStringLiteral("Untitled") : QFileInfo(t.path).fileName());
        m.insert(QStringLiteral("path"), t.path);
        m.insert(QStringLiteral("dirty"), t.dirty);
        m.insert(QStringLiteral("active"), t.id == activeTabId_);
        list.append(m);
    }
    return list;
}

void DocumentViewerBridge::syncActiveTabMeta()
{
    const int idx = findTabIndex(activeTabId_);
    if (idx < 0)
        return;
    DocumentViewerTabRecord &t = tabs_[idx];
    t.path = documentPath_;
    t.dirty = dirty_;
    t.hasDocument = hasDocument_;
}

void DocumentViewerBridge::stashActiveTab()
{
    const int idx = findTabIndex(activeTabId_);
    if (idx < 0 || !hasDocument_)
        return;
    DocumentViewerTabRecord &t = tabs_[idx];
    t.path = documentPath_;
    t.dirty = dirty_;
    t.hasDocument = true;
    // A clean tab can be restored by reopening its file, which is much
    // faster than serialising the complete document on every tab switch.
    t.state = (!dirty_ && !documentPath_.isEmpty()) ? QByteArray() : workerSnapshot();
    t.revision = revision_;
    t.cleanRevision = cleanRevision_;
    t.undo = undoStack_;
    t.redo = redoStack_;
    t.undoBytes = undoBytes_;
}

QVariantMap DocumentViewerBridge::loadTabIndex(int index)
{
    if (index < 0 || index >= tabs_.size())
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Invalid tab")}};
    if (worker_ == nullptr || workerStopped_)
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Document engine unavailable")}};
    DocumentViewerTabRecord &rec = tabs_[index];
    if (worker_ != nullptr)
        worker_->setSearchEpoch(-1);
    activeSearchId_.clear();
    QVariantMap res;
    if (!rec.state.isEmpty()) {
        res = runSync([&](DocumentViewerWorker *w) { return w->restoreState(rec.state); });
        if (!res.value(QStringLiteral("ok")).toBool()) {
            // A damaged snapshot must not block tab switching: reopen the
            // backing file, or recreate the blank document.
            if (!rec.path.isEmpty())
                res = runSync([&](DocumentViewerWorker *w) { return w->openDocument(rec.path, rec.password); });
            else if (rec.hasDocument)
                res = runSync([](DocumentViewerWorker *w) { return w->createBlankDocument(); });
        }
    } else if (!rec.path.isEmpty()) {
        res = runSync([&](DocumentViewerWorker *w) { return w->openDocument(rec.path, rec.password); });
    } else if (rec.hasDocument) {
        res = runSync([](DocumentViewerWorker *w) { return w->createBlankDocument(); });
    } else {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Tab has no saved state")}};
    }
    if (!res.value(QStringLiteral("ok")).toBool())
        return res;
    documentPath_ = rec.path;
    hasDocument_ = true;
    revision_ = rec.revision;
    cleanRevision_ = rec.cleanRevision;
    dirty_ = revision_ != cleanRevision_;
    undoStack_ = rec.undo;
    redoStack_ = rec.redo;
    undoBytes_ = rec.undoBytes;
    activeTabId_ = rec.id;
    activeSelectionId_.clear();
    activeOcrId_.clear();
    invalidateRenders();
    emit documentPathChanged();
    emit documentChanged();
    emit dirtyChanged();
    emit historyChanged();
    emit tabsChanged();
    emit activeTabChanged();
    QVariantMap info = rec.info;
    if (info.isEmpty() || !info.contains(QStringLiteral("pageCount"))) {
        info = documentInfo();
        tabs_[index].info = info;
    } else if (!info.contains(QStringLiteral("ok"))) {
        info.insert(QStringLiteral("ok"), true);
    }
    return QVariantMap{{QStringLiteral("ok"), true},
                       {QStringLiteral("tabId"), rec.id},
                       {QStringLiteral("info"), info}};
}

QVariantMap DocumentViewerBridge::openTab(const QString &path, const QString &password)
{
    if (worker_ == nullptr || workerStopped_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Document engine unavailable")}};
    }
    const QFileInfo fi(path);
    QString norm = fi.canonicalFilePath();
    if (norm.isEmpty())
        norm = fi.absoluteFilePath();
    for (int i = 0; i < tabs_.size(); ++i) {
        if (tabs_[i].hasDocument && !tabs_[i].path.isEmpty()
            && tabs_[i].path == norm) {
            if (tabs_[i].id == activeTabId_) {
                return QVariantMap{{QStringLiteral("ok"), true},
                                   {QStringLiteral("tabId"), tabs_[i].id},
                                   {QStringLiteral("existing"), true},
                                   {QStringLiteral("info"), documentInfo()}};
            }
            stashActiveTab();
            QVariantMap res = loadTabIndex(i);
            if (res.value(QStringLiteral("ok")).toBool())
                res.insert(QStringLiteral("existing"), true);
            return res;
        }
    }
    if (worker_ != nullptr)
        worker_->setSearchEpoch(-1);
    activeSearchId_.clear();
    stashActiveTab();
    const QVariantMap res = runSync([&](DocumentViewerWorker *w) { return w->openDocument(path, password); });
    if (!res.value(QStringLiteral("ok")).toBool()) {
        if (res.value(QStringLiteral("needsPassword")).toBool())
            return res;
        QVariantMap m = res;
        if (!m.contains(QStringLiteral("error")))
            m.insert(QStringLiteral("error"), QStringLiteral("Could not open document"));
        return m;
    }
    resetDocumentState(path);
    DocumentViewerTabRecord rec;
    rec.id = nextTabId_++;
    rec.path = path;
    rec.password = password;
    rec.dirty = false;
    rec.hasDocument = true;
    rec.info = res.value(QStringLiteral("info")).toMap();
    if (!rec.info.isEmpty())
        rec.info.insert(QStringLiteral("ok"), true);
    tabs_.append(rec);
    activeTabId_ = rec.id;
    emit documentPathChanged();
    emit documentChanged();
    emit dirtyChanged();
    emit historyChanged();
    emit tabsChanged();
    emit activeTabChanged();
    QVariantMap out = res;
    out.insert(QStringLiteral("tabId"), rec.id);
    return out;
}

QVariantMap DocumentViewerBridge::openDocument(const QString &path, const QString &password)
{
    return openTab(path, password);
}

QVariantMap DocumentViewerBridge::newTab()
{
    if (worker_ == nullptr || workerStopped_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Document engine unavailable")}};
    }
    stashActiveTab();
    worker_->setSearchEpoch(-1);
    activeSearchId_.clear();
    const QVariantMap res = runSync([](DocumentViewerWorker *w) { return w->createBlankDocument(); });
    if (!res.value(QStringLiteral("ok")).toBool())
        return res;
    resetDocumentState(QString());
    DocumentViewerTabRecord rec;
    rec.id = nextTabId_++;
    rec.path = QString();
    rec.dirty = false;
    rec.hasDocument = true;
    rec.info = res.value(QStringLiteral("info")).toMap();
    if (!rec.info.isEmpty())
        rec.info.insert(QStringLiteral("ok"), true);
    tabs_.append(rec);
    activeTabId_ = rec.id;
    emit documentPathChanged();
    emit documentChanged();
    emit dirtyChanged();
    emit historyChanged();
    emit tabsChanged();
    emit activeTabChanged();
    QVariantMap out = res;
    out.insert(QStringLiteral("tabId"), rec.id);
    return out;
}

QVariantMap DocumentViewerBridge::newDocument()
{
    return newTab();
}

QVariantMap DocumentViewerBridge::activateTab(int id)
{
    const int idx = findTabIndex(id);
    if (idx < 0)
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Tab not found")}};
    if (id == activeTabId_)
        return QVariantMap{{QStringLiteral("ok"), true},
                           {QStringLiteral("tabId"), id},
                           {QStringLiteral("info"), documentInfo()}};
    stashActiveTab();
    return loadTabIndex(idx);
}

QVariantMap DocumentViewerBridge::closeTab(int id)
{
    const int idx = findTabIndex(id);
    if (idx < 0)
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Tab not found")}};
    const bool wasActive = id == activeTabId_;
    tabs_.removeAt(idx);
    if (!wasActive) {
        emit tabsChanged();
        return QVariantMap{{QStringLiteral("ok"), true},
                           {QStringLiteral("activeTabId"), activeTabId_}};
    }
    if (tabs_.isEmpty()) {
        if (worker_ != nullptr && !workerStopped_)
            runSync([](DocumentViewerWorker *w) {
                w->closeDocument();
                QVariantMap m;
                m.insert(QStringLiteral("ok"), true);
                return m;
            });
        documentPath_.clear();
        hasDocument_ = false;
        revision_ = 1;
        cleanRevision_ = 1;
        dirty_ = false;
        liveResizeActive_ = false;
        liveResizeChanged_ = false;
        liveResizePage_ = -1;
        liveResizeBefore_.clear();
        liveMoveActive_ = false;
        liveMoveChanged_ = false;
        liveMovePage_ = -1;
        liveMoveBefore_.clear();
        sessionSnapshotRevision_ = 0;
        sessionSnapshotTabId_ = 0;
        undoStack_.clear();
        redoStack_.clear();
        undoBytes_ = 0;
        activeSearchId_.clear();
        activeSelectionId_.clear();
        activeOcrId_.clear();
        if (worker_ != nullptr)
            worker_->setSearchEpoch(-1);
        activeTabId_ = 0;
        invalidateRenders();
        emit documentPathChanged();
        emit documentChanged();
        emit dirtyChanged();
        emit historyChanged();
        emit tabsChanged();
        emit activeTabChanged();
        return QVariantMap{{QStringLiteral("ok"), true},
                           {QStringLiteral("activeTabId"), 0}};
    }
    const int nextIndex = qMin(idx, int(tabs_.size()) - 1);
    QVariantMap res = loadTabIndex(nextIndex);
    if (res.value(QStringLiteral("ok")).toBool())
        res.insert(QStringLiteral("activeTabId"), activeTabId_);
    return res;
}

QVariantMap DocumentViewerBridge::discardTabChanges(int id)
{
    const int idx = findTabIndex(id);
    if (idx < 0)
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Tab not found")}};
    if (id == activeTabId_) {
        if (!hasDocument_)
            return QVariantMap{{QStringLiteral("ok"), false},
                               {QStringLiteral("error"), QStringLiteral("No saved state")}};
        const QString password = tabs_[idx].password;
        QVariantMap res;
        if (documentPath_.isEmpty())
            res = runSync([](DocumentViewerWorker *w) { return w->createBlankDocument(); });
        else
            res = runSync([&](DocumentViewerWorker *w) { return w->openDocument(documentPath_, password); });
        if (!res.value(QStringLiteral("ok")).toBool())
            return res;
        resetDocumentState(documentPath_);
        revision_ = 1;
        cleanRevision_ = 1;
        dirty_ = false;
        syncActiveTabMeta();
        emit dirtyChanged();
        emit historyChanged();
        emit tabsChanged();
        return QVariantMap{{QStringLiteral("ok"), true},
                           {QStringLiteral("active"), true}};
    }
    DocumentViewerTabRecord &rec = tabs_[idx];
    rec.state.clear();
    rec.undo.clear();
    rec.redo.clear();
    rec.undoBytes = 0;
    rec.dirty = false;
    rec.revision = 1;
    rec.cleanRevision = 1;
    emit tabsChanged();
    return QVariantMap{{QStringLiteral("ok"), true},
                       {QStringLiteral("active"), false}};
}

bool DocumentViewerBridge::fileExists(const QString &path) const
{
    return !path.isEmpty() && QFileInfo::exists(path);
}

void DocumentViewerBridge::copyText(const QString &text)
{
    if (text.isEmpty())
        return;
    if (QClipboard *clipboard = QGuiApplication::clipboard())
        clipboard->setText(text);
}

QVariantMap DocumentViewerBridge::documentInfo()
{
    QVariantMap info = runSync([](DocumentViewerWorker *w) { return w->documentInfo(); });
    if (info.value(QStringLiteral("ok")).toBool() && hasDocument_) {
        const int idx = findTabIndex(activeTabId_);
        if (idx >= 0)
            tabs_[idx].info = info;
    }
    return info;
}

QVariantMap DocumentViewerBridge::saveDocument(const QString &path)
{
    if (!hasDocument_ || worker_ == nullptr || workerStopped_) {
        QVariantMap m;
        m.insert(QStringLiteral("ok"), false);
        m.insert(QStringLiteral("error"), QStringLiteral("No document open"));
        return m;
    }
    const QVariantMap res = runSync([&](DocumentViewerWorker *w) { return w->saveDocument(path); });
    if (!res.value(QStringLiteral("ok")).toBool())
        return res;
    const bool changed = documentPath_ != path;
    documentPath_ = path;
    cleanRevision_ = revision_;
    dirty_ = false;
    syncActiveTabMeta();
    emit dirtyChanged();
    emit tabsChanged();
    if (changed)
        emit documentPathChanged();
    return res;
}

void DocumentViewerBridge::closeDocument()
{
    if (worker_ != nullptr && !workerStopped_)
        runSync([](DocumentViewerWorker *w) {
            w->closeDocument();
            QVariantMap m;
            m.insert(QStringLiteral("ok"), true);
            return m;
        });
    const bool had = hasDocument_;
    documentPath_.clear();
    hasDocument_ = false;
    revision_ = 1;
    cleanRevision_ = 1;
    dirty_ = false;
    liveResizeActive_ = false;
    liveResizeChanged_ = false;
    liveResizePage_ = -1;
    liveResizeBefore_.clear();
    liveMoveActive_ = false;
    liveMoveChanged_ = false;
    liveMovePage_ = -1;
    liveMoveBefore_.clear();
    sessionSnapshotRevision_ = 0;
    sessionSnapshotTabId_ = 0;
    undoStack_.clear();
    redoStack_.clear();
    undoBytes_ = 0;
    activeSearchId_.clear();
    activeSelectionId_.clear();
    activeOcrId_.clear();
    tabs_.clear();
    activeTabId_ = 0;
    if (worker_ != nullptr)
        worker_->setSearchEpoch(-1);
    invalidateRenders();
    if (had || !tabs_.isEmpty()) {
        emit documentPathChanged();
        emit documentChanged();
        emit dirtyChanged();
        emit historyChanged();
    }
    emit tabsChanged();
    emit activeTabChanged();
}

QString DocumentViewerBridge::makeKey(bool thumbnail, int page, int width, int rotation, bool invert) const
{
    return QStringLiteral("%1-%2-%3-%4-%5-%6-%7-%8")
        .arg(renderGeneration_)
        .arg(activeTabId_)
        .arg(thumbnail ? QLatin1Char('t') : QLatin1Char('p'))
        .arg(page)
        .arg(pageEpochs_.value(page, 0))
        .arg(width)
        .arg(rotation)
        .arg(invert ? 1 : 0);
}

bool DocumentViewerBridge::hasCachedImage(const QString &key) const
{
    if (key.isEmpty())
        return false;
    return cache_->contains(key);
}

QString DocumentViewerBridge::requestPage(int page, int pixelWidth, int rotation, bool invert)
{
    if (!hasDocument_ || worker_ == nullptr || workerStopped_)
        return QString();
    const int width = qBound(32, pixelWidth, 6000);
    const QString key = makeKey(false, page, width, rotation, invert);
    QImage cachedImage;
    QVariantMap cachedOverlays;
    if (cache_->get(key, &cachedImage, &cachedOverlays)) {
        QTimer::singleShot(0, this, [this, key, cachedOverlays]() {
            emit pageReady(key, cachedOverlays, QString());
        });
        return key;
    }
    RenderJob job;
    job.key = key;
    job.page = page;
    job.width = width;
    job.rotation = rotation;
    job.invert = invert;
    job.thumbnail = false;
    enqueueRender(job);
    return key;
}

QString DocumentViewerBridge::requestPageLive(int page, int pixelWidth, int rotation, bool invert)
{
    if (!hasDocument_ || worker_ == nullptr || workerStopped_)
        return QString();
    const int width = qBound(32, pixelWidth, 6000);
    const QString key = makeKey(false, page, width, rotation, invert)
        + QStringLiteral("-live%1").arg(++livePageEpoch_);
    RenderJob job;
    job.key = key;
    job.page = page;
    job.width = width;
    job.rotation = rotation;
    job.invert = invert;
    job.thumbnail = false;
    enqueueRender(job);
    return key;
}

QString DocumentViewerBridge::requestThumbnail(int page, int pixelWidth, bool invert)
{
    if (!hasDocument_ || worker_ == nullptr || workerStopped_)
        return QString();
    const int width = qBound(32, pixelWidth, 640);
    const QString key = makeKey(true, page, width, 0, invert);
    QImage cachedImage;
    QVariantMap cachedOverlays;
    if (cache_->get(key, &cachedImage, &cachedOverlays)) {
        QTimer::singleShot(0, this, [this, key, cachedOverlays]() {
            emit pageReady(key, cachedOverlays, QString());
        });
        return key;
    }
    RenderJob job;
    job.key = key;
    job.page = page;
    job.width = width;
    job.rotation = 0;
    job.invert = invert;
    job.thumbnail = true;
    enqueueRender(job);
    return key;
}

void DocumentViewerBridge::enqueueRender(const RenderJob &job)
{
    if (renderBusy_ && job.key == inFlightKey_)
        return;
    if (job.thumbnail) {
        for (const RenderJob &existing : lowQueue_) {
            if (existing.key == job.key)
                return;
        }
        QQueue<RenderJob> filtered;
        for (const RenderJob &existing : lowQueue_) {
            if (existing.page != job.page)
                filtered.enqueue(existing);
        }
        lowQueue_ = filtered;
        while (lowQueue_.size() >= 80)
            lowQueue_.dequeue();
        lowQueue_.enqueue(job);
    } else {
        for (const RenderJob &existing : highQueue_) {
            if (existing.key == job.key)
                return;
        }
        QQueue<RenderJob> filtered;
        for (const RenderJob &existing : highQueue_) {
            if (existing.page != job.page)
                filtered.enqueue(existing);
        }
        highQueue_ = filtered;
        if (highQueue_.size() >= 16)
            highQueue_.dequeue();
        highQueue_.enqueue(job);
    }
    pumpRenderQueue();
}

void DocumentViewerBridge::pumpRenderQueue()
{
    if (renderBusy_ || worker_ == nullptr || workerStopped_)
        return;
    RenderJob job;
    if (!highQueue_.isEmpty())
        job = highQueue_.dequeue();
    else if (!lowQueue_.isEmpty())
        job = lowQueue_.dequeue();
    else
        return;
    renderBusy_ = true;
    inFlightKey_ = job.key;
    DocumentViewerWorker *w = worker_;
    QMetaObject::invokeMethod(
        w, [w, job]() { w->renderJob(job.key, job.page, job.width, job.rotation, job.invert); },
        Qt::QueuedConnection);
}

void DocumentViewerBridge::handleRenderDone(const QString &key, const QImage &image,
                                 const QVariantMap &overlays, const QString &error)
{
    if (workerStopped_)
        return;
    if (key == inFlightKey_) {
        inFlightKey_.clear();
        renderBusy_ = false;
    }
    const int keyGeneration = key.section(QLatin1Char('-'), 0, 0).toInt();
    if (keyGeneration == renderGeneration_) {
        if (!image.isNull())
            cache_->put(key, image, overlays);
        emit pageReady(key, overlays, error);
    }
    pumpRenderQueue();
}

QVariantMap DocumentViewerBridge::selectText(int page, double ax, double ay, double bx, double by)
{
    if (!hasDocument_)
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("No document open")}};
    return runSync([&](DocumentViewerWorker *w) { return w->selectText(page, ax, ay, bx, by); });
}

QVariantMap DocumentViewerBridge::selectWord(int page, double x, double y)
{
    if (!hasDocument_)
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("No document open")}};
    return runSync([&](DocumentViewerWorker *w) { return w->selectWord(page, x, y); });
}

QString DocumentViewerBridge::requestTextSelection(int page, double ax, double ay, double bx, double by)
{
    const QString id = QStringLiteral("s%1").arg(++selectionSequence_);
    activeSelectionId_ = id;
    if (worker_ != nullptr && !workerStopped_) {
        DocumentViewerWorker *w = worker_;
        QMetaObject::invokeMethod(
            w, [w, id, page, ax, ay, bx, by]() {
                w->selectJob(id, page, ax, ay, bx, by, false);
            },
            Qt::QueuedConnection);
    } else {
        QTimer::singleShot(0, this, [this, id]() {
            if (activeSelectionId_ == id) {
                activeSelectionId_.clear();
                QVariantMap m;
                m.insert(QStringLiteral("ok"), false);
                m.insert(QStringLiteral("error"), QStringLiteral("Document engine unavailable"));
                emit selectionFinished(id, m);
            }
        });
    }
    return id;
}

QString DocumentViewerBridge::requestWordSelection(int page, double x, double y)
{
    const QString id = QStringLiteral("s%1").arg(++selectionSequence_);
    activeSelectionId_ = id;
    if (worker_ != nullptr && !workerStopped_) {
        DocumentViewerWorker *w = worker_;
        QMetaObject::invokeMethod(
            w, [w, id, page, x, y]() { w->selectJob(id, page, x, y, 0, 0, true); },
            Qt::QueuedConnection);
    } else {
        QTimer::singleShot(0, this, [this, id]() {
            if (activeSelectionId_ == id) {
                activeSelectionId_.clear();
                QVariantMap m;
                m.insert(QStringLiteral("ok"), false);
                m.insert(QStringLiteral("error"), QStringLiteral("Document engine unavailable"));
                emit selectionFinished(id, m);
            }
        });
    }
    return id;
}

void DocumentViewerBridge::cancelSelection()
{
    activeSelectionId_.clear();
}

void DocumentViewerBridge::handleSelectionDone(const QString &requestId, const QVariantMap &result)
{
    if (workerStopped_ || requestId != activeSelectionId_)
        return;
    activeSelectionId_.clear();
    emit selectionFinished(requestId, result);
}

QString DocumentViewerBridge::startSearch(const QString &query)
{
    if (!hasDocument_ || worker_ == nullptr || workerStopped_)
        return QString();
    const int epoch = ++searchSequence_;
    const QString id = QStringLiteral("s%1").arg(epoch);
    activeSearchId_ = id;
    worker_->setSearchEpoch(epoch);
    const QString trimmed = query.trimmed();
    if (trimmed.isEmpty()) {
        QTimer::singleShot(0, this, [this, id]() {
            if (activeSearchId_ == id) {
                activeSearchId_.clear();
                emit searchFinished(id, QVariantList(), 0, false, QString());
            }
        });
        return id;
    }
    DocumentViewerWorker *w = worker_;
    QMetaObject::invokeMethod(
        w, [w, id, trimmed, epoch]() { w->searchJob(id, trimmed, epoch); }, Qt::QueuedConnection);
    return id;
}

void DocumentViewerBridge::cancelSearch()
{
    if (worker_ != nullptr && !workerStopped_)
        worker_->setSearchEpoch(-1);
    activeSearchId_.clear();
}

void DocumentViewerBridge::handleSearchDone(const QString &requestId, const QVariantList &matches, int count,
                                 bool truncated, const QString &error)
{
    if (workerStopped_ || requestId != activeSearchId_)
        return;
    activeSearchId_.clear();
    emit searchFinished(requestId, matches, count, truncated, error);
}

void DocumentViewerBridge::handleSearchBatch(const QString &requestId, const QVariantList &batch,
                                  int totalCount, bool truncated)
{
    if (workerStopped_ || requestId != activeSearchId_)
        return;
    emit searchBatch(requestId, batch, totalCount, truncated);
}

QString DocumentViewerBridge::startOcr(int page)
{
    return startOcrJob(page, QString());
}

QString DocumentViewerBridge::startOcrWithLanguage(int page, const QString &language)
{
    return startOcrJob(page, language);
}

QVariantMap DocumentViewerBridge::ocrInfo()
{
    return DocumentViewerDoc::ocrInfo();
}

QVariantMap DocumentViewerBridge::ocrDiagnostics()
{
    return DocumentViewerDoc::ocrDiagnostics();
}

QString DocumentViewerBridge::startOcrJob(int page, const QString &language)
{
    const QString id = QStringLiteral("o%1").arg(++ocrSequence_);
    activeOcrId_ = id;
    if (worker_ != nullptr && !workerStopped_) {
        DocumentViewerWorker *w = worker_;
        QMetaObject::invokeMethod(w, [w, id, page, language]() {
            w->ocrJob(id, page, language);
        }, Qt::QueuedConnection);
    } else {
        QTimer::singleShot(0, this, [this, id, page]() {
            if (activeOcrId_ == id) {
                activeOcrId_.clear();
                emit ocrFinished(id, page, false, QStringLiteral("Document engine unavailable"));
            }
        });
    }
    return id;
}

void DocumentViewerBridge::handleOcrDone(const QString &requestId, int page, bool ok, const QString &error)
{
    if (workerStopped_ || requestId != activeOcrId_)
        return;
    activeOcrId_.clear();
    emit ocrFinished(requestId, page, ok, error);
}

QVariantMap DocumentViewerBridge::exportPageImage(int page, const QString &path, double zoom, int rotation,
                                       bool invert, const QString &format)
{
    if (!hasDocument_)
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("No document open")}};
    return runSync([&](DocumentViewerWorker *w) {
        return w->exportPageImage(page, path, zoom, rotation, invert, format);
    });
}

QVariantMap DocumentViewerBridge::runMutationAction(const std::function<QVariantMap(DocumentViewerWorker *)> &action,
                                         bool invalidateAll, const QVector<int> &pages)
{
    if (!hasDocument_ || worker_ == nullptr || workerStopped_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("No document open")}};
    }
    const QByteArray before = workerSnapshot();
    const QVariantMap res = runSync(action);
    if (!res.value(QStringLiteral("ok")).toBool())
        return res;
    if (res.value(QStringLiteral("unchanged")).toBool())
        return res;
    pushUndo(before, revision_, true);
    ++revision_;
    const bool wasDirty = dirty_;
    dirty_ = revision_ != cleanRevision_;
    if (invalidateAll)
        invalidateRenders();
    else
        for (int p : pages)
            invalidatePage(p);
    syncActiveTabMeta();
    if (dirty_ != wasDirty)
        emit dirtyChanged();
    emit historyChanged();
    emit tabsChanged();
    return res;
}

QVariantMap DocumentViewerBridge::addMarkup(int page, const QString &type, const QVariantList &quads,
                                 const QColor &color, double opacity)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->addMarkup(page, type, quads, color, opacity); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::addInk(int page, const QVariantList &strokes, const QColor &color,
                              double width, double opacity)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->addInk(page, strokes, color, width, opacity); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::addSignatureInk(int page, const QVariantList &strokes,
                                       const QColor &color, double width, double opacity)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) {
            return w->addSignatureInk(page, strokes, color, width, opacity);
        });
    }, false, {page});
}

bool DocumentViewerBridge::signingSupported() const
{
#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL
    return true;
#else
    return false;
#endif
}

QVariantMap DocumentViewerBridge::validateSigningKey(const QString &certPath,
                                          const QString &keyPath,
                                          const QString &password)
{
    if (worker_ == nullptr || workerStopped_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Engine is not running")}};
    }
    return runSync([&](DocumentViewerWorker *w) {
        return w->validateSigningKey(certPath, keyPath, password);
    });
}

QVariantMap DocumentViewerBridge::addDigitalSignature(int page, double x, double y, double w, double h,
                                           const QString &certPath, const QString &keyPath,
                                           const QString &password, const QString &reason,
                                           const QString &location)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *wk) {
            return wk->addDigitalSignature(page, x, y, w, h, certPath, keyPath,
                                           password, reason, location);
        });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::documentSignatures()
{
    if (worker_ == nullptr || workerStopped_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Engine is not running")},
                           {QStringLiteral("signatures"), QVariantList{}}};
    }
    return runSync([](DocumentViewerWorker *w) { return w->documentSignatures(); });
}

QVariantMap DocumentViewerBridge::addFreeText(int page, double x, double y, double w, double h,
                                   const QString &text, double fontSize, const QColor &color)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *wk) {
            return wk->addFreeText(page, x, y, w, h, text, fontSize, color);
        });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::addNote(int page, double x, double y, const QString &text,
                               const QColor &color)
{
    return addNoteWithAuthor(page, x, y, text, color, QString());
}

QVariantMap DocumentViewerBridge::addNoteWithAuthor(int page, double x, double y, const QString &text,
                                         const QColor &color, const QString &author)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) {
            return w->addNoteWithAuthor(page, x, y, text, color, author);
        });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::addShape(int page, const QString &shape, double x0, double y0,
                                double x1, double y1, const QColor &stroke, double lineWidth,
                                double opacity, bool fill)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) {
            return w->addShape(page, shape, x0, y0, x1, y1, stroke, lineWidth, opacity, fill);
        });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::addTypedSignature(int page, double x, double y, double w, double h,
                                         const QString &text, const QString &fontStyle,
                                         const QColor &color)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *wk) {
            return wk->addTypedSignature(page, x, y, w, h, text, fontStyle, color);
        });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::addImageStamp(int page, double x, double y, double w, double h,
                                     const QString &imagePath)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *wk) {
            return wk->addImageStamp(page, x, y, w, h, imagePath);
        });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::addRedaction(int page, double x0, double y0, double x1, double y1)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->addRedaction(page, x0, y0, x1, y1); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::applyRedactions(int page)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->applyRedactions(page); });
    }, page < 0, page >= 0 ? QVector<int>{page} : QVector<int>());
}

QVariantMap DocumentViewerBridge::applyRedactionsAll()
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->applyRedactions(-1); });
    }, true);
}

QVariantMap DocumentViewerBridge::discardRedactions()
{
    return runMutation([&]() {
        return runSync([](DocumentViewerWorker *w) { return w->discardRedactions(); });
    }, true);
}

QVariantMap DocumentViewerBridge::moveAnnotation(int page, int index, double dx, double dy)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->moveAnnotation(page, index, dx, dy); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::moveAnnotationToPage(int page, int index, int toPage, double x, double y)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) {
            return w->moveAnnotationToPage(page, index, toPage, x, y);
        });
    }, false, {page, toPage});
}

QVariantMap DocumentViewerBridge::deleteAnnotation(int page, int index)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->deleteAnnotation(page, index); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::setAnnotationContents(int page, int index, const QString &text)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->setAnnotationContents(page, index, text); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::setAnnotationDetails(int page, int index, const QString &text,
                                            const QString &author)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->setAnnotationDetails(page, index, text, author); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::setAnnotationColor(int page, int index, const QColor &color)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->setAnnotationColor(page, index, color); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::resizeAnnotation(int page, int index, double x0, double y0,
                                       double x1, double y1, bool proportional)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) {
            return w->resizeAnnotation(page, index, x0, y0, x1, y1, proportional);
        });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::beginResizeAnnotation(int page, int index)
{
    Q_UNUSED(index);
    if (!hasDocument_ || worker_ == nullptr || workerStopped_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("No document open")}};
    }
    liveResizePage_ = page;
    liveResizeBefore_.clear();
    liveResizeActive_ = true;
    liveResizeChanged_ = false;
    return QVariantMap{{QStringLiteral("ok"), true}};
}

QVariantMap DocumentViewerBridge::resizeAnnotationLive(int page, int index, double x0, double y0,
                                            double x1, double y1, bool proportional)
{
    if (!hasDocument_ || worker_ == nullptr || workerStopped_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("No document open")}};
    }
    if (!liveResizeActive_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("No active resize")}};
    }
    // Take the undo snapshot lazily on the first live change, never on press.
    if (liveResizeBefore_.isEmpty())
        liveResizeBefore_ = workerSnapshot();
    const QVariantMap res = runSync([&](DocumentViewerWorker *w) {
        return w->resizeAnnotation(page, index, x0, y0, x1, y1, proportional);
    });
    if (res.value(QStringLiteral("ok")).toBool())
        liveResizeChanged_ = true;
    return res;
}

QVariantMap DocumentViewerBridge::endResizeAnnotation()
{
    if (!liveResizeActive_)
        return QVariantMap{{QStringLiteral("ok"), true}};
    liveResizeActive_ = false;
    const bool changed = liveResizeChanged_;
    liveResizeChanged_ = false;
    const int page = liveResizePage_;
    liveResizePage_ = -1;
    if (changed) {
        pushUndo(liveResizeBefore_, revision_, true);
        ++revision_;
        const bool wasDirty = dirty_;
        dirty_ = revision_ != cleanRevision_;
        liveResizeBefore_.clear();
        syncActiveTabMeta();
        if (page >= 0)
            invalidatePage(page);
        if (dirty_ != wasDirty)
            emit dirtyChanged();
        emit historyChanged();
        emit tabsChanged();
    } else {
        liveResizeBefore_.clear();
    }
    return QVariantMap{{QStringLiteral("ok"), true}};
}

QVariantMap DocumentViewerBridge::cancelResizeAnnotation()
{
    if (!liveResizeActive_)
        return QVariantMap{{QStringLiteral("ok"), true}};
    liveResizeActive_ = false;
    const bool changed = liveResizeChanged_;
    const QByteArray before = liveResizeBefore_;
    liveResizeBefore_.clear();
    liveResizeChanged_ = false;
    liveResizePage_ = -1;
    if (!changed || before.isEmpty())
        return QVariantMap{{QStringLiteral("ok"), true}};
    const QVariantMap res = runSync([&](DocumentViewerWorker *w) { return w->restoreState(before); });
    if (!res.value(QStringLiteral("ok")).toBool())
        return res;
    // revision_ did not change during live steps; recompute dirty from it.
    dirty_ = revision_ != cleanRevision_;
    syncActiveTabMeta();
    emit dirtyChanged();
    emit historyChanged();
    emit tabsChanged();
    return res;
}

QVariantMap DocumentViewerBridge::beginMoveAnnotation(int page, int index)
{
    Q_UNUSED(index);
    if (!hasDocument_ || worker_ == nullptr || workerStopped_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("No document open")}};
    }
    if (liveMoveActive_)
        return QVariantMap{{QStringLiteral("ok"), true}};
    liveMovePage_ = page;
    liveMoveBefore_.clear();
    liveMoveActive_ = true;
    liveMoveChanged_ = false;
    return QVariantMap{{QStringLiteral("ok"), true}};
}

QVariantMap DocumentViewerBridge::moveAnnotationLive(int page, int index, double dx, double dy)
{
    if (!hasDocument_ || worker_ == nullptr || workerStopped_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("No document open")}};
    }
    if (!liveMoveActive_) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("No active move")}};
    }
    if (liveMoveBefore_.isEmpty())
        liveMoveBefore_ = workerSnapshot();
    const QVariantMap res = runSync([&](DocumentViewerWorker *w) {
        return w->moveAnnotation(page, index, dx, dy);
    });
    if (res.value(QStringLiteral("ok")).toBool())
        liveMoveChanged_ = true;
    return res;
}

QVariantMap DocumentViewerBridge::endMoveAnnotation()
{
    if (!liveMoveActive_)
        return QVariantMap{{QStringLiteral("ok"), true}};
    liveMoveActive_ = false;
    const bool changed = liveMoveChanged_;
    liveMoveChanged_ = false;
    const int page = liveMovePage_;
    liveMovePage_ = -1;
    if (changed) {
        pushUndo(liveMoveBefore_, revision_, true);
        ++revision_;
        const bool wasDirty = dirty_;
        dirty_ = revision_ != cleanRevision_;
        liveMoveBefore_.clear();
        syncActiveTabMeta();
        if (page >= 0)
            invalidatePage(page);
        if (dirty_ != wasDirty)
            emit dirtyChanged();
        emit historyChanged();
        emit tabsChanged();
    } else {
        liveMoveBefore_.clear();
    }
    return QVariantMap{{QStringLiteral("ok"), true}};
}

QVariantMap DocumentViewerBridge::cancelMoveAnnotation()
{
    if (!liveMoveActive_)
        return QVariantMap{{QStringLiteral("ok"), true}};
    liveMoveActive_ = false;
    const bool changed = liveMoveChanged_;
    const QByteArray before = liveMoveBefore_;
    liveMoveBefore_.clear();
    liveMoveChanged_ = false;
    liveMovePage_ = -1;
    if (!changed || before.isEmpty())
        return QVariantMap{{QStringLiteral("ok"), true}};
    const QVariantMap res = runSync([&](DocumentViewerWorker *w) { return w->restoreState(before); });
    if (!res.value(QStringLiteral("ok")).toBool())
        return res;
    dirty_ = revision_ != cleanRevision_;
    syncActiveTabMeta();
    emit dirtyChanged();
    emit historyChanged();
    emit tabsChanged();
    return res;
}

QVariantMap DocumentViewerBridge::setImageStampMode(int page, int index, bool stretch)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->setImageStampMode(page, index, stretch); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::setImageShadow(int page, int index, bool shadow)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->setImageShadow(page, index, shadow); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::setMetadata(const QVariantMap &fields)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->setMetadata(fields); });
    }, false);
}

QVariantMap DocumentViewerBridge::rotatePage(int page, int delta)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->rotatePage(page, delta); });
    }, true);
}

QVariantMap DocumentViewerBridge::insertBlankPage(int at)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->insertBlankPage(at); });
    }, true);
}

QVariantMap DocumentViewerBridge::deletePage(int page)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->deletePage(page); });
    }, true);
}

QVariantMap DocumentViewerBridge::movePage(int page, int to)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->movePage(page, to); });
    }, true);
}

QVariantMap DocumentViewerBridge::setWidgetValue(int page, int index, const QString &value)
{
    return runMutation([&]() {
        return runSync([&](DocumentViewerWorker *w) { return w->setWidgetValue(page, index, value); });
    }, false, {page});
}

QVariantMap DocumentViewerBridge::undo()
{
    if (undoStack_.isEmpty()) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Nothing to undo")}};
    }
    const QByteArray current = workerSnapshot();
    const HistoryEntry target = undoStack_.takeLast();
    undoBytes_ -= target.bytes.size();
    const QVariantMap res = runSync([&](DocumentViewerWorker *w) { return w->restoreState(target.bytes); });
    if (!res.value(QStringLiteral("ok")).toBool()) {
        undoStack_.append(target);
        undoBytes_ += target.bytes.size();
        return res;
    }
    if (!current.isEmpty()) {
        redoStack_.append(HistoryEntry{current, revision_});
        while (redoStack_.size() > 32)
            redoStack_.removeFirst();
    }
    revision_ = target.revision;
    dirty_ = revision_ != cleanRevision_;
    invalidateRenders();
    syncActiveTabMeta();
    emit dirtyChanged();
    emit historyChanged();
    emit tabsChanged();
    return res;
}

QVariantMap DocumentViewerBridge::redo()
{
    if (redoStack_.isEmpty()) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Nothing to redo")}};
    }
    const QByteArray current = workerSnapshot();
    const HistoryEntry target = redoStack_.takeLast();
    const QVariantMap res = runSync([&](DocumentViewerWorker *w) { return w->restoreState(target.bytes); });
    if (!res.value(QStringLiteral("ok")).toBool()) {
        redoStack_.append(target);
        return res;
    }
    if (!current.isEmpty())
        pushUndo(current, revision_, false);
    revision_ = target.revision;
    dirty_ = revision_ != cleanRevision_;
    invalidateRenders();
    syncActiveTabMeta();
    emit dirtyChanged();
    emit historyChanged();
    emit tabsChanged();
    return res;
}

QVariantMap DocumentViewerBridge::saveSession(const QString &filePath, const QString &originalPath,
                                   const QVariantMap &view, bool clean)
{
    const QString snapPath = filePath + QStringLiteral(".snapshot");
    if (clean) {
        QFile::remove(snapPath);
        sessionSnapshotRevision_ = 0;
        sessionSnapshotTabId_ = 0;
    } else {
        if (!hasDocument_)
            return QVariantMap{{QStringLiteral("ok"), false},
                               {QStringLiteral("error"), QStringLiteral("No document open")}};
        const bool cacheHit = sessionSnapshotRevision_ == revision_
            && sessionSnapshotTabId_ == activeTabId_
            && QFileInfo::exists(snapPath)
            && QFileInfo(snapPath).size() > 0;
        if (!cacheHit) {
            const QByteArray snap = workerSnapshot();
            if (snap.isEmpty()) {
                return QVariantMap{{QStringLiteral("ok"), false},
                                   {QStringLiteral("error"),
                                    QStringLiteral("Could not snapshot the document")}};
            }
            QSaveFile snapFile(snapPath);
            if (!snapFile.open(QIODevice::WriteOnly)
                || snapFile.write(snap) != snap.size()
                || !snapFile.commit()) {
                return QVariantMap{{QStringLiteral("ok"), false},
                                   {QStringLiteral("error"),
                                    QStringLiteral("Could not write session snapshot")}};
            }
            sessionSnapshotRevision_ = revision_;
            sessionSnapshotTabId_ = activeTabId_;
        }
    }
    QJsonObject obj;
    obj.insert(QStringLiteral("version"), 2);
    obj.insert(QStringLiteral("clean"), clean);
    obj.insert(QStringLiteral("path"), originalPath);
    obj.insert(QStringLiteral("view"), QJsonObject::fromVariantMap(view));
    const QFileInfo fi(filePath);
    QDir().mkpath(fi.absolutePath());
    QSaveFile file(filePath);
    if (!file.open(QIODevice::WriteOnly)) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Could not write session")}};
    }
    file.write(QJsonDocument(obj).toJson(QJsonDocument::Compact));
    if (!file.commit()) {
        return QVariantMap{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Could not write session")}};
    }
    return QVariantMap{{QStringLiteral("ok"), true}};
}

QVariantMap DocumentViewerBridge::restoreSession(const QString &filePath)
{
    QVariantMap out;
    out.insert(QStringLiteral("ok"), false);
    out.insert(QStringLiteral("exists"), false);
    sessionSnapshotRevision_ = 0;
    sessionSnapshotTabId_ = 0;
    QFile file(filePath);
    if (!file.open(QIODevice::ReadOnly))
        return out;
    QJsonParseError parseError;
    const QJsonDocument doc = QJsonDocument::fromJson(file.readAll(), &parseError);
    if (parseError.error != QJsonParseError::NoError || !doc.isObject()) {
        out.insert(QStringLiteral("error"), QStringLiteral("Corrupt session file"));
        return out;
    }
    const QJsonObject obj = doc.object();
    const bool clean = obj.value(QStringLiteral("clean")).toBool(true);
    const QString path = obj.value(QStringLiteral("path")).toString();
    out.insert(QStringLiteral("exists"), true);
    out.insert(QStringLiteral("clean"), clean);
    out.insert(QStringLiteral("path"), path);
    out.insert(QStringLiteral("view"), obj.value(QStringLiteral("view")).toObject().toVariantMap());
    if (clean) {
        out.insert(QStringLiteral("restored"), false);
        out.insert(QStringLiteral("ok"), true);
        return out;
    }
    QByteArray snap;
    QFile snapFile(filePath + QStringLiteral(".snapshot"));
    if (snapFile.open(QIODevice::ReadOnly))
        snap = snapFile.readAll();
    if (snap.isEmpty()) {
        // Legacy version 1 sessions embedded the snapshot as base64.
        snap = QByteArray::fromBase64(obj.value(QStringLiteral("snapshot")).toString().toLatin1());
    }
    if (snap.isEmpty()) {
        out.insert(QStringLiteral("error"), QStringLiteral("Session snapshot missing"));
        return out;
    }
    if (worker_ == nullptr || workerStopped_) {
        out.insert(QStringLiteral("error"), QStringLiteral("Document engine unavailable"));
        return out;
    }
    worker_->setSearchEpoch(-1);
    const QVariantMap res = runSync([&](DocumentViewerWorker *w) { return w->restoreState(snap); });
    if (!res.value(QStringLiteral("ok")).toBool()) {
        out.insert(QStringLiteral("error"), res.value(QStringLiteral("error")).toString());
        return out;
    }
    resetDocumentState(path);
    revision_ = 2;
    cleanRevision_ = 1;
    dirty_ = true;
    tabs_.clear();
    DocumentViewerTabRecord rec;
    rec.id = nextTabId_++;
    rec.path = path;
    rec.dirty = true;
    rec.hasDocument = true;
    rec.revision = 2;
    rec.cleanRevision = 1;
    tabs_.append(rec);
    activeTabId_ = rec.id;
    emit documentPathChanged();
    emit documentChanged();
    emit dirtyChanged();
    emit historyChanged();
    emit tabsChanged();
    emit activeTabChanged();
    out.insert(QStringLiteral("ok"), true);
    out.insert(QStringLiteral("restored"), true);
    out.insert(QStringLiteral("tabId"), rec.id);
    return out;
}

void DocumentViewerBridge::clearSession(const QString &filePath)
{
    QFile::remove(filePath);
    QFile::remove(filePath + QStringLiteral(".snapshot"));
    sessionSnapshotRevision_ = 0;
    sessionSnapshotTabId_ = 0;
}

} // namespace vb::documentviewer
