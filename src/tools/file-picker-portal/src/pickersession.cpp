#include "pickersession.h"

PickerSession::PickerSession(QObject *parent)
    : QObject(parent)
{
    qRegisterMetaType<PickerFilterPattern>();
    qRegisterMetaType<QList<PickerFilterPattern>>();
    qRegisterMetaType<PickerFilter>();
    qRegisterMetaType<QList<PickerFilter>>();
    qRegisterMetaType<PickerChoiceOption>();
    qRegisterMetaType<QList<PickerChoiceOption>>();
    qRegisterMetaType<PickerChoice>();
    qRegisterMetaType<QList<PickerChoice>>();
    qRegisterMetaType<PickerRequest>();
    qRegisterMetaType<PickerResult>();
}

void PickerSession::presentRequest(const PickerRequest &request)
{
    _current = request;
    _active = true;
    emit present(request);
}

void PickerSession::dismissRequest(int id)
{
    emit dismiss(id);
}

void PickerSession::clearActive(quint64 id)
{
    if (_active && _current.id == id) {
        _active = false;
        _current = PickerRequest();
    }
}

void PickerSession::settle(const PickerResult &result)
{
    if (!_active)
        return;
    const int id = int(_current.id);
    _active = false;
    _current = PickerRequest();
    // Tell QML to drop the visit before the portal service completes it
    // and presents the next one. A window-initiated finish/dismiss has
    // already cleared its current record, so this is a no-op there; a
    // test-driver settle clears the QML state through the same signal.
    emit dismiss(id);
    emit settled(result);
}

PickerResult PickerSession::newResult() const
{
    return PickerResult();
}
