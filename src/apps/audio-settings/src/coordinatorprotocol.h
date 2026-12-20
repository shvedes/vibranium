#pragma once

#include <vb/ipc/reply.h>

#include <QJsonObject>
#include <QString>

#include <optional>

namespace vb::audio::coordinatorprotocol {

QString encodeEqUpdate(const QJsonObject &request);
vb::ipc::Reply parseEqState(const QString &stateJson);
vb::ipc::Reply parseEnvelope(const QString &envelopeJson);
std::optional<QJsonObject> parseStateEvent(const QString &stateJson);

} // namespace vb::audio::coordinatorprotocol
