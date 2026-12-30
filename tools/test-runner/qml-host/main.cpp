// vb-qml-host: minimal C++ QML component test host (proposal-v5 §4.1).
//
// Built on vb::host::run + QQmlApplicationEngine + Qt6Test/QQuickTest.
// Statically registers Vibranium.Host, disables the journald handler
// (VB_HOST_NO_JOURNAL=1) and installs a Qt message handler that forwards
// debug/warning/error to stdout/stderr instead of swallowing console.log.
//
// Protocol (qmlprobe-compatible TSV/KV on stdout, merged stderr):
//   ##KV## <key>=<value>    one observation (key: no whitespace or '=')
//   ##PASS## <case>         one passed case
//   ##FAIL## <case>         one failed case (message in ##KV## fail.<case>)
//   ##ERROR## <message>     host-level / contract error
//   ##DONE##                exactly one, last
//
// Usage:
//   vb-qml-host --list <file.qml>
//   vb-qml-host [--expect <case[,case...]>] [--timeout-ms <n>]
//               [--allow-root <dir>]... <file.qml>
//
// TestCase documents must set `when: false` (QtTest auto-run is forbidden);
// the driver calls initTestCase, init, test_*, cleanup, cleanupTestCase
// explicitly and catches synchronous JS exceptions including
// QtQuickTest::fail. Delayed failures from tryVerify/tryCompare/wait are
// caught through the same throw path; failures emitted from callbacks
// after the test function returns are captured during the quiescence pump
// and attributed to the active case.
//
// Environment:
//   VB_QML_IMPORT_PATH     colon-separated QML import path override
//   VB_QML_ALLOW_ROOTS     colon-separated allowed file/fixture/data roots
//   VB_QML_WARN_ALLOW      colon-separated substrings of allowed warnings
//   VB_QML_EXPECT_CASES    comma/space-separated expected case names
//   VB_QML_TEST_TIMEOUT_MS per-case deadline (default 15000)
//   VB_QML_STATE_DIR       private state root for injected state paths
//   VB_QML_CONTEXT_JSON    JSON object of extra context properties
//   VB_QML_NO_WARN_GATE    set to disable the QML warning/TypeError gate

#include "mediation.hpp"
#include "vb/host/vbhost.h"

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QGuiApplication>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLibraryInfo>
#include <QMetaMethod>
#include <QMetaObject>
#include <QRegularExpression>
#include <QQmlApplicationEngine>
#include <QQmlComponent>
#include <QQmlContext>
#include <QQmlEngine>
#include <QQmlPropertyMap>
#include <QTextStream>
#include <QTest>
#include <QTimer>
#include <QVariant>
#include <cstdio>
#include <cstdlib>
#include <functional>

using namespace vb::qmltest;

namespace {

struct WarningRecord {
    QString text;
    QString file;
    int line = 0;
};

// Message handler state is process-global because qInstallMessageHandler
// takes a free function pointer.
struct HandlerState {
    bool active = false;
    int warningCount = 0;
    QList<WarningRecord> warnings;
    QStringList warningAllow;
    QString activeCase;
};
HandlerState g_handler;

QString sanitizeLine(const QString &text)
{
    QString out = text;
    out.replace(QLatin1Char('\r'), QLatin1Char(' '));
    out.replace(QLatin1Char('\n'), QLatin1String("\\n"));
    return out;
}

void messageHandler(QtMsgType type, const QMessageLogContext &context, const QString &message)
{
    const char *tag = "DEBUG";
    FILE *stream = stdout;
    switch (type) {
    case QtDebugMsg: tag = "DEBUG"; stream = stdout; break;
    case QtInfoMsg: tag = "INFO"; stream = stdout; break;
    case QtWarningMsg: tag = "WARN"; stream = stderr; break;
    case QtCriticalMsg: tag = "CRIT"; stream = stderr; break;
    case QtFatalMsg: tag = "FATAL"; stream = stderr; break;
    }
    const QString clean = sanitizeLine(message);
    const QString file = context.file ? QString::fromLocal8Bit(context.file) : QString();
    // Match the qmlprobe " [A-Z]+ qml: " prefix so console.log ##KV##
    // records are parsed natively by tests/shell/lib/qmlprobe.sh.
    std::fprintf(stream, " %s qml: %s\n", tag, qPrintable(clean));
    Q_UNUSED(file)
    std::fflush(stream);

    if (!g_handler.active || type < QtWarningMsg)
        return;
    // Non-component host/portal registration noise is forwarded above
    // but must not fail component cases.
    if (clean.contains(QStringLiteral("Failed to register with host portal")))
        return;
    for (const QString &allowed : g_handler.warningAllow) {
        if (clean.contains(allowed) || file.contains(allowed))
            return;
    }
    ++g_handler.warningCount;
    g_handler.warnings.append({ clean, file, context.line });
}

void emitKv(const QString &key, const QString &value)
{
    const QString safeKey = key.trimmed();
    if (safeKey.isEmpty() || safeKey.contains(QLatin1Char('='))
        || safeKey.contains(QRegularExpression(QStringLiteral("\\s"))))
        return;
    std::printf("##KV## %s=%s\n", qPrintable(safeKey), qPrintable(sanitizeLine(value)));
    std::fflush(stdout);
}

void emitPass(const QString &name)
{
    std::printf("##PASS## %s\n", qPrintable(name));
    std::fflush(stdout);
}

void emitFail(const QString &name, const QString &reason)
{
    emitKv(QStringLiteral("fail.") + name, reason);
    std::printf("##FAIL## %s\n", qPrintable(name));
    std::fflush(stdout);
}

void emitError(const QString &reason)
{
    std::printf("##ERROR## %s\n", qPrintable(sanitizeLine(reason)));
    std::fflush(stdout);
}

void emitDone()
{
    std::printf("##DONE##\n");
    std::fflush(stdout);
}

struct Options {
    QString target;
    bool listOnly = false;
    QStringList expect;
    int timeoutMs = 15000;
    QStringList allowRoots;
    QString stateDir;
    QStringList warningAllow;
    bool warnGate = true;
    QJsonObject extraContext;
};

bool parseArgs(int argc, char **argv, Options &opt, QString &error)
{
    for (int i = 1; i < argc; ++i) {
        const QString arg = QString::fromLocal8Bit(argv[i]);
        if (arg == QStringLiteral("--list")) {
            opt.listOnly = true;
        } else if (arg == QStringLiteral("--expect") && i + 1 < argc) {
            const QString list = QString::fromLocal8Bit(argv[++i]);
            for (const QString &part : list.split(QRegularExpression(QStringLiteral("[,\\s]+")),
                                                  Qt::SkipEmptyParts))
                opt.expect.append(part);
        } else if (arg == QStringLiteral("--timeout-ms") && i + 1 < argc) {
            bool ok = false;
            opt.timeoutMs = QString::fromLocal8Bit(argv[++i]).toInt(&ok);
            if (!ok || opt.timeoutMs <= 0) {
                error = QStringLiteral("invalid --timeout-ms");
                return false;
            }
        } else if (arg == QStringLiteral("--allow-root") && i + 1 < argc) {
            opt.allowRoots.append(QString::fromLocal8Bit(argv[++i]));
        } else if (arg.startsWith(QStringLiteral("--"))) {
            error = QStringLiteral("unknown option: ") + arg;
            return false;
        } else if (opt.target.isEmpty()) {
            opt.target = arg;
        } else {
            error = QStringLiteral("unexpected argument: ") + arg;
            return false;
        }
    }
    if (opt.target.isEmpty()) {
        error = QStringLiteral("usage: vb-qml-host [--list] [--expect <cases>] [--timeout-ms <n>] [--allow-root <dir>] <file.qml>");
        return false;
    }
    return true;
}

void loadEnv(Options &opt)
{
    const QByteArray timeout = qgetenv("VB_QML_TEST_TIMEOUT_MS");
    if (!timeout.isEmpty()) {
        bool ok = false;
        const int n = timeout.toInt(&ok);
        if (ok && n > 0)
            opt.timeoutMs = n;
    }
    const QByteArray expect = qgetenv("VB_QML_EXPECT_CASES");
    if (!expect.isEmpty() && opt.expect.isEmpty()) {
        const QString s = QString::fromLocal8Bit(expect);
        for (const QString &part : s.split(QRegularExpression(QStringLiteral("[,\\s]+")),
                                           Qt::SkipEmptyParts))
            opt.expect.append(part);
    }
    const QByteArray roots = qgetenv("VB_QML_ALLOW_ROOTS");
    if (!roots.isEmpty()) {
        for (const QByteArray &part : roots.split(':')) {
            const QString s = QString::fromLocal8Bit(part).trimmed();
            if (!s.isEmpty())
                opt.allowRoots.append(s);
        }
    }
    const QByteArray allow = qgetenv("VB_QML_WARN_ALLOW");
    if (!allow.isEmpty()) {
        for (const QByteArray &part : allow.split(':')) {
            const QString s = QString::fromLocal8Bit(part).trimmed();
            if (!s.isEmpty())
                opt.warningAllow.append(s);
        }
    }
    opt.warnGate = !qEnvironmentVariableIsSet("VB_QML_NO_WARN_GATE");
    opt.stateDir = QString::fromLocal8Bit(qgetenv("VB_QML_STATE_DIR"));
    const QByteArray json = qgetenv("VB_QML_CONTEXT_JSON");
    if (!json.isEmpty()) {
        QJsonParseError err;
        const QJsonDocument doc = QJsonDocument::fromJson(json, &err);
        if (err.error == QJsonParseError::NoError && doc.isObject())
            opt.extraContext = doc.object();
    }
}

// Static case discovery: never executes product QML. Finds
// `function test_<name>(...)` in QML test documents.
QStringList staticCases(const QString &file)
{
    QFile in(file);
    if (!in.open(QIODevice::ReadOnly | QIODevice::Text))
        return {};
    QTextStream stream(&in);
    QStringList cases;
    QRegularExpression fn(QStringLiteral("^\\s*function\\s+(test_[A-Za-z0-9_]+)\\s*\\("));
    while (!stream.atEnd()) {
        const QString line = stream.readLine();
        QRegularExpressionMatch match = fn.match(line);
        if (match.hasMatch() && !cases.contains(match.captured(1)))
            cases.append(match.captured(1));
    }
    return cases;
}

bool hasMethod(QJSEngine *js, QObject *obj, const QString &name);

QStringList runtimeCases(QJSEngine *js, QObject *testCase,
                         const QString &sourceFile)
{
    // Static scan supplies the declared case order; the JS object check
    // verifies each function actually exists on the loaded TestCase.
    QStringList candidates = staticCases(sourceFile);
    const QMetaObject *mo = testCase->metaObject();
    for (int i = 0; i < mo->methodCount(); ++i) {
        const QMetaMethod method = mo->method(i);
        if (method.methodType() != QMetaMethod::Method)
            continue;
        const QByteArray name = method.name();
        if (name.startsWith("test_") && !candidates.contains(QString::fromLatin1(name)))
            candidates.append(QString::fromLatin1(name));
    }
    QStringList cases;
    for (const QString &name : candidates) {
        if (hasMethod(js, testCase, name))
            cases.append(name);
    }
    return cases;
}

// QML-defined functions are JS properties on the QML object, not C++
// QMetaMethods. Check callability through the engine when available.
bool hasMethod(QJSEngine *js, QObject *obj, const QString &name)
{
    if (obj == nullptr)
        return false;
    const QMetaObject *mo = obj->metaObject();
    if (mo->indexOfMethod(qPrintable(name + QStringLiteral("()"))) >= 0)
        return true;
    if (js == nullptr)
        return false;
    const QJSValue value = js->toScriptValue(obj);
    return value.hasProperty(name) && value.property(name).isCallable();
}

QObject *findTestCase(QObject *root)
{
    if (root == nullptr)
        return nullptr;
    const QMetaObject *mo = root->metaObject();
    const bool looksLikeCase = mo->indexOfMethod("initTestCase()") >= 0
        && root->property("when").isValid();
    if (looksLikeCase)
        return root;
    for (QObject *child : root->children()) {
        if (QObject *found = findTestCase(child))
            return found;
    }
    return nullptr;
}

struct CallResult {
    bool ok = false;
    bool isFailMarker = false;
    QString message;
};

// Invoke a QML function through QJSEngine so exceptions are caught as JS
// values. Distinguishes QtQuickTest::fail assertion failures from JS
// TypeErrors/ReferenceErrors and other exceptions.
bool hasMethod(QJSEngine *js, QObject *obj, const QString &name);

CallResult callQml(QJSEngine *js, QObject *obj, const QString &fn,
                   const QVariantList &args = {})
{
    CallResult result;
    if (!hasMethod(js, obj, fn)) {
        result.message = QStringLiteral("missing function: ") + fn;
        return result;
    }
    QStringList argExprs;
    for (const QVariant &arg : args) {
        if (arg.userType() == qMetaTypeId<QObject *>()) {
            result.message = QStringLiteral("object arguments are not supported");
            return result;
        }
        argExprs.append(QString::fromUtf8(QJsonDocument::fromVariant(arg).toJson(QJsonDocument::Compact)));
    }
    const QString script = QStringLiteral(
        "(function(o){ try { return {ok:true, value:o.%1(%2)}; } "
        "catch(e) { return {ok:false, message:String(e && e.message ? e.message : e), "
        "isFail:String(e && e.message ? e.message : e).indexOf('QtQuickTest::fail') >= 0}; } })"
    ).arg(fn, argExprs.join(QLatin1String(", ")));
    const QJSValue callable = js->evaluate(script);
    if (callable.isError()) {
        result.message = callable.toString();
        return result;
    }
    const QJSValue out = callable.call({ js->toScriptValue(obj) });
    if (out.isError()) {
        result.message = out.toString();
        return result;
    }
    result.ok = out.property(QStringLiteral("ok")).toBool();
    result.isFailMarker = out.property(QStringLiteral("isFail")).toBool();
    result.message = out.property(QStringLiteral("message")).toString();
    if (!result.ok) {
        const QJSValue failText = js->globalObject()
            .property(QStringLiteral("__vbQmlHost"))
            .property(QStringLiteral("lastFailure"));
        if (failText.isString() && !failText.toString().isEmpty())
            result.message += QStringLiteral(" | ") + failText.toString();
    }
    return result;
}

// Pump the event loop briefly after each case so delayed QtTest failures
// (tryVerify/tryCompare/wait callbacks, SignalSpy) surface before the
// next case starts. No fixed sleeps: ends on quiescence or deadline.
void pumpUntilQuiescent(int timeoutMs, QObject *context)
{
    QEventLoop loop;
    QTimer deadline(context);
    deadline.setSingleShot(true);
    QObject::connect(&deadline, &QTimer::timeout, &loop, &QEventLoop::quit);
    deadline.start(timeoutMs);
    int idleTurns = 0;
    QObject::connect(context, &QObject::destroyed, &loop, &QEventLoop::quit);
    while (deadline.isActive() && idleTurns < 3) {
        QCoreApplication::processEvents(QEventLoop::AllEvents, 10);
        if (!deadline.isActive())
            break;
        ++idleTurns;
    }
}

void setInjectedContext(QQmlContext *ctx, const Options &opt, QObject *bootstrap)
{
    const QString stateDir = opt.stateDir.isEmpty()
        ? QDir::tempPath() + QStringLiteral("/vb-qml-host-state")
        : opt.stateDir;
    QDir().mkpath(stateDir);
    const auto stateFile = [&](const QString &name) {
        return stateDir + QLatin1Char('/') + name;
    };

    ctx->setContextProperty(QStringLiteral("textEditorStatePath"), stateFile(QStringLiteral("text-editor-state.json")));
    ctx->setContextProperty(QStringLiteral("textEditorSessionPath"), stateFile(QStringLiteral("text-editor-session.json")));
    ctx->setContextProperty(QStringLiteral("mediaPlayerStatePath"), stateFile(QStringLiteral("media-player-state.json")));
    ctx->setContextProperty(QStringLiteral("mediaPlayerSessionPath"), stateFile(QStringLiteral("media-player-session.json")));
    ctx->setContextProperty(QStringLiteral("paintStatePath"), stateFile(QStringLiteral("paint-state.json")));
    ctx->setContextProperty(QStringLiteral("paintSessionPath"), stateFile(QStringLiteral("paint-session.json")));
    ctx->setContextProperty(QStringLiteral("fileManagerStatePath"), stateFile(QStringLiteral("file-manager-state.json")));
    ctx->setContextProperty(QStringLiteral("fileManagerSessionPath"), stateFile(QStringLiteral("file-manager-session.json")));

    QString stageRoot = QString::fromLocal8Bit(qgetenv("VB_QML_STAGE_ROOT"));
    if (stageRoot.isEmpty()) {
        const QByteArray importEnv = qgetenv("VB_QML_IMPORT_PATH");
        if (!importEnv.isEmpty())
            stageRoot = QString::fromLocal8Bit(importEnv.split(':').first());
    }
    if (stageRoot.isEmpty())
        stageRoot = stateDir + QStringLiteral("/import-root");
    ctx->setContextProperty(QStringLiteral("vbQmlStageRoot"), stageRoot);

    if (bootstrap != nullptr) {
        const QString testState = stateFile(QStringLiteral("test-host-state.json"));
        if (QObject *testHost = bootstrap->property("vbTestHost").value<QObject *>())
            testHost->setProperty("statePath", testState);
        if (QObject *surface = bootstrap->property("vbSurfaceContext").value<QObject *>())
            surface->setProperty("statePath", testState);
    }

    // Inert bridge/presentation facades from the bundled bootstrap QML.
    // A test can replace any of these through VB_QML_CONTEXT_JSON.
    if (bootstrap != nullptr) {
        const QList<QByteArray> bridges = {
            "vbTextEditor", "vbTextEditorBackend", "vbMediaPlayer",
            "vbMediaPlayerBackend", "vbPresentation", "vbPaint",
            "vbFileManager", "vbFileManagerBackend",
            "vbSurfaceContext", "vbTestHost"
        };
        for (const QByteArray &name : bridges) {
            const QVariant value = bootstrap->property(name.constData());
            if (!value.isValid())
                continue;
            if (QObject *obj = value.value<QObject *>())
                ctx->setContextProperty(QString::fromLatin1(name), obj);
            else
                ctx->setContextProperty(QString::fromLatin1(name), value);
        }
    }

    for (auto it = opt.extraContext.constBegin(); it != opt.extraContext.constEnd(); ++it) {
        const QVariant value = it.value().toVariant();
        if (value.userType() == qMetaTypeId<QObject *>()) {
            ctx->setContextProperty(it.key(), value);
        } else {
            ctx->setContextProperty(it.key(), value);
        }
    }
}

QString stageImportMirror(const Options &opt)
{
    // Build a minimal out-of-tree runtime bundle root: app QML dirs plus
    // Vibranium.Common, but no Vibranium.Host qmldir (Vibranium.Host is
    // registered statically by vb::host::run; loading the staged plugin
    // would double-register the namespace). This mirrors production
    // `make stage-qml` layout so relative JS imports resolve.
    const QString repoQml = QStringLiteral(VB_QML_HOST_REPO_QML_DIR);
    const QString repoRoot = QDir::cleanPath(repoQml + QStringLiteral("/.."));
    const QString base = (opt.stateDir.isEmpty()
                          ? QDir::tempPath() + QStringLiteral("/vb-qml-host-state")
                          : opt.stateDir)
        + QStringLiteral("/import-root");
    QDir().mkpath(base + QStringLiteral("/Vibranium"));
    const auto link = [&](const QString &target, const QString &linkPath) {
        if (QFileInfo::exists(linkPath))
            return;
        QFile::link(target, linkPath);
    };
    link(repoQml + QStringLiteral("/Vibranium/Common"),
         base + QStringLiteral("/Vibranium/Common"));
    struct AppDir { const char *app; const char *qmlName; };
    const AppDir apps[] = {
        { "text-editor", "TextEditor" },
        { "media-player", "MediaPlayer" },
        { "paint", "Paint" },
        { "file-manager", "FileManager" },
    };
    for (const AppDir &app : apps)
        link(repoRoot + QStringLiteral("/src/apps/") + app.app + QStringLiteral("/qml/") + app.qmlName,
             base + QStringLiteral("/") + app.qmlName);
    return base;
}

QStringList buildImportPaths(const Options &opt)
{
    QStringList paths;
    const QByteArray envPaths = qgetenv("VB_QML_IMPORT_PATH");
    if (!envPaths.isEmpty()) {
        for (const QByteArray &part : envPaths.split(':')) {
            const QString s = QString::fromLocal8Bit(part).trimmed();
            if (!s.isEmpty() && !paths.contains(s))
                paths.append(s);
        }
    } else {
        const QString mirror = stageImportMirror(opt);
        if (!mirror.isEmpty() && !paths.contains(mirror))
            paths.append(mirror);
    }
    const QString exeBundle = vb::host::bundleQmlDir();
    if (!exeBundle.isEmpty() && !paths.contains(exeBundle)
        && !QFileInfo::exists(exeBundle + QStringLiteral("/Vibranium/Host/qmldir")))
        paths.append(exeBundle);
    const QString qtQml = QLibraryInfo::path(QLibraryInfo::Qml2ImportsPath);
    if (!qtQml.isEmpty() && !paths.contains(qtQml))
        paths.append(qtQml);
    return paths;
}

int runHost(int argc, char **argv)
{
    // vb::host::run installs a journald message handler that swallows
    // qDebug/qWarning console output. Disable it before run() starts.
    qputenv("VB_HOST_NO_JOURNAL", "1");
    // Avoid Qt's platform-theme portal probe (spurious QDBusError warning
    // on headless runs) and force offscreen unless explicitly overridden.
    qputenv("QT_QPA_PLATFORMTHEME", "generic");
    if (qEnvironmentVariableIsEmpty("QT_QPA_PLATFORM"))
        qputenv("QT_QPA_PLATFORM", "offscreen");
    // Enable file: XHR so the QML engine reaches our mediated
    // QNetworkAccessManagerFactory (which enforces AllowedRoots).
    qputenv("QML_XHR_ALLOW_FILE_READ", "1");

    Options opt;
    QString argError;
    if (!parseArgs(argc, argv, opt, argError)) {
        emitError(argError);
        emitDone();
        return 2;
    }
    loadEnv(opt);
    g_handler.warningAllow = opt.warningAllow;

    if (opt.listOnly) {
        const QStringList cases = staticCases(opt.target);
        for (const QString &name : cases)
            emitKv(QStringLiteral("case"), name);
        emitKv(QStringLiteral("cases"), QString::number(cases.size()));
        emitDone();
        return cases.isEmpty() ? 1 : 0;
    }

    const QFileInfo fileInfo(opt.target);
    if (!fileInfo.isFile()) {
        emitError(QStringLiteral("target QML not found: ") + opt.target);
        emitDone();
        return 2;
    }

    vb::host::AppSpec spec;
    // No desktop file name: avoids portal app-id registration probes
    // which are irrelevant to component tests.
    spec.quitOnLastWindowClosed = false;
    spec.importPaths = buildImportPaths(opt);
    spec.pinImportPaths = true;

    AllowedRoots allowed;
    allowed.setFromEnv("VB_QML_ALLOW_ROOTS");
    for (const QString &root : opt.allowRoots)
        allowed.add(root);
    // Always allow the private state root and the target's directory.
    if (!opt.stateDir.isEmpty())
        allowed.add(opt.stateDir);
    allowed.add(fileInfo.absolutePath());

    MediatedNetworkFactory networkFactory(&allowed);

    return vb::host::run(argc, argv, spec, [&](QQmlApplicationEngine &engine) -> int {
        qInstallMessageHandler(messageHandler);
        g_handler.active = true;
        engine.setNetworkAccessManagerFactory(&networkFactory);

        FileViewGuard fileViewGuard(&allowed);
        QObject::connect(&engine, &QQmlApplicationEngine::objectCreated, &fileViewGuard,
                         [&fileViewGuard](QObject *obj, const QUrl &) {
                             fileViewGuard.watch(obj);
                         });

        QStringList warnings;
        QObject::connect(&engine, &QQmlApplicationEngine::warnings, &engine,
                         [&](const QList<QQmlError> &list) {
                             for (const QQmlError &err : list) {
                                 const QString text = err.toString();
                                 std::fprintf(stderr, "QMLWARN %s\n", qPrintable(text));
                                 bool allowedWarning = false;
                                 for (const QString &pattern : opt.warningAllow) {
                                     if (text.contains(pattern)) {
                                         allowedWarning = true;
                                         break;
                                     }
                                 }
                                 if (!allowedWarning)
                                     warnings.append(text);
                             }
                         });

        // Load the bundled inert bridge/TestHost bootstrap before product QML.
        const QString hostQmlDir = QStringLiteral(VB_QML_HOST_QML_DIR);
        const QUrl bootstrapUrl = QUrl::fromLocalFile(hostQmlDir
                                                      + QStringLiteral("/VbTestHostBootstrap.qml"));
        QObject *bootstrap = nullptr;
        if (QFileInfo::exists(bootstrapUrl.toLocalFile())) {
            QQmlComponent bootstrapComponent(&engine, bootstrapUrl, QQmlComponent::PreferSynchronous);
            if (bootstrapComponent.isReady()) {
                bootstrap = bootstrapComponent.create();
                if (bootstrap != nullptr)
                    setInjectedContext(engine.rootContext(), opt, bootstrap);
                else
                    std::fprintf(stderr, "qml-host: bootstrap create failed: %s\n",
                                 qPrintable(bootstrapComponent.errorString()));
            } else {
                std::fprintf(stderr, "qml-host: bootstrap load failed: %s\n",
                             qPrintable(bootstrapComponent.errorString()));
                setInjectedContext(engine.rootContext(), opt, nullptr);
            }
        } else {
            std::fprintf(stderr, "qml-host: bootstrap not found: %s\n",
                         qPrintable(bootstrapUrl.toLocalFile()));
            setInjectedContext(engine.rootContext(), opt, nullptr);
        }

        // If the product QML declares TestHost/SurfaceContext seams
        // (VbContext.testHost / VbContext.surfaceContext), the bootstrap
        // objects are exposed as vbTestHost / vbSurfaceContext.
        const QUrl targetUrl = QUrl::fromLocalFile(fileInfo.absoluteFilePath());
        engine.load(targetUrl);
        const QList<QObject *> roots = engine.rootObjects();
        for (QObject *root : roots)
            fileViewGuard.watch(root);

        if (roots.isEmpty() || !warnings.isEmpty()) {
            for (const QString &w : warnings)
                emitKv(QStringLiteral("load.warning"), w);
            emitError(QStringLiteral("failed to load target QML cleanly: ") + opt.target);
            emitDone();
            g_handler.active = false;
            return 2;
        }

        QObject *testCase = findTestCase(roots.first());
        if (testCase == nullptr) {
            emitError(QStringLiteral("target has no QtTest TestCase root: ") + opt.target);
            emitDone();
            g_handler.active = false;
            return 2;
        }
        const QVariant when = testCase->property("when");
        if (when.isValid() && when.toBool()) {
            emitError(QStringLiteral("TestCase when:true is forbidden (auto-run verdicts are not captured)"));
            emitDone();
            g_handler.active = false;
            return 2;
        }

        QJSEngine *js = qjsEngine(testCase);
        if (js == nullptr) {
            emitError(QStringLiteral("no QJSEngine available for TestCase"));
            emitDone();
            g_handler.active = false;
            return 2;
        }

        const QStringList discovered = runtimeCases(js, testCase, fileInfo.absoluteFilePath());
        if (discovered.isEmpty()) {
            emitError(QStringLiteral("TestCase declares no test_* functions"));
            emitDone();
            g_handler.active = false;
            return 2;
        }
        for (const QString &name : discovered)
            emitKv(QStringLiteral("case"), name);
        emitKv(QStringLiteral("cases"), QString::number(discovered.size()));
        emitKv(QStringLiteral("importPaths"), buildImportPaths(opt).join(QLatin1Char(':')));
        emitKv(QStringLiteral("journal"), QStringLiteral("disabled"));

        int failed = 0;
        if (!opt.expect.isEmpty() && opt.expect != discovered) {
            emitError(QStringLiteral("expected case set mismatch: expected [")
                      + opt.expect.join(QLatin1Char(',')) + QStringLiteral("] got [")
                      + discovered.join(QLatin1Char(',')) + QStringLiteral("]"));
            failed++;
        }
        if (opt.warnGate && g_handler.warningCount > 0) {
            emitKv(QStringLiteral("load.qmlwarn"), QString::number(g_handler.warningCount));
            emitError(QStringLiteral("QML warnings during load"));
            failed++;
        }

        // QtTest's TestResult object logs detailed assertion diagnostics
        // (expected/actual, file:line) only when startLogging() has been
        // called; otherwise fail() just throws QtQuickTest::fail.
        // Intercept QtTest's TestResult calls from JS so assertion
        // messages (verify/compare/fail) are available even when
        // QuickTestResult logging is not initialised by quick_test_main.
        js->globalObject().setProperty(QStringLiteral("__vbQmlHost"), js->newObject());
        js->globalObject().setProperty(QStringLiteral("__vbQmlHostTestCase"),
                                       js->toScriptValue(testCase));
        const QJSValue wrap = js->evaluate(QStringLiteral(R"JS(
(function(tc) {
  const orig = tc.qtest_results;
  if (!orig) return false;
  tc.qtest_results = new Proxy(orig, {
    get(target, prop) {
      const value = target[prop];
      if (typeof value !== "function") return value;
      return function(...args) {
        if (prop === "fail"
            || (prop === "verify" && !args[0])
            || (prop === "compare" && !args[0])
            || (prop === "fuzzyCompare" && !value.apply(target, args))) {
          let msg = args.length > 1 && args[1] ? String(args[1]) : "";
          if (msg === "") msg = "assertion failed (" + String(prop) + ")";
          if (prop === "compare" && args.length > 3)
            msg += " [actual=" + String(args[2]) + ", expected=" + String(args[3]) + "]";
          __vbQmlHost.lastFailure = msg;
        }
        return value.apply(target, args);
      };
    }
  });
  return true;
})(__vbQmlHostTestCase)
)JS"));
        Q_UNUSED(wrap)
        js->globalObject().deleteProperty(QStringLiteral("__vbQmlHostTestCase"));

        QObject *results = testCase->property("qtest_results").value<QObject *>();
        if (results != nullptr) {
            const QString caseName = testCase->property("name").toString();
            results->setProperty("testCaseName", caseName.isEmpty()
                                 ? QStringLiteral("qml-component") : caseName);
            QMetaObject::invokeMethod(results, "startLogging");
        }

        auto invoke = [&](const QString &fn, const QVariantList &args = {}) -> QString {
            const CallResult r = callQml(js, testCase, fn, args);
            if (r.ok)
                return QString();
            if (r.isFailMarker)
                return QStringLiteral("QtQuickTest::fail: ") + r.message;
            return QStringLiteral("exception in ") + fn + QStringLiteral(": ") + r.message;
        };

        const QString initError = invoke(QStringLiteral("initTestCase"));
        if (!initError.isEmpty()) {
            emitError(QStringLiteral("initTestCase: ") + initError);
            failed++;
        }

        for (const QString &caseName : discovered) {
            g_handler.activeCase = caseName;
            js->globalObject().property(QStringLiteral("__vbQmlHost"))
                .setProperty(QStringLiteral("lastFailure"), QString());
            if (results != nullptr) {
                results->setProperty("functionName", caseName);
            }
            const int failsBefore = results != nullptr
                ? results->property("failCount").toInt() : 0;
            const int warnsBefore = opt.warnGate ? g_handler.warningCount : 0;
            QString failure = initError.isEmpty() ? QString() : QStringLiteral("initTestCase failed");
            if (failure.isEmpty()) {
                const QString dataFn = QStringLiteral("_") + caseName + QStringLiteral("_data");
                if (hasMethod(js, testCase, dataFn))
                    failure = invoke(dataFn);
            }
            if (failure.isEmpty())
                failure = invoke(QStringLiteral("init"));
            if (failure.isEmpty())
                failure = invoke(caseName);
            if (failure.isEmpty()) {
                // Delayed failure capture: pump until quiescent and check
                // both the Qt message handler and engine warnings.
                pumpUntilQuiescent(50, testCase);
                if (opt.warnGate && g_handler.warningCount > warnsBefore)
                    failure = QStringLiteral("delayed QML warning/TypeError");
                if (!warnings.isEmpty())
                    failure = QStringLiteral("delayed QML warning: ") + warnings.first();
            }
            if (failure.isEmpty() && results != nullptr
                && results->property("failCount").toInt() > failsBefore)
                failure = QStringLiteral("QtQuickTest::fail recorded during case");
            if (results != nullptr)
                QMetaObject::invokeMethod(results, "finishTestFunction");
            const QString cleanupError = invoke(QStringLiteral("cleanup"));
            if (failure.isEmpty() && !cleanupError.isEmpty())
                failure = cleanupError;
            if (failure.isEmpty()) {
                emitKv(QStringLiteral("case.") + caseName + QStringLiteral(".result"),
                       QStringLiteral("PASS"));
                emitPass(caseName);
            } else {
                emitFail(caseName, failure);
                failed++;
            }
            g_handler.activeCase.clear();
        }
        const QString cleanupCaseError = invoke(QStringLiteral("cleanupTestCase"));
        if (!cleanupCaseError.isEmpty()) {
            emitError(QStringLiteral("cleanupTestCase: ") + cleanupCaseError);
            failed++;
        }
        emitKv(QStringLiteral("failed"), QString::number(failed));
        emitKv(QStringLiteral("total"), QString::number(discovered.size()));
        emitDone();
        g_handler.active = false;
        return failed == 0 ? 0 : 1;
    });
}

} // namespace

int main(int argc, char **argv)
{
    return runHost(argc, argv);
}
