#pragma once

// Blocking byte source behind ReadAhead's reader thread. Two
// implementations: FFmpeg's protocol stack (files, and http when no Qt
// network is installed) and Qt's network stack (mediahttp.h).
//
// Every call happens on one thread: the reader, or the consumer for the
// initial open, never both at once. Blocking calls poll `interrupted`
// and return AVERROR_EXIT once it reports true.

#include <QByteArray>
#include <QtGlobal>

#include <cstdint>
#include <memory>

struct AVDictionary;

namespace vb::ytmusic {

class ByteSource {
public:
    using InterruptFn = int (*)(void *);
    virtual ~ByteSource() = default;
    // (Re)connects at `offset`, replacing any open connection.
    virtual int open(qint64 offset, InterruptFn interrupted, void *opaque) = 0;
    // > 0: bytes read. AVERROR_EOF at the end. < 0: error (AVERROR_HTTP_*
    // for HTTP statuses, so the decoder's classification applies).
    virtual int read(uint8_t *dst, int size) = 0;
    virtual void close() = 0;
    // Known after the first successful open.
    virtual qint64 size() const = 0;
    virtual bool seekable() const = 0;
};

// FFmpeg avio, with the protocol options in `options` (whitelist,
// headers, timeouts).
std::unique_ptr<ByteSource> makeAvioSource(const QByteArray &url, const AVDictionary *options);

} // namespace vb::ytmusic
