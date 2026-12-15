#include "readahead.h"

#include "mediahttp.h"

extern "C" {
#include <libavformat/avio.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/mem.h>
}

#include <sys/mman.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstring>

namespace vb::ytmusic {
namespace {

// Demuxer-facing AVIO buffer. FFmpeg's own default size.
constexpr int kAvioBufferBytes = 32 * 1024;
// One source read. Smaller than a block so progress is published often.
constexpr int kReadSliceBytes = 64 * 1024;
// How often a blocked consumer re-checks its interrupt callback.
constexpr auto kConsumerPoll = std::chrono::milliseconds(20);

// HTTP 4xx (except 429) and malformed requests mean the descriptor
// itself is unusable: reconnecting cannot help. Everything else
// (timeouts, resets, 5xx, 429, early EOF) is worth a reconnect.
bool fatalSourceError(int err)
{
    switch (err) {
    case AVERROR_HTTP_BAD_REQUEST:
    case AVERROR_HTTP_UNAUTHORIZED:
    case AVERROR_HTTP_FORBIDDEN:
    case AVERROR_HTTP_NOT_FOUND:
    case AVERROR_HTTP_OTHER_4XX:
    case AVERROR(ENOMEM):
    case AVERROR(EINVAL):
    case AVERROR(ENOSYS):
    case AVERROR_PROTOCOL_NOT_FOUND:
    case AVERROR_INVALIDDATA:
        return true;
    default:
        return false;
    }
}

std::chrono::milliseconds backoff(int failures)
{
    // 250 ms, 500 ms, 1 s, ... capped at 8 s.
    const int shift = std::clamp(failures, 0, 5);
    return std::chrono::milliseconds(250 << shift);
}

} // namespace

struct ReadAhead::Block {};

void ReadAhead::BlockFree::operator()(Block *b) const
{
    if (b)
        ::munmap(b, size_t(kBlockBytes));
}

ReadAhead::BlockPtr ReadAhead::mapBlock()
{
    // Anonymous mappings are zero-fill-on-demand: a block costs RSS
    // only for the pages actually written, and munmap returns it to the
    // kernel at once, independent of allocator state.
    void *p = ::mmap(nullptr, size_t(kBlockBytes), PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED)
        return {};
    return BlockPtr(static_cast<Block *>(p));
}

ReadAhead::ReadAhead(InterruptFn interrupt, void *interruptOpaque, qsizetype budget,
                     std::atomic<qint64> *aheadOut)
    : _interrupt(interrupt)
    , _interruptOpaque(interruptOpaque)
    , _budget(std::max<qsizetype>(budget, kBlockBytes))
    , _aheadOut(aheadOut)
{
}

int ReadAhead::open(const char *url, const AVDictionary *options, InterruptFn interrupt,
                    void *interruptOpaque, qsizetype budgetBytes,
                    std::atomic<qint64> *aheadOut, std::unique_ptr<ReadAhead> &out)
{
    std::unique_ptr<ReadAhead> ra(new ReadAhead(interrupt, interruptOpaque, budgetBytes, aheadOut));
    // Prefer the process's Qt network stack for http(s): one TLS stack
    // and one trust store (mediahttp.h).
    ra->_src = makeQtHttpSource(QByteArray(url), options);
    if (!ra->_src)
        ra->_src = makeAvioSource(QByteArray(url), options);
    if (!ra->_src)
        return AVERROR(ENOMEM);
    const int err = ra->openSource(0, true);
    if (err < 0)
        return err;
    ra->_size = ra->_src->size();
    const bool seekable = ra->_src->seekable();
    auto *buffer = static_cast<unsigned char *>(av_malloc(kAvioBufferBytes));
    if (!buffer)
        return AVERROR(ENOMEM);
    ra->_avio = avio_alloc_context(buffer, kAvioBufferBytes, 0, ra.get(), &ReadAhead::readCb,
                                   nullptr, seekable ? &ReadAhead::seekCb : nullptr);
    if (!ra->_avio) {
        av_free(buffer);
        return AVERROR(ENOMEM);
    }
    ra->_avio->seekable = seekable ? AVIO_SEEKABLE_NORMAL : 0;
    ra->_seekable = seekable;
    ra->_thread = std::thread([p = ra.get()] { p->run(); });
    out = std::move(ra);
    return 0;
}

ReadAhead::~ReadAhead()
{
    {
        std::lock_guard lock(_mutex);
        _stop.store(true);
        _abortIo.store(true);
    }
    _cv.notify_all();
    if (_thread.joinable())
        _thread.join();
    closeSource();
    _src.reset();
    if (_avio) {
        av_freep(&_avio->buffer);
        avio_context_free(&_avio);
    }
    std::lock_guard lock(_mutex);
    _blocks.clear();
    if (_aheadOut)
        _aheadOut->store(0, std::memory_order_relaxed);
}

int ReadAhead::ioInterrupt(void *opaque)
{
    auto *self = static_cast<ReadAhead *>(opaque);
    if (self->_stop.load(std::memory_order_relaxed) || self->_abortIo.load(std::memory_order_relaxed))
        return 1;
    // Only the initial open runs on the consumer's thread, where the
    // consumer's own callback (deadline, transport command) is safe.
    return self->_openingOnConsumer.load(std::memory_order_relaxed)
            && self->_interrupt && self->_interrupt(self->_interruptOpaque)
        ? 1 : 0;
}

int ReadAhead::openSource(qint64 offset, bool consumerThread)
{
    closeSource();
    _openingOnConsumer.store(consumerThread, std::memory_order_relaxed);
    const int err = _src->open(offset, &ReadAhead::ioInterrupt, this);
    _openingOnConsumer.store(false, std::memory_order_relaxed);
    _srcOpen = err >= 0;
    return err;
}

void ReadAhead::closeSource()
{
    if (_srcOpen) {
        _src->close();
        _srcOpen = false;
    }
}

qint64 ReadAhead::bytesAhead() const
{
    std::lock_guard lock(_mutex);
    return aheadLocked();
}

qsizetype ReadAhead::mappedBlocks() const
{
    std::lock_guard lock(_mutex);
    return qsizetype(_blocks.size());
}

void ReadAhead::publishLocked()
{
    if (_aheadOut)
        _aheadOut->store(aheadLocked(), std::memory_order_relaxed);
}

void ReadAhead::releaseConsumedLocked()
{
    // Drop whole blocks that lie entirely behind the read-back window.
    // The block the reader is filling always starts at or after _end,
    // which is >= _readPos, so it is never the one released here.
    while (!_blocks.empty() && _readPos - (_first + kBlockBytes) >= kReadBackBytes) {
        _blocks.pop_front();
        _first += kBlockBytes;
    }
}

void ReadAhead::dropAllLocked(qint64 at)
{
    _blocks.clear();
    _first = _readPos = _end = at;
    _eof = false;
    _error = 0;
}

void ReadAhead::run()
{
    std::unique_lock lock(_mutex);
    int failures = 0;
    while (!_stop.load(std::memory_order_relaxed)) {
        if (_resetPending) {
            const qint64 target = _resetTarget;
            const quint64 serial = _resetSerial;
            dropAllLocked(target);
            publishLocked();
            _abortIo.store(false);
            lock.unlock();
            closeSource();
            const bool pastEnd = _size >= 0 && target >= _size;
            const int err = pastEnd ? 0 : openSource(target, false);
            lock.lock();
            if (serial != _resetSerial)
                continue; // superseded: the next pass handles the newer target
            _resetPending = false;
            _resetResult = err;
            failures = 0;
            if (err < 0)
                _error = err;
            else if (pastEnd)
                _eof = true;
            _consumerCv.notify_all();
            continue;
        }
        if (_eof || _error) {
            _cv.wait(lock, [this] { return _stop.load() || _resetPending; });
            continue;
        }
        if (!_srcOpen) {
            // Reconnect at the first missing byte after a transient error.
            // The buffered audio keeps playing meanwhile. The consumer's
            // own deadline bounds an outage that outlasts the buffer.
            if (_cv.wait_for(lock, backoff(failures),
                             [this] { return _stop.load() || _resetPending; }))
                continue;
            const quint64 serial = _resetSerial;
            const qint64 at = _end;
            lock.unlock();
            const int err = openSource(at, false);
            lock.lock();
            if (serial != _resetSerial || _resetPending)
                continue; // the reset path closes whatever was opened
            if (err < 0) {
                if (fatalSourceError(err)) {
                    _error = err;
                    _consumerCv.notify_all();
                } else {
                    ++failures;
                }
            } else {
                _reconnects.fetch_add(1, std::memory_order_relaxed);
            }
            continue;
        }
        if (aheadLocked() >= _budget) {
            _cv.wait(lock, [this] {
                return _stop.load() || _resetPending || aheadLocked() < _budget;
            });
            continue;
        }

        const qint64 offset = _end - _first;
        const size_t index = size_t(offset / kBlockBytes);
        const qsizetype inner = qsizetype(offset % kBlockBytes);
        if (index == _blocks.size()) {
            BlockPtr block = mapBlock();
            if (!block) {
                _error = AVERROR(ENOMEM);
                _consumerCv.notify_all();
                continue;
            }
            _blocks.push_back(std::move(block));
        }
        uint8_t *dst = reinterpret_cast<uint8_t *>(_blocks[index].get()) + inner;
        const int want = int(std::min<qsizetype>(kBlockBytes - inner, kReadSliceBytes));
        const quint64 serial = _resetSerial;
        lock.unlock();
        const int n = _src->read(dst, want);
        lock.lock();
        if (serial != _resetSerial || _resetPending)
            continue;
        if (n > 0) {
            _end += n;
            failures = 0;
            publishLocked();
            _consumerCv.notify_all();
            continue;
        }
        if (_stop.load())
            break;
        const bool atEnd = n == 0 || n == AVERROR_EOF;
        if (atEnd && (_size < 0 || _end >= _size)) {
            _eof = true;
            _consumerCv.notify_all();
            continue;
        }
        // Early EOF (connection closed mid-body) or an error.
        lock.unlock();
        closeSource();
        lock.lock();
        const int err = atEnd ? AVERROR(ECONNRESET) : n;
        if (fatalSourceError(err) || !_seekable) {
            _error = err;
            _consumerCv.notify_all();
        } else {
            ++failures;
        }
    }
}

bool ReadAhead::consumerInterrupted() const
{
    return _interrupt && _interrupt(_interruptOpaque);
}

int ReadAhead::readCb(void *opaque, uint8_t *buf, int size)
{
    return static_cast<ReadAhead *>(opaque)->consumerRead(buf, size);
}

int64_t ReadAhead::seekCb(void *opaque, int64_t offset, int whence)
{
    return static_cast<ReadAhead *>(opaque)->consumerSeek(offset, whence);
}

int ReadAhead::consumerRead(uint8_t *buf, int size)
{
    std::unique_lock lock(_mutex);
    for (;;) {
        if (!_resetPending) {
            const qint64 avail = _end - _readPos;
            if (avail > 0) {
                const int total = int(std::min<qint64>(avail, size));
                int done = 0;
                while (done < total) {
                    const qint64 offset = _readPos - _first;
                    const qsizetype inner = qsizetype(offset % kBlockBytes);
                    const auto *src = reinterpret_cast<const uint8_t *>(
                                          _blocks[size_t(offset / kBlockBytes)].get())
                        + inner;
                    const int n = int(std::min<qint64>(total - done, kBlockBytes - inner));
                    std::memcpy(buf + done, src, size_t(n));
                    done += n;
                    _readPos += n;
                }
                releaseConsumedLocked();
                publishLocked();
                lock.unlock();
                _cv.notify_one(); // room for the reader
                return done;
            }
            if (_error)
                return _error;
            if (_eof)
                return AVERROR_EOF;
        }
        if (consumerInterrupted())
            return AVERROR_EXIT;
        _consumerCv.wait_for(lock, kConsumerPoll);
    }
}

int64_t ReadAhead::consumerSeek(int64_t offset, int whence)
{
    whence &= ~AVSEEK_FORCE;
    if (whence == AVSEEK_SIZE)
        return _size >= 0 ? _size : AVERROR(ENOSYS);
    std::unique_lock lock(_mutex);
    int64_t target;
    switch (whence) {
    case SEEK_SET: target = offset; break;
    case SEEK_CUR: target = _readPos + offset; break;
    case SEEK_END:
        if (_size < 0)
            return AVERROR(ENOSYS);
        target = _size + offset;
        break;
    default: return AVERROR(EINVAL);
    }
    if (target < 0)
        return AVERROR(EINVAL);

    if (!_resetPending && target >= _first && target <= _end) {
        // Inside the buffer: no network at all.
        _readPos = target;
        releaseConsumedLocked();
        publishLocked();
        lock.unlock();
        _cv.notify_one();
        return target;
    }
    if (!_resetPending && !_eof && !_error && target > _end
        && target - _readPos <= _budget) {
        // Just ahead of what is arriving on the open connection:
        // waiting is cheaper than a new connection.
        while (!_resetPending && !_eof && !_error && _end < target) {
            if (consumerInterrupted())
                return AVERROR_EXIT;
            _consumerCv.wait_for(lock, kConsumerPoll);
        }
        if (!_resetPending && _end >= target) {
            _readPos = target;
            releaseConsumedLocked();
            publishLocked();
            lock.unlock();
            _cv.notify_one();
            return target;
        }
    }

    // Outside the buffer: the reader drops everything and reopens there.
    _resetPending = true;
    _resetTarget = target;
    const quint64 serial = ++_resetSerial;
    _abortIo.store(true);
    _cv.notify_all();
    while (_resetPending || serial != _resetSerial) {
        if (consumerInterrupted())
            return AVERROR_EXIT;
        _consumerCv.wait_for(lock, kConsumerPoll);
    }
    return _resetResult < 0 ? _resetResult : target;
}

namespace {

class AvioSource final : public ByteSource {
public:
    AvioSource(QByteArray url, AVDictionary *options) : _url(std::move(url)), _options(options) {}
    ~AvioSource() override
    {
        close();
        av_dict_free(&_options);
    }

    int open(qint64 offset, InterruptFn interrupted, void *opaque) override
    {
        close();
        AVDictionary *opts = nullptr;
        if (av_dict_copy(&opts, _options, 0) < 0)
            return AVERROR(ENOMEM);
        if (offset > 0)
            av_dict_set_int(&opts, "offset", offset, 0);
        const AVIOInterruptCB cb{interrupted, opaque};
        AVIOContext *pb = nullptr;
        const int err = avio_open2(&pb, _url.constData(), AVIO_FLAG_READ, &cb, &opts);
        // http consumes "offset" and requests a byte range. A protocol
        // without that option leaves it unused: position it explicitly.
        const bool offsetUnused = offset > 0 && av_dict_get(opts, "offset", nullptr, 0);
        av_dict_free(&opts);
        if (err < 0)
            return err;
        if (offsetUnused) {
            const int64_t at = avio_seek(pb, offset, SEEK_SET);
            if (at < 0) {
                avio_closep(&pb);
                return int(at);
            }
        }
        _pb = pb;
        if (offset == 0) {
            _size = avio_size(pb);
            _seekable = (pb->seekable & AVIO_SEEKABLE_NORMAL) != 0;
        }
        return 0;
    }
    int read(uint8_t *dst, int size) override { return _pb ? avio_read_partial(_pb, dst, size) : AVERROR(EINVAL); }
    void close() override
    {
        if (_pb)
            avio_closep(&_pb);
    }
    qint64 size() const override { return _size; }
    bool seekable() const override { return _seekable; }

private:
    const QByteArray _url;
    AVDictionary *_options;
    AVIOContext *_pb = nullptr;
    qint64 _size = -1;
    bool _seekable = false;
};

} // namespace

std::unique_ptr<ByteSource> makeAvioSource(const QByteArray &url, const AVDictionary *options)
{
    AVDictionary *copy = nullptr;
    if (av_dict_copy(&copy, options, 0) < 0) {
        av_dict_free(&copy);
        return {};
    }
    return std::make_unique<AvioSource>(url, copy);
}

} // namespace vb::ytmusic
