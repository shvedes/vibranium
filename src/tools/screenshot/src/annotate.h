#pragma once

#include <QByteArray>
#include <QObject>
#include <QString>

namespace vb {

struct AnnotateOutcome {
    enum class Status {
        Saved,
        Cancelled,
        // The Media Player is unavailable (declined or unreachable):
        // delivery continues without annotation.
        Unavailable,
        Failed,
    };

    Status status = Status::Failed;
    QByteArray pngBytes;
    QString detail;
};

// Writes initialPng to tempPath, then annotates it through
// org.vibranium.Annotation1 on the standalone Media Player: Begin
// transfers temp ownership, the edited PNG lands at a staging sibling,
// and Finished settles exactly once. A declined/unreachable Begin is
// Unavailable.
AnnotateOutcome runAnnotate(const QByteArray &initialPng, const QString &tempPath);

// Finished/NameOwnerChanged receiver for the D-Bus flow. Moc'd
// (see the Makefile MOC_OBJ list, the portal receiver pattern).
class AnnotationWaiter : public QObject {
    Q_OBJECT

public:
    explicit AnnotationWaiter(QObject *parent = nullptr);

    QString requestId;
    bool finished = false;
    QString outcome;
    QString path;

public Q_SLOTS:
    void onFinished(const QString &id, const QString &outcomeValue,
                    const QString &pathValue);
    void onNameOwnerChanged(const QString &name, const QString &oldOwner,
                            const QString &newOwner);

Q_SIGNALS:
    void done();

private:
    void settle(const QString &outcomeValue, const QString &pathValue);
};

} // namespace vb
