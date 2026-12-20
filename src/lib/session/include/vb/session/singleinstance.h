#pragma once

// Single instance per desktop ID per user bus (
// section 1): the bus name is requested with DO_NOT_QUEUE. The
// process that loses the name forwards its argv files as Open (or a
// bare Activate) to the owner and exits 0; nothing is queued behind
// the owner and nothing auto-starts on the forward path, because the
// name being taken proves an owner exists.

#include <QObject>
#include <QString>
#include <QStringList>
#include <QVariantMap>

namespace vb::session {

class SingleInstance : public QObject {
    Q_OBJECT

public:
    enum class Result {
        Acquired,  // this process owns the name
        Forwarded, // another process owned it and received the argv
        Failed,    // no bus, or the forward call itself failed
    };
    Q_ENUM(Result)

    explicit SingleInstance(QObject *parent = nullptr);
    ~SingleInstance() override;

    // Request `busName` with DontQueueService. Acquired keeps the
    // name until release/destruction. NotAcquired is reported
    // through the return of acquire as Failed-with-owner-taken is
    // ambiguous, so acquire returns Acquired or Failed and
    // nameTaken disambiguates.
    Result acquire(const QString &busName);
    bool nameTaken() const { return _nameTaken; }
    bool holdsName() const { return _holdsName; }
    QString busName() const { return _busName; }

    // Forward files (plain paths; converted to file:// URIs) as Open
    // to the current owner of `busName`, or a bare Activate when the
    // list is empty. Waits up to `timeoutMs` for the reply.
    bool forward(const QString &busName, const QStringList &files,
                 const QVariantMap &platformData = {}, int timeoutMs = 5000);

    // acquire, and forward on contention. The losing process must
    // exit 0 right after a Forwarded result.
    Result acquireOrForward(const QString &busName, const QStringList &files,
                            const QVariantMap &platformData = {});

    void release();

Q_SIGNALS:
    // The held name was lost (owner change observed). The process
    // should treat this like a mature single-instance application
    // losing its registration: log and exit.
    void nameLost();

private:
    QString _busName;
    bool _holdsName = false;
    bool _nameTaken = false;
};

} // namespace vb::session
