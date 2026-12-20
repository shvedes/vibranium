#pragma once

// Presentation intent and lifecycle state. The object owns
// the requested intent, the window generation and the latest pending
// Open URI. QML owns the window objects and reports ready(gen),
// failed(gen) and hidden(gen) back; reports for a retired generation
// are ignored. The sink realizes the current intent for the app.

#include <QObject>
#include <QString>

#include <functional>

namespace vb::session {

class Presentation : public QObject {
    Q_OBJECT
    Q_PROPERTY(QString intent READ intent NOTIFY intentChanged)
    Q_PROPERTY(int generation READ generation NOTIFY generationChanged)
    Q_PROPERTY(QString state READ state NOTIFY stateChanged)

public:
    explicit Presentation(QObject *parent = nullptr);
    ~Presentation() override = default;

    QString intent() const { return _intent; }
    int generation() const { return _generation; }
    QString state() const { return _state; }

    using RealizeSink = std::function<void(const QString &intent, int generation)>;
    void setRealizeSink(RealizeSink sink) { _sink = std::move(sink); }

    // Intent transitions. These run only on the GUI thread.
    Q_INVOKABLE bool present();
    Q_INVOKABLE bool hide();
    Q_INVOKABLE QString toggle();
    Q_INVOKABLE void close();

    // Queue the latest Open URI. It is delivered once the generation
    // is visible; a later Open replaces an undelivered one.
    Q_INVOKABLE void requestOpen(const QString &uri);
    QString takePendingOpen();

    // QML observations.
    Q_INVOKABLE void ready(int generation);
    Q_INVOKABLE void failed(int generation);
    Q_INVOKABLE void hidden(int generation);

Q_SIGNALS:
    void intentChanged();
    void generationChanged();
    void stateChanged();
    void readyReported(int generation);

private:
    void setState(const QString &state);
    void realize();

    QString _intent = QStringLiteral("hidden");
    QString _state = QStringLiteral("hidden");
    int _generation = 0;
    QString _pendingOpen;
    RealizeSink _sink;
};

} // namespace vb::session
