#include "testdriver.h"

#include "pickersession.h"
#include "portalservice.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocalSocket>
#include <QMetaObject>
#include <QStringList>
#include <QVariant>

namespace {

QStringList stringListFromJson(const QJsonValue &value)
{
    QStringList out;
    for (const QJsonValue &entry : value.toArray())
        out.append(entry.toString());
    return out;
}

} // namespace

PortalTestDriver::PortalTestDriver(PortalService *service, PickerSession *session,
                                   const QString &path, QObject *parent)
    : QLocalServer(parent)
    , _service(service)
    , _session(session)
    , _path(path)
{
    connect(this, &QLocalServer::newConnection, this, [this] {
        while (hasPendingConnections())
            onConnection(nextPendingConnection());
    });
}

bool PortalTestDriver::listen()
{
    QLocalServer::removeServer(_path);
    return QLocalServer::listen(_path);
}

void PortalTestDriver::onConnection(QLocalSocket *socket)
{
    auto *buffer = new QByteArray;
    connect(socket, &QLocalSocket::readyRead, this, [this, socket, buffer] {
        onReadyRead(socket, buffer);
    });
    connect(socket, &QLocalSocket::disconnected, socket, &QObject::deleteLater);
    connect(socket, &QLocalSocket::disconnected, this, [buffer] { delete buffer; });
}

void PortalTestDriver::reply(QLocalSocket *socket, const QJsonObject &object)
{
    socket->write(QJsonDocument(object).toJson(QJsonDocument::Compact) + '\n');
    socket->flush();
}

void PortalTestDriver::onReadyRead(QLocalSocket *socket, QByteArray *buffer)
{
    buffer->append(socket->readAll());
    int at;
    while ((at = buffer->indexOf('\n')) >= 0) {
        const QByteArray line = buffer->left(at).trimmed();
        buffer->remove(0, at + 1);
        if (line.isEmpty())
            continue;
        QJsonParseError error;
        const QJsonDocument document = QJsonDocument::fromJson(line, &error);
        QJsonObject out;
        out.insert(QStringLiteral("ok"), false);
        if (error.error != QJsonParseError::NoError || !document.isObject()) {
            reply(socket, out);
            continue;
        }
        const QJsonObject cmd = document.object();
        const QString name = cmd.value(QStringLiteral("cmd")).toString();
        if (name == QLatin1String("state")) {
            out.insert(QStringLiteral("ok"), true);
            out.insert(QStringLiteral("presented"), _service->presentedId() != 0);
            out.insert(QStringLiteral("id"), double(_service->presentedId()));
            out.insert(QStringLiteral("queueSize"), _service->queuedCount());
            out.insert(QStringLiteral("pending"), _service->hasPending());
            if (_session != nullptr && _session->hasActive()) {
                const PickerRequest request = _session->currentRequest();
                QString mode = QStringLiteral("open");
                if (request.method == QLatin1String("SaveFile"))
                    mode = QStringLiteral("save");
                else if (request.method == QLatin1String("SaveFiles"))
                    mode = QStringLiteral("savefiles");
                else if (request.directory)
                    mode = QStringLiteral("folder");
                QStringList filters;
                for (const PickerFilter &filter : request.filters)
                    filters.append(filter.name);
                if (filters.isEmpty())
                    filters.append(QStringLiteral("All files"));
                const int maxIndex = qMax(0, int(filters.size()) - 1);
                const int filterIndex = qBound(0, request.currentFilterIndex, maxIndex);
                QStringList choices;
                for (const PickerChoice &choice : request.choices)
                    choices.append(choice.id);
                out.insert(QStringLiteral("presented"), true);
                out.insert(QStringLiteral("id"), double(request.id));
                out.insert(QStringLiteral("mode"), mode);
                out.insert(QStringLiteral("directory"),
                           request.directory || mode == QLatin1String("folder")
                               || mode == QLatin1String("savefiles"));
                out.insert(QStringLiteral("filterIndex"), filterIndex);
                out.insert(QStringLiteral("filters"), QJsonArray::fromStringList(filters));
                out.insert(QStringLiteral("choices"), QJsonArray::fromStringList(choices));
                out.insert(QStringLiteral("multiple"), request.multiple);
                out.insert(QStringLiteral("title"), request.title);
            } else {
                out.insert(QStringLiteral("mode"), QString());
                out.insert(QStringLiteral("directory"), false);
                out.insert(QStringLiteral("filterIndex"), -1);
                out.insert(QStringLiteral("filters"), QJsonArray());
                out.insert(QStringLiteral("choices"), QJsonArray());
                out.insert(QStringLiteral("multiple"), false);
                out.insert(QStringLiteral("title"), QString());
            }
            reply(socket, out);
            continue;
        }
        if (name == QLatin1String("select")) {
            if (_session == nullptr || !_session->hasActive()) {
                reply(socket, out);
                continue;
            }
            PickerResult result;
            result.setResponse(0);
            result.setUris(stringListFromJson(cmd.value(QStringLiteral("paths"))));
            result.setPathKeys(stringListFromJson(cmd.value(QStringLiteral("pathKeys"))));
            const QJsonObject choiceObject = cmd.value(QStringLiteral("choices")).toObject();
            QMap<QString, QString> choices;
            for (auto it = choiceObject.begin(); it != choiceObject.end(); ++it)
                choices.insert(it.key(), it.value().toString());
            result.setChoices(choices);
            result.setFilterIndex(cmd.value(QStringLiteral("filterIndex")).toInt(-1));
            result.setWritable(true);
            _session->settle(result);
            out.insert(QStringLiteral("ok"), true);
            reply(socket, out);
            continue;
        }
        if (name == QLatin1String("cancel")) {
            if (_session == nullptr || !_session->hasActive()) {
                reply(socket, out);
                continue;
            }
            PickerResult result;
            result.setResponse(1);
            _session->settle(result);
            out.insert(QStringLiteral("ok"), true);
            reply(socket, out);
            continue;
        }
        reply(socket, out);
    }
}
