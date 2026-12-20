#include "vb/session/presentation.h"

#include <QDebug>

namespace vb::session {

Presentation::Presentation(QObject *parent)
    : QObject(parent)
{
}

void Presentation::setState(const QString &state)
{
    if (_state == state)
        return;
    _state = state;
    Q_EMIT stateChanged();
}

void Presentation::realize()
{
    if (_sink)
        _sink(_intent, _generation);
}

bool Presentation::present()
{
    if (_state == QLatin1String("closing") || _state == QLatin1String("exited"))
        return false;
    if (_intent == QLatin1String("visible")) {
        // Already loading or visible: ask the sink to focus an existing
        // window, without starting a new generation.
        realize();
        return true;
    }
    _intent = QStringLiteral("visible");
    ++_generation;
    _state = QStringLiteral("loading");
    Q_EMIT stateChanged();
    Q_EMIT intentChanged();
    Q_EMIT generationChanged();
    realize();
    return true;
}

bool Presentation::hide()
{
    if (_state == QLatin1String("closing") || _state == QLatin1String("exited"))
        return false;
    if (_state == QLatin1String("hidden") && _intent == QLatin1String("hidden"))
        return true;
    // Retire the loading generation and drop anything queued for it.
    _pendingOpen.clear();
    _intent = QStringLiteral("hidden");
    _state = QStringLiteral("hidden");
    Q_EMIT stateChanged();
    Q_EMIT intentChanged();
    realize();
    return true;
}

QString Presentation::toggle()
{
    if (_state == QLatin1String("closing") || _state == QLatin1String("exited"))
        return QStringLiteral("hidden");
    if (_intent == QLatin1String("visible")) {
        hide();
        return QStringLiteral("hidden");
    }
    const bool created = _generation == 0;
    present();
    return created ? QStringLiteral("created") : QStringLiteral("shown");
}

void Presentation::close()
{
    if (_state == QLatin1String("closing") || _state == QLatin1String("exited"))
        return;
    _pendingOpen.clear();
    _intent = QStringLiteral("closing");
    _state = QStringLiteral("closing");
    Q_EMIT stateChanged();
    Q_EMIT intentChanged();
    realize();
}

void Presentation::requestOpen(const QString &uri)
{
    if (uri.isEmpty())
        return;
    if (_state == QLatin1String("closing") || _state == QLatin1String("exited"))
        return;
    _pendingOpen = uri;
    if (_state == QLatin1String("hidden")) {
        present();
        return;
    }
    if (_state == QLatin1String("visible"))
        realize();
}

QString Presentation::takePendingOpen()
{
    const QString uri = _pendingOpen;
    _pendingOpen.clear();
    return uri;
}

void Presentation::ready(int generation)
{
    if (generation != _generation) {
        qDebug() << "vbPresentation: ignored ready for stale generation"
                 << generation << "current" << _generation;
        return;
    }
    if (_state != QLatin1String("loading") || _intent != QLatin1String("visible"))
        return;
    _state = QStringLiteral("visible");
    Q_EMIT stateChanged();
    Q_EMIT readyReported(generation);
    realize();
}

void Presentation::failed(int generation)
{
    if (generation != _generation) {
        qDebug() << "vbPresentation: ignored failed for stale generation"
                 << generation << "current" << _generation;
        return;
    }
    if (_state != QLatin1String("loading"))
        return;
    _pendingOpen.clear();
    _intent = QStringLiteral("hidden");
    _state = QStringLiteral("hidden");
    Q_EMIT stateChanged();
    Q_EMIT intentChanged();
    realize();
}

void Presentation::hidden(int generation)
{
    if (generation != _generation) {
        qDebug() << "vbPresentation: ignored hidden for stale generation"
                 << generation << "current" << _generation;
        return;
    }
    if (_state == QLatin1String("closing")) {
        _intent = QStringLiteral("exited");
        _state = QStringLiteral("exited");
        Q_EMIT stateChanged();
        Q_EMIT intentChanged();
        realize();
        return;
    }
    if (_state == QLatin1String("loading") || _state == QLatin1String("visible")) {
        _pendingOpen.clear();
        _intent = QStringLiteral("hidden");
        _state = QStringLiteral("hidden");
        Q_EMIT stateChanged();
        Q_EMIT intentChanged();
        realize();
    }
}

} // namespace vb::session
