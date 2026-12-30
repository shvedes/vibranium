#pragma once

// Runtime mediation for the C++ QML component test host (proposal-v5 §4.1).
//
// The host runs against a staged runtime bundle and declared fixture/data
// roots only. No arbitrary checkout or .git path is reachable through
// file: XHR or VbFileView. These are convenience/reproducibility
// boundaries, not a security sandbox: dynamic QML, Qt object introspection
// and process-type bridges remain residual channels and are covered by
// the permanent source-coupling policy check and container isolation.

#include <QNetworkAccessManager>
#include <QQmlNetworkAccessManagerFactory>
#include <QObject>
#include <QStringList>
#include <vector>

namespace vb::qmltest {

// Shared allowlist of canonical absolute directories.
class AllowedRoots {
public:
    void setFromEnv(const char *var);
    void add(const QString &path);
    bool allows(const QString &filePath) const;
    bool empty() const { return _roots.empty(); }
    QStringList roots() const { return _roots; }

private:
    QStringList _roots;           // canonical root paths
    QStringList _lexicalRoots;    // clean absolute root paths (staged symlinks)
};

// QQmlNetworkAccessManagerFactory: permits file: XHR only from allowed
// roots; denies all other schemes except qrc:/data: (Qt's own resources).
class MediatedNetworkFactory : public QQmlNetworkAccessManagerFactory {
public:
    explicit MediatedNetworkFactory(const AllowedRoots *roots) : _roots(roots) {}
    QNetworkAccessManager *create(QObject *parent) override;

private:
    const AllowedRoots *_roots;
};

// Watches a QML object tree for VbFileView instances and clamps every
// path to AllowedRoots. Denied paths are cleared and reported as
// ##KV## mediation.fileview.denied=<path> plus a warning record.
class FileViewGuard : public QObject {
public:
    explicit FileViewGuard(const AllowedRoots *roots, QObject *parent = nullptr);
    void watch(QObject *root);
    int deniedCount() const { return _denied; }
    void resetDenied() { _denied = 0; }

private:
    bool eventFilter(QObject *obj, QEvent *event) override;
    void attach(QObject *obj);
    void enforce(QObject *view);
    void scanChildren(QObject *root);

    const AllowedRoots *_roots;
    QList<QObject *> _watched;
    int _denied = 0;
};

} // namespace vb::qmltest
