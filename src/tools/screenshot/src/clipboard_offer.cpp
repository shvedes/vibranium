#include "clipboard_offer.h"

#include "common.h"

#include <QDBusConnection>
#include <QDBusMessage>
#include <QDBusUnixFileDescriptor>
#include <QVariant>

#include <atomic>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <thread>
#include <unistd.h>

namespace vb {

namespace {

constexpr const char *kClipboardService = "org.vibranium.Clipboard";
constexpr const char *kClipboardPath = "/org/vibranium/Clipboard1";
constexpr const char *kClipboardIface = "org.vibranium.Clipboard1";

} // namespace

bool tryOfferClipboard(const QByteArray &pngBytes, QString *detail)
{
    if (pngBytes.isEmpty()) {
        if (detail)
            *detail = QStringLiteral("cannot offer an empty PNG");
        return false;
    }

    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) {
        if (detail)
            *detail = QStringLiteral("session D-Bus is not available (%1)")
                          .arg(bus.lastError().message());
        return false;
    }

    // Presence first: the service activates on demand, and an unowned name
    // must fail fast without a long activation wait.
    QDBusMessage ownerMsg = QDBusMessage::createMethodCall(
        QStringLiteral("org.freedesktop.DBus"), QStringLiteral("/org/freedesktop/DBus"),
        QStringLiteral("org.freedesktop.DBus"), QStringLiteral("NameHasOwner"));
    ownerMsg << QString::fromLatin1(kClipboardService);
    const QDBusMessage ownerReply = bus.call(ownerMsg, QDBus::Block, 3000);
    if (ownerReply.type() == QDBusMessage::ErrorMessage) {
        if (detail)
            *detail = QStringLiteral("NameHasOwner for %1 failed: %2: %3")
                          .arg(QString::fromLatin1(kClipboardService), ownerReply.errorName(),
                               oneLine(ownerReply.errorMessage()));
        return false;
    }
    const bool owned = !ownerReply.arguments().isEmpty()
        && ownerReply.arguments().constFirst().toBool();
    if (!owned) {
        if (detail)
            *detail = QStringLiteral("no owner for %1").arg(QString::fromLatin1(kClipboardService));
        return false;
    }

    int pipeFds[2] = {-1, -1};
    if (::pipe(pipeFds) != 0) {
        if (detail)
            *detail = QStringLiteral("cannot create clipboard pipe: %1")
                          .arg(QString::fromLocal8Bit(std::strerror(errno)));
        return false;
    }
    ::fcntl(pipeFds[0], F_SETFD, FD_CLOEXEC);
    ::fcntl(pipeFds[1], F_SETFD, FD_CLOEXEC);
    const int writeFlags = ::fcntl(pipeFds[1], F_GETFL, 0);
    if (writeFlags >= 0)
        ::fcntl(pipeFds[1], F_SETFL, writeFlags | O_NONBLOCK);

    std::atomic<bool> stop{false};
    const int writeFd = pipeFds[1];
    // Keep SIGPIPE blocked in the writer thread only: a service that rejects
    // the offer early closes the read end, and the writer must see EPIPE.
    sigset_t pipeSet;
    sigset_t oldSet;
    sigemptyset(&pipeSet);
    sigaddset(&pipeSet, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &pipeSet, &oldSet);
    std::thread writer([writeFd, bytes = pngBytes, &stop]() {
        qsizetype offset = 0;
        while (offset < bytes.size() && !stop.load()) {
            const ssize_t n = ::write(writeFd, bytes.constData() + offset,
                                      static_cast<size_t>(bytes.size() - offset));
            if (n > 0) {
                offset += n;
                continue;
            }
            if (n < 0 && errno == EINTR)
                continue;
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                pollfd pfd{writeFd, POLLOUT, 0};
                const int rc = ::poll(&pfd, 1, 100);
                if (rc < 0 && errno != EINTR)
                    break;
                continue;
            }
            break;
        }
        ::close(writeFd);
    });
    pthread_sigmask(SIG_SETMASK, &oldSet, nullptr);

    QDBusUnixFileDescriptor sendFd(pipeFds[0]);
    QDBusMessage reply;
    {
        QDBusMessage message = QDBusMessage::createMethodCall(
            QString::fromLatin1(kClipboardService), QString::fromLatin1(kClipboardPath),
            QString::fromLatin1(kClipboardIface), QStringLiteral("OfferAndSelect"));
        message << QStringLiteral("image/png") << QVariant::fromValue(sendFd);
        reply = bus.call(message, QDBus::Block, 10000);
    }
    stop.store(true);
    if (writer.joinable())
        writer.join();

    if (reply.type() == QDBusMessage::ErrorMessage) {
        if (detail)
            *detail = QStringLiteral("OfferAndSelect failed: %1: %2")
                          .arg(reply.errorName(), oneLine(reply.errorMessage()));
        return false;
    }
    const bool accepted = !reply.arguments().isEmpty()
        && reply.arguments().constFirst().toUInt() != 0;
    if (!accepted && detail)
        *detail = QStringLiteral("clipboard service declined the offer");
    return accepted;
}

} // namespace vb
