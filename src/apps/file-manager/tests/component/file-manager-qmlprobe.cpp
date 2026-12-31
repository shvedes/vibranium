// Minimal offscreen QML harness: loads a QML probe file with staged modules on the
// import path, creates it, invokes its run() method and prints the result.
// the returned result ("OK" or "FAIL ..."). Exits non-zero on any QML error.
#include <QGuiApplication>
#include <QQmlComponent>
#include <QQmlEngine>

#include <QCoreApplication>

#include <cstdio>

static void logMessage(QtMsgType, const QMessageLogContext &, const QString &msg) {
  std::fprintf(stderr, "QML: %s\n", qPrintable(msg));
}

int main(int argc, char **argv) {
  qInstallMessageHandler(logMessage);
  qputenv("QT_QPA_PLATFORM", "offscreen");
  QGuiApplication app(argc, argv);
  if (argc != 3) {
    std::fprintf(stderr, "usage: %s <qml-import-root> <probe.qml>\n", argv[0]);
    return 2;
  }
  QQmlEngine engine;
  engine.addImportPath(QString::fromLocal8Bit(argv[1]));
  QQmlComponent component(&engine, QUrl::fromLocalFile(QString::fromLocal8Bit(argv[2])));
  QObject *probe = component.create();
  if (!probe) {
    std::fprintf(stderr, "probe load failed: %s\n", qPrintable(component.errorString()));
    return 2;
  }
  QCoreApplication::processEvents();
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
