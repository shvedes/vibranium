#pragma once

// Typed in-process presentation contract between PortalService and the
// QML picker host. PickerRequest carries every field of the former
// request map as typed data; PickerResult carries the window's answer.
// QML reads PickerRequest properties on the present signal and builds a
// PickerResult from PickerSession::newResult() before calling settle().

#include <QList>
#include <QMap>
#include <QMetaType>
#include <QObject>
#include <QString>
#include <QStringList>

struct PickerFilterPattern {
    Q_GADGET
    Q_PROPERTY(uint type MEMBER type)
    Q_PROPERTY(QString pattern MEMBER pattern)
public:
    uint type = 0;
    QString pattern;
    bool operator==(const PickerFilterPattern &) const = default;
};

struct PickerFilter {
    Q_GADGET
    Q_PROPERTY(QString name MEMBER name)
    Q_PROPERTY(QList<PickerFilterPattern> patterns MEMBER patterns)
public:
    QString name;
    QList<PickerFilterPattern> patterns;
    bool operator==(const PickerFilter &) const = default;
};

struct PickerChoiceOption {
    Q_GADGET
    Q_PROPERTY(QString id MEMBER id)
    Q_PROPERTY(QString label MEMBER label)
public:
    QString id;
    QString label;
    bool operator==(const PickerChoiceOption &) const = default;
};

struct PickerChoice {
    Q_GADGET
    Q_PROPERTY(QString id MEMBER id)
    Q_PROPERTY(QString label MEMBER label)
    Q_PROPERTY(QList<PickerChoiceOption> options MEMBER options)
    Q_PROPERTY(QString selected MEMBER selected)
public:
    QString id;
    QString label;
    QList<PickerChoiceOption> options;
    QString selected;
    bool operator==(const PickerChoice &) const = default;
};

struct PickerRequest {
    Q_GADGET
    Q_PROPERTY(qulonglong id MEMBER id)
    Q_PROPERTY(QString method MEMBER method)
    Q_PROPERTY(QString appId MEMBER appId)
    Q_PROPERTY(QString parentWindow MEMBER parentWindow)
    Q_PROPERTY(QString title MEMBER title)
    Q_PROPERTY(QString acceptLabel MEMBER acceptLabel)
    Q_PROPERTY(bool modal MEMBER modal)
    Q_PROPERTY(bool multiple MEMBER multiple)
    Q_PROPERTY(bool directory MEMBER directory)
    Q_PROPERTY(QString currentName MEMBER currentName)
    Q_PROPERTY(QString currentFolder MEMBER currentFolder)
    Q_PROPERTY(QString currentFile MEMBER currentFile)
    Q_PROPERTY(QList<PickerFilter> filters MEMBER filters)
    Q_PROPERTY(QString currentFilter MEMBER currentFilter)
    Q_PROPERTY(int currentFilterIndex MEMBER currentFilterIndex)
    Q_PROPERTY(QList<PickerChoice> choices MEMBER choices)
    Q_PROPERTY(QStringList files MEMBER files)
public:
    qulonglong id = 0;
    bool operator==(const PickerRequest &) const = default;
    QString method;
    QString appId;
    QString parentWindow;
    QString title;
    QString acceptLabel;
    bool modal = true;
    bool multiple = false;
    bool directory = false;
    QString currentName;
    QString currentFolder;
    QString currentFile;
    QList<PickerFilter> filters;
    QString currentFilter;
    int currentFilterIndex = -1;
    QList<PickerChoice> choices;
    QStringList files;
};

struct PickerResult {
    Q_GADGET
    Q_PROPERTY(int response READ response WRITE setResponse)
    Q_PROPERTY(QStringList uris READ uris WRITE setUris)
    Q_PROPERTY(QStringList pathKeys READ pathKeys WRITE setPathKeys)
    Q_PROPERTY(QMap<QString, QString> choices READ choices WRITE setChoices)
    Q_PROPERTY(int filterIndex READ filterIndex WRITE setFilterIndex)
    Q_PROPERTY(bool writable READ writable WRITE setWritable)
public:
    int response() const { return _response; }
    void setResponse(int response) { _response = response; }
    QStringList uris() const { return _uris; }
    void setUris(const QStringList &uris) { _uris = uris; }
    QStringList pathKeys() const { return _pathKeys; }
    void setPathKeys(const QStringList &pathKeys) { _pathKeys = pathKeys; }
    QMap<QString, QString> choices() const { return _choices; }
    void setChoices(const QMap<QString, QString> &choices) { _choices = choices; }
    int filterIndex() const { return _filterIndex; }
    void setFilterIndex(int filterIndex) { _filterIndex = filterIndex; }
    bool writable() const { return _writable; }
    void setWritable(bool writable) { _writable = writable; }

    // QML cannot assign a JS object to a QMap-typed gadget property; it
    // adds each selected choice through this typed mutator instead.
    Q_INVOKABLE void addChoice(const QString &id, const QString &value)
    {
        _choices.insert(id, value);
    }

private:
    int _response = 2;
    QStringList _uris;
    QStringList _pathKeys;
    QMap<QString, QString> _choices;
    int _filterIndex = -1;
    bool _writable = true;
};

Q_DECLARE_METATYPE(PickerFilterPattern)
Q_DECLARE_METATYPE(QList<PickerFilterPattern>)
Q_DECLARE_METATYPE(PickerFilter)
Q_DECLARE_METATYPE(QList<PickerFilter>)
Q_DECLARE_METATYPE(PickerChoiceOption)
Q_DECLARE_METATYPE(QList<PickerChoiceOption>)
Q_DECLARE_METATYPE(PickerChoice)
Q_DECLARE_METATYPE(QList<PickerChoice>)
Q_DECLARE_METATYPE(PickerRequest)
Q_DECLARE_METATYPE(PickerResult)

// Owned by PortalService and exposed to QML as the single context object
// "pickerSession". present/dismiss go C++ -> QML; settle goes QML -> C++
// (and is the C++ test-driver hook too). The active request is tracked
// here, so a late settle after the presentation ended is inert.
class PickerSession : public QObject {
    Q_OBJECT
public:
    explicit PickerSession(QObject *parent = nullptr);

    bool hasActive() const { return _active; }
    quint64 activeId() const { return _active ? _current.id : 0; }
    const PickerRequest &currentRequest() const { return _current; }

    void presentRequest(const PickerRequest &request);
    void dismissRequest(int id);
    void clearActive(quint64 id);

    Q_INVOKABLE void settle(const PickerResult &result);
    Q_INVOKABLE PickerResult newResult() const;

Q_SIGNALS:
    void present(PickerRequest request);
    void dismiss(int id);
    void settled(PickerResult result);

private:
    PickerRequest _current;
    bool _active = false;
};
