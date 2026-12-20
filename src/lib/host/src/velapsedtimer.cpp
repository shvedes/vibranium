#include "vb/host/velapsedtimer.h"

namespace vb::host {

VbElapsedTimer::VbElapsedTimer(QObject *parent)
    : QObject(parent)
{
    _timer.start();
}

double VbElapsedTimer::elapsed() const
{
    return double(_timer.nsecsElapsed()) / 1e9;
}

double VbElapsedTimer::restart()
{
    const double value = elapsed();
    _timer.restart();
    return value;
}

qint64 VbElapsedTimer::elapsedMs() const
{
    return _timer.elapsed();
}

qint64 VbElapsedTimer::restartMs()
{
    const qint64 value = _timer.elapsed();
    _timer.restart();
    return value;
}

qint64 VbElapsedTimer::elapsedNs() const
{
    return _timer.nsecsElapsed();
}

qint64 VbElapsedTimer::restartNs()
{
    const qint64 value = _timer.nsecsElapsed();
    _timer.restart();
    return value;
}

} // namespace vb::host
