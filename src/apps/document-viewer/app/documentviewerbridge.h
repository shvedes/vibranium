#pragma once

// Native document engine bridge. DocumentViewerWorker owns the MuPDF DocumentViewerDoc on a worker
// thread; DocumentViewerBridge lives on the GUI thread and exposes a small synchronous
// editing API plus asynchronous page rendering and search to QML. Rendered
// images are served to QML through the "documentviewer" QQuickImageProvider backed by a
// bounded LRU cache shared between the bridge, worker results and provider.

#include "documentviewerdoc.h"

#include <QAtomicInt>
#include <QByteArray>
#include <QColor>
#include <QHash>
#include <QImage>
#include <QMutex>
#include <QObject>
#include <QQueue>
#include <QQuickImageProvider>
#include <QSharedPointer>
#include <QString>
#include <QStringList>
#include <QThread>
#include <QVariantList>
#include <QVariantMap>
#include <QVector>
#include <functional>
#include <list>

namespace vb::documentviewer {

struct DocumentViewerCacheEntry {
    QImage image;
    QVariantMap overlays;
};

class DocumentViewerImageCache {
public:
    void put(const QString &key, const QImage &image, const QVariantMap &overlays);
    bool get(const QString &key, QImage *image, QVariantMap *overlays) const;
    bool contains(const QString &key) const;
    void clear();
    qint64 bytes() const;

private:
    struct Entry {
        DocumentViewerCacheEntry data;
        std::list<QString>::iterator node;
    };
    void trimLocked();
    mutable QMutex mutex_;
    QHash<QString, Entry> entries_;
    mutable std::list<QString> order_; // front = oldest, back = newest
    qint64 bytes_ = 0;
    static constexpr qint64 kMaxBytes = 128LL * 1024 * 1024;
};

using DocumentViewerImageCachePtr = QSharedPointer<DocumentViewerImageCache>;

class DocumentViewerImageProvider : public QQuickImageProvider {
public:
    explicit DocumentViewerImageProvider(const DocumentViewerImageCachePtr &cache);
    QImage requestImage(const QString &id, QSize *size, const QSize &requestedSize) override;

private:
    DocumentViewerImageCachePtr cache_;
};

class DocumentViewerWorker : public QObject {
    Q_OBJECT

public:
    explicit DocumentViewerWorker(QObject *parent = nullptr);
    ~DocumentViewerWorker() override;

    // All methods below are called on the worker thread only.
    void closeDocument();
    QVariantMap openDocument(const QString &path, const QString &password);
    QVariantMap createBlankDocument();
    QVariantMap documentInfo();
    QVariantMap selectText(int page, double ax, double ay, double bx, double by);
    QVariantMap selectWord(int page, double x, double y);
    void selectJob(const QString &requestId, int page, double ax, double ay, double bx, double by,
                   bool word);
    QByteArray snapshotState();
    QVariantMap restoreState(const QByteArray &bytes);
    QVariantMap saveDocument(const QString &path);
    QVariantMap addMarkup(int page, const QString &type, const QVariantList &quads,
                          const QColor &color, double opacity);
    QVariantMap addInk(int page, const QVariantList &strokes, const QColor &color,
                       double width, double opacity);
    QVariantMap addFreeText(int page, double x, double y, double w, double h,
                            const QString &text, double fontSize, const QColor &color);
    QVariantMap addNote(int page, double x, double y, const QString &text, const QColor &color);
    QVariantMap addNoteWithAuthor(int page, double x, double y, const QString &text,
                                  const QColor &color, const QString &author);
    QVariantMap addShape(int page, const QString &shape, double x0, double y0, double x1, double y1,
                         const QColor &stroke, double lineWidth, double opacity, bool fill);
    QVariantMap addTypedSignature(int page, double x, double y, double w, double h,
                                  const QString &text, const QString &fontStyle, const QColor &color);
    QVariantMap addSignatureInk(int page, const QVariantList &strokes,
                                const QColor &color, double width, double opacity);
    QVariantMap validateSigningKey(const QString &certPath, const QString &keyPath,
                                   const QString &password);
    QVariantMap addDigitalSignature(int page, double x, double y, double w, double h,
                                    const QString &certPath, const QString &keyPath,
                                    const QString &password, const QString &reason,
                                    const QString &location);
    QVariantMap documentSignatures();
    QVariantMap addImageStamp(int page, double x, double y, double w, double h,
                              const QString &imagePath);
    QVariantMap addRedaction(int page, double x0, double y0, double x1, double y1);
    QVariantMap applyRedactions(int page);
    QVariantMap discardRedactions();
    QVariantMap moveAnnotation(int page, int index, double dx, double dy);
    QVariantMap moveAnnotationToPage(int page, int index, int toPage, double x, double y);
    QVariantMap deleteAnnotation(int page, int index);
    QVariantMap setAnnotationContents(int page, int index, const QString &text);
    QVariantMap setAnnotationDetails(int page, int index, const QString &text,
                                     const QString &author);
    QVariantMap setAnnotationColor(int page, int index, const QColor &color);
    QVariantMap resizeAnnotation(int page, int index, double x0, double y0, double x1, double y1,
                                 bool proportional);
    QVariantMap setImageStampMode(int page, int index, bool stretch);
    QVariantMap setImageShadow(int page, int index, bool shadow);
    QVariantMap setMetadata(const QVariantMap &fields);
    QVariantMap rotatePage(int page, int delta);
    QVariantMap insertBlankPage(int at);
    QVariantMap deletePage(int page);
    QVariantMap movePage(int page, int to);
    QVariantMap setWidgetValue(int page, int index, const QString &value);
    QVariantMap exportPageImage(int page, const QString &path, double zoom, int rotation,
                                bool invert, const QString &format);
    QVariantMap ocrPage(int page, const QString &language);
    void renderJob(const QString &key, int page, int width, int rotation, bool invert);
    void searchJob(const QString &requestId, const QString &query, int epoch);
    void ocrJob(const QString &requestId, int page, const QString &language);
    void setSearchEpoch(int epoch);

signals:
    void renderDone(const QString &key, const QImage &image, const QVariantMap &overlays,
                    const QString &error);
    void searchDone(const QString &requestId, const QVariantList &matches, int count,
                    bool truncated, const QString &error);
    void searchBatch(const QString &requestId, const QVariantList &batch, int totalCount,
                     bool truncated);
    void selectionDone(const QString &requestId, const QVariantMap &result);
    void ocrDone(const QString &requestId, int page, bool ok, const QString &error);

private:
    QVariantMap result(bool ok, const QString &error = QString()) const;
    QVariantMap annotationResult(bool ok, const QString &error, int page) const;
    DocumentViewerDoc doc_;
    QString password_;
    QAtomicInt searchEpoch_{-1};
};

class DocumentViewerBridge : public QObject {
    Q_OBJECT
    Q_PROPERTY(QString documentPath READ documentPath NOTIFY documentPathChanged)
    Q_PROPERTY(bool hasDocument READ hasDocument NOTIFY documentChanged)
    Q_PROPERTY(bool dirty READ dirty NOTIFY dirtyChanged)
    Q_PROPERTY(bool canUndo READ canUndo NOTIFY historyChanged)
    Q_PROPERTY(bool canRedo READ canRedo NOTIFY historyChanged)
    Q_PROPERTY(bool startHidden READ startHidden CONSTANT)
    Q_PROPERTY(QString statePath READ statePath CONSTANT)
    Q_PROPERTY(QString sessionPath READ sessionPath CONSTANT)
    Q_PROPERTY(QVariantList tabs READ tabs NOTIFY tabsChanged)
    Q_PROPERTY(int activeTabId READ activeTabId NOTIFY activeTabChanged)

public:
    explicit DocumentViewerBridge(QObject *parent = nullptr);
    ~DocumentViewerBridge() override;

    DocumentViewerImageCachePtr imageCache() const { return cache_; }
    QString documentPath() const { return documentPath_; }
    bool hasDocument() const { return hasDocument_; }
    bool dirty() const { return dirty_; }
    bool canUndo() const { return !undoStack_.isEmpty(); }
    bool canRedo() const { return !redoStack_.isEmpty(); }
    bool startHidden() const { return _startHidden; }
    QString statePath() const { return _statePath; }
    QString sessionPath() const { return _sessionPath; }
    bool quitRequested() const { return _quitRequested; }
    QVariantList tabs() const;
    int activeTabId() const { return activeTabId_; }

    void setPaths(const QString &statePath, const QString &sessionPath);
    void setRootObject(QObject *root) { _root = root; }
    QObject *rootObject() const { return _root; }
    Q_INVOKABLE void quitNow();

    // Document lifecycle.
    Q_INVOKABLE QVariantMap openDocument(const QString &path, const QString &password = QString());
    Q_INVOKABLE QVariantMap newDocument();
    Q_INVOKABLE void copyText(const QString &text);
    Q_INVOKABLE QVariantMap documentInfo();
    Q_INVOKABLE QVariantMap saveDocument(const QString &path);
    Q_INVOKABLE void closeDocument();

    // Reading.
    Q_INVOKABLE QString requestPage(int page, int pixelWidth, int rotation, bool invert);
    Q_INVOKABLE QString requestPageLive(int page, int pixelWidth, int rotation, bool invert);
    Q_INVOKABLE QString requestThumbnail(int page, int pixelWidth, bool invert);
    Q_INVOKABLE bool hasCachedImage(const QString &key) const;
    Q_INVOKABLE QVariantMap openTab(const QString &path, const QString &password = QString());
    Q_INVOKABLE QVariantMap newTab();
    Q_INVOKABLE QVariantMap activateTab(int id);
    Q_INVOKABLE QVariantMap closeTab(int id);
    Q_INVOKABLE QVariantMap discardTabChanges(int id);
    Q_INVOKABLE bool fileExists(const QString &path) const;
    Q_INVOKABLE QVariantMap selectText(int page, double ax, double ay, double bx, double by);
    Q_INVOKABLE QVariantMap selectWord(int page, double x, double y);
    Q_INVOKABLE QString requestTextSelection(int page, double ax, double ay, double bx, double by);
    Q_INVOKABLE QString requestWordSelection(int page, double x, double y);
    Q_INVOKABLE void cancelSelection();
    Q_INVOKABLE QString startSearch(const QString &query);
    Q_INVOKABLE void cancelSearch();
    Q_INVOKABLE QString startOcr(int page);
    Q_INVOKABLE QString startOcrWithLanguage(int page, const QString &language);
    Q_INVOKABLE QVariantMap ocrInfo();
    Q_INVOKABLE QVariantMap ocrDiagnostics();
    Q_INVOKABLE QVariantMap exportPageImage(int page, const QString &path, double zoom,
                                            int rotation, bool invert, const QString &format);

    // Editing (all undoable and recorded on the document history).
    Q_INVOKABLE QVariantMap addMarkup(int page, const QString &type, const QVariantList &quads,
                                      const QColor &color, double opacity);
    Q_INVOKABLE QVariantMap addInk(int page, const QVariantList &strokes, const QColor &color,
                                   double width, double opacity);
    Q_INVOKABLE QVariantMap addFreeText(int page, double x, double y, double w, double h,
                                        const QString &text, double fontSize, const QColor &color);
    Q_INVOKABLE QVariantMap addNote(int page, double x, double y, const QString &text,
                                    const QColor &color);
    Q_INVOKABLE QVariantMap addNoteWithAuthor(int page, double x, double y, const QString &text,
                                              const QColor &color, const QString &author);
    Q_INVOKABLE QVariantMap addShape(int page, const QString &shape, double x0, double y0,
                                     double x1, double y1, const QColor &stroke,
                                     double lineWidth, double opacity, bool fill);
    Q_INVOKABLE QVariantMap addTypedSignature(int page, double x, double y, double w, double h,
                                              const QString &text, const QString &fontStyle,
                                              const QColor &color);
    Q_INVOKABLE QVariantMap addSignatureInk(int page, const QVariantList &strokes,
                                            const QColor &color, double width, double opacity);
    Q_INVOKABLE bool signingSupported() const;
    Q_INVOKABLE QVariantMap validateSigningKey(const QString &certPath,
                                               const QString &keyPath,
                                               const QString &password);
    Q_INVOKABLE QVariantMap addDigitalSignature(int page, double x, double y, double w, double h,
                                                const QString &certPath, const QString &keyPath,
                                                const QString &password, const QString &reason,
                                                const QString &location);
    Q_INVOKABLE QVariantMap documentSignatures();
    Q_INVOKABLE QVariantMap addImageStamp(int page, double x, double y, double w, double h,
                                          const QString &imagePath);
    Q_INVOKABLE QVariantMap addRedaction(int page, double x0, double y0, double x1, double y1);
    Q_INVOKABLE QVariantMap applyRedactions(int page);
    Q_INVOKABLE QVariantMap applyRedactionsAll();
    Q_INVOKABLE QVariantMap discardRedactions();
    Q_INVOKABLE QVariantMap moveAnnotation(int page, int index, double dx, double dy);
    Q_INVOKABLE QVariantMap moveAnnotationToPage(int page, int index, int toPage, double x, double y);
    Q_INVOKABLE QVariantMap deleteAnnotation(int page, int index);
    Q_INVOKABLE QVariantMap setAnnotationContents(int page, int index, const QString &text);
    Q_INVOKABLE QVariantMap setAnnotationDetails(int page, int index, const QString &text,
                                                 const QString &author);
    Q_INVOKABLE QVariantMap setAnnotationColor(int page, int index, const QColor &color);
    Q_INVOKABLE QVariantMap resizeAnnotation(int page, int index, double x0, double y0,
                                             double x1, double y1, bool proportional);
    Q_INVOKABLE QVariantMap beginResizeAnnotation(int page, int index);
    Q_INVOKABLE QVariantMap resizeAnnotationLive(int page, int index, double x0, double y0,
                                                 double x1, double y1, bool proportional);
    Q_INVOKABLE QVariantMap endResizeAnnotation();
    Q_INVOKABLE QVariantMap cancelResizeAnnotation();
    Q_INVOKABLE QVariantMap beginMoveAnnotation(int page, int index);
    Q_INVOKABLE QVariantMap moveAnnotationLive(int page, int index, double dx, double dy);
    Q_INVOKABLE QVariantMap endMoveAnnotation();
    Q_INVOKABLE QVariantMap cancelMoveAnnotation();
    Q_INVOKABLE QVariantMap setImageStampMode(int page, int index, bool stretch);
    Q_INVOKABLE QVariantMap setImageShadow(int page, int index, bool shadow);
    Q_INVOKABLE QVariantMap setMetadata(const QVariantMap &fields);
    Q_INVOKABLE QVariantMap rotatePage(int page, int delta);
    Q_INVOKABLE QVariantMap insertBlankPage(int at);
    Q_INVOKABLE QVariantMap deletePage(int page);
    Q_INVOKABLE QVariantMap movePage(int page, int to);
    Q_INVOKABLE QVariantMap setWidgetValue(int page, int index, const QString &value);
    Q_INVOKABLE QVariantMap undo();
    Q_INVOKABLE QVariantMap redo();

    // Session recovery.
    Q_INVOKABLE QVariantMap saveSession(const QString &filePath, const QString &originalPath,
                                        const QVariantMap &view, bool clean);
    Q_INVOKABLE QVariantMap restoreSession(const QString &filePath);
    Q_INVOKABLE void clearSession(const QString &filePath);

    // Shutdown before the QML engine (and image provider) goes away.
    void stopWorker();

signals:
    void documentChanged();
    void documentPathChanged();
    void dirtyChanged();
    void historyChanged();
    void tabsChanged();
    void activeTabChanged();
    void pageReady(const QString &key, const QVariantMap &overlays, const QString &error);
    void searchFinished(const QString &requestId, const QVariantList &matches, int count,
                        bool truncated, const QString &error);
    void searchBatch(const QString &requestId, const QVariantList &batch, int totalCount,
                     bool truncated);
    void selectionFinished(const QString &requestId, const QVariantMap &result);
    void ocrFinished(const QString &requestId, int page, bool ok, const QString &error);
    void pageContentChanged(int page);

private:
    struct RenderJob {
        QString key;
        int page = 0;
        int width = 0;
        int rotation = 0;
        bool invert = false;
        bool thumbnail = false;
    };

    struct HistoryEntry {
        QByteArray bytes;
        quint64 revision = 0;
    };

    struct DocumentViewerTabRecord {
        int id = 0;
        QString path;
        QString password;
        bool dirty = false;
        bool hasDocument = false;
        QByteArray state;
        QVariantMap info;
        QVector<HistoryEntry> undo;
        QVector<HistoryEntry> redo;
        quint64 revision = 1;
        quint64 cleanRevision = 1;
        qint64 undoBytes = 0;
    };

    int findTabIndex(int id) const;
    void syncActiveTabMeta();
    void stashActiveTab();
    QVariantMap loadTabIndex(int index);
    QVariantMap runMutationAction(const std::function<QVariantMap(DocumentViewerWorker *)> &action,
                                  bool invalidateAll,
                                  const QVector<int> &pages = QVector<int>());
    template <typename Fn>
    QVariantMap runMutation(Fn &&fn, bool invalidateAll,
                            const QVector<int> &pages = QVector<int>())
    {
        return runMutationAction([&](DocumentViewerWorker *) { return fn(); }, invalidateAll, pages);
    }
    void enqueueRender(const RenderJob &job);
    QString makeKey(bool thumbnail, int page, int width, int rotation, bool invert) const;
    void pumpRenderQueue();
    void handleRenderDone(const QString &key, const QImage &image, const QVariantMap &overlays,
                          const QString &error);
    void handleSearchDone(const QString &requestId, const QVariantList &matches, int count,
                          bool truncated, const QString &error);
    void handleSearchBatch(const QString &requestId, const QVariantList &batch, int totalCount,
                           bool truncated);
    void handleSelectionDone(const QString &requestId, const QVariantMap &result);
    void handleOcrDone(const QString &requestId, int page, bool ok, const QString &error);
    QString startOcrJob(int page, const QString &language);
    QVariantMap runSync(const std::function<QVariantMap(DocumentViewerWorker *)> &fn);
    QByteArray workerSnapshot();
    void pushUndo(const QByteArray &snapshot, quint64 revision, bool clearRedo);
    void trimUndo();
    void invalidateRenders();
    void invalidatePage(int page);
    void resetDocumentState(const QString &path);

    DocumentViewerImageCachePtr cache_;
    QThread thread_;
    DocumentViewerWorker *worker_ = nullptr;

    bool _startHidden = true;
    QString _statePath;
    QString _sessionPath;
    bool _quitRequested = false;
    QObject *_root = nullptr;

    QString documentPath_;
    bool hasDocument_ = false;
    bool dirty_ = false;
    quint64 revision_ = 1;
    quint64 cleanRevision_ = 1;
    int renderGeneration_ = 1;
    QHash<int, quint64> pageEpochs_;
    quint64 nextPageEpoch_ = 1;
    quint64 livePageEpoch_ = 0;
    QByteArray liveResizeBefore_;
    bool liveResizeActive_ = false;
    bool liveResizeChanged_ = false;
    int liveResizePage_ = -1;
    QByteArray liveMoveBefore_;
    bool liveMoveActive_ = false;
    bool liveMoveChanged_ = false;
    int liveMovePage_ = -1;
    int searchSequence_ = 0;
    QString activeSearchId_;
    int selectionSequence_ = 0;
    QString activeSelectionId_;
    int ocrSequence_ = 0;
    QString activeOcrId_;
    quint64 sessionSnapshotRevision_ = 0;
    int sessionSnapshotTabId_ = 0;
    bool workerStopped_ = false;

    QVector<HistoryEntry> undoStack_;
    QVector<HistoryEntry> redoStack_;
    qint64 undoBytes_ = 0;

    QQueue<RenderJob> highQueue_;
    QQueue<RenderJob> lowQueue_;
    QString inFlightKey_;
    bool renderBusy_ = false;

    QVector<DocumentViewerTabRecord> tabs_;
    int activeTabId_ = 0;
    int nextTabId_ = 1;
};

} // namespace vb::documentviewer
