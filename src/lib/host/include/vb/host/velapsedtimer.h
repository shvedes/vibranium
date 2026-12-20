#pragma once

// QS ElapsedTimer equivalent. Starts at
// construction; restart* returns the elapsed span and resets.

#include <QElapsedTimer>
#include <QObject>

namespace vb::host {

class VbElapsedTimer : public QObject {
    Q_OBJECT

public:
    explicit VbElapsedTimer(QObject *parent = nullptr);
    ~VbElapsedTimer() override = default;

    // Seconds since construction or the last restart.
    Q_INVOKABLE double elapsed() const;
    // Seconds since the last restart; resets the clock.
    Q_INVOKABLE double restart();
    Q_INVOKABLE qint64 elapsedMs() const;
    Q_INVOKABLE qint64 restartMs();
    Q_INVOKABLE qint64 elapsedNs() const;
    Q_INVOKABLE qint64 restartNs();

private:
    QElapsedTimer _timer;
};

} // namespace vb::host
