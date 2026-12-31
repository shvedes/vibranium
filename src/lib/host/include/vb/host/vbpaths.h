#pragma once

#include <QObject>
#include <QString>

namespace vb::host {

// QML wrapper over vb::paths: the single path resolver for apps and tools.
class VbPaths : public QObject {
    Q_OBJECT
    Q_PROPERTY(QString home READ home CONSTANT)
    Q_PROPERTY(QString configHome READ configHome CONSTANT)
    Q_PROPERTY(QString stateHome READ stateHome CONSTANT)
    Q_PROPERTY(QString cacheHome READ cacheHome CONSTANT)
    Q_PROPERTY(QString dataHome READ dataHome CONSTANT)
    Q_PROPERTY(QString runtimeBase READ runtimeBase CONSTANT)
    Q_PROPERTY(QString vibraniumState READ vibraniumState CONSTANT)
    Q_PROPERTY(QString vibraniumRuntime READ vibraniumRuntime CONSTANT)
    Q_PROPERTY(QString vibraniumCache READ vibraniumCache CONSTANT)
    Q_PROPERTY(QString generationRoot READ generationRoot CONSTANT)
    Q_PROPERTY(QString binRoot READ binRoot CONSTANT)
    Q_PROPERTY(QString libRoot READ libRoot CONSTANT)
    Q_PROPERTY(QString shareRoot READ shareRoot CONSTANT)

public:
    explicit VbPaths(QObject *parent = nullptr);

    static VbPaths *createSingleton();

    QString home() const { return _home; }
    QString configHome() const { return _configHome; }
    QString stateHome() const { return _stateHome; }
    QString cacheHome() const { return _cacheHome; }
    QString dataHome() const { return _dataHome; }
    QString runtimeBase() const { return _runtimeBase; }
    QString vibraniumState() const { return _vibraniumState; }
    QString vibraniumRuntime() const { return _vibraniumRuntime; }
    QString vibraniumCache() const { return _vibraniumCache; }
    QString generationRoot() const { return _generationRoot; }
    QString binRoot() const { return _binRoot; }
    QString libRoot() const { return _libRoot; }
    QString shareRoot() const { return _shareRoot; }

    Q_INVOKABLE QString appState(const QString &appId) const;
    Q_INVOKABLE QString asset(const QString &relative) const;

private:
    QString _home;
    QString _configHome;
    QString _stateHome;
    QString _cacheHome;
    QString _dataHome;
    QString _runtimeBase;
    QString _vibraniumState;
    QString _vibraniumRuntime;
    QString _vibraniumCache;
    QString _generationRoot;
    QString _binRoot;
    QString _libRoot;
    QString _shareRoot;
};

} // namespace vb::host
