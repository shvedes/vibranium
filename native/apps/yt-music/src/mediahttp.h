#pragma once

// Media byte streams over Qt's network stack.
//
// Why: FFmpeg's https goes through GnuTLS, whose system trust loading
// (p11-kit + libtasn1) keeps ~6 MiB of parsed root certificates alive
// for the life of the process, beside the OpenSSL trust Qt already
// holds for every InnerTube request. Fetching media through the
// existing QNetworkAccessManager leaves the process with one TLS stack
// and one trust store, and reuses its keep-alive connections.
//
// Threading: the QNetworkReply lives on the network manager's thread
// (the main thread). The blocking reader (ReadAhead's thread, or a
// remux worker) talks to it through a small bounded pipe:
//   reply --(main thread, readyRead)--> pipe --(reader)--> caller
// When the pipe is full the main thread stops reading the reply. With
// the reply's read buffer bounded and HTTP/1.1, that stops reading the
// socket, so a paused stream exerts TCP backpressure instead of
// growing a buffer anywhere. The reader never waits on the main thread
// without polling its interrupt, so a main thread that is joining the
// reader cannot deadlock.

#include "bytesource.h"

class QNetworkAccessManager;

namespace vb::ytmusic {

// Installs the manager media requests use (main thread, before any
// stream opens; nullptr uninstalls). Without one, http(s) media falls
// back to FFmpeg's protocol stack.
void setMediaNetwork(QNetworkAccessManager *network);
bool mediaNetworkInstalled();

// `options` supplies the "headers" entry ("Name: value\r\n" lines).
// Returns nullptr when no network is installed or the URL is not http(s).
std::unique_ptr<ByteSource> makeQtHttpSource(const QByteArray &url, const AVDictionary *options);

} // namespace vb::ytmusic
