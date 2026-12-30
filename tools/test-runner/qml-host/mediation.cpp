#include "mediation.hpp"
#include "vb/host/vfileview.h"

#include <QDir>
#include <QEvent>
#include <QFileInfo>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QUrl>
#include <cstdio>

namespace vb::qmltest {

static QString canonicalPath(const QString &path)
{
    if (path.isEmpty())
        return {};
    const QFileInfo info(path);
    if (!info.exists())
        return QDir::cleanPath(QDir().absoluteFilePath(path));
    return info.canonicalFilePath();
}

void AllowedRoots::setFromEnv(const char *var)
{
    const QByteArray raw = qgetenv(var);
    if (raw.isEmpty())
        return;
    for (const QByteArray &part : raw.split(':')) {
        const QString s = QString::fromLocal8Bit(part).trimmed();
        if (!s.isEmpty())
            add(s);
    }
}

void AllowedRoots::add(const QString &path)
{
    const QString clean = QDir::cleanPath(QDir().absoluteFilePath(path));
    const QString canon = canonicalPath(path);
    if (!clean.isEmpty() && !_lexicalRoots.contains(clean))
        _lexicalRoots.append(clean);
    if (!canon.isEmpty() && !_roots.contains(canon))
        _roots.append(canon);
}

bool AllowedRoots::allows(const QString &filePath) const
{
    if (filePath.isEmpty())
        return false;
    if (_roots.isEmpty() && _lexicalRoots.isEmpty())
        return false;
    // Accept either the lexical path under a declared root (staged
    // bundles contain symlinks into the product tree) or the resolved
    // canonical path under a canonicalised root.
    const QString lexical = QDir::cleanPath(QDir().absoluteFilePath(filePath));
    const QString canon = canonicalPath(filePath);
    const auto under = [](const QString &candidate, const QString &root) {
        return candidate == root || candidate.startsWith(root + QLatin1Char('/'));
    };
    for (const QString &root : _lexicalRoots) {
        if (under(lexical, root))
            return true;
    }
    for (const QString &root : _roots) {
        if (under(canon, root))
            return true;
    }
    return false;
}

namespace {

// Denies a request synchronously with ContentAccessDenied, so QML XHR
// callers see an error rather than hanging or reading outside the bundle.
class DenyingNetworkReply : public QNetworkReply {
public:
    explicit DenyingNetworkReply(const QNetworkRequest &request, QObject *parent)
        : QNetworkReply(parent)
    {
        setRequest(request);
        setUrl(request.url());
        setFinished(true);
        setError(QNetworkReply::ContentAccessDenied,
                 QStringLiteral("qml-host: file URL outside allowed fixture/data roots"));
        emit errorOccurred(QNetworkReply::ContentAccessDenied);
        emit finished();
    }
    void abort() override {}
protected:
    qint64 readData(char *, qint64) override { return -1; }
};

class MediatedNetworkAccessManager : public QNetworkAccessManager {
public:
    explicit MediatedNetworkAccessManager(const AllowedRoots *roots, QObject *parent)
        : QNetworkAccessManager(parent), _roots(roots) {}

protected:
    QNetworkReply *createRequest(Operation op, const QNetworkRequest &request,
                                 QIODevice *outgoingData) override
    {
        const QUrl url = request.url();
        if (url.scheme() == QLatin1String("file")) {
            QString local = url.toLocalFile();
            if (_roots == nullptr || !_roots->allows(local)) {
                local.replace(QLatin1Char('\n'), QLatin1Char(' '));
                std::printf("##KV## mediation.xhr.denied=%s\n", qPrintable(local));
                std::fflush(stdout);
                return new DenyingNetworkReply(request, this);
            }
        } else if (url.scheme() != QLatin1String("qrc")
                   && url.scheme() != QLatin1String("data")) {
            std::printf("##KV## mediation.network.denied=%s\n",
                        qPrintable(url.toString().replace('\n', ' ')));
            std::fflush(stdout);
            return new DenyingNetworkReply(request, this);
        }
        return QNetworkAccessManager::createRequest(op, request, outgoingData);
    }

private:
    const AllowedRoots *_roots;
};

} // namespace

QNetworkAccessManager *MediatedNetworkFactory::create(QObject *parent)
{
    return new MediatedNetworkAccessManager(_roots, parent);
}

FileViewGuard::FileViewGuard(const AllowedRoots *roots, QObject *parent)
    : QObject(parent), _roots(roots)
{
}

void FileViewGuard::watch(QObject *root)
{
    if (root == nullptr)
        return;
    attach(root);
    scanChildren(root);
}

bool FileViewGuard::eventFilter(QObject *obj, QEvent *event)
{
    if (event->type() == QEvent::ChildAdded) {
        auto *childEvent = static_cast<QChildEvent *>(event);
        if (QObject *child = childEvent->child())
            attach(child);
    }
    return false;
}

void FileViewGuard::attach(QObject *obj)
{
    if (obj == nullptr || _watched.contains(obj))
        return;
    _watched.append(obj);
    obj->installEventFilter(this);
    if (qobject_cast<vb::host::VbFileView *>(obj) != nullptr)
        enforce(obj);
}

void FileViewGuard::scanChildren(QObject *root)
{
    const QObjectList children = root->children();
    for (QObject *child : children) {
        attach(child);
        scanChildren(child);
    }
}

void FileViewGuard::enforce(QObject *view)
{
    auto *fv = qobject_cast<vb::host::VbFileView *>(view);
    if (fv == nullptr || _roots == nullptr)
        return;
    QObject::connect(fv, &vb::host::VbFileView::pathChanged, fv, [this, fv] {
        QString next = fv->path();
        if (next.isEmpty() || _roots->allows(next))
            return;
        ++_denied;
        next.replace(QLatin1Char('\n'), QLatin1Char(' '));
        std::printf("##KV## mediation.fileview.denied=%s\n", qPrintable(next));
        std::fflush(stdout);
        // Clamp the view to an inert state; no reads/writes/watches escape.
        fv->setWatchChanges(false);
        fv->setBlockLoading(true);
        fv->setBlockWrites(true);
        fv->setPath(QString());
    });
    QString path = fv->path();
    if (path.isEmpty() || _roots->allows(path))
        return;
    ++_denied;
    path.replace(QLatin1Char('\n'), QLatin1Char(' '));
    std::printf("##KV## mediation.fileview.denied=%s\n", qPrintable(path));
    std::fflush(stdout);
    fv->setWatchChanges(false);
    fv->setBlockLoading(true);
    fv->setBlockWrites(true);
    fv->setPath(QString());
}

} // namespace vb::qmltest
