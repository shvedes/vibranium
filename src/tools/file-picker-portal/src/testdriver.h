#pragma once

// Test-only window driver (compiled only with VB_TEST_HOOKS; the
// release binary contains none of this - cli/portal-impl asserts the
// driver env name and socket handling are absent from the release
// artifact's strings). A QLocalServer at $VB_PICKER_TEST_DRIVER
// accepts one JSON-lines control connection:
//
// {"cmd":"state"} -> {ok, presented, id, queueSize, pending,
// filterIndex, filters, choices, mode, directory, multiple, title}
// {"cmd":"select","paths":[...],"pathKeys":[...],
// "choices":{id:value},"filterIndex":n}
// -> settle the presented visit through PickerSession::settle with a
// typed PickerResult (the same C++ hook the window's accept path uses)
// {"cmd":"cancel"} -> settle the presented visit with response 1
//
// There is no QML test back door: the driver connects only to
// PortalService (queue state) and PickerSession (request/settle).

#include <QLocalServer>
#include <QObject>
#include <QString>

class PickerSession;
class PortalService;

class PortalTestDriver : public QLocalServer {
    Q_OBJECT
public:
    PortalTestDriver(PortalService *service, PickerSession *session, const QString &path,
                     QObject *parent = nullptr);
    bool listen();

private:
    void onConnection(QLocalSocket *socket);
    void onReadyRead(QLocalSocket *socket, QByteArray *buffer);
    void reply(QLocalSocket *socket, const QJsonObject &object);

    PortalService *_service = nullptr;
    PickerSession *_session = nullptr;
    QString _path;
};
