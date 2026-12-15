#include "mediahttp.h"

extern "C" {
#include <libavutil/dict.h>
#include <libavutil/error.h>
}

#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QPointer>
#include <QTimer>
#include <QUrl>

#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <mutex>

namespace vb::ytmusic {
namespace {

std::atomic<QNetworkAccessManager *> gNetwork{nullptr};

// Bytes in flight between the main thread and the reader. It also
// bounds the reply's own read buffer, so a stalled stream holds at
// most about twice this much.
constexpr qsizetype kPipeBytes = 256 * 1024;
// No byte for this long while the reader wants data: the connection is
// dead. The reader reconnects at the same offset (ReadAhead).
constexpr int kInactivityMs = 10000;
constexpr auto kPoll = std::chrono::milliseconds(20);

struct Pipe {
    std::mutex mutex;
    std::condition_variable cv;
    QByteArray data;
    qsizetype head = 0; // consumed prefix of `data`
    bool headers = false; // response accepted (status, size known)
    bool finished = false; // no more bytes will arrive
    int error = 0; // with `finished`: 0 = clean end of body
    qint64 size = -1;
    bool seekable = false;
    bool stalled = false; // the main thread stopped reading: pipe full

    qsizetype available() const { return data.size() - head; }
};

int statusError(int status)
{
    switch (status) {
    case 400: return AVERROR_HTTP_BAD_REQUEST;
    case 401: return AVERROR_HTTP_UNAUTHORIZED;
    case 403: return AVERROR_HTTP_FORBIDDEN;
    case 404: return AVERROR_HTTP_NOT_FOUND;
    case 429: return AVERROR_HTTP_TOO_MANY_REQUESTS;
    default: return status >= 500 ? AVERROR_HTTP_SERVER_ERROR : AVERROR_HTTP_OTHER_4XX;
    }
}

// "bytes 100-199/1000" -> 1000; -1 when absent or "*".
qint64 contentRangeTotal(const QByteArray &value)
{
    const qsizetype slash = value.lastIndexOf('/');
    if (slash < 0)
        return -1;
    bool ok = false;
    const qint64 total = value.mid(slash + 1).trimmed().toLongLong(&ok);
    return ok && total >= 0 ? total : -1;
}

// Lives on the network manager's thread. Owns the reply.
class Feed : public QObject {
public:
    Feed(std::shared_ptr<Pipe> pipe, QNetworkRequest request, qint64 offset)
        : _pipe(std::move(pipe)), _request(std::move(request)), _offset(offset)
    {
    }

    void start(QNetworkAccessManager *network)
    {
        // Created here, on the network thread this object was moved to.
        _idle = new QTimer(this);
        _idle->setSingleShot(true);
        _idle->setInterval(kInactivityMs);
        connect(_idle, &QTimer::timeout, this, [this] {
            _timedOut = true;
            if (_reply)
                _reply->abort();
        });
        _reply = network->get(_request);
        _reply->setReadBufferSize(kPipeBytes);
        connect(_reply, &QNetworkReply::metaDataChanged, this, &Feed::onMetaData);
        connect(_reply, &QNetworkReply::readyRead, this, &Feed::drain);
        connect(_reply, &QNetworkReply::finished, this, &Feed::onFinished);
        _idle->start();
    }

    // Reader made room after a stall.
    void resume()
    {
        if (!_reply)
            return;
        if (!_replyDone)
            _idle->start();
        drain();
    }

    void shutdown()
    {
        if (_reply) {
            _reply->disconnect(this);
            _reply->abort();
            _reply->deleteLater();
            _reply = nullptr;
        }
        deleteLater();
    }

private:
    void publish(int error)
    {
        {
            std::lock_guard lock(_pipe->mutex);
            if (_pipe->finished)
                return;
            _pipe->finished = true;
            _pipe->error = error;
        }
        _pipe->cv.notify_all();
        _idle->stop();
    }

    void onMetaData()
    {
        if (_accepted || !_reply)
            return;
        const int status = _reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        if (status >= 300 && status < 400)
            return; // redirect hop; the policy follows it
        if (status >= 400) {
            _statusError = statusError(status);
            publish(_statusError);
            _reply->abort();
            return;
        }
        qint64 size = -1;
        bool seekable = false;
        if (status == 206) {
            size = contentRangeTotal(_reply->rawHeader("Content-Range"));
            seekable = true;
        } else if (status == 200 && _offset == 0) {
            const QVariant length = _reply->header(QNetworkRequest::ContentLengthHeader);
            size = length.isValid() ? length.toLongLong() : -1;
            seekable = _reply->rawHeader("Accept-Ranges").contains("bytes");
        } else {
            // A full body for a ranged request would put wrong bytes at
            // the requested offset.
            _statusError = AVERROR_INVALIDDATA;
            publish(_statusError);
            _reply->abort();
            return;
        }
        _accepted = true;
        {
            std::lock_guard lock(_pipe->mutex);
            _pipe->headers = true;
            _pipe->size = size;
            _pipe->seekable = seekable;
        }
        _pipe->cv.notify_all();
    }

    void drain()
    {
        if (!_reply || !_accepted)
            return;
        if (!_replyDone)
            _idle->start();
        for (;;) {
            qsizetype room;
            {
                std::lock_guard lock(_pipe->mutex);
                room = kPipeBytes - _pipe->available();
                if (room <= 0) {
                    _pipe->stalled = true;
                    break;
                }
            }
            const qint64 ready = _reply->bytesAvailable();
            if (ready <= 0)
                break;
            const QByteArray chunk = _reply->read(qMin<qint64>(room, ready));
            if (chunk.isEmpty())
                break;
            {
                std::lock_guard lock(_pipe->mutex);
                if (_pipe->head > 0 && _pipe->head >= _pipe->data.size() / 2) {
                    _pipe->data.remove(0, _pipe->head);
                    _pipe->head = 0;
                }
                _pipe->data.append(chunk);
            }
            _pipe->cv.notify_all();
        }
        bool stalled;
        {
            std::lock_guard lock(_pipe->mutex);
            stalled = _pipe->stalled;
        }
        if (stalled)
            _idle->stop(); // waiting on the reader is not a dead connection
        maybeFinish();
    }

    void onFinished()
    {
        if (!_reply)
            return;
        _replyDone = true;
        const QNetworkReply::NetworkError error = _reply->error();
        if (_statusError) {
            _finalError = _statusError;
        } else if (error == QNetworkReply::NoError) {
            _finalError = 0;
        } else {
            const int status = _reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
            if (status >= 400)
                _finalError = statusError(status);
            else if (_timedOut || error == QNetworkReply::TimeoutError)
                _finalError = AVERROR(ETIMEDOUT);
            else if (error == QNetworkReply::RemoteHostClosedError)
                _finalError = AVERROR(ECONNRESET);
            else
                _finalError = AVERROR(EIO);
            if (!_accepted) {
                publish(_finalError);
                return;
            }
        }
        _idle->stop();
        drain(); // bytes still buffered in the reply are delivered first
    }

    void maybeFinish()
    {
        if (_replyDone && _reply && _reply->bytesAvailable() <= 0)
            publish(_finalError);
    }

    std::shared_ptr<Pipe> _pipe;
    QNetworkRequest _request;
    const qint64 _offset;
    QPointer<QNetworkReply> _reply; // child of the manager: may die first at teardown
    QTimer *_idle = nullptr;
    bool _accepted = false;
    bool _replyDone = false;
    bool _timedOut = false;
    int _statusError = 0;
    int _finalError = 0;
};

class QtHttpSource final : public ByteSource {
public:
    QtHttpSource(QNetworkAccessManager *network, QUrl url, QList<QPair<QByteArray, QByteArray>> headers)
        : _network(network), _url(std::move(url)), _headers(std::move(headers))
    {
    }
    ~QtHttpSource() override { close(); }

    int open(qint64 offset, InterruptFn interrupted, void *opaque) override
    {
        close();
        _interrupted = interrupted;
        _opaque = opaque;
        QNetworkRequest request(_url);
        for (const auto &[name, value] : std::as_const(_headers))
            request.setRawHeader(name, value);
        request.setRawHeader("Range", "bytes=" + QByteArray::number(offset) + '-');
        // Exact byte offsets: no transparent decompression.
        request.setRawHeader("Accept-Encoding", "identity");
        // HTTP/1.1, so the bounded read buffer becomes TCP backpressure.
        request.setAttribute(QNetworkRequest::Http2AllowedAttribute, false);
        request.setAttribute(QNetworkRequest::CookieLoadControlAttribute, QNetworkRequest::Manual);
        request.setAttribute(QNetworkRequest::CookieSaveControlAttribute, QNetworkRequest::Manual);
        request.setAttribute(QNetworkRequest::CacheLoadControlAttribute, QNetworkRequest::AlwaysNetwork);
        request.setAttribute(QNetworkRequest::CacheSaveControlAttribute, false);
        request.setAttribute(QNetworkRequest::RedirectPolicyAttribute,
                             QNetworkRequest::NoLessSafeRedirectPolicy);
        // Inactivity is judged by the feed, which knows when a quiet
        // connection is only waiting on a full pipe.
        request.setTransferTimeout(24 * 3600 * 1000);

        _pipe = std::make_shared<Pipe>();
        auto *feed = new Feed(_pipe, request, offset);
        feed->moveToThread(_network->thread());
        _feed = feed;
        QMetaObject::invokeMethod(feed, [feed, network = _network] { feed->start(network); },
                                  Qt::QueuedConnection);

        std::unique_lock lock(_pipe->mutex);
        while (!_pipe->headers && !_pipe->finished) {
            if (interruptedNow()) {
                lock.unlock();
                close();
                return AVERROR_EXIT;
            }
            _pipe->cv.wait_for(lock, kPoll);
        }
        if (!_pipe->headers) {
            const int error = _pipe->error ? _pipe->error : AVERROR(EIO);
            lock.unlock();
            close();
            return error;
        }
        if (_pipe->size >= 0)
            _size = _pipe->size;
        if (offset == 0)
            _seekable = _pipe->seekable && _pipe->size >= 0;
        return 0;
    }

    int read(uint8_t *dst, int size) override
    {
        if (!_pipe)
            return AVERROR(EINVAL);
        std::unique_lock lock(_pipe->mutex);
        for (;;) {
            const qsizetype available = _pipe->available();
            if (available > 0) {
                const int n = int(qMin<qsizetype>(available, size));
                std::memcpy(dst, _pipe->data.constData() + _pipe->head, size_t(n));
                _pipe->head += n;
                const bool resume = _pipe->stalled && _pipe->available() <= kPipeBytes / 2;
                if (resume)
                    _pipe->stalled = false;
                lock.unlock();
                if (resume && _feed)
                    QMetaObject::invokeMethod(_feed, [feed = _feed] { feed->resume(); },
                                              Qt::QueuedConnection);
                return n;
            }
            if (_pipe->finished)
                return _pipe->error ? _pipe->error : AVERROR_EOF;
            if (interruptedNow())
                return AVERROR_EXIT;
            _pipe->cv.wait_for(lock, kPoll);
        }
    }

    void close() override
    {
        if (_feed) {
            QMetaObject::invokeMethod(_feed, [feed = _feed] { feed->shutdown(); },
                                      Qt::QueuedConnection);
            _feed = nullptr;
        }
        _pipe.reset();
    }

    qint64 size() const override { return _size; }
    bool seekable() const override { return _seekable; }

private:
    bool interruptedNow() const { return _interrupted && _interrupted(_opaque); }

    QNetworkAccessManager *_network;
    const QUrl _url;
    const QList<QPair<QByteArray, QByteArray>> _headers;
    std::shared_ptr<Pipe> _pipe;
    Feed *_feed = nullptr; // deleted only by its own shutdown(), which close() posts
    InterruptFn _interrupted = nullptr;
    void *_opaque = nullptr;
    qint64 _size = -1;
    bool _seekable = false;
};

} // namespace

void setMediaNetwork(QNetworkAccessManager *network)
{
    gNetwork.store(network);
}

bool mediaNetworkInstalled()
{
    return gNetwork.load() != nullptr;
}

std::unique_ptr<ByteSource> makeQtHttpSource(const QByteArray &url, const AVDictionary *options)
{
    QNetworkAccessManager *network = gNetwork.load();
    const QUrl parsed = QUrl::fromEncoded(url, QUrl::StrictMode);
    if (!network || !parsed.isValid()
        || (parsed.scheme() != QLatin1String("https") && parsed.scheme() != QLatin1String("http")))
        return {};
    QList<QPair<QByteArray, QByteArray>> headers;
    if (const AVDictionaryEntry *entry = av_dict_get(options, "headers", nullptr, 0)) {
        for (const QByteArray &line : QByteArray(entry->value).split('\n')) {
            const QByteArray trimmed = line.trimmed();
            const qsizetype colon = trimmed.indexOf(':');
            if (colon > 0)
                headers.append({trimmed.left(colon).trimmed(), trimmed.mid(colon + 1).trimmed()});
        }
    }
    return std::make_unique<QtHttpSource>(network, parsed, std::move(headers));
}

} // namespace vb::ytmusic
