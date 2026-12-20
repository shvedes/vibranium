#include "coordinatoradaptor.h"

#include "service.h"

#include <vb/ipc/reply.h>

#include <QJsonDocument>
#include <QJsonObject>

namespace vb::audio {

namespace {

QString failEnvelope(const QString &code, const QString &message)
{
    return QString::fromUtf8(vb::ipc::Reply::fail(code, message).body());
}

QString dispatch(Service *service, const QString &cmd, QJsonObject request)
{
    if (service == nullptr)
        return failEnvelope(QStringLiteral("failed"), QStringLiteral("The audio coordinator is unavailable."));
    request.insert(QStringLiteral("cmd"), cmd);
    const vb::ipc::Reply reply = service->handle(request);
    if (reply.isEmpty())
        return failEnvelope(QStringLiteral("failed"), QStringLiteral("The operation did not complete."));
    return QString::fromUtf8(reply.body());
}

} // namespace

CoordinatorAdaptor::CoordinatorAdaptor(QObject *parent, Service *service)
    : QDBusAbstractAdaptor(parent)
    , _service(service)
{
}

QString CoordinatorAdaptor::GetState()
{
    return _service != nullptr ? _service->stateJson() : QStringLiteral("{}");
}

void CoordinatorAdaptor::Reconcile()
{
    if (_reconcile)
        _reconcile();
}

QString CoordinatorAdaptor::SetEq(const QString &requestJson)
{
    const QJsonDocument doc = QJsonDocument::fromJson(requestJson.toUtf8());
    if (!doc.isObject())
        return failEnvelope(QStringLiteral("invalid-argument"),
                            QStringLiteral("The equalizer request must be a JSON object."));
    QJsonObject request = doc.object();
    request.remove(QStringLiteral("cmd"));
    request.remove(QStringLiteral("id"));
    request.remove(QStringLiteral("interactive"));
    return dispatch(_service, QStringLiteral("eqUpdate"), request);
}

QString CoordinatorAdaptor::SetEqEnabled(bool enabled)
{
    return dispatch(_service, QStringLiteral("eqSetEnabled"),
                    QJsonObject{{QStringLiteral("enabled"), enabled}});
}

QString CoordinatorAdaptor::SetEqOutput(const QString &name, const QString &label)
{
    return dispatch(_service, QStringLiteral("eqSetOutput"),
                    QJsonObject{{QStringLiteral("name"), name}, {QStringLiteral("label"), label}});
}

QString CoordinatorAdaptor::RestartEq()
{
    return dispatch(_service, QStringLiteral("eqRestart"), {});
}

QString CoordinatorAdaptor::PresetList()
{
    return dispatch(_service, QStringLiteral("eqPresetList"), {});
}

QString CoordinatorAdaptor::PresetSave(const QString &name)
{
    return dispatch(_service, QStringLiteral("eqPresetSave"), QJsonObject{{QStringLiteral("name"), name}});
}

QString CoordinatorAdaptor::PresetLoad(const QString &name)
{
    return dispatch(_service, QStringLiteral("eqPresetLoad"), QJsonObject{{QStringLiteral("name"), name}});
}

QString CoordinatorAdaptor::PresetDelete(const QString &name)
{
    return dispatch(_service, QStringLiteral("eqPresetDelete"), QJsonObject{{QStringLiteral("name"), name}});
}

QString CoordinatorAdaptor::PresetImport(const QString &name, const QString &text)
{
    return dispatch(_service, QStringLiteral("eqPresetImport"),
                    QJsonObject{{QStringLiteral("name"), name}, {QStringLiteral("text"), text}});
}

QString CoordinatorAdaptor::PresetExport(const QString &name)
{
    return dispatch(_service, QStringLiteral("eqPresetExport"), QJsonObject{{QStringLiteral("name"), name}});
}

void CoordinatorAdaptor::Attach()
{
    if (_attach)
        _attach();
}

void CoordinatorAdaptor::Detach()
{
    if (_detach)
        _detach();
}

void CoordinatorAdaptor::onServiceEvent(const AudioEvent &event)
{
    if (event.kind != AudioEvent::Kind::EqState)
        return;
    Q_EMIT StateChanged(QString::fromUtf8(QJsonDocument(event.eqState).toJson(QJsonDocument::Compact)));
}

} // namespace vb::audio
