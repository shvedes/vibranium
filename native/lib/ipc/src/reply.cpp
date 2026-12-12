#include <vb/ipc/reply.h>

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonValue>

namespace vb::ipc {

namespace {

QByteArray wrap(const char *head, const QByteArray &json, const char *tail)
{
    QByteArray body;
    body.reserve(json.size() + 24);
    body += head;
    body += json;
    body += tail;
    return body;
}

} // namespace

QByteArray encodeId(const QJsonValue &id)
{
    const QByteArray array = QJsonDocument(QJsonArray{id}).toJson(QJsonDocument::Compact);
    return array.mid(1, array.size() - 2);
}

QByteArray Reply::frame(const QJsonValue &id) const
{
    Q_ASSERT(!isEmpty());
    const QByteArray encodedId = encodeId(id);
    QByteArray line;
    line.reserve(_body.size() + encodedId.size() + 16);
    line += "{\"id\":";
    line += encodedId;
    line += ',';
    line.append(_body.constData() + 1, _body.size() - 1);
    line += '\n';
    return line;
}

Reply Reply::ok(const QJsonObject &result)
{
    const QByteArray json = QJsonDocument(result).toJson(QJsonDocument::Compact);
    return Reply(wrap("{\"ok\":true,\"result\":", json, "}"));
}

Reply Reply::okJson(QByteArray resultJson)
{
    if (resultJson.isEmpty())
        resultJson = "{}";
    return Reply(wrap("{\"ok\":true,\"result\":", resultJson, "}"));
}

Reply Reply::fail(const QString &code, const QString &message)
{
    const QJsonObject error{
        {QStringLiteral("code"), code},
        {QStringLiteral("message"), message},
    };
    const QByteArray json = QJsonDocument(error).toJson(QJsonDocument::Compact);
    return Reply(wrap("{\"ok\":false,\"error\":", json, "}"));
}

} // namespace vb::ipc
