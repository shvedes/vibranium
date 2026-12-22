#pragma once

// Lyrics acquisition off the main thread.
//
// LyricsWorker lives on its own QThread and owns its own
// QNetworkAccessManager, so lyric lookups (a third-party service with
// its own latency) never share the InnerTube scheduler's slots and never
// run response parsing on the thread that serves IPC and playback.
//
// Source: lrclib.net (keyless, the same service and scoring rules the
// shell's Player View and the MPD player use; scoring lives in the
// shared src/lib/lyrics). One search request per lookup; synced LRC
// beats plain text, and among equals the duration closest to the
// playing track wins. VB_YT_MUSIC_LYRICS_BASE overrides the API base
// for controlled test fixtures.
//
// Results are delivered with `finished` (queued to the owner's thread):
// result = vb::lyrics::toJson(...) shape {source, synced, lines:[{t,x}], text}
// or noneJson for a definitive absence
// ok = false for transport/parse failures (not cached as absence)

#include <QJsonObject>
#include <QObject>
#include <QNetworkProxy>
#include <QString>

#include <memory>

class QNetworkAccessManager;

namespace vb::ytmusic {

struct LyricsQuery {
    QString title;
    QString artist;
    QString album;
    double durationSec = 0;
};

class LyricsWorker : public QObject {
    Q_OBJECT
public:
    explicit LyricsWorker(QObject *parent = nullptr);
    ~LyricsWorker() override;

public slots:
    // Thread-safe to invoke via QMetaObject::invokeMethod (queued).
    void fetch(quint64 requestId, const QString &title, const QString &artist,
               const QString &album, double durationSec, const QNetworkProxy &proxy);

signals:
    void finished(quint64 requestId, const QJsonObject &result, bool ok);

private:
    QNetworkAccessManager *_net = nullptr; // created lazily on the worker thread
    QNetworkProxy _familyProxy;
};

} // namespace vb::ytmusic
