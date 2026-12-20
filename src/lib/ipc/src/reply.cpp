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

Reply::Reply(QByteArray body)
    : _body(std::move(body))
    , _ok(true)
{
}

const QByteArray &Reply::body() const
{
    if (_body.isEmpty() && _ok && _structured) {
        const QByteArray json = QJsonDocument(_result).toJson(QJsonDocument::Compact);
        _body = wrap("{\"ok\":true,\"result\":", json, "}");
    } else if (_body.isEmpty() && _failed) {
        const QJsonObject error{
            {QStringLiteral("code"), _errorCode},
            {QStringLiteral("message"), _errorMessage},
        };
        const QByteArray json = QJsonDocument(error).toJson(QJsonDocument::Compact);
        _body = wrap("{\"ok\":false,\"error\":", json, "}");
    }
    return _body;
}

QByteArray Reply::frame(const QJsonValue &id) const
{
    Q_ASSERT(!isEmpty());
    const QByteArray &encodedBody = body();
    const QByteArray encodedId = encodeId(id);
    QByteArray line;
    line.reserve(encodedBody.size() + encodedId.size() + 16);
    line += "{\"id\":";
    line += encodedId;
    line += ',';
    line.append(encodedBody.constData() + 1, encodedBody.size() - 1);
    line += '\n';
    return line;
}

Reply Reply::ok(const QJsonObject &result)
{
    Reply reply;
    reply._ok = true;
    reply._structured = true;
    reply._result = result;
    return reply;
}

Reply Reply::okJson(QByteArray resultJson)
{
    if (resultJson.isEmpty())
        resultJson = "{}";
    return Reply(wrap("{\"ok\":true,\"result\":", resultJson, "}"));
}

Reply Reply::fail(const QString &code, const QString &message)
{
    Reply reply;
    reply._failed = true;
    reply._errorCode = code;
    reply._errorMessage = message;
    return reply;
}

} // namespace vb::ipc
