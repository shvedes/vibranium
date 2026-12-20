#include "coordinatorprotocol.h"

#include <QJsonDocument>
#include <QJsonValue>

namespace vb::audio::coordinatorprotocol {

QString encodeEqUpdate(const QJsonObject &request)
{
    QJsonObject args = request;
    args.remove(QStringLiteral("id"));
    args.remove(QStringLiteral("cmd"));
    args.remove(QStringLiteral("interactive"));
    return QString::fromUtf8(QJsonDocument(args).toJson(QJsonDocument::Compact));
}

vb::ipc::Reply parseEqState(const QString &stateJson)
{
    const QJsonDocument document = QJsonDocument::fromJson(stateJson.toUtf8());
    if (!document.isObject())
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                    QStringLiteral("Equalizer service unavailable"));
    return vb::ipc::Reply::ok(document.object());
}

vb::ipc::Reply parseEnvelope(const QString &envelopeJson)
{
    const QJsonDocument document = QJsonDocument::fromJson(envelopeJson.toUtf8());
    if (!document.isObject())
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                    QStringLiteral("Equalizer service unavailable"));
    const QJsonObject envelope = document.object();
    if (envelope.value(QStringLiteral("ok")).toBool())
        return vb::ipc::Reply::ok(envelope.value(QStringLiteral("result")).toObject());
    const QJsonObject error = envelope.value(QStringLiteral("error")).toObject();
    const QString code = error.value(QStringLiteral("code")).toString();
    const QString message = error.value(QStringLiteral("message")).toString();
    return vb::ipc::Reply::fail(code.isEmpty() ? QStringLiteral("failed") : code,
                                message.isEmpty() ? QStringLiteral("The operation failed") : message);
}

std::optional<QJsonObject> parseStateEvent(const QString &stateJson)
{
    const QJsonDocument document = QJsonDocument::fromJson(stateJson.toUtf8());
    if (!document.isObject())
        return std::nullopt;
    return document.object();
}

} // namespace vb::audio::coordinatorprotocol
