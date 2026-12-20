#include "service.h"

#include <vb/ipc/jsonchannel.h>

#include <QCoreApplication>
#include <QEventLoop>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>
#include <QSocketNotifier>
#include <QTemporaryDir>
#include <QTimer>
#include <QVariantMap>

#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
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

QByteArray canonicalReply(const DocumentReply &reply)
{
    QJsonObject out;
    if (reply.kind == DocumentReplyKind::Error) {
        out.insert(QStringLiteral("error"), QJsonObject{
            {QStringLiteral("code"), reply.error.code},
            {QStringLiteral("message"), reply.error.message},
        });
    } else {
        out = documentReplyToJsonObject(reply);
    }
    return QJsonDocument(out).toJson(QJsonDocument::Compact);
}

QJsonObject substituteRequest(const QJsonObject &source, const QString &file,
                              const QString &out, const QString &journal)
{
    QJsonObject result;
    for (auto it = source.constBegin(); it != source.constEnd(); ++it) {
        QJsonValue value = it.value();
        if (value.isString()) {
            const QString text = value.toString();
            if (text == QLatin1String("__FILE__"))
                value = file;
            else if (text == QLatin1String("__OUT__"))
                value = out;
            else if (text == QLatin1String("__JOURNAL__"))
                value = journal;
        }
        result.insert(it.key(), value);
    }
    return result;
}

QByteArray normalizeOutput(QByteArray bytes, const QString &file, const QString &out,
                           const QString &journal, const QString &dir)
{
    bytes.replace(file.toUtf8(), "<FILE>");
    bytes.replace(out.toUtf8(), "<OUT>");
    bytes.replace(journal.toUtf8(), "<JOURNAL>");
    bytes.replace(dir.toUtf8(), "<DIR>");
    return bytes;
}

struct ParityRunner {
    Service &service;
    QVector<QJsonObject> replies;
    QVector<QJsonObject> events;
    QEventLoop *loop = nullptr;
    DocumentReply last;
    bool got = false;

    explicit ParityRunner(Service &s) : service(s)
    {
        service.setResponder([this](QJsonValue, DocumentReply reply) {
            last = std::move(reply);
            got = true;
            if (loop != nullptr)
                loop->quit();
        });
        service.setEventSink([this](const DocumentEvent &event) {
            events.append(documentEventToJsonObject(event));
        });
    }

    QJsonObject run(const DocumentRequest &request, int id)
    {
        got = false;
        DocumentReply immediate = service.handle(request, QJsonValue(id));
        if (immediate.kind == DocumentReplyKind::Pending) {
            QEventLoop wait;
            loop = &wait;
            QTimer timeout;
            timeout.setSingleShot(true);
            timeout.setInterval(5000);
            QObject::connect(&timeout, &QTimer::timeout, &wait, &QEventLoop::quit);
            timeout.start();
            wait.exec();
            loop = nullptr;
            if (!got)
                return QJsonObject{{QStringLiteral("error"),
                                    QJsonObject{{QStringLiteral("code"), QStringLiteral("timeout")},
                                                {QStringLiteral("message"), QStringLiteral("Parity request timed out.")}}}};
            immediate = last;
        }
        const QJsonDocument doc = QJsonDocument::fromJson(canonicalReply(immediate));
        return doc.object();
    }
};

int runDocumentParity()
{
    QTemporaryDir temp;
    if (!temp.isValid()) {
        std::fprintf(stderr, "PARITY setup failed: %s\n", qPrintable(temp.errorString()));
        return 1;
    }
    const QString fileA = temp.filePath(QStringLiteral("a.txt"));
    const QString fileB = temp.filePath(QStringLiteral("b.txt"));
    const QString outA = temp.filePath(QStringLiteral("a.out.txt"));
    const QString outB = temp.filePath(QStringLiteral("b.out.txt"));
    const QString journalA = temp.filePath(QStringLiteral("a-history.json"));
    const QString journalB = temp.filePath(QStringLiteral("b-history.json"));
    const QByteArray text("alpha\nbeta\ngamma\n");
    for (const QString &path : {fileA, fileB}) {
        QFile file(path);
        if (!file.open(QIODevice::WriteOnly) || file.write(text) != text.size()) {
            std::fprintf(stderr, "PARITY setup failed: could not write %s\n", qPrintable(path));
            return 1;
        }
    }
    const QVector<QJsonObject> fixture{
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("ping")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("setHistoryPath")},
                    {QStringLiteral("path"), QStringLiteral("__JOURNAL__")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("setAutoSave")},
                    {QStringLiteral("enabled"), true},
                    {QStringLiteral("intervalMs"), 60000}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("createDoc")},
                    {QStringLiteral("doc"), QStringLiteral("d1")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("open")},
                    {QStringLiteral("doc"), QStringLiteral("d2")},
                    {QStringLiteral("path"), QStringLiteral("__FILE__")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("blobBegin")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("kind"), QStringLiteral("text")},
                    {QStringLiteral("length"), text.size()},
                    {QStringLiteral("path"), QStringLiteral("__FILE__")},
                    {QStringLiteral("encoding"), QStringLiteral("utf-8")},
                    {QStringLiteral("newline"), QStringLiteral("\n")},
                    {QStringLiteral("bom"), false}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("blobChunk")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("kind"), QStringLiteral("text")},
                    {QStringLiteral("text"), QString::fromUtf8(text)}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("blobEnd")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("kind"), QStringLiteral("text")},
                    {QStringLiteral("clean"), true}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("edit")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("start"), 0},
                    {QStringLiteral("end"), 0},
                    {QStringLiteral("baseSeq"), 0},
                    {QStringLiteral("text"), QStringLiteral("X")},
                    {QStringLiteral("removed"), QString()},
                    {QStringLiteral("cursorBefore"), 0},
                    {QStringLiteral("cursorAfter"), 1},
                    {QStringLiteral("standalone"), true}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("vimSetEnabled")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("enabled"), true},
                    {QStringLiteral("cursor"), 1}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("vimKey")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("key"), QStringLiteral("i")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("vimKey")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("key"), QStringLiteral("A")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("vimPaste")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("text"), QStringLiteral("paste")},
                    {QStringLiteral("cursor"), 2}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("vimKey")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("key"), QStringLiteral("Escape")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("getRange")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("start"), 0},
                    {QStringLiteral("end"), 5}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("undo")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("count"), 1}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("redo")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("count"), 1}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("findAll")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("query"), QStringLiteral("a")},
                    {QStringLiteral("matchCase"), false},
                    {QStringLiteral("limit"), 10},
                    {QStringLiteral("revision"), 7}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("analyse")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("revision"), 8},
                    {QStringLiteral("stats"), true},
                    {QStringLiteral("count"), true},
                    {QStringLiteral("diff"), true},
                    {QStringLiteral("format"), QStringLiteral("lines")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("analyse")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("revision"), 9},
                    {QStringLiteral("stats"), false},
                    {QStringLiteral("count"), false},
                    {QStringLiteral("diff"), true},
                    {QStringLiteral("format"), QStringLiteral("runs")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("stats")},
                    {QStringLiteral("doc"), QStringLiteral("d3")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("replaceAll")},
                    {QStringLiteral("doc"), QStringLiteral("d3")},
                    {QStringLiteral("query"), QStringLiteral("a")},
                    {QStringLiteral("replacement"), QStringLiteral("Z")},
                    {QStringLiteral("matchCase"), false},
                    {QStringLiteral("cursor"), 2}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("conflictResolve")},
                    {QStringLiteral("doc"), QStringLiteral("d1")},
                    {QStringLiteral("action"), QStringLiteral("keep")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("setUndoLimit")},
                    {QStringLiteral("limit"), 5},
                    {QStringLiteral("doc"), QStringLiteral("d3")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("drop")},
                    {QStringLiteral("doc"), QStringLiteral("d3")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("notACommand")}},
        QJsonObject{{QStringLiteral("cmd"), QStringLiteral("shutdown")}},
    };

    Service jsonService;
    Service variantService;
    ParityRunner jsonRunner(jsonService);
    ParityRunner variantRunner(variantService);
    int mismatches = 0;
    int cases = 0;
    for (int i = 0; i < int(fixture.size()); ++i) {
        const QJsonObject jsonRequest = substituteRequest(fixture.at(i), fileA, outA, journalA);
        const QJsonObject variantRequest = substituteRequest(fixture.at(i), fileB, outB, journalB);
        const DocumentRequest fromJson = documentRequestFromJson(jsonRequest);
        QVariantMap args = variantRequest.toVariantMap();
        const QString command = args.take(QStringLiteral("cmd")).toString();
        args.remove(QStringLiteral("id"));
        const DocumentRequest fromVariant = documentRequestFromVariant(command, args);
        const QJsonObject jsonReply = jsonRunner.run(fromJson, i + 1);
        const QJsonObject variantReply = variantRunner.run(fromVariant, i + 1);
        const QByteArray left = normalizeOutput(QJsonDocument(jsonReply).toJson(QJsonDocument::Compact),
                                                fileA, outA, journalA, temp.path());
        const QByteArray right = normalizeOutput(QJsonDocument(variantReply).toJson(QJsonDocument::Compact),
                                                 fileB, outB, journalB, temp.path());
        ++cases;
        if (left != right) {
            ++mismatches;
            std::fprintf(stderr, "MISMATCH %s: json=%s variant=%s\n",
                         qPrintable(command), left.constData(), right.constData());
        }
    }
    QJsonArray jsonEvents;
    for (const QJsonObject &event : jsonRunner.events)
        jsonEvents.append(event);
    QJsonArray variantEvents;
    for (const QJsonObject &event : variantRunner.events)
        variantEvents.append(event);
    const QByteArray leftEvents = normalizeOutput(QJsonDocument(jsonEvents).toJson(QJsonDocument::Compact),
                                                  fileA, outA, journalA, temp.path());
    const QByteArray rightEvents = normalizeOutput(QJsonDocument(variantEvents).toJson(QJsonDocument::Compact),
                                                   fileB, outB, journalB, temp.path());
    if (leftEvents != rightEvents) {
        ++mismatches;
        std::fprintf(stderr, "MISMATCH events: json=%s variant=%s\n",
                     leftEvents.constData(), rightEvents.constData());
    }
    if (mismatches == 0)
        std::printf("DOCUMENT PARITY OK %d cases\n", cases);
    return mismatches == 0 ? 0 : 1;
}

} // namespace

// vb-app-text-editor: the Text Editor's document service.
//
// One event thread owns stdin/stdout and the document map. Commands are
// handled in arrival order, so a splice sent before an analysis request is
// always applied first. The heavy work is bounded per line: validation, then
// a single pass over the document. No command blocks on another process.
int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-app-text-editor"));
    app.setApplicationVersion(QStringLiteral("1.0"));

    if (argc > 1 && std::strcmp(argv[1], "--document-parity") == 0)
        return runDocumentParity();

    if (::pipe2(signalPipe, O_CLOEXEC | O_NONBLOCK) != 0)
        return 1;
    std::signal(SIGINT, handleSignal);
    std::signal(SIGTERM, handleSignal);
    std::signal(SIGPIPE, SIG_IGN);

    vb::ipc::JsonChannel channel;
    if (!channel.valid())
        return 1;

    Service service;
    // Deferred writes answer from the event thread when they finish. An empty
    // reply means the request is still in flight and must not be answered now.
    service.setResponder([&](QJsonValue id, DocumentReply reply) {
        channel.send(documentReplyToReply(reply).frame(id));
        if (service.shutdownRequested())
            channel.finish();
    });
    service.setDrained([&] { channel.finish(); });
    service.setEventSink([&](const DocumentEvent &event) {
        channel.sendEvent(documentEventToJsonObject(event));
    });
    channel.received = [&](QJsonObject request, qsizetype) {
        const QJsonValue id = request.value(QStringLiteral("id"));
        const DocumentReply reply = service.handle(documentRequestFromJson(request), id);
        if (reply.kind == DocumentReplyKind::Pending)
            return;
        channel.send(documentReplyToReply(reply).frame(id));
        if (service.shutdownRequested())
            channel.finish();
    };
    channel.eof = [&] { service.requestEof(); };
    channel.drained = [&] { app.quit(); };
    channel.disconnected = [&] { app.quit(); };

    QSocketNotifier signalNotifier(signalPipe[0], QSocketNotifier::Read);
    QObject::connect(&signalNotifier, &QSocketNotifier::activated, &app, [&] {
        signalNotifier.setEnabled(false);
        channel.abort();
        app.quit();
    });

    channel.sendEvent({
        {QStringLiteral("event"), QStringLiteral("ready")},
        {QStringLiteral("protocol"), 2},
        {QStringLiteral("version"), QStringLiteral("1.0")},
        {QStringLiteral("pid"), double(::getpid())},
        {QStringLiteral("commands"),
         QJsonArray{QStringLiteral("ping"), QStringLiteral("setHistoryPath"),
                     QStringLiteral("setUndoLimit"), QStringLiteral("setAutoSave"),
                     QStringLiteral("createDoc"), QStringLiteral("open"),
                     QStringLiteral("blobBegin"), QStringLiteral("blobChunk"),
                     QStringLiteral("blobEnd"), QStringLiteral("edit"),
                     QStringLiteral("vimKey"), QStringLiteral("vimPaste"),
                     QStringLiteral("vimGet"), QStringLiteral("vimSetEnabled"),
                     QStringLiteral("undo"), QStringLiteral("redo"),
                     QStringLiteral("replaceAll"), QStringLiteral("analyse"),
                     QStringLiteral("stats"), QStringLiteral("findAll"),
                     QStringLiteral("getRange"), QStringLiteral("save"),
                     QStringLiteral("flushHistory"), QStringLiteral("conflictResolve"), QStringLiteral("setPosition"),
                     QStringLiteral("drop"), QStringLiteral("shutdown")}},
    });

    const int result = app.exec();
    std::signal(SIGINT, SIG_DFL);
    std::signal(SIGTERM, SIG_DFL);
    ::close(signalPipe[0]);
    ::close(signalPipe[1]);
    return result;
}
