#pragma once

#include <QByteArray>
#include <QJsonObject>
#include <QString>

namespace vb::ipc {

QByteArray encodeId(const QJsonValue &id);

// A response body: one complete JSON object without the `id` field.
//
// Handlers return a Reply instead of QJsonObject so a listing of tens of
// thousands of entries can be encoded straight into its final bytes. Building
// a QJsonObject tree and then serializing it costs roughly ten times more
// than appending the same JSON by hand, and it allocates two copies of every
// string. Small replies still use QJsonObject, which keeps the common command
// handlers short and obviously correct.
//
// Bodies always start with '{' and are valid compact JSON. The scheduler adds
// the request id when it frames the reply, on the worker that produced it.
class Reply {
public:
    Reply() = default;

    // {"ok":true,"result":<result>}
    static Reply ok(const QJsonObject &result = {});

    // {"ok":true,"result":<resultJson>}; resultJson must be one JSON value.
    static Reply okJson(QByteArray resultJson);

    // {"ok":false,"error":{"code":...,"message":...}}
    static Reply fail(const QString &code, const QString &message);

    const QByteArray &body() const;
    bool isEmpty() const { return !_ok && !_failed && _body.isEmpty(); }
    bool isOk() const { return _ok; }
    bool hasStructuredResult() const { return _ok && _structured; }
    const QJsonObject &resultObject() const { return _result; }
    const QString &errorCode() const { return _errorCode; }
    const QString &errorMessage() const { return _errorMessage; }
    QByteArray frame(const QJsonValue &id) const;

private:
    explicit Reply(QByteArray body);
    mutable QByteArray _body;
    bool _ok = false;
    bool _failed = false;
    bool _structured = false;
    QJsonObject _result;
    QString _errorCode;
    QString _errorMessage;
};

} // namespace vb::ipc
