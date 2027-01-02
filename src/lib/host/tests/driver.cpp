// Plain-host test driver for the Vibranium.Host types and the
// session library. Modes:
//
// qml <file.qml> register types, load, exec (10 s cap)
// qml-socket <file.qml> <sock> same, plus a QLocalServer on <sock>
// that greets each client and echoes
// "pong" for a "ping" line
// session-server <bus-name> acquire + serve Activate/Open, print
// SESSION lines, run until killed
// session-client <bus-name> [file...]
// acquireOrForward; exit 0 forwarded,
// 4 acquired (wrong here), 5 failed
// session-action <bus-name> <action> [param...]
// forwardIntent ActivateAction; exit 0 delivered, 3 no owner, 4 failed
// scope-print pure scope-helper checks as ##KV##
// paths-parity check vb::paths against the VbPaths QML wrapper table

#include "vb/host/vbhost.h"
#include "vb/host/vbpaths.h"
#include "vb/paths/paths.h"
#include "vb/session/applicationadaptor.h"
#include "vb/session/launchintent.h"
#include "vb/session/scope.h"
#include "vb/session/sessionservice.h"

#include <QGuiApplication>
#include <QFileInfo>
#include <QLocalServer>
#include <QLocalSocket>
#include <QQmlApplicationEngine>
#include <QTimer>
#include <cstdio>
#include <cstdlib>

namespace {

int runQml(const QString &file, const QString &socketPath)
{
    // Static registration is for hosts whose import path carries no
    // Vibranium.Host module. When the suite pins the artifact plugin
    // through QML_IMPORT_PATH it sets HOST_DRIVER_NO_STATIC_REGISTER
    // so the plugin registers the namespace exactly once (loading
    // both copies is a hard QML error).
    if (qEnvironmentVariableIsEmpty("HOST_DRIVER_NO_STATIC_REGISTER")) {
        vb::host::registerQmlTypes();
        vb::host::registerProcessTypes();
    }

    QLocalServer *server = nullptr;
    if (!socketPath.isEmpty()) {
        server = new QLocalServer;
        server->removeServer(socketPath);
        if (server->listen(socketPath)) {
            QObject::connect(server, &QLocalServer::newConnection, server, [server] {
                while (server->hasPendingConnections()) {
                    auto *client = server->nextPendingConnection();
                    client->write("hello\nwor");
                    QTimer::singleShot(50, client, [client] {
                        if (client->isValid())
                            client->write("ld\n");
                    });
                    QObject::connect(client, &QLocalSocket::readyRead, client, [client] {
                        const QByteArray data = client->readAll();
                        std::printf("SERVER got=%s\n", data.constData());
                        std::fflush(stdout);
                        if (data.contains("ping"))
                            client->write("pong\n");
                    });
                }
            });
        }
    }

    QQmlApplicationEngine engine;
    QObject::connect(&engine, &QQmlApplicationEngine::warnings, &engine,
                     [](const QList<QQmlError> &warnings) {
                         for (const QQmlError &warning : warnings)
                             std::fprintf(stderr, "QMLWARN %s\n",
                                          qPrintable(warning.toString()));
                     });
    const QUrl url = QUrl::fromLocalFile(QFileInfo(file).absoluteFilePath());
    QObject::connect(&engine, &QQmlApplicationEngine::objectCreationFailed, &engine,
                     [](const QUrl &) { QCoreApplication::exit(2); });
    engine.load(url);
    if (engine.rootObjects().isEmpty()) {
        std::fprintf(stderr, "host-driver: failed to load %s\n", qPrintable(file));
        return 2;
    }
    QTimer::singleShot(15000, &engine, [] { QCoreApplication::exit(3); });
    const int code = QGuiApplication::exec();
    delete server;
    return code;
}

void printKv(const char *key, const QString &value)
{
    std::printf("KV %s=%s\n", key, qPrintable(value));
    std::fflush(stdout);
}

int runScopePrint()
{
    using namespace vb::session;
    printKv("unit_cgroup_v2",
            unitFromCgroup(QStringLiteral("0::/user.slice/user-1000.slice/user@1000.service/"
                                           "app.slice/vibranium-shell.service")));
    printKv("unit_cgroup_scope",
            unitFromCgroup(QStringLiteral("0::/user.slice/user-1000.slice/app.slice/"
                                           "vibranium-yt-music-123.scope")));
    printKv("unit_cgroup_none", unitFromCgroup(QStringLiteral("0::/init.scope")));
    printKv("scope_name", scopeNameFor(4242));
    printKv("own_scope",
            isOwnScope(QStringLiteral("vibranium-4242.scope")) ? QStringLiteral("yes")
                                                               : QStringLiteral("no"));
    printKv("own_scope_other_prefix",
            isOwnScope(QStringLiteral("vibranium-yt-music-9.scope"), QStringLiteral("vibranium-"))
                ? QStringLiteral("yes")
                : QStringLiteral("no"));
    printKv("own_unit_match",
            isOwnUnit(QStringLiteral("vibranium-yt-music.service"),
                      QStringLiteral("vibranium-yt-music.service"))
                ? QStringLiteral("yes")
                : QStringLiteral("no"));
    printKv("own_unit_miss",
            isOwnUnit(QStringLiteral("vibranium-shell.service"),
                      QStringLiteral("vibranium-yt-music.service"))
                ? QStringLiteral("yes")
                : QStringLiteral("no"));
    printKv("current_unit", currentUnit());
    return 0;
}

int runPathsParity()
{
    struct Row {
        const char *label;
        const char *home;
        const char *config;
        const char *state;
        const char *cache;
        const char *data;
        const char *runtime;
        const char *vibState;
        const char *vibRuntime;
        const char *vibCache;
    };
    const Row rows[] = {
        {"defaults", "/home/parity", nullptr, nullptr, nullptr, nullptr, nullptr,
         nullptr, nullptr, nullptr},
        {"xdg", "/home/parity", "/cfg", "/state", "/cache", "/data", "/run/user/1000",
         nullptr, nullptr, nullptr},
        {"overrides", "/home/parity", "/cfg", "/state", "/cache", "/data", "/run/user/1000",
         "/explicit/state", "/explicit/runtime", "/explicit/cache"},
        {"relative-runtime", "/home/parity", "/cfg", "/state", "/cache", "/data", "relative/run",
         nullptr, nullptr, nullptr},
        {"missing-runtime", "/home/parity", nullptr, nullptr, nullptr, nullptr, nullptr,
         nullptr, nullptr, nullptr},
    };
    const char *keys[] = {"HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME",
                          "XDG_DATA_HOME", "XDG_RUNTIME_DIR", "VIBRANIUM_STATE",
                          "VIBRANIUM_RUNTIME", "VIBRANIUM_CACHE"};
    const auto set = [](const char *name, const char *value) {
        if (value == nullptr)
            ::unsetenv(name);
        else
            ::setenv(name, value, 1);
    };
    int failures = 0;
    for (const Row &row : rows) {
        for (const char *key : keys)
            set(key, nullptr);
        set("HOME", row.home);
        set("XDG_CONFIG_HOME", row.config);
        set("XDG_STATE_HOME", row.state);
        set("XDG_CACHE_HOME", row.cache);
        set("XDG_DATA_HOME", row.data);
        set("XDG_RUNTIME_DIR", row.runtime);
        set("VIBRANIUM_STATE", row.vibState);
        set("VIBRANIUM_RUNTIME", row.vibRuntime);
        set("VIBRANIUM_CACHE", row.vibCache);
        vb::host::VbPaths paths;
        const auto expect = [&](const char *name, const QString &actual, const std::string &want) {
            if (actual != QString::fromStdString(want)) {
                ++failures;
                std::fprintf(stderr, "paths-parity %s: %s got '%s' want '%s'\n", row.label,
                             name, qPrintable(actual), want.c_str());
            }
        };
        expect("home", paths.home(), vb::paths::home());
        expect("configHome", paths.configHome(), vb::paths::configHome());
        expect("stateHome", paths.stateHome(), vb::paths::stateHome());
        expect("cacheHome", paths.cacheHome(), vb::paths::cacheHome());
        expect("dataHome", paths.dataHome(), vb::paths::dataHome());
        expect("runtimeBase", paths.runtimeBase(),
               vb::paths::runtimeBase().value_or(std::string()));
        expect("vibraniumState", paths.vibraniumState(), vb::paths::vibraniumState());
        expect("vibraniumRuntime", paths.vibraniumRuntime(), vb::paths::vibraniumRuntime());
        expect("vibraniumCache", paths.vibraniumCache(), vb::paths::vibraniumCache());
        expect("appState", paths.appState(QStringLiteral("org.vibranium.Canvas")),
               vb::paths::appState("org.vibranium.Canvas"));
        expect("generationRoot", paths.generationRoot(), vb::paths::generationRoot());
        expect("binRoot", paths.binRoot(), vb::paths::binRoot());
        expect("libRoot", paths.libRoot(), vb::paths::libRoot());
        expect("shareRoot", paths.shareRoot(), vb::paths::shareRoot());
        expect("asset", paths.asset(QStringLiteral("icons")), vb::paths::asset("icons"));
    }
    std::printf("PATHS_PARITY rows=%zu failures=%d\n", sizeof(rows) / sizeof(rows[0]), failures);
    return failures == 0 ? 0 : 1;
}

} // namespace

int main(int argc, char **argv)
{
    QGuiApplication app(argc, argv);
    QCoreApplication::setApplicationName(QStringLiteral("vb-host-driver"));
    const QStringList args = app.arguments();
    if (args.size() < 2) {
        std::fprintf(stderr, "usage: host-driver <mode> ...\n");
        return 2;
    }
    const QString mode = args.at(1);

    if (mode == QLatin1String("qml") && args.size() >= 3)
        return runQml(args.at(2), QString());
    if (mode == QLatin1String("qml-socket") && args.size() >= 4)
        return runQml(args.at(2), args.at(3));
    if (mode == QLatin1String("scope-print"))
        return runScopePrint();
    if (mode == QLatin1String("paths-parity"))
        return runPathsParity();
    if (mode == QLatin1String("session-server") && args.size() >= 3) {
        vb::session::SessionService service;
        const QString busName = args.at(2);
        const QString objectPath =
            QLatin1Char('/') + QString(busName).replace(QLatin1Char('.'), QLatin1Char('/'));
        QObject::connect(service.applicationAdaptor(),
                         &vb::session::ApplicationAdaptor::activateRequested, &service,
                         [](const QVariantMap &platformData) {
                             std::printf("SESSION activate token=%s\n",
                                         qPrintable(platformData.value(QStringLiteral(
                                                          "activation-token"))
                                                          .toString()));
                             std::fflush(stdout);
                         });
        QObject::connect(service.applicationAdaptor(),
                         &vb::session::ApplicationAdaptor::openRequested, &service,
                         [](const QStringList &uris, const QVariantMap &platformData) {
                             std::printf("SESSION open uris=%s token=%s\n",
                                         qPrintable(uris.join(QStringLiteral(","))),
                                         qPrintable(platformData.value(QStringLiteral(
                                                          "activation-token"))
                                                          .toString()));
                             std::fflush(stdout);
                         });
        QObject::connect(service.applicationAdaptor(),
                         &vb::session::ApplicationAdaptor::activateActionRequested, &service,
                         [](const QString &action, const QVariantList &params,
                            const QVariantMap &platformData) {
                             QStringList values;
                             for (const QVariant &v : params)
                                 values.append(v.toString());
                             std::printf("SESSION action action=%s params=%s token=%s\n",
                                         qPrintable(action),
                                         qPrintable(values.join(QStringLiteral(","))),
                                         qPrintable(platformData.value(QStringLiteral(
                                                          "activation-token"))
                                                          .toString()));
                             std::fflush(stdout);
                         });
        const auto result = service.start(busName, objectPath);
        if (result != vb::session::SingleInstance::Result::Acquired) {
            std::printf("SESSIONSERVER failed\n");
            return 5;
        }
        std::printf("SESSIONSERVER ready\n");
        std::fflush(stdout);
        return app.exec();
    }
    if (mode == QLatin1String("session-action") && args.size() >= 4) {
        using namespace vb::session;
        const QString busName = args.at(2);
        const QString objectPath =
            QLatin1Char('/') + QString(busName).replace(QLatin1Char('.'), QLatin1Char('/'));
        LaunchIntent intent;
        intent.verb = LaunchIntent::Verb::ActivateAction;
        intent.action = args.at(3);
        for (int i = 4; i < args.size(); i++)
            intent.parameters.append(args.at(i));
        intent.platformData.insert(QStringLiteral("activation-token"),
                                   QStringLiteral("test-token-1"));
        const ForwardResult result = forwardIntent(busName, objectPath, intent);
        switch (result.status) {
        case ForwardResult::Status::Delivered:
            std::printf("SESSIONACTION delivered\n");
            return 0;
        case ForwardResult::Status::NoOwner:
            std::printf("SESSIONACTION no-owner\n");
            return 3;
        case ForwardResult::Status::Failed:
            std::printf("SESSIONACTION failed %s\n", qPrintable(result.error));
            return 4;
        case ForwardResult::Status::BusUnavailable:
            std::printf("SESSIONACTION bus-unavailable\n");
            return 6;
        }
    }
    if (mode == QLatin1String("session-client") && args.size() >= 3) {
        vb::session::SingleInstance instance;
        QStringList files = args.mid(3);
        QVariantMap platformData;
        platformData.insert(QStringLiteral("activation-token"),
                            QStringLiteral("test-token-1"));
        const auto result = instance.acquireOrForward(args.at(2), files, platformData);
        switch (result) {
        case vb::session::SingleInstance::Result::Forwarded:
            std::printf("SESSIONCLIENT forwarded\n");
            return 0;
        case vb::session::SingleInstance::Result::Acquired:
            std::printf("SESSIONCLIENT acquired\n");
            return 4;
        case vb::session::SingleInstance::Result::Failed:
            std::printf("SESSIONCLIENT failed\n");
            return 5;
        }
    }
    std::fprintf(stderr, "host-driver: bad mode/args\n");
    return 2;
}
