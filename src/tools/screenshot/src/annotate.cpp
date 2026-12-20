#include "annotate.h"

#include "common.h"

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusMessage>
#include <QEventLoop>
#include <QFile>
#include <QImage>

#include <unistd.h>

namespace vb {

namespace {

constexpr const char *kMediaPlayerService = "org.vibranium.MediaPlayer";
constexpr const char *kMediaPlayerPath = "/org/vibranium/MediaPlayer";
constexpr const char *kAnnotationIface = "org.vibranium.Annotation1";

AnnotateOutcome runDbusAnnotate(const QByteArray &initialPng,
                                const QString &tempPath)
{
    AnnotateOutcome outcome;
    const auto unavailable = [&outcome](const QString &why) {
        outcome.status = AnnotateOutcome::Status::Unavailable;
        outcome.detail = why;
        return outcome;
    };

    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return unavailable(QStringLiteral("session D-Bus is not available"));

    QString error;
    if (!writePrivateFile(tempPath, initialPng, &error)) {
        outcome.status = AnnotateOutcome::Status::Failed;
        outcome.detail = QStringLiteral("cannot prepare annotation temp PNG: %1").arg(error);
        return outcome;
    }
    const QString stagingPath = tempPath + QStringLiteral(".saved.png");
    static int sequence = 0;
    const QString requestId =
        QStringLiteral("vb-core-screenshot-%1-%2").arg(qApp->applicationPid()).arg(++sequence);

    AnnotationWaiter waiter;
    waiter.requestId = requestId;
    QEventLoop loop;
    QObject::connect(&waiter, &AnnotationWaiter::done, &loop, &QEventLoop::quit);
    bus.connect(QString::fromLatin1(kMediaPlayerService),
                QString::fromLatin1(kMediaPlayerPath),
                QString::fromLatin1(kAnnotationIface), QStringLiteral("Finished"),
                &waiter, SLOT(onFinished(QString, QString, QString)));
    bus.connect(QStringLiteral("org.freedesktop.DBus"),
                QStringLiteral("/org/freedesktop/DBus"),
                QStringLiteral("org.freedesktop.DBus"),
                QStringLiteral("NameOwnerChanged"), &waiter,
                SLOT(onNameOwnerChanged(QString, QString, QString)));

    QDBusMessage begin = QDBusMessage::createMethodCall(
        QString::fromLatin1(kMediaPlayerService),
        QString::fromLatin1(kMediaPlayerPath),
        QString::fromLatin1(kAnnotationIface), QStringLiteral("Begin"));
    begin.setArguments({requestId, tempPath, stagingPath});
    const QDBusMessage reply = bus.call(begin, QDBus::BlockWithGui, -1);
    if (reply.type() == QDBusMessage::ErrorMessage) {
        QFile::remove(tempPath);
        return unavailable(QStringLiteral("annotation Begin failed: %1")
                            .arg(reply.errorName()));
    }
    const QList<QVariant> args = reply.arguments();
    const bool accepted = args.size() > 0 && args.at(0).toBool();
    if (!accepted) {
        QFile::remove(tempPath);
        const QString reason = args.size() > 1 ? args.at(1).toString() : QString();
        return unavailable(reason.isEmpty() ? QStringLiteral("annotation unavailable")
                                            : reason);
    }

    // Accepted: ownership of tempPath transferred (06 rule 2/4).
    // Wait for the one Finished; a lost owner settles as failed
    // (rule 6) through the waiter's NameOwnerChanged slot.
    loop.exec();
    bus.disconnect(QString::fromLatin1(kMediaPlayerService),
                   QString::fromLatin1(kMediaPlayerPath),
                   QString::fromLatin1(kAnnotationIface), QStringLiteral("Finished"),
                   &waiter, SLOT(onFinished(QString, QString, QString)));
    bus.disconnect(QStringLiteral("org.freedesktop.DBus"),
                   QStringLiteral("/org/freedesktop/DBus"),
                   QStringLiteral("org.freedesktop.DBus"),
                   QStringLiteral("NameOwnerChanged"), &waiter,
                   SLOT(onNameOwnerChanged(QString, QString, QString)));

    if (waiter.outcome == QLatin1String("cancelled")) {
        outcome.status = AnnotateOutcome::Status::Cancelled;
        outcome.detail = QStringLiteral("annotation cancelled in the Media Player");
        return outcome;
    }
    if (waiter.outcome != QLatin1String("saved")) {
        outcome.status = AnnotateOutcome::Status::Failed;
        outcome.detail = QStringLiteral("annotation failed in the Media Player");
        return outcome;
    }

    QFile saved(stagingPath);
    if (!saved.open(QIODevice::ReadOnly)) {
        outcome.status = AnnotateOutcome::Status::Failed;
        outcome.detail = QStringLiteral("annotated PNG cannot be read: %1")
                             .arg(saved.errorString());
        return outcome;
    }
    const QByteArray bytes = saved.readAll();
    saved.close();
    QFile::remove(stagingPath);
    if (QImage::fromData(bytes, "PNG").isNull()) {
        outcome.status = AnnotateOutcome::Status::Failed;
        outcome.detail = QStringLiteral("annotated output is not a valid PNG");
        return outcome;
    }
    outcome.status = AnnotateOutcome::Status::Saved;
    outcome.pngBytes = bytes;
    return outcome;
}

} // namespace

AnnotationWaiter::AnnotationWaiter(QObject *parent)
    : QObject(parent)
{
}

void AnnotationWaiter::settle(const QString &outcomeValue, const QString &pathValue)
{
    if (finished)
        return;
    finished = true;
    outcome = outcomeValue;
    path = pathValue;
    Q_EMIT done();
}

void AnnotationWaiter::onFinished(const QString &id, const QString &outcomeValue,
                                  const QString &pathValue)
{
    if (id != requestId)
        return; // stale completion is rejected (06 rule 4)
    settle(outcomeValue, pathValue);
}

void AnnotationWaiter::onNameOwnerChanged(const QString &name, const QString &,
                                          const QString &newOwner)
{
    if (name == QLatin1String(kMediaPlayerService) && newOwner.isEmpty())
        settle(QStringLiteral("failed"), QString());
}

AnnotateOutcome runAnnotate(const QByteArray &initialPng, const QString &tempPath)
{
    return runDbusAnnotate(initialPng, tempPath);
}

} // namespace vb
