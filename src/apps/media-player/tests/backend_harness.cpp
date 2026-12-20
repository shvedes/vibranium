#include "../src/dispatcher.h"

#include <vb/ipc/jsonchannel.h>
#include <vb/ipc/reply.h>
#include <vb/paths/paths.h>

#include <QDir>
#include <QEventLoop>
#include <QGuiApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QSocketNotifier>
#include <QStringList>
#include <QTimer>
#include <QVariantMap>

#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <functional>
#include <unistd.h>

namespace {

int signalPipe[2];

void handleSignal(int)
{
    const int saved = errno;
    const char byte = 1;
    const ssize_t ignored = ::write(signalPipe[1], &byte, 1);
    Q_UNUSED(ignored)
    errno = saved;
}

class ChannelTransport : public DispatcherTransport {
public:
    explicit ChannelTransport(vb::ipc::JsonChannel *channel) : _channel(channel) {}

    void reply(const QJsonValue &id, const vb::ipc::Reply &reply) override
    {
        _channel->send(reply.frame(id));
    }

    void event(const QJsonObject &event) override
    {
        _channel->sendEvent(event);
    }

    void finish() override
    {
        _channel->finish();
    }

private:
    vb::ipc::JsonChannel *_channel;
};

class JsonParityTransport : public DispatcherTransport {
public:
    QJsonValue expectedId;
    bool got = false;
    bool idOk = true;
    QByteArray body;
    std::function<void()> onGot;

    void reply(const QJsonValue &id, const vb::ipc::Reply &reply) override
    {
        if (id != expectedId)
            idOk = false;
        body = reply.body();
        got = true;
        if (onGot)
            onGot();
    }
    void event(const QJsonObject &) override {}
    void finish() override {}
};

class TypedParityTransport : public DispatcherTransport {
public:
    QJsonValue expectedId;
    bool got = false;
    bool idOk = true;
    bool unexpectedReply = false;
    MetaResult result;
    std::function<void()> onGot;

    void reply(const QJsonValue &, const vb::ipc::Reply &) override
    {
        unexpectedReply = true;
        got = true;
        if (onGot)
            onGot();
    }
    void typedReply(const QJsonValue &id, const MetaResult &typed) override
    {
        if (id != expectedId)
            idOk = false;
        result = typed;
        got = true;
        if (onGot)
            onGot();
    }
    void event(const QJsonObject &) override {}
    void finish() override {}
};

QString canonicalJson(const QJsonValue &value)
{
    if (value.isObject()) {
        const QJsonObject object = value.toObject();
        QStringList keys = object.keys();
        keys.sort();
        QStringList parts;
        for (const QString &key : keys) {
            QJsonArray keyArray;
            keyArray.append(key);
            const QByteArray encodedKey = QJsonDocument(keyArray).toJson(QJsonDocument::Compact);
            const QString keyJson = QString::fromUtf8(encodedKey.mid(1, encodedKey.size() - 2));
            parts.append(keyJson + QLatin1Char(':') + canonicalJson(object.value(key)));
        }
        return QLatin1Char('{') + parts.join(QLatin1Char(',')) + QLatin1Char('}');
    }
    if (value.isArray()) {
        const QJsonArray array = value.toArray();
        QStringList parts;
        for (const QJsonValue &item : array)
            parts.append(canonicalJson(item));
        return QLatin1Char('[') + parts.join(QLatin1Char(',')) + QLatin1Char(']');
    }
    QJsonArray wrapper;
    wrapper.append(value);
    const QByteArray encoded = QJsonDocument(wrapper).toJson(QJsonDocument::Compact);
    return QString::fromUtf8(encoded.mid(1, encoded.size() - 2));
}

vb::ipc::Reply replyForMetaResult(const MetaResult &result)
{
    if (const auto *error = std::get_if<BackendError>(&result))
        return vb::ipc::Reply::fail(error->code, error->message);
    return vb::ipc::Reply::ok(metaResultToJsonObject(result));
}

vb::ipc::Reply replyForImageResult(const ImageResult &result)
{
    if (const auto *error = std::get_if<BackendError>(&result))
        return vb::ipc::Reply::fail(error->code, error->message);
    return vb::ipc::Reply::ok(imageResultToJsonObject(result));
}

vb::ipc::Reply replyForMprisResult(const MprisResult &result)
{
    if (const auto *error = std::get_if<BackendError>(&result))
        return vb::ipc::Reply::fail(error->code, error->message);
    return vb::ipc::Reply::ok(mprisResultToJsonObject(result));
}

bool sameMprisSnapshot(const MprisSnapshot &a, const MprisSnapshot &b)
{
    return a.hasStatus == b.hasStatus && a.status == b.status && a.source == b.source
        && a.duration == b.duration && a.position == b.position && a.title == b.title
        && a.artist == b.artist && a.artwork == b.artwork && a.volume == b.volume
        && a.rate == b.rate && a.minRate == b.minRate && a.maxRate == b.maxRate
        && a.next == b.next && a.previous == b.previous && a.seekable == b.seekable;
}

class BatchJsonTransport : public DispatcherTransport {
public:
    QHash<qint64, QByteArray> bodies;
    std::function<void()> onGot;

    void reply(const QJsonValue &id, const vb::ipc::Reply &reply) override
    {
        bodies.insert(id.toVariant().toLongLong(), reply.body());
        if (onGot)
            onGot();
    }
    void event(const QJsonObject &) override {}
    void finish() override {}
};

class BatchTypedTransport : public DispatcherTransport {
public:
    QHash<qint64, MetaResult> results;
    bool unexpectedReply = false;
    std::function<void()> onGot;

    void reply(const QJsonValue &, const vb::ipc::Reply &) override
    {
        unexpectedReply = true;
        if (onGot)
            onGot();
    }
    void typedReply(const QJsonValue &id, const MetaResult &result) override
    {
        results.insert(id.toVariant().toLongLong(), result);
        if (onGot)
            onGot();
    }
    void event(const QJsonObject &) override {}
    void finish() override {}
};

class ImageTypedParityTransport : public DispatcherTransport {
public:
    QJsonValue expectedId;
    bool got = false;
    bool idOk = true;
    bool unexpectedReply = false;
    ImageResult result;
    std::function<void()> onGot;

    void reply(const QJsonValue &, const vb::ipc::Reply &) override
    {
        unexpectedReply = true;
        got = true;
        if (onGot)
            onGot();
    }
    void typedReply(const QJsonValue &id, const ImageResult &typed) override
    {
        if (id != expectedId)
            idOk = false;
        result = typed;
        got = true;
        if (onGot)
            onGot();
    }
    void event(const QJsonObject &) override {}
    void finish() override {}
};

class BatchImageTypedTransport : public DispatcherTransport {
public:
    QHash<qint64, ImageResult> results;
    bool unexpectedReply = false;
    std::function<void()> onGot;

    void reply(const QJsonValue &, const vb::ipc::Reply &) override
    {
        unexpectedReply = true;
        if (onGot)
            onGot();
    }
    void typedReply(const QJsonValue &id, const ImageResult &result) override
    {
        results.insert(id.toVariant().toLongLong(), result);
        if (onGot)
            onGot();
    }
    void event(const QJsonObject &) override {}
    void finish() override {}
};

class MprisTypedParityTransport : public DispatcherTransport {
public:
    QJsonValue expectedId;
    bool got = false;
    bool idOk = true;
    bool unexpectedReply = false;
    MprisResult result;

    void reply(const QJsonValue &, const vb::ipc::Reply &) override
    {
        unexpectedReply = true;
        got = true;
    }
    void typedReply(const QJsonValue &id, const MprisResult &typed) override
    {
        if (id != expectedId)
            idOk = false;
        result = typed;
        got = true;
    }
    void event(const QJsonObject &) override {}
    void finish() override {}
};

int runMetaParity(const QStringList &paths)
{
    JsonParityTransport jsonTransport;
    TypedParityTransport typedTransport;
    Dispatcher jsonDispatcher(&jsonTransport);
    Dispatcher typedDispatcher(&typedTransport);
    const QStringList commands{QStringLiteral("probe"), QStringLiteral("probeFull"),
                               QStringLiteral("statPath")};
    int cases = 0;
    int mismatches = 0;
    int errors = 0;
    qint64 nextId = 1;
    for (const QString &path : paths) {
        for (const QString &cmd : commands) {
            const qint64 jsonId = nextId++;
            const qint64 typedId = nextId++;
            jsonTransport.expectedId = QJsonValue(jsonId);
            jsonTransport.got = false;
            jsonTransport.idOk = true;
            jsonTransport.body.clear();
            typedTransport.expectedId = QJsonValue(typedId);
            typedTransport.got = false;
            typedTransport.idOk = true;
            typedTransport.unexpectedReply = false;

            QEventLoop loop;
            QTimer timer;
            timer.setSingleShot(true);
            QObject::connect(&timer, &QTimer::timeout, &loop, &QEventLoop::quit);
            const auto maybeQuit = [&] {
                if (jsonTransport.got && typedTransport.got)
                    loop.quit();
            };
            jsonTransport.onGot = maybeQuit;
            typedTransport.onGot = maybeQuit;

            QJsonObject request{{QStringLiteral("id"), jsonId},
                                {QStringLiteral("cmd"), cmd},
                                {QStringLiteral("path"), path}};
            const auto meta = fromVariant(cmd, QVariantMap{{QStringLiteral("path"), path}});
            if (!meta) {
                ++mismatches;
                std::printf("MISMATCH %s %s: fromVariant rejected\n",
                            cmd.toUtf8().constData(), path.toUtf8().constData());
                continue;
            }
            jsonDispatcher.handle(request);
            typedDispatcher.handleMeta(typedId, *meta);
            if (!(jsonTransport.got && typedTransport.got)) {
                timer.start(30000);
                loop.exec();
            }

            ++cases;
            const bool complete = jsonTransport.got && typedTransport.got;
            if (!complete || !jsonTransport.idOk || !typedTransport.idOk
                || typedTransport.unexpectedReply) {
                ++mismatches;
                std::printf("MISMATCH %s %s: transport/reply mismatch complete=%d\n",
                            cmd.toUtf8().constData(), path.toUtf8().constData(),
                            int(complete));
                continue;
            }
            const QJsonDocument jsonDoc = QJsonDocument::fromJson(jsonTransport.body);
            const vb::ipc::Reply typedReply = replyForMetaResult(typedTransport.result);
            const QJsonDocument typedDoc = QJsonDocument::fromJson(typedReply.body());
            const QString jsonCanonical = canonicalJson(QJsonValue(jsonDoc.object()));
            const QString typedCanonical = canonicalJson(QJsonValue(typedDoc.object()));
            if (jsonCanonical != typedCanonical) {
                ++mismatches;
                std::printf("MISMATCH %s %s: json=%s typed=%s\n",
                            cmd.toUtf8().constData(), path.toUtf8().constData(),
                            jsonCanonical.toUtf8().constData(),
                            typedCanonical.toUtf8().constData());
            } else if (!jsonDoc.object().value(QStringLiteral("ok")).toBool()) {
                ++errors;
            }
        }
    }

    // Supersession parity: two same-key probe requests handled back to back
    // before the event loop runs. The first must answer superseded on both
    // paths and the second must produce the same canonical reply.
    bool supersedeOk = false;
    if (!paths.isEmpty()) {
        BatchJsonTransport batchJson;
        BatchTypedTransport batchTyped;
        Dispatcher batchJsonDispatcher(&batchJson);
        Dispatcher batchTypedDispatcher(&batchTyped);
        QEventLoop loop;
        QTimer timer;
        timer.setSingleShot(true);
        QObject::connect(&timer, &QTimer::timeout, &loop, &QEventLoop::quit);
        const auto maybeQuit = [&] {
            if (batchJson.bodies.size() >= 2 && batchTyped.results.size() >= 2)
                loop.quit();
        };
        batchJson.onGot = maybeQuit;
        batchTyped.onGot = maybeQuit;
        const qint64 j1 = nextId++;
        const qint64 j2 = nextId++;
        const qint64 t1 = nextId++;
        const qint64 t2 = nextId++;
        const QString path = paths.first();
        const auto meta = fromVariant(QStringLiteral("probe"),
                                      QVariantMap{{QStringLiteral("path"), path}});
        batchJsonDispatcher.handle(QJsonObject{{QStringLiteral("id"), j1},
                                              {QStringLiteral("cmd"), QStringLiteral("probe")},
                                              {QStringLiteral("path"), path}});
        batchJsonDispatcher.handle(QJsonObject{{QStringLiteral("id"), j2},
                                              {QStringLiteral("cmd"), QStringLiteral("probe")},
                                              {QStringLiteral("path"), path}});
        if (meta) {
            batchTypedDispatcher.handleMeta(t1, *meta);
            batchTypedDispatcher.handleMeta(t2, *meta);
        }
        if (batchJson.bodies.size() < 2 || batchTyped.results.size() < 2) {
            timer.start(30000);
            loop.exec();
        }
        if (batchJson.bodies.size() == 2 && batchTyped.results.size() == 2
            && !batchTyped.unexpectedReply && meta) {
            const QJsonObject jsonFirst = QJsonDocument::fromJson(batchJson.bodies.value(j1)).object();
            const QJsonObject jsonSecond = QJsonDocument::fromJson(batchJson.bodies.value(j2)).object();
            const auto typedFirst = batchTyped.results.value(t1);
            const auto typedSecond = batchTyped.results.value(t2);
            const QJsonObject typedFirstObj = QJsonDocument::fromJson(
                replyForMetaResult(typedFirst).body()).object();
            const QJsonObject typedSecondObj = QJsonDocument::fromJson(
                replyForMetaResult(typedSecond).body()).object();
            supersedeOk = jsonFirst.value(QStringLiteral("error")).toObject()
                              .value(QStringLiteral("code")).toString()
                              == QLatin1String("superseded")
                && typedFirstObj.value(QStringLiteral("error")).toObject()
                              .value(QStringLiteral("code")).toString()
                              == QLatin1String("superseded")
                && canonicalJson(QJsonValue(jsonFirst)) == canonicalJson(QJsonValue(typedFirstObj))
                && canonicalJson(QJsonValue(jsonSecond)) == canonicalJson(QJsonValue(typedSecondObj));
        }
        if (!supersedeOk)
            ++mismatches;
    }
    std::printf("META_PARITY cases=%d mismatches=%d errors=%d supersede=%s\n",
                cases, mismatches, errors, supersedeOk ? "ok" : "failed");
    return mismatches == 0 ? 0 : 1;
}

void clearImageryCaches()
{
    const QString root = QDir(QString::fromStdString(vb::paths::vibraniumCache()))
                             .filePath(QStringLiteral("media-player"));
    QDir(root + QStringLiteral("/image-thumbs-v1")).removeRecursively();
    QDir(root + QStringLiteral("/image-tiles-v1")).removeRecursively();
}

QVariantMap imageArgsFor(const QString &cmd, const QString &path)
{
    QVariantMap args;
    args.insert(QStringLiteral("path"), path);
    if (cmd == QLatin1String("imageThumb")) {
        args.insert(QStringLiteral("edge"), 320);
    } else if (cmd == QLatin1String("imagePreview")) {
        args.insert(QStringLiteral("maxW"), 256);
        args.insert(QStringLiteral("maxH"), 256);
    } else if (cmd == QLatin1String("imageTile")) {
        args.insert(QStringLiteral("scale"), 1.0);
        args.insert(QStringLiteral("x"), 0);
        args.insert(QStringLiteral("y"), 0);
        args.insert(QStringLiteral("w"), 32);
        args.insert(QStringLiteral("h"), 32);
    }
    return args;
}

int runImageParity(const QStringList &paths)
{
    JsonParityTransport jsonTransport;
    ImageTypedParityTransport typedTransport;
    Dispatcher jsonDispatcher(&jsonTransport);
    Dispatcher typedDispatcher(&typedTransport);
    const QStringList commands{QStringLiteral("imageInfo"), QStringLiteral("imageThumb"),
                               QStringLiteral("imagePreview"), QStringLiteral("imageTile")};
    int cases = 0;
    int mismatches = 0;
    int errors = 0;
    int hits = 0;
    qint64 nextId = 1;

    const auto runJson = [&](qint64 id, const QJsonObject &base,
                             const QString &cmd) -> bool {
        jsonTransport.expectedId = QJsonValue(id);
        jsonTransport.got = false;
        jsonTransport.idOk = true;
        jsonTransport.body.clear();
        QEventLoop loop;
        QTimer timer;
        timer.setSingleShot(true);
        QObject::connect(&timer, &QTimer::timeout, &loop, &QEventLoop::quit);
        jsonTransport.onGot = [&] { loop.quit(); };
        QJsonObject request = base;
        request.insert(QStringLiteral("id"), id);
        request.insert(QStringLiteral("cmd"), cmd);
        jsonDispatcher.handle(request);
        if (!jsonTransport.got) {
            timer.start(60000);
            loop.exec();
        }
        jsonTransport.onGot = nullptr;
        return jsonTransport.got && jsonTransport.idOk;
    };

    const auto runTyped = [&](qint64 id, const ImageRequest &image) -> bool {
        typedTransport.expectedId = QJsonValue(id);
        typedTransport.got = false;
        typedTransport.idOk = true;
        typedTransport.unexpectedReply = false;
        QEventLoop loop;
        QTimer timer;
        timer.setSingleShot(true);
        QObject::connect(&timer, &QTimer::timeout, &loop, &QEventLoop::quit);
        typedTransport.onGot = [&] { loop.quit(); };
        typedDispatcher.handleImage(id, image);
        if (!typedTransport.got) {
            timer.start(60000);
            loop.exec();
        }
        typedTransport.onGot = nullptr;
        return typedTransport.got && typedTransport.idOk && !typedTransport.unexpectedReply;
    };

    for (const QString &path : paths) {
        for (const QString &cmd : commands) {
            ++cases;
            const QVariantMap args = imageArgsFor(cmd, path);
            const auto image = imageFromVariant(cmd, args);
            if (!image) {
                ++mismatches;
                std::printf("MISMATCH %s %s: fromVariant rejected\n",
                            cmd.toUtf8().constData(), path.toUtf8().constData());
                continue;
            }
            QJsonObject baseRequest;
            for (auto it = args.constBegin(); it != args.constEnd(); ++it)
                baseRequest.insert(it.key(), QJsonValue::fromVariant(it.value()));

            bool caseOk = true;
            for (int round = 0; round < 2; ++round) {
                const bool miss = round == 0;
                if (miss)
                    clearImageryCaches();
                const qint64 jsonId = nextId++;
                const bool jsonGot = runJson(jsonId, baseRequest, cmd);
                if (miss)
                    clearImageryCaches();
                const qint64 typedId = nextId++;
                const bool typedGot = runTyped(typedId, *image);
                if (!jsonGot || !typedGot) {
                    ++mismatches;
                    caseOk = false;
                    std::printf("MISMATCH %s %s %s: transport/reply mismatch json=%d typed=%d\n",
                                cmd.toUtf8().constData(), path.toUtf8().constData(),
                                miss ? "miss" : "hit", int(jsonGot), int(typedGot));
                    continue;
                }
                const QJsonDocument jsonDoc = QJsonDocument::fromJson(jsonTransport.body);
                const vb::ipc::Reply typedReply = replyForImageResult(typedTransport.result);
                const QJsonDocument typedDoc = QJsonDocument::fromJson(typedReply.body());
                const QString jsonCanonical = canonicalJson(QJsonValue(jsonDoc.object()));
                const QString typedCanonical = canonicalJson(QJsonValue(typedDoc.object()));
                if (jsonCanonical != typedCanonical) {
                    ++mismatches;
                    caseOk = false;
                    std::printf("MISMATCH %s %s %s: json=%s typed=%s\n",
                                cmd.toUtf8().constData(), path.toUtf8().constData(),
                                miss ? "miss" : "hit",
                                jsonCanonical.toUtf8().constData(),
                                typedCanonical.toUtf8().constData());
                    continue;
                }
                if (miss && !jsonDoc.object().value(QStringLiteral("ok")).toBool())
                    ++errors;
                if (!miss && jsonDoc.object().value(QStringLiteral("ok")).toBool()
                    && jsonDoc.object().value(QStringLiteral("result")).toObject()
                          .value(QStringLiteral("cached")).toBool())
                    ++hits;
            }
            (void)caseOk;
        }
    }

    // Supersession parity: two same-key imageInfo requests handled back to
    // back before the event loop runs. The first must answer superseded on
    // both paths and the second must produce the same canonical reply.
    bool supersedeOk = false;
    if (!paths.isEmpty()) {
        BatchJsonTransport batchJson;
        BatchImageTypedTransport batchTyped;
        Dispatcher batchJsonDispatcher(&batchJson);
        Dispatcher batchTypedDispatcher(&batchTyped);
        QEventLoop loop;
        QTimer timer;
        timer.setSingleShot(true);
        QObject::connect(&timer, &QTimer::timeout, &loop, &QEventLoop::quit);
        const auto maybeQuit = [&] {
            if (batchJson.bodies.size() >= 2 && batchTyped.results.size() >= 2)
                loop.quit();
        };
        batchJson.onGot = maybeQuit;
        batchTyped.onGot = maybeQuit;
        const qint64 j1 = nextId++;
        const qint64 j2 = nextId++;
        const qint64 t1 = nextId++;
        const qint64 t2 = nextId++;
        const QString path = paths.first();
        const auto image = imageFromVariant(QStringLiteral("imageInfo"),
                                            QVariantMap{{QStringLiteral("path"), path}});
        batchJsonDispatcher.handle(QJsonObject{{QStringLiteral("id"), j1},
                                              {QStringLiteral("cmd"), QStringLiteral("imageInfo")},
                                              {QStringLiteral("path"), path}});
        batchJsonDispatcher.handle(QJsonObject{{QStringLiteral("id"), j2},
                                              {QStringLiteral("cmd"), QStringLiteral("imageInfo")},
                                              {QStringLiteral("path"), path}});
        if (image) {
            batchTypedDispatcher.handleImage(t1, *image);
            batchTypedDispatcher.handleImage(t2, *image);
        }
        if (batchJson.bodies.size() < 2 || batchTyped.results.size() < 2) {
            timer.start(60000);
            loop.exec();
        }
        if (batchJson.bodies.size() == 2 && batchTyped.results.size() == 2
            && !batchTyped.unexpectedReply && image) {
            const QJsonObject jsonFirst = QJsonDocument::fromJson(batchJson.bodies.value(j1)).object();
            const QJsonObject jsonSecond = QJsonDocument::fromJson(batchJson.bodies.value(j2)).object();
            const QJsonObject typedFirstObj = QJsonDocument::fromJson(
                replyForImageResult(batchTyped.results.value(t1)).body()).object();
            const QJsonObject typedSecondObj = QJsonDocument::fromJson(
                replyForImageResult(batchTyped.results.value(t2)).body()).object();
            supersedeOk = jsonFirst.value(QStringLiteral("error")).toObject()
                              .value(QStringLiteral("code")).toString()
                              == QLatin1String("superseded")
                && typedFirstObj.value(QStringLiteral("error")).toObject()
                              .value(QStringLiteral("code")).toString()
                              == QLatin1String("superseded")
                && canonicalJson(QJsonValue(jsonFirst)) == canonicalJson(QJsonValue(typedFirstObj))
                && canonicalJson(QJsonValue(jsonSecond)) == canonicalJson(QJsonValue(typedSecondObj));
        }
        if (!supersedeOk)
            ++mismatches;
    }
    std::printf("IMAGE_PARITY cases=%d mismatches=%d errors=%d hits=%d supersede=%s\n",
                cases, mismatches, errors, hits, supersedeOk ? "ok" : "failed");
    return mismatches == 0 ? 0 : 1;
}

int runMprisParity()
{
    JsonParityTransport jsonTransport;
    MprisTypedParityTransport typedTransport;
    Dispatcher jsonDispatcher(&jsonTransport);
    Dispatcher typedDispatcher(&typedTransport);
    int cases = 0;
    int mismatches = 0;
    qint64 nextId = 1;

    const auto snapshotCase = [&](const QString &name, const QJsonValue &snapshotValue,
                                  bool includeSnapshot) {
        ++cases;
        const qint64 jsonId = nextId++;
        const qint64 typedId = nextId++;
        QJsonObject jsonRequest{{QStringLiteral("id"), jsonId},
                                {QStringLiteral("cmd"), QStringLiteral("mprisPublish")}};
        QVariantMap args;
        if (includeSnapshot) {
            jsonRequest.insert(QStringLiteral("snapshot"), snapshotValue);
            args.insert(QStringLiteral("snapshot"),
                        snapshotValue.isObject()
                            ? QVariant(snapshotValue.toObject().toVariantMap())
                            : snapshotValue.toVariant());
        }
        const MprisRequest fromJsonRequest = mprisFromJson(jsonRequest);
        const MprisRequest fromVariantRequest = mprisFromVariant(args);
        if (!sameMprisSnapshot(fromJsonRequest.snapshot, fromVariantRequest.snapshot)) {
            ++mismatches;
            std::printf("MISMATCH mpris snapshot %s: fromJson != fromVariant\n",
                        name.toUtf8().constData());
        }

        jsonTransport.expectedId = QJsonValue(jsonId);
        jsonTransport.got = false;
        jsonTransport.idOk = true;
        jsonTransport.body.clear();
        typedTransport.expectedId = QJsonValue(typedId);
        typedTransport.got = false;
        typedTransport.idOk = true;
        typedTransport.unexpectedReply = false;

        jsonDispatcher.handle(jsonRequest);
        typedDispatcher.handleMpris(QJsonValue(typedId), fromVariantRequest);

        if (!jsonTransport.got || !typedTransport.got || !jsonTransport.idOk
            || !typedTransport.idOk || typedTransport.unexpectedReply) {
            ++mismatches;
            std::printf("MISMATCH mpris %s: transport/reply mismatch\n",
                        name.toUtf8().constData());
            return;
        }
        const QJsonDocument jsonDoc = QJsonDocument::fromJson(jsonTransport.body);
        const vb::ipc::Reply typedReply = replyForMprisResult(typedTransport.result);
        const QJsonDocument typedDoc = QJsonDocument::fromJson(typedReply.body());
        const QString jsonCanonical = canonicalJson(QJsonValue(jsonDoc.object()));
        const QString typedCanonical = canonicalJson(QJsonValue(typedDoc.object()));
        if (jsonCanonical != typedCanonical) {
            ++mismatches;
            std::printf("MISMATCH mpris %s: json=%s typed=%s\n",
                        name.toUtf8().constData(), jsonCanonical.toUtf8().constData(),
                        typedCanonical.toUtf8().constData());
        }
    };

    QJsonObject fullSnapshot{
        {QStringLiteral("source"), QStringLiteral("file:///tmp/a.mp3")},
        {QStringLiteral("duration"), 8000000},
        {QStringLiteral("position"), 1000000},
        {QStringLiteral("title"), QStringLiteral("Tone")},
        {QStringLiteral("artist"), QStringLiteral("Artist")},
        {QStringLiteral("artwork"), QStringLiteral("file:///tmp/a.png")},
        {QStringLiteral("status"), QStringLiteral("Playing")},
        {QStringLiteral("volume"), 1.0},
        {QStringLiteral("rate"), 1.25},
        {QStringLiteral("minRate"), 0.5},
        {QStringLiteral("maxRate"), 4.0},
        {QStringLiteral("next"), true},
        {QStringLiteral("previous"), false},
        {QStringLiteral("seekable"), true}};
    snapshotCase(QStringLiteral("full"), fullSnapshot, true);
    snapshotCase(QStringLiteral("missing-snapshot"), QJsonValue(QJsonValue::Undefined), false);
    snapshotCase(QStringLiteral("null-snapshot"), QJsonValue(QJsonValue::Null), true);
    snapshotCase(QStringLiteral("empty-snapshot"), QJsonObject{}, true);

    QJsonObject noStatus = fullSnapshot;
    noStatus.remove(QStringLiteral("status"));
    snapshotCase(QStringLiteral("no-status"), noStatus, true);

    QJsonObject mixedTypes{
        {QStringLiteral("status"), 3},
        {QStringLiteral("duration"), QStringLiteral("1234")},
        {QStringLiteral("position"), true},
        {QStringLiteral("volume"), QStringLiteral("0.75")},
        {QStringLiteral("rate"), false},
        {QStringLiteral("next"), QStringLiteral("true")},
        {QStringLiteral("seekable"), 1}};
    snapshotCase(QStringLiteral("mixed-types"), mixedTypes, true);

    QJsonObject negativeSnapshot{
        {QStringLiteral("status"), QStringLiteral("Paused")},
        {QStringLiteral("source"), QStringLiteral("file:///tmp/\u00e9.mp3")},
        {QStringLiteral("duration"), -5},
        {QStringLiteral("position"), -100},
        {QStringLiteral("volume"), -1.0},
        {QStringLiteral("next"), true}};
    snapshotCase(QStringLiteral("negative"), negativeSnapshot, true);

    QJsonObject extraSnapshot = fullSnapshot;
    extraSnapshot.insert(QStringLiteral("extra"), QStringLiteral("ignored"));
    extraSnapshot.insert(QStringLiteral("title"), QStringLiteral("Line 1\nLine 2"));
    snapshotCase(QStringLiteral("extra"), extraSnapshot, true);

    int events = 0;
    const QList<QPair<QString, double>> eventFixtures{
        {QStringLiteral("toggle"), 0.0}, {QStringLiteral("play"), 0.0},
        {QStringLiteral("volume"), 0.75}, {QStringLiteral("seek"), 123456.5}};
    for (const auto &fixture : eventFixtures) {
        const QJsonObject expected{
            {QStringLiteral("event"), QStringLiteral("mprisCommand")},
            {QStringLiteral("action"), fixture.first},
            {QStringLiteral("value"), fixture.second}};
        const QJsonObject actual =
            mprisCommandEventToJsonObject(MprisCommandEvent{fixture.first, fixture.second});
        if (canonicalJson(QJsonValue(actual)) != canonicalJson(QJsonValue(expected))) {
            ++mismatches;
            std::printf("MISMATCH mpris event %s\n", fixture.first.toUtf8().constData());
        }
        ++events;
    }
    std::printf("MPRIS_PARITY cases=%d mismatches=%d events=%d\n", cases, mismatches, events);
    return mismatches == 0 ? 0 : 1;
}

} // namespace

// Test-only stdio backend harness: speaks the original JSON-lines protocol
// so the stdio suites keep working without shipping transport/worker code
// in the app. In-process workers run on the shared bounded pool.
int main(int argc, char **argv)
{
    if (qEnvironmentVariableIsEmpty("QT_QPA_PLATFORM")
        && qEnvironmentVariableIsEmpty("DISPLAY")
        && qEnvironmentVariableIsEmpty("WAYLAND_DISPLAY")) {
        qputenv("QT_QPA_PLATFORM", "offscreen");
    }
    QGuiApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-app-media-player"));
    app.setApplicationVersion(QStringLiteral("1.0"));

    const QStringList arguments = app.arguments();
    const int parityIndex = arguments.indexOf(QStringLiteral("--meta-parity"));
    if (parityIndex >= 0)
        return runMetaParity(arguments.mid(parityIndex + 1));
    const int imageParityIndex = arguments.indexOf(QStringLiteral("--image-parity"));
    if (imageParityIndex >= 0)
        return runImageParity(arguments.mid(imageParityIndex + 1));
    if (arguments.contains(QStringLiteral("--mpris-parity")))
        return runMprisParity();

    if (::pipe2(signalPipe, O_CLOEXEC | O_NONBLOCK) != 0)
        return 1;
    std::signal(SIGINT, handleSignal);
    std::signal(SIGTERM, handleSignal);
    std::signal(SIGPIPE, SIG_IGN);

    vb::ipc::JsonChannel channel;
    if (!channel.valid())
        return 1;

    ChannelTransport transport(&channel);
    Dispatcher dispatcher(&transport);
    channel.received = [&dispatcher](QJsonObject request, qsizetype) {
        dispatcher.handle(std::move(request));
    };
    channel.eof = [&dispatcher] { dispatcher.requestEof(); };
    channel.drained = [&app] { app.quit(); };
    channel.disconnected = [&app] { app.quit(); };

    QSocketNotifier signalNotifier(signalPipe[0], QSocketNotifier::Read);
    QObject::connect(&signalNotifier, &QSocketNotifier::activated, &app, [&] {
        signalNotifier.setEnabled(false);
        channel.abort();
        app.quit();
    });

    channel.sendEvent({
        {QStringLiteral("event"), QStringLiteral("ready")},
        {QStringLiteral("protocol"), 1},
        {QStringLiteral("version"), QStringLiteral("1.0")},
        {QStringLiteral("pid"), double(::getpid())},
        {QStringLiteral("commands"),
         QJsonArray{QStringLiteral("ping"), QStringLiteral("shutdown"),
                     QStringLiteral("setState"), QStringLiteral("cancel"),
                     QStringLiteral("probe"), QStringLiteral("probeFull"),
                     QStringLiteral("statPath"),
                     QStringLiteral("artwork"), QStringLiteral("previewStill"),
                     QStringLiteral("previewExact"),
                     QStringLiteral("previewStrip"), QStringLiteral("previewOverview"),
                     QStringLiteral("mprisPublish"), QStringLiteral("cacheInfo"),
                     QStringLiteral("imageInfo"), QStringLiteral("imageThumb"),
                     QStringLiteral("imagePreview"), QStringLiteral("imageTile"),
                     QStringLiteral("cacheClear"), QStringLiteral("composeExport"),
                     QStringLiteral("exportBegin"), QStringLiteral("exportChunk"),
                     QStringLiteral("exportCommit"), QStringLiteral("exportAbort"),
                     QStringLiteral("encodeTrim")}},
    });

    const int result = app.exec();
    std::signal(SIGINT, SIG_DFL);
    std::signal(SIGTERM, SIG_DFL);
    ::close(signalPipe[0]);
    ::close(signalPipe[1]);
    return result;
}
