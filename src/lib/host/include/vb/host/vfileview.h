#pragma once

// QS Quickshell.Io FileView + JsonAdapter + JsonObject equivalents
//. Behavior matched
// to QS 0.3.2 by probe, with the 3.3 requirements QS itself does
// not meet called out in ARCHITECTURE.md (unknown-key preservation
// is ours; QS 0.3.2 drops unknown keys).
//
// QML shape:
//
// VbFileView {
// path: "/some/file.json"
// atomicWrites: true
// watchChanges: true
// onLoaded: {... }
// onLoadFailed: (error) => { if (error === 2)... }
// VbJsonAdapter {
// property var data: ({})
// property string title: "unset"
// property VbJsonObject nested: VbJsonObject {
// property string inner: "default"
// }
// }
// }
//
// text is a method, not a property, exactly like QS: the bare
// identifier `text` is the function object. Adapter properties are
// discovered from the QML subclass meta-object; a `var` property
// holding an object serializes the object, never null.

#include <QFileSystemWatcher>
#include <QFuture>
#include <QFutureWatcher>
#include <QJsonObject>
#include <QQmlParserStatus>
#include <QObject>
#include <QString>

namespace vb::host {

struct VbFileLoadResult {
    int error = 1; // VbFileView::Unknown until the job maps it
    QByteArray bytes;
};


class VbAdapterBase : public QObject {
    Q_OBJECT

public:
    explicit VbAdapterBase(QObject *parent = nullptr);
    ~VbAdapterBase() override = default;

    // FileView-side protocol.
    virtual void applyJson(const QJsonObject &doc) = 0;
    virtual QJsonObject collectJson() const = 0;

    bool applying() const { return _applying; }
    void beginApply() { _applying = true; }
    void endApply() { _applying = false; }

    // Connects NOTIFY signals of declared (and nested child)
    // properties to updated. Idempotent; called by FileView when
    // the adapter is attached and by QQmlParserStatus completion.
    void armNotifications();

    // Unknown top-level keys from the last apply, preserved on
    // collect. Nested objects keep their own.
    QJsonObject unknownKeys() const { return _unknown; }

Q_SIGNALS:
    // One declared property (own or nested child's) changed outside
    // a load apply. FileView forwards this as adapterUpdated.
    void updated();

private Q_SLOTS:
    void notePropertyChanged();

protected:

    // Declared-property machinery shared by JsonAdapter/JsonObject.
    void applyToDeclared(const QJsonObject &doc);
    QJsonObject collectFromDeclared() const;
    void captureUnknown(const QJsonObject &doc);
    void storeUnknown(const QString &key, const QJsonValue &value) { _unknown.insert(key, value); }
    void clearUnknown() { _unknown = {}; }

private:
    void armChild(VbAdapterBase *child);

    bool _applying = false;
    bool _armed = false;
    QJsonObject _unknown;
};

class VbJsonAdapter : public VbAdapterBase, public QQmlParserStatus {
    Q_OBJECT
    Q_INTERFACES(QQmlParserStatus)

public:
    explicit VbJsonAdapter(QObject *parent = nullptr);
    ~VbJsonAdapter() override = default;

    void classBegin() override;
    void componentComplete() override;

    void applyJson(const QJsonObject &doc) override;
    QJsonObject collectJson() const override;
};

class VbJsonObject : public VbAdapterBase, public QQmlParserStatus {
    Q_OBJECT
    Q_INTERFACES(QQmlParserStatus)

public:
    explicit VbJsonObject(QObject *parent = nullptr);
    ~VbJsonObject() override = default;

    void classBegin() override;
    void componentComplete() override;

    void applyJson(const QJsonObject &doc) override;
    QJsonObject collectJson() const override;
};

class VbFileView : public QObject {
    Q_OBJECT
    Q_CLASSINFO("DefaultProperty", "adapter")
    Q_PROPERTY(QString path READ path WRITE setPath NOTIFY pathChanged)
    Q_PROPERTY(bool preload READ preload WRITE setPreload NOTIFY preloadChanged)
    Q_PROPERTY(bool blockLoading READ blockLoading WRITE setBlockLoading NOTIFY blockLoadingChanged)
    Q_PROPERTY(bool blockWrites READ blockWrites WRITE setBlockWrites NOTIFY blockWritesChanged)
    Q_PROPERTY(bool atomicWrites READ atomicWrites WRITE setAtomicWrites NOTIFY atomicWritesChanged)
    Q_PROPERTY(bool watchChanges READ watchChanges WRITE setWatchChanges NOTIFY watchChangesChanged)
    Q_PROPERTY(bool printErrors READ printErrors WRITE setPrintErrors NOTIFY printErrorsChanged)
    // True once a load has started (async) or finished; mirrors the
    // QS internal loadedOrAsync property.
    Q_PROPERTY(bool loaded READ isLoaded NOTIFY loadedChanged)
    Q_PROPERTY(VbAdapterBase *adapter READ adapter WRITE setAdapter NOTIFY adapterChanged)

public:
    // QS FileViewError.Enum values, in QS order.
    enum FileViewError {
        Success = 0,
        Unknown = 1,
        FileNotFound = 2,
        PermissionDenied = 3,
        NotAFile = 4,
    };
    Q_ENUM(FileViewError)

    explicit VbFileView(QObject *parent = nullptr);
    ~VbFileView() override;

    QString path() const { return _path; }
    void setPath(const QString &path);
    bool preload() const { return _preload; }
    void setPreload(bool preload);
    bool blockLoading() const { return _blockLoading; }
    void setBlockLoading(bool block);
    bool blockWrites() const { return _blockWrites; }
    void setBlockWrites(bool block);
    bool atomicWrites() const { return _atomicWrites; }
    void setAtomicWrites(bool atomic);
    bool watchChanges() const { return _watchChanges; }
    void setWatchChanges(bool watch);
    bool printErrors() const { return _printErrors; }
    void setPrintErrors(bool print);
    bool isLoaded() const { return _loadedFlag; }
    VbAdapterBase *adapter() const { return _adapter; }
    void setAdapter(VbAdapterBase *adapter);

    // Current body. Triggers the first load when none ran yet;
    // blocks for it when blockLoading is true.
    Q_INVOKABLE QString text();
    Q_INVOKABLE QByteArray data();

    Q_INVOKABLE void reload();
    // Blocks (spinning a nested event loop) until the pending load
    // finishes. Returns the last load's success.
    Q_INVOKABLE bool waitForJob();
    // Writes text now (or defers while blockWrites). Atomic when
    // atomicWrites. Does not touch the adapter.
    Q_INVOKABLE void setText(const QString &text);
    Q_INVOKABLE void setData(const QByteArray &bytes);
    // Serializes the adapter (indented JSON + trailing newline,
    // the QS byte shape) through the same write path.
    Q_INVOKABLE void writeAdapter();

Q_SIGNALS:
    void loaded();
    void loadFailed(int error);
    void saved();
    void saveFailed(int error);
    void fileChanged();
    void adapterUpdated();
    void pathChanged();
    void adapterChanged();
    void preloadChanged();
    void blockLoadingChanged();
    void blockWritesChanged();
    void atomicWritesChanged();
    void watchChangesChanged();
    void printErrorsChanged();
    void loadedChanged();
    // QS name for the same transition (QS FileView.loaded notify);
    // emitted together with loadedChanged so QS-shaped handlers work.
    void loadedOrAsyncChanged();
    void textChanged();

private Q_SLOTS:
    void forwardAdapterUpdated();

private:
    void startLoad();
    void loadNow();
    void applyLoadResult(const VbFileLoadResult &result);
    bool writeBytes(const QByteArray &bytes);
    void updateWatches();
    void checkWatchedChange();
    void armAdapter();
    QString normalizedPath(const QString &path) const;
    void noteLoadedFlag(bool value);

    QString _path;
    bool _preload = true;
    bool _blockLoading = false;
    bool _blockWrites = false;
    bool _atomicWrites = false;
    bool _watchChanges = false;
    bool _printErrors = true;

    QString _text;
    QByteArray _data;
    bool _loadedFlag = false;
    bool _loadAttempted = false;
    bool _loadPending = false;
    bool _lastLoadOk = false;
    int _generation = 0;

    VbAdapterBase *_adapter = nullptr;
    // adapterUpdated announces local writes only after the first
    // successful apply; creation-time defaults and the load apply
    // itself stay silent.
    bool _adapterAnnounce = false;
    QFileSystemWatcher _watcher;
    QByteArray _lastHash;
    bool _hasPendingWrite = false;
    QByteArray _pendingWrite;
    QFutureWatcher<VbFileLoadResult> _loadWatcher;
    QFuture<VbFileLoadResult> _loadFuture;
};

} // namespace vb::host
