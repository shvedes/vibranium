#include <vb/layershell/layershell.h>

#include <QGuiApplication>
#include <QPointer>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickWindow>
#include <QTimer>
#include <QWindow>

#include <cstdio>

namespace {

// A plain, content-free second window. It exists to prove that loading
// vb-layer-shell does not turn ordinary windows into layer surfaces: this
// window must come up as an xdg toplevel in the same process.
QWindow *makePlainWindow()
{
    auto *window = new QWindow();
    window->setTitle(QStringLiteral("vb-layer-shell-proof-plain"));
    window->setGeometry(100, 100, 320, 200);
    return window;
}

int envInt(const char *name, int fallback)
{
    bool ok = false;
    const int value = qEnvironmentVariableIntValue(name, &ok);
    return ok ? value : fallback;
}

} // namespace

int main(int argc, char *argv[])
{
    QGuiApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-layer-shell-proof"));
    app.setQuitOnLastWindowClosed(true);

    const bool noLayer = qEnvironmentVariableIsSet("VB_PROOF_NO_LAYER");
    const bool plain = qEnvironmentVariableIsSet("VB_PROOF_PLAIN");

    if (!vb::layershell::registerQmlTypes())
        std::fprintf(stderr, "PROOF_WARN qml registration failed; overlay will be plain\n");

    QQmlApplicationEngine engine;
    QObject::connect(&engine, &QQmlApplicationEngine::warnings, &app,
                     [](const QList<QQmlError> &warnings) {
                         for (const QQmlError &warning : warnings)
                             std::fprintf(stderr, "PROOF_QML_WARNING %s\n", qPrintable(warning.toString()));
                     });
    engine.rootContext()->setContextProperty(QStringLiteral("proofNoLayer"), noLayer);
    engine.load(QUrl(QStringLiteral("qrc:/proof/main.qml")));
    if (engine.rootObjects().isEmpty()) {
        std::fprintf(stderr, "PROOF_FAIL qml failed to load\n");
        return 2;
    }
    std::printf("PROOF_READY noLayer=%d plain=%d\n", noLayer ? 1 : 0, plain ? 1 : 0);
    std::fflush(stdout);

    QPointer<QWindow> plainWindow;
    if (plain) {
        plainWindow = makePlainWindow();
        QTimer::singleShot(400, plainWindow, [plainWindow] {
            if (plainWindow)
                plainWindow->show();
        });
    }

    const int closeAfterMs = envInt("VB_PROOF_CLOSE_AFTER_MS", 2500);
    if (closeAfterMs > 0) {
        // Env-triggered close. Real Esc injection through hyprctl is tried
        // by tests/run.sh first (VB_PROOF_CLOSE_AFTER_MS is set long enough
        // for that attempt); this timer is the fallback and also the proof
        // that closing the QWindow destroys the layer surface.
        QTimer::singleShot(closeAfterMs, &app, [&app, plainWindow] {
            std::printf("PROOF_CLOSE env timer\n");
            std::fflush(stdout);
            if (plainWindow)
                plainWindow->close();
            for (QWindow *window : QGuiApplication::topLevelWindows())
                window->close();
            app.quit();
        });
    }

    return app.exec();
}
