#pragma once

// Compressed read-ahead between the network and the demuxer.
//
// Network sources are buffered here as *encoded* bytes instead of as
// decoded PCM. A YouTube audio stream is Opus or AAC at 0.13 to
// 0.26 Mbit/s. Decoded stereo float32 at 48 kHz is 3.07 Mbit/s. The same
// stall tolerance therefore costs 12 to 24 times less memory here than
// in the PCM ring, which now only has to absorb decoder scheduling jitter
// and can stay a few seconds long.
//
// Structure: a dedicated reader thread pulls bytes from FFmpeg's
// protocol stack (http/tls) into a chain of fixed-size anonymous mmap
// blocks. The demuxer reads them through a custom AVIOContext. Blocks
// are mapped on demand and unmapped as soon as the consumer has moved a
// read-back window past them, so resident memory tracks what is
// actually buffered. Nothing goes through malloc, so freed memory
// cannot be stranded in a fragmented heap or a per-thread arena.
//
// Concurrency: one producer (the reader thread), one consumer (the
// decoder worker, through the AVIO callbacks). Block-list edits and
// position updates happen under one mutex. The reader fills the tail
// block outside the lock, past `end`, which the consumer never reads.
// A reposition is the only operation that discards blocks. The reader
// performs it on request, so a block is never unmapped under a write
// that is in progress.
//
// Failure semantics: a read error is parked and reported only after
// the consumer has drained every byte that arrived before it. Transient
// transport errors are retried in the background by reopening at the
// current byte offset, so a stall shorter than the buffered audio never
// reaches the decoder. HTTP 4xx is never retried because the descriptor
// is dead. It surfaces once the buffered audio has been played.

#include "bytesource.h"

#include <QByteArray>
#include <QtGlobal>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>

struct AVIOContext;
struct AVDictionary;

namespace vb::ytmusic {

class ReadAhead {
public:
    // Block granularity of the buffer. Large enough to be a whole
    // number of pages and to amortize mmap, small enough that the
    // resident overshoot past the budget is negligible.
    static constexpr qsizetype kBlockBytes = 256 * 1024;
    // Consumed bytes kept for short backward seeks by the demuxer
    // (probing, resync). Larger backward seeks reopen at the offset.
    static constexpr qsizetype kReadBackBytes = 256 * 1024;

    using InterruptFn = int (*)(void *);

    // Opens `url` with `options` (protocol options: headers, timeouts,
    // whitelist), on the calling thread, honoring `interrupt`. On
    // success returns a running read-ahead whose avio() can be handed
    // to avformat with AVFMT_FLAG_CUSTOM_IO. `budgetBytes` caps the
    // bytes held ahead of the consumer. `aheadOut`, when given, always
    // carries the current number of bytes ahead (lock-free, for UI).
    static int open(const char *url, const AVDictionary *options,
                    InterruptFn interrupt, void *interruptOpaque, qsizetype budgetBytes,
                    std::atomic<qint64> *aheadOut, std::unique_ptr<ReadAhead> &out);

    ~ReadAhead();
    ReadAhead(const ReadAhead &) = delete;
    ReadAhead &operator=(const ReadAhead &) = delete;

    AVIOContext *avio() const { return _avio; }
    qint64 size() const { return _size; }

    // Diagnostics and tests.
    qint64 bytesAhead() const;
    int reconnects() const { return _reconnects.load(std::memory_order_relaxed); }
    qsizetype mappedBlocks() const;

private:
    ReadAhead(InterruptFn interrupt, void *interruptOpaque, qsizetype budget,
              std::atomic<qint64> *aheadOut);

    static int ioInterrupt(void *opaque);
    static int readCb(void *opaque, uint8_t *buf, int size);
    static int64_t seekCb(void *opaque, int64_t offset, int whence);

    int openSource(qint64 offset, bool consumerThread);
    void closeSource();
    void run();
    int consumerRead(uint8_t *buf, int size);
    int64_t consumerSeek(int64_t offset, int whence);
    bool consumerInterrupted() const;

    // Under _mutex.
    void releaseConsumedLocked();
    void dropAllLocked(qint64 at);
    void publishLocked();
    qint64 aheadLocked() const { return _end - _readPos; }

    struct Block;
    struct BlockFree { void operator()(Block *b) const; };
    using BlockPtr = std::unique_ptr<Block, BlockFree>;
    static BlockPtr mapBlock();

    // Fixed at open.
    InterruptFn _interrupt;
    void *_interruptOpaque;
    const qsizetype _budget;
    std::atomic<qint64> *_aheadOut;
    qint64 _size = -1;
    bool _seekable = false;
    AVIOContext *_avio = nullptr; // consumer-side custom context

    // Reader thread only (and the opening thread before the reader starts).
    std::unique_ptr<ByteSource> _src; // Qt http, or FFmpeg avio
    bool _srcOpen = false;
    std::atomic<bool> _openingOnConsumer{false};

    std::thread _thread;
    mutable std::mutex _mutex;
    std::condition_variable _cv; // reader waits: room, reposition, stop
    std::condition_variable _consumerCv; // consumer waits: data, reposition done
    std::atomic<bool> _stop{false};
    std::atomic<bool> _abortIo{false}; // interrupts a blocking source read

    // Protected by _mutex. Absolute byte offsets in the source.
    std::deque<BlockPtr> _blocks;
    qint64 _first = 0; // offset of _blocks.front()'s first byte
    qint64 _readPos = 0; // consumer position, _first <= _readPos <= _end
    qint64 _end = 0; // bytes below this are valid
    bool _eof = false;
    int _error = 0; // parked source error, reported at _end
    bool _resetPending = false;
    qint64 _resetTarget = 0;
    int _resetResult = 0;
    quint64 _resetSerial = 0;
    std::atomic<int> _reconnects{0};
};

} // namespace vb::ytmusic
