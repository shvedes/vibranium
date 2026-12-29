#include "../src/backend_main.h"

#include "../src/backendtypes.h"
#include "../src/dispatcher.h"
#include "../src/fsbackend.h"

#include <QCoreApplication>
#include <QDir>
#include <QEventLoop>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>
#include <QMutex>
#include <QStandardPaths>
#include <QTimer>
#include <QVariantMap>

#include <cstdio>
#include <cstring>

namespace {

QString idKey(const QJsonValue &id)
{
    if (id.isString())
        return id.toString();
    if (id.isDouble())
        return QString::number(qint64(id.toDouble()));
    return QString();
}

QString canonicalJson(const QJsonValue &value, bool statOps = false)
{
    if (value.isObject()) {
        const QJsonObject object = value.toObject();
        QStringList keys = object.keys();
        keys.sort();
        QString out = QStringLiteral("{");
        for (qsizetype i = 0; i < keys.size(); ++i) {
            if (i > 0)
                out += QLatin1Char(',');
            const QString &key = keys.at(i);
            out += canonicalJson(QJsonValue(key), statOps);
            out += QLatin1Char(':');
            // Free space is live system state: concurrent writers between
            // the two replay paths must not read as a serialization mismatch.
            if (key == QLatin1String("freeBytes")
                || key == QLatin1String("totalBytes")) {
                out += QLatin1Char('0');
                continue;
            }
            if (statOps
                && (key == QLatin1String("durationMs")
                    || key == QLatin1String("averageBytesPerSecond")
                    || key == QLatin1String("elapsedMs")
                    || key == QLatin1String("bytesPerSecond")
                    || key == QLatin1String("inode")
                    || key == QLatin1String("created")
                    || key == QLatin1String("modified")
                    || key == QLatin1String("accessed")
                    || (key == QLatin1String("deleted")
                        && object.contains(QStringLiteral("trashPath")))))
                out += QLatin1Char('0');
            else
                out += canonicalJson(object.value(key), statOps);
        }
        out += QLatin1Char('}');
        return out;
    }
    if (value.isArray()) {
        const QJsonArray array = value.toArray();
        QString out = QStringLiteral("[");
        for (qsizetype i = 0; i < array.size(); ++i) {
            if (i > 0)
                out += QLatin1Char(',');
            out += canonicalJson(array.at(i), statOps);
        }
        out += QLatin1Char(']');
        return out;
    }
    const QByteArray encoded =
        QJsonDocument(QJsonArray{value}).toJson(QJsonDocument::Compact);
    return QString::fromUtf8(encoded.mid(1, encoded.size() - 2));
}

struct PathResult {
    QVector<QVector<QJsonObject>> responses;
    QString error;
};

bool runListingPath(bool typed, const QVector<QJsonObject> &fixtures, PathResult *result)
{
    QVector<QJsonObject> serviceEvents;
    FsBackend backend(
        [](const QJsonObject &) {},
        [&serviceEvents](const ListingServiceEvent &event) {
            serviceEvents.append(listingServiceEventToJsonObject(event));
        });

    QEventLoop *currentLoop = nullptr;
    bool gotTerminal = false;
    QString expectedKey;
    QVector<QJsonObject> currentLines;
    const auto captureLine = [&](const QByteArray &line) {
        const QJsonDocument document = QJsonDocument::fromJson(line);
        if (!document.isObject())
            return;
        const QJsonObject object = document.object();
        currentLines.append(object);
        if (!object.contains(QStringLiteral("event"))
            && idKey(object.value(QStringLiteral("id"))) == expectedKey) {
            gotTerminal = true;
            if (currentLoop != nullptr)
                currentLoop->quit();
        }
    };

    Dispatcher::ListingReplySink listingReply;
    Dispatcher::ListingBatchSink listingBatch;
    if (typed) {
        listingReply = [&captureLine](const QJsonValue &id,
                                      const ListingCommandResult &reply) {
            captureLine(listingCommandResultToReply(reply).frame(id));
        };
        listingBatch = [&captureLine](const ListingBatchEvent &event) {
            captureLine(listingBatchEventJsonLine(event));
        };
    }
    Dispatcher dispatcher(backend,
        [&captureLine](QByteArray line) { captureLine(line); },
        [] {},
        std::move(listingReply), std::move(listingBatch));

    for (const QJsonObject &fixture : fixtures) {
        QJsonObject request = fixture;
        const QString from = request.value(QStringLiteral("_from")).toString();
        if (!from.isEmpty()) {
            request.remove(QStringLiteral("_from"));
            QJsonObject previousResult;
            for (const auto &fixtureLines : std::as_const(result->responses)) {
                for (const QJsonObject &line : fixtureLines) {
                    if (line.contains(QStringLiteral("result"))
                        && idKey(line.value(QStringLiteral("id"))) == idKey(QJsonValue(from))) {
                        previousResult = line.value(QStringLiteral("result")).toObject();
                    }
                }
            }
            request.insert(QStringLiteral("cursor"),
                           previousResult.value(QStringLiteral("cursor")));
            request.insert(QStringLiteral("snapshot"),
                           previousResult.value(QStringLiteral("snapshot")));
        }
        const QString command = request.value(QStringLiteral("cmd")).toString();
        const QJsonValue id = request.value(QStringLiteral("id"));
        expectedKey = idKey(id);
        gotTerminal = false;
        currentLines.clear();
        QEventLoop loop;
        QTimer timeout;
        timeout.setSingleShot(true);
        QObject::connect(&timeout, &QTimer::timeout, &loop, &QEventLoop::quit);
        currentLoop = &loop;
        timeout.start(15000);

        if (typed) {
            const QVariantMap args = request.toVariantMap();
            const auto typedRequest = listingCommandFromVariant(command, args);
            if (!typedRequest) {
                result->error = QStringLiteral("typed adapter rejected fixture %1").arg(expectedKey);
                return false;
            }
            dispatcher.submitListing(id, *typedRequest, listingRequestWireSize(*typedRequest));
        } else {
            const qsizetype wireBytes =
                QJsonDocument(request).toJson(QJsonDocument::Compact).size();
            dispatcher.submit(request, wireBytes);
        }
        loop.exec();
        currentLoop = nullptr;
        timeout.stop();
        if (!gotTerminal) {
            result->error = QStringLiteral("timed out waiting for fixture %1").arg(expectedKey);
            return false;
        }
        result->responses.append(currentLines);
    }
    if (!serviceEvents.isEmpty()) {
        result->error = QStringLiteral("unexpected watcher event during the read-only parity run");
        return false;
    }
    dispatcher.stop();
    return true;
}

QJsonObject baseRequest(const QString &command, const QJsonValue &id)
{
    return QJsonObject{{QStringLiteral("id"), id},
                       {QStringLiteral("cmd"), command},
                       {QStringLiteral("interactive"), true}};
}

QVector<QJsonObject> parityFixtures(const QString &root, const QString &missing,
                                    const QString &filePath)
{
    QVector<QJsonObject> fixtures;

    QJsonObject full = baseRequest(QStringLiteral("list"), QStringLiteral("full"));
    full.insert(QStringLiteral("path"), root);
    full.insert(QStringLiteral("showHidden"), false);
    fixtures.append(full);

    QJsonObject hidden = baseRequest(QStringLiteral("list"), QStringLiteral("hidden"));
    hidden.insert(QStringLiteral("path"), root);
    hidden.insert(QStringLiteral("showHidden"), true);
    fixtures.append(hidden);

    QJsonObject ordered = baseRequest(QStringLiteral("list"), QStringLiteral("ordered"));
    ordered.insert(QStringLiteral("path"), root);
    ordered.insert(QStringLiteral("showHidden"), true);
    ordered.insert(QStringLiteral("sortKey"), QStringLiteral("size"));
    ordered.insert(QStringLiteral("sortDescending"), true);
    ordered.insert(QStringLiteral("foldersFirst"), true);
    ordered.insert(QStringLiteral("hiddenLast"), true);
    ordered.insert(QStringLiteral("minSize"), 0);
    ordered.insert(QStringLiteral("maxSize"), 1000000);
    ordered.insert(QStringLiteral("filterPatterns"),
                   QJsonArray{QJsonObject{{QStringLiteral("type"), 2},
                                          {QStringLiteral("pattern"), QStringLiteral("*.txt")}}});
    fixtures.append(ordered);

    QJsonObject page1 = baseRequest(QStringLiteral("list"), QStringLiteral("page1"));
    page1.insert(QStringLiteral("path"), root);
    page1.insert(QStringLiteral("limit"), 2);
    fixtures.append(page1);

    QJsonObject page2 = baseRequest(QStringLiteral("list"), QStringLiteral("page2"));
    page2.insert(QStringLiteral("path"), root);
    page2.insert(QStringLiteral("limit"), 2);
    page2.insert(QStringLiteral("_from"), QStringLiteral("page1"));
    fixtures.append(page2);

    QJsonObject stream = baseRequest(QStringLiteral("list"), 7);
    stream.insert(QStringLiteral("path"), root + QStringLiteral("/stream"));
    stream.insert(QStringLiteral("stream"), true);
    fixtures.append(stream);

    QJsonObject missingRequest = baseRequest(QStringLiteral("list"), QStringLiteral("missing"));
    missingRequest.insert(QStringLiteral("path"), missing);
    fixtures.append(missingRequest);

    QJsonObject notDirectory = baseRequest(QStringLiteral("list"), QStringLiteral("notdir"));
    notDirectory.insert(QStringLiteral("path"), filePath);
    fixtures.append(notDirectory);

    QJsonObject badKey = baseRequest(QStringLiteral("list"), QStringLiteral("badkey"));
    badKey.insert(QStringLiteral("pathKey"), QStringLiteral("!!!"));
    fixtures.append(badKey);

    QJsonObject relative = baseRequest(QStringLiteral("list"), QStringLiteral("relative"));
    relative.insert(QStringLiteral("path"), QStringLiteral("relative/path"));
    fixtures.append(relative);

    QJsonObject stale = baseRequest(QStringLiteral("list"), QStringLiteral("stale"));
    stale.insert(QStringLiteral("path"), root);
    stale.insert(QStringLiteral("cursor"), QStringLiteral("!!!"));
    stale.insert(QStringLiteral("snapshot"), QStringLiteral("wrong"));
    fixtures.append(stale);

    QJsonObject objectPath = baseRequest(QStringLiteral("list"), QStringLiteral("objectpath"));
    objectPath.insert(QStringLiteral("path"),
                      QJsonObject{{QStringLiteral("path"), root}});
    fixtures.append(objectPath);

    QJsonObject unwatch = baseRequest(QStringLiteral("unwatch"), QStringLiteral("unwatch"));
    unwatch.insert(QStringLiteral("watchSlot"), QStringLiteral("parity"));
    fixtures.append(unwatch);

    return fixtures;
}

void resetStatTree(const QString &root)
{
    QDir rootDir(root);
    if (rootDir.exists())
        rootDir.removeRecursively();
    QDir().mkpath(root + QStringLiteral("/dir"));
    const auto write = [](const QString &path, const QByteArray &data) {
        QFile file(path);
        if (file.open(QIODevice::WriteOnly))
            file.write(data);
    };
    write(root + QStringLiteral("/a.txt"), QByteArrayLiteral("alpha\n"));
    write(root + QStringLiteral("/b.log"), QByteArrayLiteral("beta\n"));
    write(root + QStringLiteral("/dir/nested.txt"), QByteArrayLiteral("nested\n"));
    write(root + QStringLiteral("/dir/a.txt"), QByteArrayLiteral("inside\n"));
    const QString trash = QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation)
        + QStringLiteral("/Trash");
    QDir trashDir(trash);
    if (trashDir.exists())
        trashDir.removeRecursively();
}

QVector<QJsonObject> statParityFixtures(const QString &root)
{
    QVector<QJsonObject> fixtures;
    const QString a = root + QStringLiteral("/a.txt");
    const QString b = root + QStringLiteral("/b.log");
    const QString dir = root + QStringLiteral("/dir");
    const QString nested = dir + QStringLiteral("/nested.txt");
    const QString newDir = root + QStringLiteral("/newfolder");
    const QString newFile = newDir + QStringLiteral("/new.txt");
    const QString renamed = newDir + QStringLiteral("/renamed.txt");
    const QString copied = dir + QStringLiteral("/a (2).txt");
    const QString trash = QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation)
        + QStringLiteral("/Trash");
    const QString trashFiles = trash + QStringLiteral("/files");

    const auto add = [&fixtures](const QString &command, const QString &id,
                                 const QJsonObject &fields = {}) {
        QJsonObject request = baseRequest(command, id);
        for (auto it = fields.constBegin(); it != fields.constEnd(); ++it)
            request.insert(it.key(), it.value());
        fixtures.append(request);
    };

    add(QStringLiteral("stat"), QStringLiteral("stat-file"),
        {{QStringLiteral("path"), a}});
    add(QStringLiteral("stat"), QStringLiteral("stat-dir"),
        {{QStringLiteral("path"), dir}, {QStringLiteral("countChildren"), true}});
    add(QStringLiteral("stat"), QStringLiteral("stat-missing"),
        {{QStringLiteral("path"), root + QStringLiteral("/missing")}});
    add(QStringLiteral("stat"), QStringLiteral("stat-bad-key"),
        {{QStringLiteral("pathKey"), QStringLiteral("!!!")}});
    add(QStringLiteral("stat"), QStringLiteral("stat-object"),
        {{QStringLiteral("path"), QJsonObject{{QStringLiteral("path"), a}}}});

    add(QStringLiteral("capabilities"), QStringLiteral("caps-dir"),
        {{QStringLiteral("path"), dir}});
    add(QStringLiteral("capabilities"), QStringLiteral("caps-file"),
        {{QStringLiteral("path"), a}});
    add(QStringLiteral("capabilities"), QStringLiteral("caps-missing"),
        {{QStringLiteral("path"), root + QStringLiteral("/missing")}});

    add(QStringLiteral("usage"), QStringLiteral("usage-dir"),
        {{QStringLiteral("path"), dir}});
    add(QStringLiteral("usage"), QStringLiteral("usage-file"),
        {{QStringLiteral("path"), a}});
    add(QStringLiteral("usage"), QStringLiteral("usage-remote"),
        {{QStringLiteral("path"), QStringLiteral("smb://example.invalid/share")}});

    add(QStringLiteral("mkdir"), QStringLiteral("mkdir"),
        {{QStringLiteral("path"), newDir}});
    add(QStringLiteral("mkdir"), QStringLiteral("mkdir-existing"),
        {{QStringLiteral("path"), newDir}});
    add(QStringLiteral("newFile"), QStringLiteral("new-file"),
        {{QStringLiteral("path"), newFile}});
    add(QStringLiteral("rename"), QStringLiteral("rename"),
        {{QStringLiteral("path"), newFile}, {QStringLiteral("name"), QStringLiteral("renamed.txt")}});
    add(QStringLiteral("rename"), QStringLiteral("rename-bad"),
        {{QStringLiteral("path"), renamed}, {QStringLiteral("name"), QStringLiteral("../escape")}});
    add(QStringLiteral("setExecutable"), QStringLiteral("set-exec-on"),
        {{QStringLiteral("path"), a}, {QStringLiteral("executable"), true}});
    add(QStringLiteral("setExecutable"), QStringLiteral("set-exec-dir"),
        {{QStringLiteral("path"), dir}, {QStringLiteral("executable"), true}});

    add(QStringLiteral("conflicts"), QStringLiteral("conflicts"),
        {{QStringLiteral("destination"), dir},
         {QStringLiteral("sources"), QJsonArray{a, b}}});
    add(QStringLiteral("conflicts"), QStringLiteral("conflicts-bad"),
        {{QStringLiteral("destination"), root + QStringLiteral("/missing")},
         {QStringLiteral("sources"), QJsonArray{a}}});

    add(QStringLiteral("copy"), QStringLiteral("copy"),
        {{QStringLiteral("sources"), QJsonArray{a}}, {QStringLiteral("destination"), dir}});
    add(QStringLiteral("move"), QStringLiteral("move"),
        {{QStringLiteral("sources"), QJsonArray{nested}}, {QStringLiteral("destination"), root}});

    add(QStringLiteral("trash"), QStringLiteral("trash"),
        {{QStringLiteral("paths"), QJsonArray{root + QStringLiteral("/nested.txt")}}});
    add(QStringLiteral("trashList"), QStringLiteral("trash-list"));
    add(QStringLiteral("restoreTrash"), QStringLiteral("restore"),
        {{QStringLiteral("paths"), QJsonArray{trashFiles + QStringLiteral("/nested.txt")}}});
    add(QStringLiteral("trashList"), QStringLiteral("trash-list-empty"));
    add(QStringLiteral("newFile"), QStringLiteral("new-file-empty"),
        {{QStringLiteral("path"), root + QStringLiteral("/empty-me.txt")}});
    add(QStringLiteral("trash"), QStringLiteral("trash-empty-me"),
        {{QStringLiteral("paths"), QJsonArray{root + QStringLiteral("/empty-me.txt")}}});
    add(QStringLiteral("emptyTrash"), QStringLiteral("empty-trash"));
    add(QStringLiteral("trash"), QStringLiteral("trash-admin"),
        {{QStringLiteral("paths"), QJsonArray{QStringLiteral("/run/vibranium/admin/foo")}}});

    add(QStringLiteral("delete"), QStringLiteral("delete-mix"),
        {{QStringLiteral("paths"), QJsonArray{copied, root + QStringLiteral("/missing")}}});
    add(QStringLiteral("delete"), QStringLiteral("delete-empty"),
        {{QStringLiteral("paths"), QJsonArray{}}});
    add(QStringLiteral("delete"), QStringLiteral("delete-bad-object"),
        {{QStringLiteral("paths"), QJsonArray{QJsonObject{{QStringLiteral("pathKey"), QStringLiteral("!!!")}}}}});
    add(QStringLiteral("copy"), QStringLiteral("copy-empty"),
        {{QStringLiteral("sources"), QJsonArray{}}, {QStringLiteral("destination"), root}});
    add(QStringLiteral("restoreTrash"), QStringLiteral("restore-not-trash"),
        {{QStringLiteral("paths"), QJsonArray{a}}});
    add(QStringLiteral("setExecutable"), QStringLiteral("set-exec-off"),
        {{QStringLiteral("path"), a}, {QStringLiteral("executable"), false}});
    return fixtures;
}

bool runStatOperationPath(bool typed, const QString &root,
                          const QVector<QJsonObject> &fixtures, PathResult *result)
{
    resetStatTree(root);
    QMutex lineMutex;
    QVector<QJsonObject> currentLines;
    FsBackend backend(
        [&](const QJsonObject &event) {
            QMutexLocker locker(&lineMutex);
            currentLines.append(event);
        },
        [](const ListingServiceEvent &) {});

    QEventLoop *currentLoop = nullptr;
    bool gotTerminal = false;
    QString expectedKey;
    const auto captureLine = [&](const QByteArray &line) {
        const QJsonDocument document = QJsonDocument::fromJson(line);
        if (!document.isObject())
            return;
        const QJsonObject object = document.object();
        bool terminal = false;
        {
            QMutexLocker locker(&lineMutex);
            currentLines.append(object);
            if (!object.contains(QStringLiteral("event"))
                && idKey(object.value(QStringLiteral("id"))) == expectedKey) {
                gotTerminal = true;
                terminal = true;
            }
        }
        if (terminal && currentLoop != nullptr)
            currentLoop->quit();
    };

    Dispatcher::StatOperationReplySink statReply;
    if (typed) {
        statReply = [&captureLine](const QJsonValue &id, const StatOperationResult &reply) {
            captureLine(statOperationResultToReply(reply).frame(id));
        };
    }
    Dispatcher dispatcher(backend,
        [&captureLine](QByteArray line) { captureLine(line); },
        [] {}, {}, {}, std::move(statReply));

    for (const QJsonObject &fixture : fixtures) {
        const QString command = fixture.value(QStringLiteral("cmd")).toString();
        const QJsonValue id = fixture.value(QStringLiteral("id"));
        expectedKey = idKey(id);
        gotTerminal = false;
        {
            QMutexLocker locker(&lineMutex);
            currentLines.clear();
        }
        QEventLoop loop;
        QTimer timeout;
        timeout.setSingleShot(true);
        QObject::connect(&timeout, &QTimer::timeout, &loop, &QEventLoop::quit);
        currentLoop = &loop;
        timeout.start(15000);

        if (typed) {
            const QVariantMap args = fixture.toVariantMap();
            const auto typedRequest = statOperationCommandFromVariant(command, args);
            if (!typedRequest) {
                result->error = QStringLiteral("typed adapter rejected fixture %1").arg(expectedKey);
                return false;
            }
            dispatcher.submitStatOperation(id, *typedRequest,
                                           statOperationRequestWireSize(*typedRequest));
        } else {
            const qsizetype wireBytes =
                QJsonDocument(fixture).toJson(QJsonDocument::Compact).size();
            dispatcher.submit(fixture, wireBytes);
        }
        loop.exec();
        currentLoop = nullptr;
        timeout.stop();
        if (!gotTerminal) {
            result->error = QStringLiteral("timed out waiting for fixture %1").arg(expectedKey);
            return false;
        }
        result->responses.append(currentLines);
    }
    dispatcher.stop();
    return true;
}

} // namespace

int main(int argc, char **argv)
{
    if (argc > 1 && std::strcmp(argv[1], "--statops-parity") == 0) {
        if (argc < 3) {
            std::fprintf(stderr, "statops parity requires a root path\n");
            return 2;
        }
        QCoreApplication app(argc, argv);
        const QString root = QString::fromLocal8Bit(argv[2]);
        const QVector<QJsonObject> fixtures = statParityFixtures(root);
        PathResult jsonPath;
        PathResult typedPath;
        if (!runStatOperationPath(false, root, fixtures, &jsonPath)) {
            std::fprintf(stderr, "statops parity JSON path: %s\n",
                         jsonPath.error.toUtf8().constData());
            return 1;
        }
        if (!runStatOperationPath(true, root, fixtures, &typedPath)) {
            std::fprintf(stderr, "statops parity typed path: %s\n",
                         typedPath.error.toUtf8().constData());
            return 1;
        }
        int mismatches = 0;
        qsizetype lines = 0;
        for (qsizetype i = 0; i < fixtures.size(); ++i) {
            const QVector<QJsonObject> &left = jsonPath.responses.at(i);
            const QVector<QJsonObject> &right = typedPath.responses.at(i);
            lines += left.size();
            if (left.size() != right.size()) {
                ++mismatches;
                std::fprintf(stderr,
                             "statops parity mismatch in fixture %s: line counts %lld/%lld\n",
                             idKey(fixtures.at(i).value(QStringLiteral("id"))).toUtf8().constData(),
                             static_cast<long long>(left.size()),
                             static_cast<long long>(right.size()));
                continue;
            }
            for (qsizetype line = 0; line < left.size(); ++line) {
                const QString a = canonicalJson(left.at(line), true);
                const QString b = canonicalJson(right.at(line), true);
                if (a == b)
                    continue;
                ++mismatches;
                std::fprintf(stderr, "statops parity mismatch in fixture %s line %lld\n",
                             idKey(fixtures.at(i).value(QStringLiteral("id"))).toUtf8().constData(),
                             static_cast<long long>(line));
                std::fprintf(stderr, "  json: %s\n  typed: %s\n",
                             a.toUtf8().left(600).constData(),
                             b.toUtf8().left(600).constData());
            }
        }
        std::printf("STATOPS_PARITY cases=%lld mismatches=%d lines=%lld\n",
                    static_cast<long long>(fixtures.size()), mismatches,
                    static_cast<long long>(lines));
        return mismatches == 0 ? 0 : 1;
    }
    if (argc > 1 && std::strcmp(argv[1], "--listing-parity") == 0) {
        if (argc < 5) {
            std::fprintf(stderr, "listing parity requires root, missing and file paths\n");
            return 2;
        }
        QCoreApplication app(argc, argv);
        const QString root = QString::fromLocal8Bit(argv[2]);
        const QString missing = QString::fromLocal8Bit(argv[3]);
        const QString filePath = QString::fromLocal8Bit(argv[4]);
        const QVector<QJsonObject> fixtures = parityFixtures(root, missing, filePath);
        PathResult jsonPath;
        PathResult typedPath;
        if (!runListingPath(false, fixtures, &jsonPath)) {
            std::fprintf(stderr, "listing parity JSON path: %s\n",
                         jsonPath.error.toUtf8().constData());
            return 1;
        }
        if (!runListingPath(true, fixtures, &typedPath)) {
            std::fprintf(stderr, "listing parity typed path: %s\n",
                         typedPath.error.toUtf8().constData());
            return 1;
        }
        int mismatches = 0;
        qsizetype lines = 0;
        for (qsizetype i = 0; i < fixtures.size(); ++i) {
            const QVector<QJsonObject> &left = jsonPath.responses.at(i);
            const QVector<QJsonObject> &right = typedPath.responses.at(i);
            lines += left.size();
            if (left.size() != right.size()) {
                ++mismatches;
                std::fprintf(stderr, "listing parity mismatch in fixture %s: line counts %lld/%lld\n",
                             idKey(fixtures.at(i).value(QStringLiteral("id"))).toUtf8().constData(),
                             static_cast<long long>(left.size()),
                             static_cast<long long>(right.size()));
                continue;
            }
            for (qsizetype line = 0; line < left.size(); ++line) {
                const QString a = canonicalJson(left.at(line));
                const QString b = canonicalJson(right.at(line));
                if (a == b)
                    continue;
                ++mismatches;
                std::fprintf(stderr, "listing parity mismatch in fixture %s line %lld\n",
                             idKey(fixtures.at(i).value(QStringLiteral("id"))).toUtf8().constData(),
                             static_cast<long long>(line));
                std::fprintf(stderr, "  json: %s\n  typed: %s\n",
                             a.toUtf8().left(600).constData(),
                             b.toUtf8().left(600).constData());
            }
        }
        std::printf("LISTING_PARITY cases=%lld mismatches=%d lines=%lld\n",
                    static_cast<long long>(fixtures.size()), mismatches,
                    static_cast<long long>(lines));
        return mismatches == 0 ? 0 : 1;
    }
    return fileManagerBackendMain(argc, argv);
}
