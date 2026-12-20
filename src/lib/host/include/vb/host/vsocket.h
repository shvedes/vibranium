#pragma once

// QS Quickshell.Io Socket equivalent over QLocalSocket. Line-split
// convenience (lineRead) plus an optional
// QS-style parser object. Unlike QS, setting `path` does not
// connect by itself: set connected:true (the FilePicker pattern)
// or call connectSocket. That difference is deliberate and
// documented in ARCHITECTURE.md; codes against this API.

#include <QLocalSocket>
#include <QObject>
#include <QString>
#include <QStringDecoder>

#include "vb/host/vprocess.h"

namespace vb::host {

class VbSocket : public QObject {
    Q_OBJECT
    Q_PROPERTY(bool connected READ isConnected WRITE setConnected NOTIFY connectionStateChanged)
    Q_PROPERTY(QString path READ path WRITE setPath NOTIFY pathChanged)
    Q_PROPERTY(VbDataStreamParser *parser READ parser WRITE setParser NOTIFY parserChanged)

public:
    explicit VbSocket(QObject *parent = nullptr);
    ~VbSocket() override = default;

    bool isConnected() const { return _socket.state() == QLocalSocket::ConnectedState; }
    QString path() const { return _path; }
    void setPath(const QString &path);
    VbDataStreamParser *parser() const { return _parser; }
    void setParser(VbDataStreamParser *parser);

    void setConnected(bool connected);
    Q_INVOKABLE void connectSocket();
    Q_INVOKABLE void disconnectSocket();
    Q_INVOKABLE qint64 write(const QString &data);
    Q_INVOKABLE void flush();

Q_SIGNALS:
    void connectionStateChanged();
    void disconnected();
    // QLocalSocket::LocalSocketError as int.
    void error(int errorCode);
    void pathChanged();
    void parserChanged();
    // Per complete line (marker "\n", marker excluded). The
    // trailing partial line flushes on disconnect, like QS
    // SplitParser at stream end.
    void lineRead(const QString &line);

private:
    void flushPartialLine();

    QLocalSocket _socket;
    QString _path;
    VbDataStreamParser *_parser = nullptr;
    QString _lineBuffer;
    QStringDecoder _decoder{QStringDecoder::Utf8};
    bool _wasConnected = false;
};

} // namespace vb::host
