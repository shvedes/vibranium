// Minimal offscreen QML harness: loads a probe QML file with the staged
// application QML on the import path, invokes its run() method and prints
// the returned result ("OK" or "FAIL ..."). Exits non-zero on any QML error.
#include <QGuiApplication>
#include <QQmlComponent>
#include <QQmlContext>
#include <QQmlEngine>

#include <cstdio>
#include <memory>

static void logMessage(QtMsgType, const QMessageLogContext &, const QString &msg) {
  std::fprintf(stderr, "QML: %s\n", qPrintable(msg));
}

int main(int argc, char **argv) {
  qInstallMessageHandler(logMessage);
  qputenv("QT_QPA_PLATFORM", "offscreen");
  QGuiApplication app(argc, argv);
  if (argc != 3 && argc != 4) {
    std::fprintf(stderr, "usage: %s <qml-import-root> <probe.qml> [bridge-object]\n", argv[0]);
    return 2;
  }
  QQmlEngine engine;
  engine.addImportPath(QString::fromLocal8Bit(argv[1]));
  std::unique_ptr<QObject> bridgeObject;
  if (argc == 4) {
    // Optional context bridge for probes loading the real window holder.
    QQmlComponent bridge(&engine);
    bridge.setData("import QtQml\nQtObject { function ocrInfo() { return ({}) } "
                   "function signingSupported() { return false } "
                   "function cancelSelection() {} function cancelSearch() {} }",
                   QUrl(QStringLiteral("qrc:/document-viewer-fake-bridge")));
    if (!bridge.isReady()) {
      std::fprintf(stderr, "fake bridge failed: %s\n", qPrintable(bridge.errorString()));
      return 2;
    }
    bridgeObject.reset(bridge.create());
    if (!bridgeObject) return 2;
    engine.rootContext()->setContextProperty(QStringLiteral("vbDocumentViewer"),
                                             bridgeObject.get());
    engine.rootContext()->setContextProperty(QStringLiteral("documentViewerStatePath"),
                                             QStringLiteral("/tmp/document-viewer-probe-state.json"));
  }
  QQmlComponent component(&engine, QUrl::fromLocalFile(QString::fromLocal8Bit(argv[2])));
  QObject *probe = component.create();
  if (!probe) {
    std::fprintf(stderr, "probe load failed: %s\n", qPrintable(component.errorString()));
    return 2;
  }
  QVariant result;
  if (!QMetaObject::invokeMethod(probe, "run", Q_RETURN_ARG(QVariant, result))) {
    std::fprintf(stderr, "probe run() is not invokable\n");
    delete probe;
    return 3;
  }
  const QString text = result.toString();
  std::fprintf(stdout, "%s\n", qPrintable(text));
  delete probe;
  return text == QStringLiteral("OK") ? 0 : 1;
}
