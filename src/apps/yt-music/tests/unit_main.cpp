// Unit tests: queue authority, PCM ring, playback clock, state names.
// Native tests use bounded in-memory PCM fixtures and the diagnostic
// null sink. No network or audio device is required.

#include "account.h"
#include "decoder.h"
#include "domain.h"
#include "downloads.h"
#include "innertube.h"
#include "innertube_player.h"
#include "provider.h"
#include "remux.h"
#include "innertube_write.h"
#include "actions.h"
#include "artwork.h"
#include "shell_settings.h"
#include "lyrics_manager.h"

extern "C" {
#include <libavformat/avformat.h>
}
#include "playback.h"
#include "queue.h"
#include "ring.h"
#include "readahead.h"
#include "album_discs.h"
#include "mixer.h"

#include <QCoreApplication>
#include <QJSEngine>

#include <iostream>
#include <QCryptographicHash>
#include <QDataStream>
#include <QTemporaryDir>
#include <QFile>
#include <QJsonDocument>
#include <QNetworkReply>
#include <QDir>
#include <QRandomGenerator>
#include <QUrl>
#include <QUrlQuery>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <vector>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>

using namespace vb::ytmusic;

static int failures = 0;
static int checks = 0;

#define CHECK(cond)                                                            \
    do {                                                                       \
        ++checks;                                                              \
        if (!(cond)) {                                                         \
            ++failures;                                                        \
            std::printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #cond);          \
        }                                                                      \
    } while (0)

static Track trk(const char *id)
{
    Track t;
    t.id = QString::fromUtf8(id);
    t.title = QStringLiteral("T-") + t.id;
    t.artist = QStringLiteral("A");
    return t;
}

void testQueue()
{
    Queue q(42);
    const quint64 e1 = q.append(trk("a"));
    const quint64 e2 = q.append(trk("a")); // duplicate track, distinct entry
    const quint64 e3 = q.append(trk("b"));
    CHECK(e1 != e2 && e2 != e3 && e1 != e3);
    CHECK(q.length() == 3);
    CHECK(q.setCurrent(e1));
    CHECK(q.advance(false) == e2);
    CHECK(q.currentEntryId() == e2);
    CHECK(q.advance(false) == e3);
    CHECK(q.advance(false) == 0); // end of queue, repeat off
    CHECK(q.currentEntryId() == e3);

    q.setRepeat(RepeatMode::All);
    CHECK(q.advance(true) == e1); // wrap
    q.setRepeat(RepeatMode::One);
    CHECK(q.advance(true) == e1); // automatic end repeats
    CHECK(q.advance(false) == e2); // explicit next does not

    // Previous walks back sequentially (no shuffle).
    CHECK(q.previous() == e1);
    CHECK(q.previous() == e1); // already first: stays

    // Remove current: successor becomes current.
    q.setRepeat(RepeatMode::Off);
    CHECK(q.removeEntry(e1));
    CHECK(q.currentEntryId() == e2);
    CHECK(q.length() == 2);

    // Move current entry; order respected by advance.
    CHECK(q.moveEntry(e3, 0));
    CHECK(q.entries()[0].entryId == e3);
    CHECK(q.currentEntryId() == e2);

    // Shuffle: advance visits every other entry before stopping
    // (repeat off), and never returns the current entry immediately.
    Queue s(7);
    QList<quint64> ids;
    for (int i = 0; i < 5; ++i)
        ids.append(s.append(trk("x")));
    s.setCurrent(ids[0]);
    s.setShuffle(true);
    QHash<quint64, int> seen;
    seen[ids[0]] = 1;
    quint64 nxt;
    int guard = 0;
    while ((nxt = s.advance(false)) != 0 && guard++ < 10)
        seen[nxt]++;
    CHECK(seen.size() == 5);
    for (quint64 id : ids)
        CHECK(seen.value(id) == 1);

    // replaceAll resets.
    Queue r(1);
    r.append(trk("old"));
    const quint64 cur = r.replaceAll({trk("n1"), trk("n2")}, 1);
    CHECK(r.length() == 2);
    CHECK(r.current()->track.id == QLatin1String("n2"));
    CHECK(cur == r.currentEntryId());

    // Clear.
    r.clear();
    CHECK(r.isEmpty());
    CHECK(r.currentEntryId() == 0);
    CHECK(r.advance(true) == 0);
}

void testRing()
{
    // Production sizing: a 2 s jitter ring, producer pauses at 1.5 s.
    // Stall tolerance is the compressed read-ahead's job (testReadAhead).
    CHECK(kPcmCapacityFrames == 48000 * 2);
    CHECK(kPcmHighFrames == 72000 && kPcmHighFrames < kPcmCapacityFrames);
    CHECK(readAheadBudget(160000) == 160000 / 8 * kReadAheadSec); // 6.3 MiB Opus
    CHECK(readAheadBudget(0) == 256000 / 8 * kReadAheadSec);
    CHECK(readAheadBudget(8000) == kReadAheadMinBytes);
    CHECK(readAheadBudget(2000000) == kReadAheadMaxBytes);
    PcmRing ring(8); // 8 frames capacity, stereo
    std::vector<float> in(64);
    for (int i = 0; i < 64; ++i)
        in[i] = float(i);
    // Write 6 frames (12 floats), read 4, write more (wraparound).
    CHECK(ring.write(in.data(), 6) == 6);
    CHECK(ring.availableFrames() == 6);
    std::vector<float> out(64, -1.0f);
    CHECK(ring.read(out.data(), 4) == 4);
    CHECK(out[0] == 0.0f && out[7] == 7.0f);
    CHECK(ring.write(in.data() + 12, 6) == 6); // wraps past capacity end
    CHECK(ring.availableFrames() == 8);
    CHECK(ring.read(out.data(), 8) == 8);
    CHECK(out[0] == 8.0f); // frames 4..5 then wrapped 6..11 (values 12..)
    // Partial write when full.
    CHECK(ring.write(in.data(), 4) == 4);
    CHECK(ring.write(in.data(), 4) == 4); // fills to capacity
    CHECK(ring.write(in.data(), 4) == 0); // full: nothing written

    // A flush discards unread PCM, preserves the first new write, and
    // leaves no consumer-side resynchronization step to drop later data.
    ring.flush();
    CHECK(ring.availableFrames() == 0);
    CHECK(ring.write(in.data() + 40, 3) == 3);
    CHECK(ring.read(out.data(), 8) == 3);
    CHECK(out[0] == 40.0f && out[5] == 45.0f);
}

bool writeWave(const QString &path, int frames);
std::atomic<bool> gReadAheadInterrupt{false};
int readAheadTestInterrupt(void *) { return gReadAheadInterrupt.load() ? 1 : 0; }

void testReadAhead()
{
    QTemporaryDir directory;
    CHECK(directory.isValid());
    const QString path = directory.filePath(QStringLiteral("stream.bin"));
    const qsizetype size = 3 * 1024 * 1024 + 123;
    const auto byteAt = [](qint64 i) { return char((quint64(i) * 2654435761u) >> 13); };
    {
        QByteArray data(size, Qt::Uninitialized);
        for (qsizetype i = 0; i < size; ++i)
            data[i] = byteAt(i);
        QFile file(path);
        CHECK(file.open(QIODevice::WriteOnly) && file.write(data) == size);
    }
    const auto matches = [&](const std::vector<uint8_t> &buf, int n, qint64 at) {
        for (int i = 0; i < n; ++i)
            if (char(buf[size_t(i)]) != byteAt(at + i))
                return false;
        return true;
    };
    const QByteArray url = "file:" + QFile::encodeName(path);
    AVDictionary *options = nullptr;
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    constexpr qsizetype budget = 512 * 1024;
    std::atomic<qint64> ahead{-1};
    std::unique_ptr<ReadAhead> ra;
    CHECK(ReadAhead::open(url.constData(), options, &readAheadTestInterrupt, nullptr, budget,
                          &ahead, ra) == 0);
    av_dict_free(&options);
    CHECK(ra && ra->size() == size);
    AVIOContext *pb = ra->avio();
    CHECK(avio_size(pb) == size);

    // The reader fills to the budget and stops: memory is bounded by
    // bytes ahead, not by the stream length.
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (ahead.load() < budget && std::chrono::steady_clock::now() < deadline)
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
    CHECK(ahead.load() >= budget && ahead.load() < budget + ReadAhead::kBlockBytes);
    CHECK(ra->mappedBlocks() <= budget / ReadAhead::kBlockBytes + 1);

    // Sequential read of the whole stream: exact bytes, bounded blocks.
    const qsizetype blockCap = (budget + ReadAhead::kReadBackBytes) / ReadAhead::kBlockBytes + 2;
    std::vector<uint8_t> buf(65536);
    qint64 at = 0;
    qsizetype maxBlocks = 0;
    bool exact = true;
    for (;;) {
        const int n = avio_read(pb, buf.data(), 4093);
        if (n <= 0)
            break;
        exact = exact && matches(buf, n, at);
        at += n;
        maxBlocks = std::max(maxBlocks, ra->mappedBlocks());
    }
    CHECK(exact);
    CHECK(at == size);
    CHECK(avio_feof(pb));
    CHECK(maxBlocks <= blockCap);
    CHECK(ahead.load() == 0);

    // Backward seek far outside the read-back window: repositions.
    CHECK(avio_seek(pb, 1000, SEEK_SET) == 1000);
    CHECK(avio_read(pb, buf.data(), 5000) == 5000 && matches(buf, 5000, 1000));
    // Forward seek well past the budget: repositions again.
    const qint64 far = 2 * 1024 * 1024 + 7;
    CHECK(avio_seek(pb, far, SEEK_SET) == far);
    CHECK(avio_read(pb, buf.data(), 30000) == 30000 && matches(buf, 30000, far));
    // Short backward seek inside the retained window: served from memory.
    CHECK(avio_seek(pb, far + 100, SEEK_SET) == far + 100);
    CHECK(avio_read(pb, buf.data(), 1000) == 1000 && matches(buf, 1000, far + 100));
    // Seek to the end: EOF without a connection; then back again.
    CHECK(avio_seek(pb, size, SEEK_SET) == size);
    CHECK(avio_read(pb, buf.data(), 10) == AVERROR_EOF);
    CHECK(avio_seek(pb, 0, SEEK_SET) == 0);
    CHECK(avio_read(pb, buf.data(), 64) == 64 && matches(buf, 64, 0));
    CHECK(ra->reconnects() == 0);
    ra.reset();
    CHECK(ahead.load() == 0);

    // A wave file demuxes and seeks through the read-ahead.
    const QString wave = directory.filePath(QStringLiteral("tone.wav"));
    CHECK(writeWave(wave, 3 * kOutSampleRate));
    const QByteArray waveUrl = "file:" + QFile::encodeName(wave);
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    CHECK(ReadAhead::open(waveUrl.constData(), options, &readAheadTestInterrupt, nullptr,
                          budget, nullptr, ra) == 0);
    av_dict_free(&options);
    AVFormatContext *format = avformat_alloc_context();
    format->pb = ra->avio();
    format->flags |= AVFMT_FLAG_CUSTOM_IO;
    CHECK(avformat_open_input(&format, waveUrl.constData(), nullptr, nullptr) == 0);
    CHECK(avformat_find_stream_info(format, nullptr) >= 0);
    CHECK(qAbs(double(format->duration) / AV_TIME_BASE - 3.0) < 0.01);
    CHECK(avformat_seek_file(format, -1, INT64_MIN, 2 * AV_TIME_BASE, 2 * AV_TIME_BASE, 0) >= 0);
    AVPacket *packet = av_packet_alloc();
    CHECK(av_read_frame(format, packet) == 0);
    const double pts = double(packet->pts) * av_q2d(format->streams[0]->time_base);
    CHECK(qAbs(pts - 2.0) < 0.05);
    av_packet_free(&packet);
    avformat_close_input(&format);

    // A reposition the consumer abandons (interrupted) never blocks
    // teardown: the reader finishes or aborts it on its own.
    gReadAheadInterrupt.store(true);
    const int64_t abandoned = avio_seek(ra->avio(), 0, SEEK_SET);
    CHECK(abandoned == 0 || abandoned == AVERROR_EXIT);
    ra.reset();
    gReadAheadInterrupt.store(false);
}

void testClock()
{
    PlaybackClock clock;
    clock.durationSec = 100;
    clock.anchor(10.0, 0);
    CHECK(clock.positionSec(0) == 10.0);
    CHECK(qAbs(clock.positionSec(48000) - 11.0) < 1e-9);
    CHECK(qAbs(clock.positionSec(48000 * 2) - 12.0) < 1e-9);
    // Clamped to duration.
    CHECK(clock.positionSec(48000 * 1000) == 100.0);
    // Seek anchor mid-stream: position jumps, then advances from there.
    clock.anchor(50.0, 48000 * 2);
    CHECK(clock.positionSec(48000 * 2) == 50.0);
    CHECK(qAbs(clock.positionSec(48000 * 3) - 51.0) < 1e-9);
    // Never negative (consumed behind the anchor clamps to 0).
    clock.anchor(5.0, 480000);
    CHECK(clock.positionSec(0) == 0.0);
}

void testConcurrentFlush()
{
    constexpr qsizetype frames = 8192;
    PcmRing ring(frames);
    std::vector<float> input(frames * 2);
    std::atomic<bool> done{false};
    std::atomic<int> reads{0};
    std::atomic<bool> mixed{false};
    std::thread consumer([&] {
        std::vector<float> output(frames * 2);
        while (!done.load(std::memory_order_relaxed)) {
            const qsizetype n = ring.read(output.data(), frames);
            if (n == 0) {
                std::this_thread::yield();
                continue;
            }
            reads.fetch_add(1, std::memory_order_relaxed);
            if (!std::all_of(output.begin(), output.begin() + 2 * n,
                             [&](float f) { return f == output[0]; }))
                mixed.store(true, std::memory_order_relaxed);
        }
    });
    for (int epoch = 0; epoch < 2000; ++epoch) {
        ring.flush();
        std::fill(input.begin(), input.end(), float(epoch));
        if (ring.write(input.data(), frames) != frames)
            mixed.store(true, std::memory_order_relaxed);
    }
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(1);
    while (reads.load() == 0 && std::chrono::steady_clock::now() < deadline)
        std::this_thread::yield();
    done.store(true, std::memory_order_relaxed);
    consumer.join();
    CHECK(reads.load() > 0);
    CHECK(!mixed.load());
}

bool waitFor(const std::function<bool()> &predicate)
{
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
    while (std::chrono::steady_clock::now() < deadline) {
        QCoreApplication::processEvents();
        if (predicate())
            return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    return false;
}

bool writeWave(const QString &path, int frames)
{
    QFile file(path);
    if (!file.open(QIODevice::WriteOnly))
        return false;
    QDataStream out(&file);
    out.setByteOrder(QDataStream::LittleEndian);
    const quint32 dataBytes = frames * 2 * sizeof(qint16);
    out.writeRawData("RIFF", 4);
    out << quint32(36 + dataBytes);
    out.writeRawData("WAVEfmt ", 8);
    out << quint32(16) << quint16(1) << quint16(2) << quint32(kOutSampleRate)
        << quint32(4 * kOutSampleRate) << quint16(4) << quint16(16);
    out.writeRawData("data", 4);
    out << dataBytes;
    for (int i = 0; i < frames; ++i) {
        const qint16 sample = i < frames / 2 ? 4096 : -8192;
        out << sample << sample;
    }
    return out.status() == QDataStream::Ok;
}

// Constant-level stereo WAV (one value for every sample), for crossfade tests.
bool writeLevelWave(const QString &path, int frames, qint16 level)
{
    QFile file(path);
    if (!file.open(QIODevice::WriteOnly))
        return false;
    QDataStream out(&file);
    out.setByteOrder(QDataStream::LittleEndian);
    const quint32 dataBytes = frames * 2 * sizeof(qint16);
    out.writeRawData("RIFF", 4);
    out << quint32(36 + dataBytes);
    out.writeRawData("WAVEfmt ", 8);
    out << quint32(16) << quint16(1) << quint16(2) << quint32(kOutSampleRate)
        << quint32(4 * kOutSampleRate) << quint16(4) << quint16(16);
    out.writeRawData("data", 4);
    out << dataBytes;
    for (int i = 0; i < frames; ++i)
        out << level << level;
    return out.status() == QDataStream::Ok;
}

// Crossfade mixer (mixer.h): frame-exact plan on the output timeline,
// equal-power curves, the realtime handover, both cut modes, and the
// "outgoing track ran dry early" guard.
void testCrossfadeMixer()
{
    const auto fill = [](PcmRing &ring, int frames, float value) {
        std::vector<float> data(size_t(frames) * kOutChannels, value);
        return ring.write(data.data(), frames) == frames;
    };
    // Reads like the output does: chunks, consumed advanced by what was read.
    const auto pull = [](PcmMixer &mixer, std::atomic<qint64> &consumed, int frames, int chunk) {
        std::vector<float> all;
        std::vector<float> buf(size_t(chunk) * kOutChannels);
        int stalls = 0;
        while (int(all.size()) / kOutChannels < frames && stalls < 4) {
            const qsizetype n = mixer.read(buf.data(), qMin<qsizetype>(chunk, frames - qsizetype(all.size()) / kOutChannels));
            if (n == 0) {
                ++stalls;
                continue;
            }
            all.insert(all.end(), buf.begin(), buf.begin() + n * kOutChannels);
            consumed.fetch_add(n);
        }
        return all;
    };
    {
        PcmRing a(4096), b(4096);
        std::atomic<qint64> consumed{1000}; // an arbitrary point on the output timeline
        PcmMixer mixer(&a, &b, &consumed, 64);
        CHECK(fill(a, 1000, 1.0f) && fill(b, 1000, 0.5f));
        mixer.arm(1100, 200);
        CHECK(mixer.armed() && mixer.primary() == 0);
        const std::vector<float> out = pull(mixer, consumed, 500, 37);
        CHECK(out.size() == 500 * kOutChannels);
        const auto at = [&](int frame) { return out[size_t(frame) * kOutChannels]; };
        CHECK(at(0) == 1.0f && at(99) == 1.0f); // before the fade: outgoing only
        CHECK(std::abs(at(100) - 1.0f) < 1e-6f); // t = 0: cos 1, sin 0
        const float mid = float(std::cos(M_PI_4) * 1.0 + std::sin(M_PI_4) * 0.5);
        CHECK(std::abs(at(200) - mid) < 1e-4f); // equal-power midpoint
        CHECK(at(299) < 0.52f && at(300) == 0.5f && at(499) == 0.5f); // incoming only
        CHECK(out[201 * kOutChannels + 1] == at(201)); // both channels mixed alike
        CHECK(!mixer.armed() && mixer.primary() == 1 && mixer.completedFades() == 1);
    }
    {
        PcmRing a(4096), b(4096);
        std::atomic<qint64> consumed{0};
        PcmMixer mixer(&a, &b, &consumed, 64);
        fill(a, 100, 1.0f);
        fill(b, 100, 0.5f);
        mixer.arm(50, 20);
        mixer.cut(false); // aborted before promotion: the outgoing slot stays
        CHECK(!mixer.armed() && mixer.primary() == 0 && mixer.completedFades() == 0);
        mixer.arm(50, 20);
        mixer.cut(true); // after promotion: the incoming slot survives
        CHECK(!mixer.armed() && mixer.primary() == 1);
        mixer.setPrimary(0);
        CHECK(mixer.primary() == 0);
        mixer.arm(10, 5);
        mixer.setPrimary(1); // ignored while armed
        CHECK(mixer.primary() == 0);
    }
    {
        // The outgoing track holds only 50 frames although the plan said 300:
        // without the end flag that is an underrun (the output keeps asking),
        // with it the fade starts where the PCM ran out, never stalling.
        PcmRing a(4096), b(4096);
        std::atomic<qint64> consumed{0};
        PcmMixer mixer(&a, &b, &consumed, 64);
        fill(a, 50, 1.0f);
        fill(b, 1000, 0.5f);
        mixer.arm(300, 100);
        std::vector<float> buf(200 * kOutChannels);
        const qsizetype first = mixer.read(buf.data(), 200);
        CHECK(first == 50);
        consumed.fetch_add(first);
        CHECK(mixer.read(buf.data(), 200) == 0 && mixer.fadeStart() == 300);
        mixer.noteOutgoingEnded();
        const std::vector<float> out = pull(mixer, consumed, 300, 64);
        CHECK(out.size() == 300 * kOutChannels && mixer.fadeStart() == 50);
        CHECK(out[0] < 0.05f); // t = 0 of a fade against an empty outgoing ring
        CHECK(out[150 * kOutChannels] == 0.5f && mixer.primary() == 1);
    }
    {
        // Transport fades (pause/resume): positional smoothstep gain,
        // resting at the target afterwards, reversible mid-fade from
        // the current gain, cancellable back to unity.
        PcmRing a(4096), b(4096);
        std::atomic<qint64> consumed{0};
        PcmMixer mixer(&a, &b, &consumed, 64);
        CHECK(fill(a, 2000, 1.0f));
        const auto at = [](const std::vector<float> &out, int frame) {
            return out[size_t(frame) * kOutChannels];
        };
        mixer.armTransportFade(0, 1.0f, 0.0f, 100); // fade out (pause)
        CHECK(mixer.transportFadeActive());
        CHECK(std::abs(mixer.transportFadeGainAt(50) - 0.5f) < 1e-4f);
        std::vector<float> out = pull(mixer, consumed, 100, 37);
        CHECK(at(out, 0) == 1.0f && std::abs(at(out, 50) - 0.5f) < 1e-4f && at(out, 99) < 0.01f);
        out = pull(mixer, consumed, 100, 37);
        CHECK(at(out, 0) == 0.0f && at(out, 99) == 0.0f); // rests at the target gain
        CHECK(mixer.transportFadeGainAt(consumed.load()) == 0.0f);
        // Fade back in (resume) from the resting gain.
        mixer.armTransportFade(consumed.load(), 0.0f, 1.0f, 100);
        out = pull(mixer, consumed, 200, 37);
        CHECK(std::abs(at(out, 50) - 0.5f) < 1e-4f && at(out, 99) > 0.99f && at(out, 150) == 1.0f);
        // Reverse mid-fade-out: resume from the current gain.
        const qint64 now = consumed.load();
        mixer.armTransportFade(now, 1.0f, 0.0f, 100);
        out = pull(mixer, consumed, 50, 37);
        const float midGain = mixer.transportFadeGainAt(consumed.load());
        CHECK(std::abs(midGain - 0.5f) < 0.02f);
        mixer.armTransportFade(consumed.load(), midGain, 1.0f, 100);
        out = pull(mixer, consumed, 100, 37);
        CHECK(std::abs(at(out, 0) - midGain) < 0.02f);
        CHECK(std::abs(at(out, 50) - 0.75f) < 0.02f && at(out, 99) > 0.99f);
        // Cancel returns to unity immediately.
        mixer.armTransportFade(consumed.load(), 1.0f, 0.0f, 100);
        mixer.cancelTransportFade();
        CHECK(!mixer.transportFadeActive() && mixer.transportFadeGainAt(consumed.load()) == 1.0f);
        out = pull(mixer, consumed, 20, 37);
        CHECK(at(out, 0) == 1.0f && at(out, 19) == 1.0f);
    }
}

// Crossfade through the real decoders and the paced null sink: the queue
// advances by fade (no drain, no Ended, no re-resolution), a queue change
// under a planned fade re-targets it, and a seek during a fade cuts the tail.
void testCrossfadePlayback()
{
    QTemporaryDir directory;
    CHECK(directory.isValid());
    const QHash<QString, QString> files{
        {QStringLiteral("xa"), directory.filePath(QStringLiteral("a.wav"))},
        {QStringLiteral("xb"), directory.filePath(QStringLiteral("b.wav"))},
        {QStringLiteral("xc"), directory.filePath(QStringLiteral("c.wav"))}};
    for (auto it = files.cbegin(); it != files.cend(); ++it)
        CHECK(writeLevelWave(it.value(), 2 * kOutSampleRate, 4096));
    int resolutions = 0;
    PlaybackCoordinator coordinator([&](const Track &track, quint64, bool, bool, bool,
                                        std::function<void(std::optional<SourceDesc>, ProviderError)> done) {
        ++resolutions;
        SourceDesc source;
        source.url = QUrl::fromLocalFile(files.value(track.id)).toString();
        source.trustedLocal = true;
        done(source, {});
        return std::function<void()>([] {});
    });
    coordinator.startAudio(QStringLiteral("null"));
    coordinator.setPreparationEnabled(true);
    coordinator.setCrossfade(0.6);
    CHECK(qAbs(coordinator.crossfadeSec() - 0.6) < 1e-9);
    const auto waitLong = [](const std::function<bool()> &predicate, int seconds) {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        while (std::chrono::steady_clock::now() < deadline) {
            QCoreApplication::processEvents();
            if (predicate())
                return true;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        return false;
    };
    const auto currentId = [&] {
        const Track *t = coordinator.currentTrack();
        return t ? t->id : QString();
    };
    QList<PlayState> states;
    QObject::connect(&coordinator, &PlaybackCoordinator::stateChanged,
                     [&] { if (states.isEmpty() || states.constLast() != coordinator.state()) states.append(coordinator.state()); });

    coordinator.playTracks({trk("xa"), trk("xb"), trk("xc")}, 0);
    CHECK(waitLong([&] { return coordinator.state() == PlayState::Playing; }, 3));
    // Re-target under a planned fade: c moves up to play next. The incoming
    // b (opened early: the tracks are shorter than the lead) is dropped.
    CHECK(waitLong([&] { return coordinator.crossfadeDiagnostics().value(QStringLiteral("incoming")).toBool(); }, 3));
    const quint64 cEntry = coordinator.queue().entries().at(2).entryId;
    CHECK(coordinator.moveEntry(cEntry, 1));
    states.clear();
    double lastA = 0;
    CHECK(waitLong([&] {
        if (currentId() == QLatin1String("xa"))
            lastA = coordinator.positionSec();
        return currentId() == QLatin1String("xc");
    }, 5));
    const QJsonObject first = coordinator.crossfadeDiagnostics();
    CHECK(first.value(QStringLiteral("crossfades")).toDouble() == 1);
    CHECK(first.value(QStringLiteral("aborted")).toDouble() >= 1);
    // The switch happened at the fade start (2.0 - 0.6 s), long before a's end.
    CHECK(lastA > 1.2 && lastA < 1.75);
    CHECK(coordinator.positionSec() < 0.3);
    // No gapful path: never Resolving, Buffering, Ended or Error on the way.
    CHECK(!states.contains(PlayState::Resolving) && !states.contains(PlayState::Ended)
          && !states.contains(PlayState::Error) && !states.contains(PlayState::Buffering));
    // The a -> c tail is still fading right after the switch; it releases itself.
    CHECK(waitLong([&] { return !coordinator.snapshot().value(QStringLiteral("crossfading")).toBool(); }, 2));

    // c -> b: a seek during the fade cuts the tail and keeps b current.
    CHECK(waitLong([&] { return coordinator.snapshot().value(QStringLiteral("crossfading")).toBool(); }, 4));
    CHECK(currentId() == QLatin1String("xb"));
    CHECK(coordinator.seek(0.2));
    CHECK(!coordinator.snapshot().value(QStringLiteral("crossfading")).toBool()
          && !coordinator.crossfadeDiagnostics().value(QStringLiteral("active")).toBool());
    CHECK(waitLong([&] { return coordinator.state() == PlayState::Playing && coordinator.positionSec() >= 0.2; }, 3));
    CHECK(currentId() == QLatin1String("xb"));
    // b is the last entry: it ends the ordinary way.
    CHECK(waitLong([&] { return coordinator.state() == PlayState::Ended; }, 5));
    CHECK(coordinator.crossfadeDiagnostics().value(QStringLiteral("crossfades")).toDouble() == 2);
    const int resolved = resolutions;
    // Off: no incoming track is opened any more.
    coordinator.setCrossfade(0);
    CHECK(coordinator.crossfadeSec() == 0 && resolved >= 3);
    coordinator.stopAudio();
}

// Pause/resume transport fades through the real decoder and the paced
// null sink: pause reports Paused immediately but the audible tail
// fades over ~250 ms before the position freezes; resume fades back
// in; a play interrupting a fade-out keeps the position advancing.
void testPauseFade()
{
    QTemporaryDir directory;
    CHECK(directory.isValid());
    const QString file = directory.filePath(QStringLiteral("fade.wav"));
    CHECK(writeLevelWave(file, 6 * kOutSampleRate, 4096));
    PlaybackCoordinator coordinator([&](const Track &, quint64, bool, bool, bool,
                                        std::function<void(std::optional<SourceDesc>, ProviderError)> done) {
        SourceDesc source;
        source.url = QUrl::fromLocalFile(file).toString();
        source.trustedLocal = true;
        done(source, {});
        return std::function<void()>([] {});
    });
    coordinator.startAudio(QStringLiteral("null"));
    const auto waitLong = [](const std::function<bool()> &predicate, int seconds) {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        while (std::chrono::steady_clock::now() < deadline) {
            QCoreApplication::processEvents();
            if (predicate())
                return true;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        return false;
    };
    const auto waitMs = [&](int ms) {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(ms);
        while (std::chrono::steady_clock::now() < deadline) {
            QCoreApplication::processEvents();
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    };
    coordinator.playTracks({trk("fade")}, 0);
    CHECK(waitLong([&] { return coordinator.state() == PlayState::Playing; }, 3));
    CHECK(waitLong([&] { return coordinator.positionSec() > 0.3; }, 3));

    coordinator.pause();
    CHECK(coordinator.state() == PlayState::Paused && !coordinator.wantPlay());
    const double atPause = coordinator.positionSec();
    waitMs(700); // fade-out (250 ms) plus finalization slack
    const double afterFade = coordinator.positionSec();
    CHECK(afterFade > atPause + 0.02 && afterFade - atPause < 0.45);
    waitMs(400);
    CHECK(qAbs(coordinator.positionSec() - afterFade) < 0.02); // frozen once faded

    coordinator.play();
    CHECK(waitLong([&] { return coordinator.positionSec() > afterFade + 0.3; }, 3));
    CHECK(coordinator.state() == PlayState::Playing);

    // A play interrupting a fade-out reverses it: no stuck pause.
    const double beforeInterrupt = coordinator.positionSec();
    coordinator.pause();
    coordinator.play();
    CHECK(waitLong([&] { return coordinator.positionSec() > beforeInterrupt + 0.25; }, 3));
    CHECK(coordinator.state() == PlayState::Playing);
    coordinator.stopAudio();
}

// Manual track switches (no crossfade): the current track fades out
// over ~250 ms before the retire+load runs, and the new track fades
// in at its anchor. The queue target switches immediately; the old
// clock keeps advancing through the fade tail.
void testManualSwitchFade()
{
    QTemporaryDir directory;
    CHECK(directory.isValid());
    const QString file = directory.filePath(QStringLiteral("switch.wav"));
    CHECK(writeLevelWave(file, 6 * kOutSampleRate, 4096));
    int resolutions = 0;
    PlaybackCoordinator coordinator([&](const Track &, quint64, bool, bool, bool,
                                        std::function<void(std::optional<SourceDesc>, ProviderError)> done) {
        ++resolutions;
        SourceDesc source;
        source.url = QUrl::fromLocalFile(file).toString();
        source.trustedLocal = true;
        done(source, {});
        return std::function<void()>([] {});
    });
    coordinator.startAudio(QStringLiteral("null"));
    const auto waitLong = [](const std::function<bool()> &predicate, int seconds) {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        while (std::chrono::steady_clock::now() < deadline) {
            QCoreApplication::processEvents();
            if (predicate())
                return true;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        return false;
    };
    const auto waitMs = [&](int ms) {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(ms);
        while (std::chrono::steady_clock::now() < deadline) {
            QCoreApplication::processEvents();
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    };
    const auto currentId = [&] {
        const Track *t = coordinator.currentTrack();
        return t ? t->id : QString();
    };
    const auto playOrigin = [&] {
        return coordinator.snapshot().value(QStringLiteral("playOrigin")).toObject();
    };
    const QString albumId = QStringLiteral("MPREfixtureAlbum");
    coordinator.playTracks({trk("sa"), trk("sb"), trk("sc")}, 0, {QStringLiteral("album"), albumId});
    const quint64 scEntry = coordinator.queue().entries().at(2).entryId;
    CHECK(waitLong([&] { return coordinator.state() == PlayState::Playing; }, 3));
    CHECK(waitLong([&] { return coordinator.positionSec() > 0.5; }, 3));
    CHECK(playOrigin().value(QStringLiteral("kind")) == QLatin1String("album")
          && playOrigin().value(QStringLiteral("id")) == albumId);

    // next: the old track keeps playing through the fade tail, the
    // load (resolution) only starts once the fade completes.
    int before = resolutions;
    coordinator.next();
    const double atSwitch = coordinator.positionSec();
    waitMs(120);
    CHECK(coordinator.positionSec() > atSwitch + 0.03); // old clock still advancing
    CHECK(waitLong([&] { return resolutions > before; }, 3));
    waitMs(300);
    CHECK(currentId() == QLatin1String("sb") && coordinator.positionSec() < 0.75);
    CHECK(waitLong([&] { return coordinator.state() == PlayState::Playing; }, 3));
    CHECK(playOrigin().value(QStringLiteral("id")) == albumId);

    // previous below the restart threshold switches back the same way.
    before = resolutions;
    coordinator.previous();
    CHECK(waitLong([&] { return resolutions > before; }, 3));
    waitMs(300);
    CHECK(currentId() == QLatin1String("sa") && coordinator.positionSec() < 0.75);

    // playEntry: a direct jump switches with the same fade sequence.
    before = resolutions;
    coordinator.playEntry(scEntry);
    CHECK(waitLong([&] { return resolutions > before; }, 3));
    waitMs(300);
    CHECK(currentId() == QLatin1String("sc") && coordinator.positionSec() < 0.75);
    CHECK(waitLong([&] { return coordinator.state() == PlayState::Playing; }, 3));

    // Previous past the threshold fades out and seeks within the same entry.
    CHECK(coordinator.seek(3.5));
    CHECK(waitLong([&] {
        return coordinator.state() == PlayState::Playing && coordinator.positionSec() >= 3.5;
    }, 3));
    before = resolutions;
    coordinator.previous();
    const double atRestart = coordinator.positionSec();
    waitMs(120);
    CHECK(coordinator.positionSec() > atRestart + 0.03);
    CHECK(waitLong([&] {
        return coordinator.state() == PlayState::Playing && coordinator.positionSec() < 0.75;
    }, 3));
    CHECK(coordinator.currentEntryId() == scEntry && resolutions == before);

    // A user seek during the fade replaces the deferred restart.
    CHECK(coordinator.seek(3.5));
    CHECK(waitLong([&] { return coordinator.state() == PlayState::Playing; }, 3));
    coordinator.previous();
    CHECK(coordinator.seek(1.5));
    waitMs(350);
    CHECK(coordinator.state() == PlayState::Playing && coordinator.positionSec() >= 1.5
          && coordinator.currentEntryId() == scEntry);

    // EOF can arrive before a restart fade finishes. The restart wins.
    CHECK(coordinator.seek(5.85));
    CHECK(waitLong([&] { return coordinator.state() == PlayState::Playing; }, 3));
    coordinator.previous();
    CHECK(waitLong([&] {
        return coordinator.state() == PlayState::Playing && coordinator.positionSec() < 0.75;
    }, 3));
    CHECK(coordinator.currentEntryId() == scEntry && resolutions == before);

    // Origin follows the entries launched by the album, including
    // after edits. An appended copy of the same track is independent.
    const quint64 appended = coordinator.appendTrack(trk("sc"));
    CHECK(appended != 0 && coordinator.moveEntry(scEntry, 0));
    coordinator.pause();
    CHECK(coordinator.state() == PlayState::Paused && playOrigin().value(QStringLiteral("id")) == albumId);
    coordinator.playEntry(appended);
    CHECK(playOrigin().isEmpty());
    coordinator.playEntry(scEntry);
    CHECK(playOrigin().value(QStringLiteral("id")) == albumId);
    coordinator.stop();
    CHECK(playOrigin().isEmpty());
    coordinator.playEntry(scEntry);
    CHECK(playOrigin().value(QStringLiteral("id")) == albumId);
    coordinator.playTracks({trk("sc")}, 0);
    CHECK(playOrigin().isEmpty());
    coordinator.stopAudio();
}

void testSeekContent(const QString &path)
{
    PcmRing ring(kPcmCapacityFrames);
    std::atomic<qint64> consumed{0};
    std::atomic<quint64> anchor{0};
    Decoder dec(&ring, &consumed);
    dec.onEvent = [&](const DecoderEvent &ev) {
        if (ev.kind == DecoderEvent::Kind::Anchor)
            anchor.store(ev.generation, std::memory_order_release);
    };
    dec.start();
    SourceDesc source;
    source.url = QUrl::fromLocalFile(path).toString();
    source.generation = 1;
    source.trustedLocal = true;
    CHECK(dec.post({DecoderCommand::Kind::Open, source, 0, false}));
    CHECK(waitFor([&] { return anchor.load(std::memory_order_acquire) == 1; }));
    // Leave the entire first segment unread and seek into negative PCM.
    CHECK(dec.post({DecoderCommand::Kind::Seek, {}, 0.75, false, 2}));
    CHECK(waitFor([&] { return anchor.load(std::memory_order_acquire) == 2; }));
    std::vector<float> samples(512);
    CHECK(ring.read(samples.data(), samples.size() / 2) == qsizetype(samples.size() / 2));
    CHECK(std::all_of(samples.begin(), samples.end(), [](float f) { return f == -0.25f; }));
    dec.shutdown();
}

void testPlaybackTransitions()
{
    QTemporaryDir directory;
    CHECK(directory.isValid());
    const QString wave = directory.filePath(QStringLiteral("two segments.wav"));
    const QString shortWave = directory.filePath(QStringLiteral("short.wav"));
    CHECK(writeWave(wave, kOutSampleRate));
    CHECK(writeWave(shortWave, 240));
    testSeekContent(wave);

    using Completion = std::function<void(std::optional<SourceDesc>, ProviderError)>;
    QList<Completion> completions;
    int cancellations = 0;
    PlaybackCoordinator coordinator([&](const Track &, quint64, bool, bool, bool, Completion completion) {
        completions.append(std::move(completion));
        return [&] { ++cancellations; };
    });
    coordinator.startAudio(QStringLiteral("null"));
    SourceDesc source;
    source.url = QUrl::fromLocalFile(wave).toString();
    source.trustedLocal = true;
    const QList<Track> tracks{trk("a"), trk("b")};

    CHECK(coordinator.playTracks(tracks, 0) != 0);
    CHECK(coordinator.playTracks({}, 0) == 0 && coordinator.queue().length() == 2);
    coordinator.pause();
    completions.at(0)(source, {});
    CHECK(waitFor([&] { return coordinator.state() == PlayState::Paused; }));
    CHECK(!coordinator.wantPlay() && coordinator.positionSec() == 0);
    // The opened stream's duration backfills the queue entry (the
    // track arrived with durationSec 0), so the value persists and
    // a later restore shows real duration instead of 0:00.
    CHECK(coordinator.queue().current() && coordinator.queue().current()->track.durationSec > 0.9);

    QList<double> seeks;
    QObject::connect(&coordinator, &PlaybackCoordinator::seekCompleted,
                     [&](double position) { seeks.append(position); });
    for (double position : {0.25, 0.50, 0.75})
        CHECK(coordinator.seek(position));
    CHECK(waitFor([&] { return coordinator.state() == PlayState::Paused; }));
    CHECK(seeks.size() == 1 && qAbs(seeks.constLast() - 0.75) < 0.001);
    CHECK(qAbs(coordinator.positionSec() - 0.75) < 0.001);
    CHECK(coordinator.removeEntry(coordinator.currentEntryId()));
    CHECK(coordinator.state() == PlayState::Paused && !coordinator.seekable());
    coordinator.play();
    CHECK(coordinator.state() == PlayState::Resolving && completions.size() == 2);
    coordinator.stop();
    CHECK(cancellations == 1);
    if (completions.size() == 2)
        completions.at(1)(source, {});
    CHECK(coordinator.state() == PlayState::Idle);
    coordinator.clearQueue();
    const quint64 appended = coordinator.appendTrack(trk("appended"));
    CHECK(appended != 0 && coordinator.currentEntryId() == 0);
    coordinator.play();
    CHECK(completions.size() == 3 && coordinator.currentEntryId() == appended);

    source.url = QUrl::fromLocalFile(shortWave).toString();
    coordinator.playSource(source, trk("short"));
    CHECK(coordinator.currentEntryId() == 0 && coordinator.currentTrack()->id == QLatin1String("short"));
    CHECK(waitFor([&] { return coordinator.state() == PlayState::Ended; }));
    CHECK(qAbs(coordinator.positionSec() - 240.0 / kOutSampleRate) < 1e-6);
}

// Restore round trip: a persisted queue entry with durationSec>0
// shows that duration (and the resume position) in the snapshot
// before anything plays — the reopened-app shape from the bug.
void testRestoreDuration()
{
    using Completion = std::function<void(std::optional<SourceDesc>, ProviderError)>;
    PlaybackCoordinator coordinator(
        [](const Track &, quint64, bool, bool, bool, Completion) { return std::function<void()>{}; });
    coordinator.startAudio(QStringLiteral("null"));
    Track restored = trk("restored");
    restored.durationSec = 225;
    CHECK(Track::fromJson(restored.toJson()).durationSec == 225);
    Queue queue(7);
    const quint64 entry = queue.append(restored);
    CHECK(entry != 0 && queue.setCurrent(entry));
    coordinator.restoreQueue(std::move(queue), 27);
    const QJsonObject snap = coordinator.snapshot();
    CHECK(snap.value(QStringLiteral("durationSec")).toDouble() == 225);
    CHECK(qAbs(snap.value(QStringLiteral("positionSec")).toDouble() - 27) < 0.001);
    CHECK(snap.value(QStringLiteral("track")).toObject().value(QStringLiteral("durationSec")).toDouble()
          == 225);
    CHECK(coordinator.state() == PlayState::Idle);
    CHECK(coordinator.snapshot().value(QStringLiteral("volume")).toDouble() == 1.0);
    CHECK(coordinator.snapshot().value(QStringLiteral("muted")).toBool() == false);
}

void testStateNames()
{
    CHECK(stateName(PlayState::Playing) == QLatin1String("playing"));
    CHECK(stateName(PlayState::Seeking) == QLatin1String("seeking"));
    CHECK(stateName(PlayState::Error) == QLatin1String("error"));
}

// The slider and PipeWire channelVolumes share WirePlumber's cubic UI
// scale: UI 0.5 is linear 0.125, and the inverse returns the UI level.
void testVolumeScale()
{
    CHECK(std::abs(PipeWireOut::linearFromLevel(0.5) - 0.125f) < 1e-6f);
    CHECK(PipeWireOut::linearFromLevel(0.0) == 0.0f);
    CHECK(PipeWireOut::linearFromLevel(1.0) == 1.0f);
    CHECK(PipeWireOut::linearFromLevel(-1.0) == 0.0f);
    CHECK(PipeWireOut::linearFromLevel(2.0) == 1.0f);
    CHECK(std::abs(PipeWireOut::levelFromLinear(0.125) - 0.5) < 1e-6);
    CHECK(PipeWireOut::levelFromLinear(0.0) == 0.0);
    CHECK(PipeWireOut::levelFromLinear(1.0) == 1.0);
    CHECK(PipeWireOut::levelFromLinear(8.0) == 1.0);
    CHECK(PipeWireOut::levelFromLinear(-1.0) == 0.0);
}

// Sample-level decoder verification against a generated tone fixture
// (VB_YT_TEST_TONE1=/path/tone440.m4a, VB_YT_TEST_TONE_FREQ=440).
// Skipped (no checks) when the fixture is absent — the suite driver
// generates it with ffmpeg. Verifies decoded sample count, dominant
// frequency by zero crossings, seek anchoring, and that no samples
// from before a seek/flush appear after it.
void testDecoderSamples()
{
    const QString tonePath = qEnvironmentVariable("VB_YT_TEST_TONE1");
    if (tonePath.isEmpty())
        return;
    const double expectFreq = qEnvironmentVariable("VB_YT_TEST_TONE_FREQ", "440").toDouble();

    auto runDecode = [&](bool doSeek, std::vector<float> *leftOut,
                         std::vector<DecoderEvent> *eventsOut) {
        PcmRing ring(kPcmCapacityFrames);
        std::atomic<qint64> consumed{0};
        Decoder dec(&ring, &consumed);
        std::mutex m;
        std::condition_variable cv;
        std::vector<DecoderEvent> events;
        dec.onEvent = [&](const DecoderEvent &ev) {
            {
                std::lock_guard lock(m);
                events.push_back(ev);
            }
            cv.notify_all();
        };
        dec.start();
        SourceDesc src;
        src.url = QUrl::fromLocalFile(tonePath).toString();
        src.trustedLocal = true;
        src.generation = 7;
        src.seekable = true;
        DecoderCommand open;
        open.kind = DecoderCommand::Kind::Open;
        open.source = src;
        open.wantPlay = true;
        CHECK(dec.post(open));

        std::vector<float> buf(8192 * 2);
        bool seeked = false;
        bool collecting = !doSeek;
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(30);
        for (;;) {
            const qsizetype n = ring.read(buf.data(), 8192);
            if (n > 0) {
                consumed.fetch_add(n);
                // Production contract: frames decoded before the seek
                // may be consumed while Seeking, but after the flush
                // (ring generation bump) and the seek Anchor, ONLY
                // post-seek audio counts. Collect from the anchor on.
                if (doSeek && seeked && !collecting) {
                    bool anchored = false;
                    {
                        std::lock_guard lock(m);
                        for (const DecoderEvent &ev : events)
                            if (ev.kind == DecoderEvent::Kind::Anchor
                                && ev.generation == 8 && ev.positionSec > 2.5)
                                anchored = true;
                    }
                    if (anchored) {
                        collecting = true;
                        leftOut->clear();
                    }
                }
                if (collecting) {
                    for (qsizetype i = 0; i < n; ++i)
                        leftOut->push_back(buf[static_cast<size_t>(i) * 2]);
                }
                if (doSeek && !seeked && consumed.load() > 48000) {
                    DecoderCommand seek;
                    seek.kind = DecoderCommand::Kind::Seek;
                    seek.positionSec = 3.0;
                    seek.generation = 8;
                    CHECK(dec.post(seek));
                    seeked = true;
                }
                continue;
            }
            {
                std::unique_lock lock(m);
                cv.wait_for(lock, std::chrono::milliseconds(20));
            }
            bool ended = false;
            {
                std::lock_guard lock(m);
                for (const DecoderEvent &ev : events)
                    if (ev.kind == DecoderEvent::Kind::Ended && ev.generation == (doSeek ? 8 : 7))
                        ended = true;
            }
            // Drain the tail after Ended (resampler flush lands first).
            if (ended) {
                const qsizetype tailN = ring.read(buf.data(), 8192);
                if (tailN > 0) {
                    if (collecting) {
                        for (qsizetype i = 0; i < tailN; ++i)
                            leftOut->push_back(buf[static_cast<size_t>(i) * 2]);
                    }
                    continue;
                }
                break;
            }
            if (std::chrono::steady_clock::now() > deadline)
                break;
        }
        dec.shutdown();
        *eventsOut = events;
        return seeked;
    };

    auto freqOf = [](const std::vector<float> &left, qsizetype from, qsizetype count) {
        if (count < 1000 || from + count > qsizetype(left.size()))
            return 0.0;
        int crossings = 0;
        for (qsizetype i = from + 1; i < from + count; ++i) {
            if ((left[i - 1] < 0 && left[i] >= 0) || (left[i - 1] >= 0 && left[i] < 0))
                ++crossings;
        }
        return crossings / 2.0 / (double(count) / kOutSampleRate);
    };

    {
        std::vector<float> left;
        std::vector<DecoderEvent> events;
        runDecode(false, &left, &events);
        const qsizetype frames = qsizetype(left.size());
        // ~6 s fixture at 48 kHz (±5% for codec priming/padding).
        CHECK(frames > 270000 && frames < 300000);
        const double f = freqOf(left, 48000, 48000);
        CHECK(qAbs(f - expectFreq) < 12.0);
        bool sawAnchor = false;
        for (const DecoderEvent &ev : events)
            if (ev.kind == DecoderEvent::Kind::Anchor && ev.generation == 7)
                sawAnchor = true;
        CHECK(sawAnchor);
        // No leading silence run of consequence (tone starts at once).
        qsizetype firstLoud = 0;
        while (firstLoud < frames && qAbs(left[firstLoud]) < 0.01)
            ++firstLoud;
        CHECK(firstLoud < 4800);
    }
    {
        std::vector<float> left;
        std::vector<DecoderEvent> events;
        const bool seeked = runDecode(true, &left, &events);
        CHECK(seeked);
        // Post-seek audio: one tone (440 Hz), sample count ~3 s.
        CHECK(left.size() > 120000 && left.size() < 165000);
        const double f = freqOf(left, 10000, 48000);
        CHECK(qAbs(f - expectFreq) < 12.0);
        bool anchorNear3 = false;
        for (const DecoderEvent &ev : events) {
            if (ev.kind == DecoderEvent::Kind::Anchor && ev.generation == 8
                && ev.positionSec >= 3.0 && ev.positionSec < 3.05)
                anchorNear3 = true;
        }
        if (qEnvironmentVariableIsSet("VB_YT_TEST_DEBUG")) {
            for (const DecoderEvent &ev : events)
                std::printf("EV kind=%d pos=%.3f played=%lld code=%s msg=%s\n",
                            int(ev.kind), ev.positionSec, (long long)ev.playedAtConsumed,
                            ev.code.toUtf8().constData(), ev.message.toUtf8().constData());
            std::printf("left=%zu seeked=%d\n", left.size(), int(seeked));
        }
        CHECK(anchorNear3);
    }
}

// ---------------------------------------------------------------------------
// Provider contracts: InnerTube parsing, error taxonomy, capabilities and
// typed resolution through the coordinator.
// ---------------------------------------------------------------------------

static QJsonObject fixture(const char *name)
{
    QFile file(QStringLiteral(VB_YT_FIXTURE_DIR "/") + QString::fromUtf8(name));
    if (!file.open(QIODevice::ReadOnly))
        return {};
    return QJsonDocument::fromJson(file.readAll()).object();
}

static QList<QJsonObject> items(const innertube::Page &page, const QString &section = {})
{
    QList<QJsonObject> out;
    for (const QJsonValue &s : page.sections) {
        if (!section.isEmpty() && s.toObject().value(QStringLiteral("title")).toString() != section)
            continue;
        for (const QJsonValue &i : s.toObject().value(QStringLiteral("items")).toArray())
            out.append(i.toObject());
    }
    return out;
}

static QStringList sectionTitles(const innertube::Page &page)
{
    QStringList out;
    for (const QJsonValue &s : page.sections)
        out.append(s.toObject().value(QStringLiteral("title")).toString());
    return out;
}

static QString str(const QJsonObject &o, const char *key)
{
    return o.value(QLatin1String(key)).toString();
}

void testInnerTubeParsing()
{
    using innertube::parsePage;

    // Home: shelves keep their titles; play counts never become albums;
    // collaborator runs stay joined; unsupported destinations are dropped;
    // the section-list token (not the framework reload token) continues.
    const auto home = parsePage(QStringLiteral("home"), {}, fixture("live-home.json"));
    CHECK(home.recognized && !home.tooLarge);
    CHECK(sectionTitles(home) == (QStringList{QStringLiteral("Quick picks"), QStringLiteral("New releases")}));
    const auto quick = items(home, QStringLiteral("Quick picks"));
    // The live-home fixture shape carries no duration anywhere (no
    // fixed column, no duration segment): durationSec stays 0
    // until the stream opens and backfills it. Pinned so a parser
    // regression that drops real durations elsewhere is not masked.
    CHECK(quick.size() == 2 && quick[0].value(QStringLiteral("durationSec")).toDouble() == 0);
    CHECK(quick.size() == 2);
    if (quick.size() == 2) {
        CHECK(str(quick[0], "id") == QLatin1String("fixtureHm01") && str(quick[0], "kind") == QLatin1String("track"));
        CHECK(str(quick[0], "artist") == QLatin1String("Row Artist")
              && str(quick[0], "artistId") == QLatin1String("UCfixtureArtistA"));
        CHECK(str(quick[0], "album") == QLatin1String("Row Album")
              && str(quick[0], "albumId") == QLatin1String("MPREbfixtureAlbumA"));
        CHECK(!quick[0].contains(QStringLiteral("explicit")) && quick[1].value(QStringLiteral("explicit")).toBool());
        CHECK(str(quick[0], "artworkUrl").endsWith(QLatin1String("fixtureHm01-226.jpg")));
    }
    const auto fresh = items(home, QStringLiteral("New releases"));
    // The mood tile (FEmusic_ category + params) is a browseable page item.
    CHECK(fresh.size() == 4);
    if (fresh.size() == 4) {
        CHECK(str(fresh[0], "kind") == QLatin1String("album") && str(fresh[0], "id") == QLatin1String("MPREbfixtureSingle1"));
        CHECK(str(fresh[0], "artist") == QLatin1String("Tile Artist"));
        CHECK(str(fresh[1], "artist") == QLatin1String("First Artist & Second Artist")
              && str(fresh[1], "artistId") == QLatin1String("UCfixtureArtistC"));
        CHECK(str(fresh[2], "kind") == QLatin1String("page")
              && str(fresh[2], "id") == QLatin1String("FEmusic_moods_and_genres_category")
              && str(fresh[2], "params") == QLatin1String("fixtureParams"));
        CHECK(str(fresh[3], "kind") == QLatin1String("track") && str(fresh[3], "id") == QLatin1String("fixtureHm03")
              && str(fresh[3], "artist") == QLatin1String("Tile Artist") && str(fresh[3], "album").isEmpty());
        // Two-row tiles carry no duration anywhere in the tile
        // object: durationSec stays 0 until the stream opens (the
        // coordinator then backfills the queue entry from Opened).
        CHECK(fresh[3].value(QStringLiteral("durationSec")).toDouble() == 0);
    }
    CHECK(home.continuation == QLatin1String("fixture-home-sections-2"));
    CHECK(home.title.isEmpty());

    // Album: header owns artist/album/artwork; fixed-column durations
    // (including h:mm:ss); greyed-out rows are listed but not playable;
    // related releases keep their own section.
    const auto album = parsePage(QStringLiteral("album"), QStringLiteral("MPREbfixtureAlbum"),
                                 fixture("live-album.json"));
    CHECK(album.title == QLatin1String("Synthetic Album"));
    const auto tracks = items(album, QString());
    CHECK(tracks.size() == 4);
    if (tracks.size() == 4) {
        for (int i = 0; i < 3; ++i) {
            CHECK(str(tracks[i], "artist") == QLatin1String("Album Artist")
                  && str(tracks[i], "artistId") == QLatin1String("UCfixtureAlbumArtist"));
            CHECK(str(tracks[i], "album") == QLatin1String("Synthetic Album")
                  && str(tracks[i], "albumId") == QLatin1String("MPREbfixtureAlbum"));
            CHECK(str(tracks[i], "artworkUrl").endsWith(QLatin1String("album-cover-544.jpg")));
        }
        CHECK(tracks[0].value(QStringLiteral("durationSec")).toDouble() == 321);
        CHECK(tracks[2].value(QStringLiteral("durationSec")).toDouble() == 3723);
        CHECK(!tracks[0].contains(QStringLiteral("playable"))
              && !tracks[0].contains(QStringLiteral("unavailableReason"))
              && tracks[2].value(QStringLiteral("playable")).toBool(true) == false
              && str(tracks[2], "unavailableReason") == QLatin1String("Unavailable"));
        CHECK(tracks[1].value(QStringLiteral("explicit")).toBool());
        CHECK(str(tracks[3], "kind") == QLatin1String("album")
              && str(tracks[3], "artist") == QLatin1String("Someone Else"));
    }
    CHECK(sectionTitles(album).size() == 2 && sectionTitles(album).at(1) == QLatin1String("Releases for you"));
    CHECK(album.continuation.isEmpty());

    // Unplayable reason: a row with no identity at all is listable
    // but carries playable:false plus the no-media reason.
    const QJsonObject ghostText{
        {QStringLiteral("runs"), QJsonArray{QJsonObject{{QStringLiteral("text"), QStringLiteral("Ghost Row")}}}}};
    QJsonObject ghostColumn;
    ghostColumn.insert(QStringLiteral("musicResponsiveListItemFlexColumnRenderer"),
                       QJsonObject{{QStringLiteral("text"), ghostText}});
    QJsonObject ghostRow;
    ghostRow.insert(QStringLiteral("flexColumns"), QJsonArray{ghostColumn});
    QJsonObject ghostShelf;
    ghostShelf.insert(QStringLiteral("contents"),
                      QJsonArray{QJsonObject{{QStringLiteral("musicResponsiveListItemRenderer"), ghostRow}}});
    QJsonObject ghostContents;
    ghostContents.insert(QStringLiteral("musicShelfRenderer"), ghostShelf);
    QJsonObject noIdentityRoot;
    noIdentityRoot.insert(QStringLiteral("contents"), ghostContents);
    const auto noIdentity = items(parsePage(QStringLiteral("playlist"), {}, noIdentityRoot));
    CHECK(noIdentity.size() == 1
          && str(noIdentity[0], "kind") == QLatin1String("track")
          && noIdentity[0].value(QStringLiteral("playable")).toBool(true) == false
          && str(noIdentity[0], "unavailableReason")
                 == QLatin1String("No playable media for this entry"));

    // Unlinked composite bylines can arrive as a single run.
    const auto creditsRow = [](const QJsonArray &bylineRuns) {
        QJsonObject titleRun;
        titleRun.insert(QStringLiteral("text"), QStringLiteral("Credit Song"));
        titleRun.insert(QStringLiteral("navigationEndpoint"),
                        QJsonObject{{QStringLiteral("watchEndpoint"),
                                     QJsonObject{{QStringLiteral("videoId"),
                                                  QStringLiteral("fixtureSong")}}}});
        QJsonObject titleColumn;
        titleColumn.insert(QStringLiteral("text"),
                           QJsonObject{{QStringLiteral("runs"), QJsonArray{titleRun}}});
        QJsonObject bylineColumn;
        bylineColumn.insert(QStringLiteral("text"), QJsonObject{{QStringLiteral("runs"), bylineRuns}});
        QJsonObject row;
        row.insert(QStringLiteral("flexColumns"),
                   QJsonArray{QJsonObject{{QStringLiteral("musicResponsiveListItemFlexColumnRenderer"), titleColumn}},
                              QJsonObject{{QStringLiteral("musicResponsiveListItemFlexColumnRenderer"), bylineColumn}}});
        QJsonObject shelf;
        shelf.insert(QStringLiteral("contents"),
                     QJsonArray{QJsonObject{{QStringLiteral("musicResponsiveListItemRenderer"), row}}});
        QJsonObject contents;
        contents.insert(QStringLiteral("musicShelfRenderer"), shelf);
        return QJsonObject{{QStringLiteral("contents"), contents}};
    };
    const auto creditsOf = [](const QJsonObject &root) {
        const auto rows = items(parsePage(QStringLiteral("search"), {}, root));
        return rows.isEmpty() ? QJsonArray{} : rows[0].value(QStringLiteral("artists")).toArray();
    };
    const auto creditNames = [](const QJsonArray &credits) {
        QStringList names;
        for (const QJsonValue &c : credits)
            names.append(c.toObject().value(QStringLiteral("name")).toString());
        return names;
    };
    // (1) single unlinked run containing " & ": two credits, no ids;
    // the display artist string stays intact and artistId is empty.
    const auto singleRun = creditsRow(QJsonArray{QJsonObject{{QStringLiteral("text"),
                                                              QStringLiteral("Ellie Goulding & Juice WRLD")}}});
    const auto singleItems = items(parsePage(QStringLiteral("search"), {}, singleRun));
    CHECK(creditNames(creditsOf(singleRun))
          == (QStringList{QStringLiteral("Ellie Goulding"), QStringLiteral("Juice WRLD")}));
    CHECK(singleItems.size() == 1
          && str(singleItems[0], "artist") == QLatin1String("Ellie Goulding & Juice WRLD")
          && str(singleItems[0], "artistId").isEmpty()
          && !singleItems[0].value(QStringLiteral("artists")).toArray().isEmpty()
          && !singleItems[0].value(QStringLiteral("artists")).toArray().at(0).toObject()
                 .contains(QStringLiteral("id")));
    // (2) linked run + separator run + unlinked run.
    const QString ellieId = QStringLiteral("UCfixtureEllie000000001");
    const auto linkedFirst = creditsRow(QJsonArray{
        QJsonObject{{QStringLiteral("text"), QStringLiteral("Ellie Goulding")},
                    {QStringLiteral("navigationEndpoint"),
                     QJsonObject{{QStringLiteral("browseEndpoint"),
                                  QJsonObject{{QStringLiteral("browseId"), ellieId}}}}}},
        QJsonObject{{QStringLiteral("text"), QStringLiteral(" & ")}},
        QJsonObject{{QStringLiteral("text"), QStringLiteral("Juice WRLD")}}});
    const auto linkedCredits = creditsOf(linkedFirst);
    CHECK(creditNames(linkedCredits)
          == (QStringList{QStringLiteral("Ellie Goulding"), QStringLiteral("Juice WRLD")}));
    CHECK(linkedCredits.size() == 2
          && str(linkedCredits.at(0).toObject(), "id") == ellieId
          && !linkedCredits.at(1).toObject().contains(QStringLiteral("id")));
    // (4) separator letters without token boundaries must not split.
    CHECK(creditNames(creditsOf(creditsRow(QJsonArray{
              QJsonObject{{QStringLiteral("text"), QStringLiteral("The xx")}}})))
          == (QStringList{QStringLiteral("The xx")}));
    CHECK(creditNames(creditsOf(creditsRow(QJsonArray{
              QJsonObject{{QStringLiteral("text"), QStringLiteral("Sandra")}}})))
          == (QStringList{QStringLiteral("Sandra")}));

    // Multi-segment bylines: artists spread over successive
    // "•"-separated segments are all collected; the album/year
    // segments after them are not credits.
    const auto segRun = [](const char *text, const char *browseId) {
        QJsonObject run{{QStringLiteral("text"), QString::fromUtf8(text)}};
        if (browseId != nullptr)
            run.insert(QStringLiteral("navigationEndpoint"),
                       QJsonObject{{QStringLiteral("browseEndpoint"),
                                    QJsonObject{{QStringLiteral("browseId"), QString::fromUtf8(browseId)}}}});
        return run;
    };
    const auto punctuated = creditsOf(creditsRow(QJsonArray{
        segRun("nothing, nowhere.", "UCfixtureSolo0000000005"), segRun(", ", nullptr),
        segRun("Earth, Wind & Fire", "UCfixtureJuice0000000002")}));
    CHECK(creditNames(punctuated)
          == (QStringList{QStringLiteral("nothing, nowhere."), QStringLiteral("Earth, Wind & Fire")}));
    CHECK(punctuated.size() == 2
          && str(punctuated.at(0).toObject(), "id") == QLatin1String("UCfixtureSolo0000000005")
          && str(punctuated.at(1).toObject(), "id") == QLatin1String("UCfixtureJuice0000000002"));
    // A provider-collapsed collab link ("Josh A & Iamjakehill") splits on
    // the spaced ampersand; only the first name keeps the link id.
    const QString collapsedId = QStringLiteral("UCfixtureCollab00000001");
    const auto collapsed = creditsOf(creditsRow(QJsonArray{
        segRun("Josh A & Iamjakehill", "UCfixtureCollab00000001")}));
    CHECK(creditNames(collapsed)
          == (QStringList{QStringLiteral("Josh A"), QStringLiteral("Iamjakehill")}));
    CHECK(collapsed.size() == 2
          && str(collapsed.at(0).toObject(), "id") == collapsedId
          && !collapsed.at(1).toObject().contains(QStringLiteral("id")));
    const QJsonArray bullet{QJsonObject{{QStringLiteral("text"), QStringLiteral(" • ")}}};
    const auto bulletRun = bullet.at(0).toObject();
    // (a) linked, linked, linked, then album + year segments.
    const auto multiSeg = creditsRow(QJsonArray{segRun("Juice WRLD", "UCfixtureJuice0000000002"), bulletRun,
                                                segRun("Marshmello", "UCfixtureMarsh0000000003"), bulletRun,
                                                segRun("The Kid LA", "UCfixtureKid00000000004"), bulletRun,
                                                segRun("Some Album", "MPREbfixtureSomeAlbum00"), bulletRun,
                                                segRun("2024", nullptr)});
    const auto multiItems = items(parsePage(QStringLiteral("search"), {}, multiSeg));
    const QJsonArray multiCredits = multiItems.isEmpty()
        ? QJsonArray{} : multiItems[0].value(QStringLiteral("artists")).toArray();
    CHECK(multiItems.size() == 1
          && str(multiItems[0], "artist") == QStringLiteral("Juice WRLD \u2022 Marshmello \u2022 The Kid LA")
          && str(multiItems[0], "artistId") == QLatin1String("UCfixtureJuice0000000002"));
    CHECK(multiCredits.size() == 3
          && str(multiCredits.at(0).toObject(), "id") == QLatin1String("UCfixtureJuice0000000002")
          && str(multiCredits.at(1).toObject(), "name") == QLatin1String("Marshmello")
          && str(multiCredits.at(1).toObject(), "id") == QLatin1String("UCfixtureMarsh0000000003")
          && str(multiCredits.at(2).toObject(), "name") == QLatin1String("The Kid LA")
          && str(multiCredits.at(2).toObject(), "id") == QLatin1String("UCfixtureKid00000000004"));
    // (b) classic "Artist • Album • 2024": exactly one credit.
    const auto classic = creditsRow(QJsonArray{segRun("Solo Artist", "UCfixtureSolo0000000005"), bulletRun,
                                               segRun("Classic Album", "MPREbfixtureClassic00"), bulletRun,
                                               segRun("2024", nullptr)});
    const auto classicItems = items(parsePage(QStringLiteral("search"), {}, classic));
    CHECK(classicItems.size() == 1
          && str(classicItems[0], "artist") == QLatin1String("Solo Artist")
          && creditNames(creditsOf(classic)) == (QStringList{QStringLiteral("Solo Artist")}));
    // (c) linked segment, unlinked artist segment, album segment:
    // unlinked artist credited id-less, album excluded.
    const auto mixedSeg = creditsRow(QJsonArray{segRun("Linked Act", "UCfixtureLinked0000006"), bulletRun,
                                                segRun("Plain Guest", nullptr), bulletRun,
                                                segRun("Mixed Album", "MPREbfixtureMixed0000"), bulletRun,
                                                segRun("2024", nullptr)});
    const auto mixedItems = items(parsePage(QStringLiteral("search"), {}, mixedSeg));
    const QJsonArray mixedCredits = mixedItems.isEmpty()
        ? QJsonArray{} : mixedItems[0].value(QStringLiteral("artists")).toArray();
    CHECK(mixedItems.size() == 1
          && str(mixedItems[0], "artist") == QStringLiteral("Linked Act \u2022 Plain Guest"));
    CHECK(mixedCredits.size() == 2
          && str(mixedCredits.at(0).toObject(), "id") == QLatin1String("UCfixtureLinked0000006")
          && str(mixedCredits.at(1).toObject(), "name") == QLatin1String("Plain Guest")
          && !mixedCredits.at(1).toObject().contains(QStringLiteral("id")));

    // Playlist: the member shelf's token continues the collection; the
    // section list's related-playlists token is never used.
    const auto playlist = parsePage(QStringLiteral("playlist"), QStringLiteral("VLfixture"),
                                    fixture("live-playlist.json"));
    CHECK(playlist.title == QLatin1String("Synthetic Playlist"));
    CHECK(playlist.continuation == QLatin1String("fixture-playlist-members-2"));
    const auto members = items(playlist);
    CHECK(members.size() == 2);
    if (members.size() == 2) {
        CHECK(str(members[0], "artist") == QLatin1String("Lead & Guest")
              && str(members[0], "album") == QLatin1String("Collab Album"));
        // Playlist rows: both linked artists keep their UC ids.
        const QJsonArray memberCredits = members[0].value(QStringLiteral("artists")).toArray();
        CHECK(memberCredits.size() == 2
              && str(memberCredits.at(0).toObject(), "name") == QLatin1String("Lead")
              && str(memberCredits.at(0).toObject(), "id") == QLatin1String("UCfixtureLead")
              && str(memberCredits.at(1).toObject(), "name") == QLatin1String("Guest")
              && str(memberCredits.at(1).toObject(), "id") == QLatin1String("UCfixtureGuest"));
        CHECK(members[0].value(QStringLiteral("durationSec")).toDouble() == 241);
        CHECK(str(members[1], "album").isEmpty());
    }
    // Album feat. track: the header names one linked artist, the
    // ROW byline names two linked artists. Row credits must win
    // (header credits are fallback only, never a clobber).
    {
        const auto linkedRun = [](const char *text, const char *browseId) {
            QJsonObject run{{QStringLiteral("text"), QString::fromUtf8(text)}};
            if (browseId != nullptr)
                run.insert(QStringLiteral("navigationEndpoint"),
                           QJsonObject{{QStringLiteral("browseEndpoint"),
                                        QJsonObject{{QStringLiteral("browseId"), QString::fromUtf8(browseId)}}}});
            return run;
        };
        const auto textColumn = [](const QJsonArray &runs) {
            return QJsonObject{{QStringLiteral("musicResponsiveListItemFlexColumnRenderer"),
                                QJsonObject{{QStringLiteral("text"),
                                             QJsonObject{{QStringLiteral("runs"), runs}}}}}};
        };
        QJsonObject featTitleRun{{QStringLiteral("text"), QStringLiteral("Feat Song")}};
        featTitleRun.insert(QStringLiteral("navigationEndpoint"),
                            QJsonObject{{QStringLiteral("watchEndpoint"),
                                         QJsonObject{{QStringLiteral("videoId"),
                                                      QStringLiteral("fixtureFeat01")}}}});
        const QJsonObject albumHeader{
            {QStringLiteral("title"),
             QJsonObject{{QStringLiteral("runs"), QJsonArray{linkedRun("Feat Album", nullptr)}}}},
            {QStringLiteral("straplineTextOne"),
             QJsonObject{{QStringLiteral("runs"),
                          QJsonArray{linkedRun("Ellie Goulding", "UCfixtureEllie000000001")}}}}};
        QJsonObject featRow;
        featRow.insert(QStringLiteral("flexColumns"),
                       QJsonArray{textColumn(QJsonArray{featTitleRun}),
                                  textColumn(QJsonArray{linkedRun("Ellie Goulding", "UCfixtureEllie000000001"),
                                                        linkedRun(", ", nullptr),
                                                        linkedRun("Juice WRLD", "UCfixtureJuice0000000002")})});
        featRow.insert(QStringLiteral("navigationEndpoint"),
                       QJsonObject{{QStringLiteral("watchEndpoint"),
                                    QJsonObject{{QStringLiteral("videoId"),
                                                 QStringLiteral("fixtureFeat01")}}}});
        QJsonObject featShelf;
        featShelf.insert(QStringLiteral("contents"),
                         QJsonArray{QJsonObject{{QStringLiteral("musicResponsiveListItemRenderer"), featRow}}});
        QJsonObject featSectionList;
        QJsonArray featSectionContents;
        featSectionContents.append(QJsonObject{{QStringLiteral("musicResponsiveHeaderRenderer"), albumHeader}});
        featSectionContents.append(QJsonObject{{QStringLiteral("musicShelfRenderer"), featShelf}});
        featSectionList.insert(QStringLiteral("contents"), featSectionContents);
        QJsonObject featContent;
        featContent.insert(QStringLiteral("sectionListRenderer"), featSectionList);
        QJsonObject featTab;
        featTab.insert(QStringLiteral("content"), featContent);
        QJsonObject featTwoColumn;
        featTwoColumn.insert(QStringLiteral("tabs"),
                             QJsonArray{QJsonObject{{QStringLiteral("tabRenderer"), featTab}}});
        QJsonObject featContents;
        featContents.insert(QStringLiteral("twoColumnBrowseResultsRenderer"), featTwoColumn);
        QJsonObject featRoot;
        featRoot.insert(QStringLiteral("contents"), featContents);

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                const auto featItems = items(parsePage(QStringLiteral("album"), QStringLiteral("MPREbfixtureFeat"), featRoot));
        const QJsonArray featCredits = featItems.isEmpty()
            ? QJsonArray{} : featItems[0].value(QStringLiteral("artists")).toArray();
        CHECK(featItems.size() == 1
              && str(featItems[0], "artist") == QLatin1String("Ellie Goulding, Juice WRLD")
              && str(featItems[0], "artistId") == QLatin1String("UCfixtureEllie000000001")
              && str(featItems[0], "album") == QLatin1String("Feat Album"));
        CHECK(featCredits.size() == 2
              && str(featCredits.at(0).toObject(), "name") == QLatin1String("Ellie Goulding")
              && str(featCredits.at(0).toObject(), "id") == QLatin1String("UCfixtureEllie000000001")
              && str(featCredits.at(1).toObject(), "name") == QLatin1String("Juice WRLD")
              && str(featCredits.at(1).toObject(), "id") == QLatin1String("UCfixtureJuice0000000002"));
    }
    const auto page2 = parsePage(QStringLiteral("playlist"), QStringLiteral("VLfixture"),
                                 fixture("live-playlist-continuation.json"));
    CHECK(page2.recognized && items(page2).size() == 1
          && page2.continuation == QLatin1String("fixture-playlist-members-3"));
    // Related playlists only (no member shelf) end the collection.
    QJsonObject related = fixture("live-playlist.json");
    {
        QJsonObject contents = related.value(QStringLiteral("contents")).toObject();
        QJsonObject two = contents.value(QStringLiteral("twoColumnBrowseResultsRenderer")).toObject();
        QJsonObject secondary = two.value(QStringLiteral("secondaryContents")).toObject();
        QJsonObject list = secondary.value(QStringLiteral("sectionListRenderer")).toObject();
        list.insert(QStringLiteral("contents"), QJsonArray{});
        secondary.insert(QStringLiteral("sectionListRenderer"), list);
        two.insert(QStringLiteral("secondaryContents"), secondary);
        contents.insert(QStringLiteral("twoColumnBrowseResultsRenderer"), two);
        related.insert(QStringLiteral("contents"), contents);
    }
    CHECK(parsePage(QStringLiteral("playlist"), {}, related).continuation.isEmpty());
    // The same section-list token is the right continuation for home.
    CHECK(parsePage(QStringLiteral("home"), {}, related).continuation
          == QLatin1String("fixture-related-playlists"));

    // Artist: header title; collaborators; album tiles inherit the artist;
    // artist pages are complete (no continuation).
    const auto artist = parsePage(QStringLiteral("artist"), QStringLiteral("UCfixtureSynthetic"),
                                  fixture("live-artist.json"));
    CHECK(artist.title == QLatin1String("Synthetic Artist") && artist.continuation.isEmpty());
    const auto top = items(artist, QStringLiteral("Top songs"));
    CHECK(top.size() == 1 && str(top.value(0), "artist") == QLatin1String("Synthetic Artist, Feature")
          && str(top.value(0), "album") == QLatin1String("Top Album")
          && top.value(0).value(QStringLiteral("durationSec")).toDouble() == 0);
    const auto albums = items(artist, QStringLiteral("Albums"));
    CHECK(albums.size() == 1 && str(albums.value(0), "artist") == QLatin1String("Synthetic Artist")
          && str(albums.value(0), "artistId") == QLatin1String("UCfixtureSynthetic"));

    // Legacy synthetic fixtures keep parsing; search continuation shapes.
    const auto search = parsePage(QStringLiteral("search"), {}, fixture("search.json"));
    CHECK(search.recognized && !items(search).isEmpty() && !search.continuation.isEmpty());
    // Duration provenance per surface: search rows carry it as a
    // flex-column segment (scan fallback), legacy row shapes likewise.
    CHECK(items(search).at(0).value(QStringLiteral("durationSec")).toDouble() == 201);
    const auto search2 = parsePage(QStringLiteral("search"), {}, fixture("search-page2.json"));
    CHECK(search2.recognized && !items(search2).isEmpty()
          && items(search2).at(0).value(QStringLiteral("durationSec")).toDouble() == 201);
    for (const char *name : {"home.json", "artist.json", "album.json", "playlist.json"}) {
        const auto legacyRows = items(parsePage(QStringLiteral("home"), {}, fixture(name)));
        bool anyTrackDuration = false;
        for (const QJsonObject &row : legacyRows) {
            if (str(row, "kind") == QLatin1String("track")
                && row.value(QStringLiteral("durationSec")).toDouble() > 0)
                anyTrackDuration = true;
        }
        CHECK(anyTrackDuration);
    }
    const auto partial = parsePage(QStringLiteral("playlist"), {}, fixture("unknown-partial.json"));
    CHECK(partial.recognized && !items(partial).isEmpty());

    // Incompatible and oversized responses.
    CHECK(!parsePage(QStringLiteral("home"), {}, QJsonObject{{QStringLiteral("error"), 1}}).recognized);
    CHECK(fixture("malformed.json").isEmpty());
    QJsonArray many;
    for (int i = 0; i <= innertube::kMaxItemsPerPage; ++i)
        many.append(QJsonObject{{QStringLiteral("musicTwoRowItemRenderer"), QJsonObject{
            {QStringLiteral("title"), QJsonObject{{QStringLiteral("runs"), QJsonArray{
                QJsonObject{{QStringLiteral("text"), QStringLiteral("x")}}}}}},
            {QStringLiteral("navigationEndpoint"), QJsonObject{{QStringLiteral("watchEndpoint"),
                QJsonObject{{QStringLiteral("videoId"), QStringLiteral("v%1").arg(i)}}}}}}}});
    CHECK(parsePage(QStringLiteral("search"), {}, QJsonObject{{QStringLiteral("contents"), many}}).tooLarge);

    // Durations.
    CHECK(innertube::parseDuration(QStringLiteral("3:58")) == 238);
    CHECK(innertube::parseDuration(QStringLiteral("1:02:03")) == 3723);
    for (const char *bad : {"", "2001", "3:5", "3:60", "a:bc", "1:2:3:4", "0:00"})
        CHECK(innertube::parseDuration(QString::fromLatin1(bad)) == 0);
}

void testTransportClassification()
{
    using innertube::classifyTransport;
    const auto code = [](const ProviderError &e) { return e.code; };
    CHECK(code(classifyTransport(QStringLiteral("timeout"), 0, 0)) == QLatin1String("timeout"));
    CHECK(classifyTransport(QStringLiteral("timeout"), 0, 0).retryable);
    CHECK(code(classifyTransport(QStringLiteral("http-429"), 429, 0)) == QLatin1String("rate-limited"));
    CHECK(code(classifyTransport(QStringLiteral("http-503"), 503, 0)) == QLatin1String("provider-unavailable"));
    const auto denied = classifyTransport(QStringLiteral("http-403"), 403, 0);
    CHECK(denied.code == QLatin1String("provider-access-denied") && !denied.retryable);
    CHECK(code(classifyTransport(QStringLiteral("http-404"), 404, 0)) == QLatin1String("content-unavailable"));
    CHECK(code(classifyTransport(QStringLiteral("http-400"), 400, 0)) == QLatin1String("provider-request-rejected"));
    CHECK(code(classifyTransport(QStringLiteral("network"), 0, QNetworkReply::HostNotFoundError))
          == QLatin1String("dns-failure"));
    const auto tls = classifyTransport(QStringLiteral("network"), 0, QNetworkReply::SslHandshakeFailedError);
    CHECK(tls.code == QLatin1String("tls-failure") && !tls.retryable);
    CHECK(code(classifyTransport(QStringLiteral("network"), 0, QNetworkReply::ConnectionRefusedError))
          == QLatin1String("network-unavailable"));
    CHECK(code(classifyTransport(QStringLiteral("too-large"), 200, 0)) == QLatin1String("response-too-large"));
    CHECK(code(classifyTransport(QStringLiteral("queue-full"), 0, 0)) == QLatin1String("busy"));
    // Request-scoped, and never a guessed region/subscription verdict.
    for (int status : {400, 401, 403, 404, 410, 418, 451})
        CHECK(classifyTransport(QStringLiteral("http"), status, 0).scope == QLatin1String("request"));
}

// account pure functions and manager lifecycle. All cookie
// values here are fictional test strings held in variables so a
// failure line never prints one. main pins the session-bus address
// to a nonexistent path before any test runs, so AccountManager's
// SecretStore is always unavailable in this binary (session-only)
// and no real keyring is ever reached.
void testAccount()
{
    const QString origin = QStringLiteral("https://music.youtube.com");
    const QByteArray fixtureSapisid = "fixture-sapisid-for-hash-0001";

    // Cookie parsing: valid shapes keep the full header verbatim.
    const QString valid = QStringLiteral("OTHER=1; SAPISID=%1; __Secure-3PAPISID=fixture3p-value")
                              .arg(QString::fromUtf8(fixtureSapisid));
    const auto parsed = parseCookieHeader(valid);
    CHECK(parsed.has_value());
    if (parsed) {
        CHECK(parsed->cookie == valid.toUtf8());
        CHECK(parsed->sapisid == fixtureSapisid);
        const QByteArray expected3p = "fixture3p-value";
        CHECK(parsed->sapisid3p == expected3p);
    }
    const QString spaced = QStringLiteral("SAPISID=spaced-value ; OTHER=1");
    const auto spacedParsed = parseCookieHeader(spaced);
    CHECK(spacedParsed.has_value());
    if (spacedParsed) {
        const QByteArray expectedSpaced = "spaced-value";
        CHECK(spacedParsed->sapisid == expectedSpaced);
    }
    const QString only3p = QStringLiteral("__Secure-3PAPISID=only3p-value; OTHER=1");
    const auto only3pParsed = parseCookieHeader(only3p);
    CHECK(only3pParsed.has_value() && only3pParsed->sapisid.isEmpty()
          && only3pParsed->sapisid3p == QByteArray("only3p-value"));

    // Cookie parsing: invalid shapes are rejected.
    CHECK(!parseCookieHeader(QStringLiteral("OTHER=1; SESSION=abc")).has_value());
    CHECK(!parseCookieHeader(QStringLiteral("SAPISID=; OTHER=1")).has_value());
    CHECK(!parseCookieHeader(QString{}).has_value());
    const QString crlf = valid + QStringLiteral("\r\nX-Injected: 1");
    CHECK(!parseCookieHeader(crlf).has_value());
    const QString lf = valid + QLatin1Char('\n');
    CHECK(!parseCookieHeader(lf).has_value());
    const QString oversize = QStringLiteral("SAPISID=") + QString(17000, QChar(u'a'));
    CHECK(!parseCookieHeader(oversize).has_value());

    // SAPISIDHASH known answer (cross-checked with python3 hashlib
    // for ts=1234567890, the fixture sapisid above, and the Music
    // origin), plus a format cross-check computed in-test.
    const QString expectedHash = QStringLiteral("a7d1e4e7d9fb73a2746722abf28fefa79dea6c99");
    CHECK(sapisidHashHex(1234567890, fixtureSapisid, origin) == expectedHash);
    const QByteArray payload = QByteArray::number(1234567890) + ' ' + fixtureSapisid + ' '
        + origin.toUtf8();
    const QString recomputed = QString::fromLatin1(
        QCryptographicHash::hash(payload, QCryptographicHash::Sha1).toHex());
    CHECK(recomputed == expectedHash);
    const QString expectedAuth = QStringLiteral("SAPISIDHASH 1234567890_") + expectedHash;
    CHECK(authorizationHeader(1234567890, fixtureSapisid, origin) == expectedAuth);
    CHECK(accountHashFor(fixtureSapisid).size() == 16);
    CHECK(accountHashFor(fixtureSapisid)
          == QString::fromLatin1(QCryptographicHash::hash(fixtureSapisid, QCryptographicHash::Sha1)
                                     .toHex().left(16)));

    // signingHeaders: exact pair set/order, 3P fallback, and the
    // no-signing-value case (no Authorization pair).
    if (parsed) {
        AccountSession session;
        session.cookie = parsed->cookie;
        session.sapisid = parsed->sapisid;
        session.sapisid3p = parsed->sapisid3p;
        const auto headers = signingHeaders(session, 1234567890, origin);
        CHECK(headers.size() == 4);
        if (headers.size() == 4) {
            CHECK(headers[0].first == QByteArray("Cookie") && headers[0].second == session.cookie);
            CHECK(headers[1].first == QByteArray("Authorization")
                  && headers[1].second == expectedAuth.toUtf8());
            CHECK(headers[2].first == QByteArray("X-Goog-AuthUser")
                  && headers[2].second == QByteArray("0"));
            CHECK(headers[3].first == QByteArray("X-Origin")
                  && headers[3].second == origin.toUtf8());
        }
        AccountSession session3p;
        session3p.cookie = only3p.toUtf8();
        session3p.sapisid3p = QByteArray("only3p-value");
        const auto headers3p = signingHeaders(session3p, 1234567890, origin);
        const QByteArray expected3pAuth =
            authorizationHeader(1234567890, session3p.sapisid3p, origin).toUtf8();
        CHECK(headers3p.size() == 4 && headers3p[1].second == expected3pAuth);
        AccountSession bare;
        bare.cookie = QByteArray("OTHER=1");
        const auto bareHeaders = signingHeaders(bare, 1234567890, origin);
        CHECK(bareHeaders.size() == 3);
        bool anyAuth = false;
        for (const auto &pair : bareHeaders)
            anyAuth = anyAuth || pair.first == QByteArray("Authorization");
        CHECK(!anyAuth);
    }

    // Probe classification over the wave-1 fixtures.
    CHECK(classifySessionProbe(fixture("account-probe-signed-in.json")) == SessionProbe::SignedIn);
    CHECK(classifySessionProbe(fixture("account-probe-signed-out.json")) == SessionProbe::SignedOut);
    // A bare "Sign in" label is weak evidence: Unknown.
    QJsonObject bareButton;
    bareButton.insert(QStringLiteral("text"),
                      QJsonObject{{QStringLiteral("simpleText"), QStringLiteral("Sign in")}});
    QJsonObject bareRoot;
    bareRoot.insert(QStringLiteral("contents"),
                    QJsonObject{{QStringLiteral("buttonRenderer"), bareButton}});
    CHECK(classifySessionProbe(bareRoot) == SessionProbe::Unknown);
    CHECK(classifySessionProbe(QJsonObject{}) == SessionProbe::Unknown);
    QJsonObject loggedOut;
    loggedOut.insert(QStringLiteral("logged_in"), QStringLiteral("0"));
    CHECK(classifySessionProbe(loggedOut) == SessionProbe::SignedOut);

    // Probe shape hints (secret-free diagnostics): exact logged_in
    // values, shelf counts/sizes/keys, endpoint and visitor flags.
    const SessionProbeHints inHints = probeHints(fixture("account-probe-signed-in.json"));
    CHECK(inHints.shelfCount == 1 && inHints.shelfMaxArray == 2
          && inHints.shelfKeys.contains(QStringLiteral("contents"))
          && !inHints.loggedIn0 && !inHints.signInEndpoint);
    const SessionProbeHints outHints = probeHints(fixture("account-probe-signed-out.json"));
    CHECK(outHints.shelfCount == 0 && outHints.signInEndpoint && !outHints.loggedIn1);
    QJsonObject tracking;
    tracking.insert(QStringLiteral("key"), QStringLiteral("logged_in"));
    tracking.insert(QStringLiteral("value"), QStringLiteral("1"));
    QJsonObject emptyShelf;
    emptyShelf.insert(QStringLiteral("musicPlaylistShelfRenderer"),
                      QJsonObject{{QStringLiteral("contents"), QJsonArray{}}});
    QJsonObject synthetic;
    synthetic.insert(QStringLiteral("tracking"), tracking);
    synthetic.insert(QStringLiteral("shelf"), emptyShelf);
    const SessionProbeHints synthHints = probeHints(synthetic);
    CHECK(synthHints.loggedIn1 && synthHints.shelfCount == 1 && synthHints.shelfMaxArray == 0);
    // The live shape (2026-12-15): logged_in=1 with an empty shelf is
    // SignedIn — Google's own flag for this signed probe request.
    CHECK(classifySessionProbe(synthetic) == SessionProbe::SignedIn);
    QJsonObject contradictory = synthetic;
    contradictory.insert(QStringLiteral("prompt"), QJsonObject{{QStringLiteral("signInEndpoint"), QJsonObject{}}});
    CHECK(classifySessionProbe(contradictory) == SessionProbe::SignedOut); // explicit prompt wins

    // AccountManager lifecycle with an unavailable Secret Store:
    // sign-in is session-only, invalid is rejected untouched, and
    // the verdicts move state exactly once per transition.
    AccountManager manager;
    CHECK(manager.persistenceIsSessionOnly());
    CHECK(!manager.session() && manager.stateName() == QLatin1String("signedOut"));
    manager.loadPersisted(); // unavailable store: no-op, never a crash
    CHECK(!manager.session());
    QString errorCode;
    const QString invalid = QStringLiteral("OTHER=1");
    CHECK(!manager.signIn(invalid, &errorCode));
    CHECK(errorCode == QLatin1String("invalid-cookie"));
    CHECK(!manager.session() && manager.stateName() == QLatin1String("signedOut"));
    CHECK(manager.signIn(valid, &errorCode) && errorCode.isEmpty());
    CHECK(manager.session() && manager.stateName() == QLatin1String("verifying"));
    CHECK(manager.reason().isEmpty());
    if (manager.session()) {
        CHECK(manager.session()->accountHash == accountHashFor(fixtureSapisid));
        const quint64 generation = manager.session()->generation;
        // Unknown while verifying: no verdict, reason recorded; the
        // service retries bounded times, then failVerification ends
        // the episode (never a hang in "verifying").
        manager.setVerification(SessionProbe::Unknown);
        CHECK(manager.stateName() == QLatin1String("verifying"));
        CHECK(manager.reason() == QLatin1String("verification-unknown"));
        // A valid probe verdict concludes the episode and clears it.
        manager.setVerification(SessionProbe::SignedIn);
        CHECK(manager.stateName() == QLatin1String("signedIn") && manager.reason().isEmpty());
        // Unknown while signed in (periodic check) changes nothing,
        // and a late deadline failure must not demote signed-in.
        manager.setVerification(SessionProbe::Unknown);
        CHECK(manager.stateName() == QLatin1String("signedIn") && manager.reason().isEmpty());
        manager.failVerification(QStringLiteral("verification-timeout"));
        CHECK(manager.stateName() == QLatin1String("signedIn"));
        manager.setVerification(SessionProbe::SignedOut);
        CHECK(manager.stateName() == QLatin1String("invalid"));
        CHECK(manager.reason() == QLatin1String("signed-out"));
        CHECK(manager.session() && manager.session()->generation > generation);
        manager.signOut();
        CHECK(!manager.session() && manager.stateName() == QLatin1String("signedOut"));
        CHECK(manager.reason().isEmpty());
    }
    // Retries exhausted / deadline while verifying: terminal invalid
    // with the episode's reason, generation bumped to fence laggards.
    AccountManager failing;
    CHECK(failing.signIn(valid));
    const quint64 failGeneration = failing.session()->generation;
    failing.failVerification(QStringLiteral("verification-failed"));
    CHECK(failing.stateName() == QLatin1String("invalid"));
    CHECK(failing.reason() == QLatin1String("verification-failed"));
    CHECK(failing.session() && failing.session()->generation > failGeneration);
    AccountManager timedOut;
    CHECK(timedOut.signIn(valid));
    timedOut.failVerification(QStringLiteral("verification-timeout"));
    CHECK(timedOut.stateName() == QLatin1String("invalid"));
    CHECK(timedOut.reason() == QLatin1String("verification-timeout"));
    timedOut.failVerification(QStringLiteral("verification-failed")); // no-op: not verifying
    CHECK(timedOut.reason() == QLatin1String("verification-timeout"));
    // Invalid cookie leaves state and reason untouched.
    QString badCode;
    CHECK(!timedOut.signIn(QStringLiteral("OTHER=1"), &badCode));
    CHECK(badCode == QLatin1String("invalid-cookie"));
    CHECK(timedOut.stateName() == QLatin1String("invalid")
          && timedOut.reason() == QLatin1String("verification-timeout"));
}

void testProviderCapabilities()
{
    HttpScheduler http;
    InnerTubeProvider innertube(&http);
    const QJsonObject json = innertube.capabilities().toJson();
    CHECK(json.value(QStringLiteral("anonymousBrowse")).toBool() && json.value(QStringLiteral("search")).toBool());
    CHECK(json.value(QStringLiteral("playback")) == QJsonValue(true)
          && json.value(QStringLiteral("anonymousPlayback")) == QJsonValue(true)
          && !json.contains(QStringLiteral("playbackReason")));
    CHECK(json.value(QStringLiteral("seeking")) == QJsonValue(true)
          && json.value(QStringLiteral("backgroundPlayback")) == QJsonValue(true)
          && json.value(QStringLiteral("qualitySelection")) == QJsonValue(true));
    CHECK(json.value(QStringLiteral("authenticated")) == QJsonValue(false)
          && json.value(QStringLiteral("signInAvailable")) == QJsonValue(true)
          && json.value(QStringLiteral("privateLibrary")) == QJsonValue(false)
          && json.value(QStringLiteral("libraryModification")) == QJsonValue(false));

    // session state: installing a session flips only the
    // account label; private surfaces wait for the verified flag,
    // and playback stays available (anonymous path) throughout. The
    // published capabilities never carry the account hash.
    const QString sessionCookie = QStringLiteral("SAPISID=fixture-session-value-for-caps");
    const auto parsedSession = parseCookieHeader(sessionCookie);
    CHECK(parsedSession.has_value());
    if (parsedSession) {
        auto session = std::make_shared<AccountSession>();
        session->cookie = parsedSession->cookie;
        session->sapisid = parsedSession->sapisid;
        session->accountHash = accountHashFor(parsedSession->sapisid);
        innertube.setSession(session);
        // Probe evidence starts empty and carries no credential data.
        const QJsonObject probeDiag = innertube.diagnostics().value(QStringLiteral("sessionProbe")).toObject();
        CHECK(probeDiag.value(QStringLiteral("attempts")).toDouble() == 0
              && probeDiag.value(QStringLiteral("lastVerdict")).toString().isEmpty()
              && probeDiag.value(QStringLiteral("lastHttpStatus")).toInt() == 0
              && !probeDiag.value(QStringLiteral("lastShelfPresent")).toBool());
        QJsonObject signedJson = innertube.capabilities().toJson();
        CHECK(signedJson.value(QStringLiteral("account")) == QJsonValue(QStringLiteral("signed-in"))
              && signedJson.value(QStringLiteral("authenticated")) == QJsonValue(false)
              && signedJson.value(QStringLiteral("authenticatedBrowse")) == QJsonValue(false)
              && signedJson.value(QStringLiteral("privateLibrary")) == QJsonValue(false)
              && signedJson.value(QStringLiteral("historySync")) == QJsonValue(false)
              && signedJson.value(QStringLiteral("libraryModification")) == QJsonValue(false)
              && signedJson.value(QStringLiteral("playback")) == QJsonValue(true)
              && !QJsonDocument(signedJson).toJson(QJsonDocument::Compact)
                       .contains(session->accountHash.toUtf8()));
        innertube.setSessionVerified(true);
        signedJson = innertube.capabilities().toJson();
        CHECK(signedJson.value(QStringLiteral("authenticated")) == QJsonValue(true)
              && signedJson.value(QStringLiteral("authenticatedBrowse")) == QJsonValue(true)
              && signedJson.value(QStringLiteral("privateLibrary")) == QJsonValue(true)
              && signedJson.value(QStringLiteral("historySync")) == QJsonValue(true)
              && signedJson.value(QStringLiteral("libraryModification")) == QJsonValue(true)
              && signedJson.value(QStringLiteral("playback")) == QJsonValue(true));
        innertube.setSession(nullptr);
        innertube.setSessionVerified(true); // ignored without a session
        signedJson = innertube.capabilities().toJson();
        CHECK(signedJson.value(QStringLiteral("account")) == QJsonValue(QStringLiteral("anonymous"))
              && signedJson.value(QStringLiteral("authenticated")) == QJsonValue(false));
    }

    // A non-video identity is refused synchronously, track-scoped.
    int calls = 0;
    ProviderError error;
    CHECK(innertube.resolveSource(trk("not/a/video"),
        [&](std::optional<SourceDesc> source, ProviderError e) {
            ++calls;
            CHECK(!source.has_value());
            error = e;
        }) == 0);
    CHECK(calls == 1 && error.code == QLatin1String("content-unavailable") && error.scope == QLatin1String("track"));

    // A cancelled resolution never completes and leaves nothing pending.
    calls = 0;
    const quint64 token = innertube.resolveSource(trk("abcdefghijk"),
        [&](std::optional<SourceDesc>, ProviderError) { ++calls; });
    CHECK(token != 0 && innertube.diagnostics().value(QStringLiteral("resolutionsPending")).toInt() == 1);
    innertube.cancelResolution(token);
    QCoreApplication::processEvents();
    CHECK(calls == 0 && innertube.diagnostics().value(QStringLiteral("resolutionsPending")).toInt() == 0);

    // The real transport path against a closed loopback port (main
    // pins the InnerTube base): one typed, request-scoped completion.
    error = {};
    std::optional<SourceDesc> got;
    innertube.resolveSource(trk("abcdefghijk"), [&](std::optional<SourceDesc> source, ProviderError e) {
        ++calls;
        got = source;
        error = e;
    });
    CHECK(waitFor([&] { return calls == 1; }));
    CHECK(!got && error.code == QLatin1String("network-unavailable") && error.scope == QLatin1String("request")
          && error.retryable);
    const QJsonObject diag = innertube.diagnostics();
    CHECK(diag.value(QStringLiteral("playerClient")).toString().startsWith(QLatin1String("VISIONOS "))
          && diag.value(QStringLiteral("resolutionsFailed")).toInt() == 1
          && diag.value(QStringLiteral("visitorSession")) == QJsonValue(false));

    FixtureProvider fixtures;
    const bool configured = qEnvironmentVariableIsSet("VB_YT_MUSIC_FIXTURE_MEDIA_DIR")
        || qEnvironmentVariableIsSet("VB_YT_MUSIC_FIXTURE_URL_PREFIX");
    CHECK(fixtures.capabilities().playback() == configured);
    ProviderError invalid;
    fixtures.resolveSource(trk("../escape"), [&](std::optional<SourceDesc>, ProviderError e) { invalid = e; });
    CHECK(invalid.code == QLatin1String("content-unavailable") && invalid.scope == QLatin1String("track"));

    // setLiked: fixture round-trips in memory with no capability
    // change; innertube without a verified session refuses
    // synchronously with authentication-required (no request).
    CHECK(!fixtures.capabilities().toJson().value(QStringLiteral("libraryModification")).toBool());
    int likeCalls = 0;
    ProviderError likeError;
    const QString fixtureTrack = QStringLiteral("fixture-tone-1");
    CHECK(fixtures.setLiked(fixtureTrack, true,
          [&](const ProviderError &e) { ++likeCalls; likeError = e; }) == 0);
    CHECK(likeCalls == 1 && likeError.isEmpty());
    CHECK(fixtures.setLiked(fixtureTrack, false,
          [&](const ProviderError &e) { ++likeCalls; likeError = e; }) == 0);
    CHECK(likeCalls == 2 && likeError.isEmpty());
    CHECK(fixtures.setLiked(QStringLiteral("../escape"), true,
          [&](const ProviderError &e) { ++likeCalls; likeError = e; }) == 0);
    CHECK(likeCalls == 3 && likeError.code == QLatin1String("content-unavailable")
          && likeError.scope == QLatin1String("track"));
    likeCalls = 0;
    CHECK(innertube.setLiked(QStringLiteral("dQw4w9WgXcQ"), true,
          [&](const ProviderError &e) { ++likeCalls; likeError = e; }) == 0);
    CHECK(likeCalls == 1 && likeError.code == QLatin1String("authentication-required")
          && likeError.scope == QLatin1String("request") && !likeError.retryable);
}

void testPlayerParsing()
{
    using namespace innertube;
    const MediaUrlPolicy production;

    // Request body: fixed profile, visitor, and nothing that asserts a
    // user's content confirmation, player-JS state or attestation.
    const ClientProfile profile = playbackProfile();
    const QJsonObject body = playerRequestBody(profile, QStringLiteral("abcdefghijk"), QStringLiteral("v1"));
    const QJsonObject client = body.value(QStringLiteral("context")).toObject()
                                   .value(QStringLiteral("client")).toObject();
    CHECK(str(client, "clientName") == QLatin1String("VISIONOS") && str(client, "visitorData") == QLatin1String("v1"));
    CHECK(str(body, "videoId") == QLatin1String("abcdefghijk"));
    const QByteArray compact = QJsonDocument(body).toJson(QJsonDocument::Compact);
    for (const char *absent : {"contentCheckOk", "racyCheckOk", "signatureTimestamp", "poToken",
                               "serviceIntegrityDimensions"})
        CHECK(!compact.contains(absent));
    CHECK(validVideoId(QStringLiteral("abcdefghijk")) && validVideoId(QStringLiteral("A-_0123456z")));
    for (const char *bad : {"", "abcdefghij", "abcdefghijkl", "abc/efghijk", "fixture-tone-1"})
        CHECK(!validVideoId(QString::fromLatin1(bad)));

    // Media URL policy.
    CHECK(production.accepts(QStringLiteral("https://rr1---sn-x.googlevideo.com/videoplayback?a=1")));
    for (const char *bad : {"http://rr1---sn-x.googlevideo.com/v", "https://googlevideo.com.evil.example/v",
                            "https://user@rr1.googlevideo.com/v", "http://127.0.0.1:8/a.webm", ""})
        CHECK(!production.accepts(QString::fromLatin1(bad)));
    MediaUrlPolicy fixtureMode;
    fixtureMode.allowLoopbackFixture = true;
    CHECK(fixtureMode.accepts(QStringLiteral("http://127.0.0.1:8/a.webm")));

    // OK: native-rate Opus at the highest bitrate; video, SABR and the
    // attestation challenge are ignored; expiry and duration surface.
    const PlayerResult ok = parsePlayer(fixture("player-ok.json"), production);
    CHECK(ok.error.isEmpty() && ok.format && ok.playability == QLatin1String("OK"));
    if (ok.format) {
        CHECK(ok.format->itag == 251 && ok.format->codec == QLatin1String("opus")
              && ok.format->mimeType == QLatin1String("audio/webm") && ok.format->sampleRate == 48000);
        CHECK(qAbs(ok.format->durationSec - 237.821) < 0.001 && ok.format->contentLength == 3966494);
    }
    CHECK(ok.expiresInSec == 21540 && ok.availableAfterSec == 0 && ok.rejectedFormats == 0);

    // quality policy: bandwidth-conscious prefers the lowest
    // Opus rungs (249, then 250, then lowest Opus offered), never a
    // protected/ciphered format; automatic stays highest-bitrate.
    const PlayerResult bw = parsePlayer(fixture("player-ok.json"), production,
                                        QualityPolicy::BandwidthConscious);
    CHECK(bw.error.isEmpty() && bw.format && bw.format->itag == 249);
    {
        QJsonObject no249 = fixture("player-ok.json");
        QJsonObject sd2 = no249.value(QStringLiteral("streamingData")).toObject();
        QJsonArray kept;
        for (const QJsonValue &f : sd2.value(QStringLiteral("adaptiveFormats")).toArray())
            if (f.toObject().value(QStringLiteral("itag")).toInt() != 249)
                kept.append(f);
        sd2.insert(QStringLiteral("adaptiveFormats"), kept);
        no249.insert(QStringLiteral("streamingData"), sd2);
        const PlayerResult bw2 = parsePlayer(no249, production, QualityPolicy::BandwidthConscious);
        CHECK(bw2.error.isEmpty() && bw2.format && bw2.format->itag == 250);
        QJsonArray kept2;
        for (const QJsonValue &f : kept)
            if (f.toObject().value(QStringLiteral("itag")).toInt() != 250)
                kept2.append(f);
        sd2.insert(QStringLiteral("adaptiveFormats"), kept2);
        no249.insert(QStringLiteral("streamingData"), sd2);
        const PlayerResult bw3 = parsePlayer(no249, production, QualityPolicy::BandwidthConscious);
        CHECK(bw3.error.isEmpty() && bw3.format && bw3.format->itag == 251);
    }
    // Multi-language audio (dubbed podcast episodes): every itag
    // exists per dubbed language, often at higher bitrates than the
    // original. The original-language track must win over dubs under
    // both policies; the default track wins over untagged others, and
    // descriptive audio loses to everything.
    const auto taggedPlayer = [](const QHash<int, QJsonObject> &tracks) {
        QJsonObject copy = fixture("player-ok.json");
        QJsonObject stream = copy.value(QStringLiteral("streamingData")).toObject();
        QJsonArray formats;
        for (const QJsonValue &value : stream.value(QStringLiteral("adaptiveFormats")).toArray()) {
            QJsonObject f = value.toObject();
            const auto track = tracks.constFind(f.value(QStringLiteral("itag")).toInt());
            if (track != tracks.constEnd())
                f.insert(QStringLiteral("audioTrack"), track.value());
            formats.append(f);
        }
        stream.insert(QStringLiteral("adaptiveFormats"), formats);
        copy.insert(QStringLiteral("streamingData"), stream);
        return copy;
    };
    const QJsonObject dubTrack{{QStringLiteral("id"), QStringLiteral("de-DE.5")},
                               {QStringLiteral("displayName"), QStringLiteral("Deutsch (Deutschland) - dubbed-auto")}};
    const QJsonObject originalTrack{{QStringLiteral("id"), QStringLiteral("en-US.17")},
                                    {QStringLiteral("displayName"), QStringLiteral("American English - original")},
                                    {QStringLiteral("audioIsDefault"), true}};
    {
        // Original on the AAC rung beats the dubbed Opus.
        const PlayerResult r = parsePlayer(taggedPlayer({{251, dubTrack}, {140, originalTrack}}), production);
        CHECK(r.format && r.format->itag == 140 && r.format->language == QLatin1String("en-US")
              && r.format->languagePreference == 10);
        // Original on 250 beats a higher-bitrate dubbed 251.
        const PlayerResult r2 = parsePlayer(taggedPlayer({{251, dubTrack}, {250, originalTrack}}), production);
        CHECK(r2.format && r2.format->itag == 250);
        // Bandwidth-conscious still prefers the original over a
        // lower-tier dubbed rung.
        const PlayerResult r3 = parsePlayer(taggedPlayer({{249, dubTrack}, {251, originalTrack}}), production,
                                            QualityPolicy::BandwidthConscious);
        CHECK(r3.format && r3.format->itag == 251 && r3.format->language == QLatin1String("en-US"));
        // No "original" tag: the default track beats untagged others.
        QJsonObject defaultTrack = originalTrack;
        defaultTrack.insert(QStringLiteral("displayName"), QStringLiteral("English (US)"));
        const PlayerResult r4 = parsePlayer(taggedPlayer({{249, defaultTrack}}), production);
        CHECK(r4.format && r4.format->itag == 249 && r4.format->languagePreference == 5);
        // Descriptive audio loses even at the top codec/bitrate.
        QJsonObject descriptive = dubTrack;
        descriptive.insert(QStringLiteral("displayName"), QStringLiteral("English descriptive"));
        descriptive.insert(QStringLiteral("id"), QStringLiteral("en.9"));
        const PlayerResult r5 = parsePlayer(taggedPlayer({{251, descriptive}}), production);
        CHECK(r5.format && r5.format->itag == 250 && r5.format->languagePreference == -1);
    }
    const PlayerResult bwProtected = parsePlayer(fixture("player-protected-only.json"), production,
                                                 QualityPolicy::BandwidthConscious);
    CHECK(!bwProtected.format
          && bwProtected.error.code == QLatin1String("provider-integration-unsupported"));

    // Delivery boundary: ciphered, `n`-challenged, DRM and non-https
    // formats are rejected; the plain AAC format remains.
    const PlayerResult boundary = parsePlayer(fixture("player-boundary.json"), production);
    CHECK(boundary.error.isEmpty() && boundary.format && boundary.format->itag == 140
          && boundary.rejectedFormats == 4);
    const PlayerResult protectedOnly = parsePlayer(fixture("player-protected-only.json"), production);
    CHECK(!protectedOnly.format && protectedOnly.error.code == QLatin1String("provider-integration-unsupported")
          && protectedOnly.error.scope == QLatin1String("track") && !protectedOnly.error.retryable);
    // The fixture hosts are googlevideo-shaped; loopback-only policy
    // must not widen what production accepts.
    CHECK(parsePlayer(fixture("player-ok.json"), fixtureMode).format.has_value());

    // Server-enforced pre-roll window: before-content placements and
    // slots only (skip offset wins over length); mid-rolls ignored.
    const PlayerResult preroll = parsePlayer(fixture("player-preroll.json"), production);
    CHECK(preroll.error.isEmpty() && qAbs(preroll.availableAfterSec - 20.0) < 0.001);

    // Playability verdicts.
    const auto verdict = [&](const char *name) { return parsePlayer(fixture(name), production).error; };
    const ProviderError age = verdict("player-age.json");
    CHECK(age.code == QLatin1String("age-restricted") && age.scope == QLatin1String("track") && !age.retryable);
    const ProviderError ageVerification = verdict("player-age-verification.json");
    CHECK(ageVerification.code == QLatin1String("age-restricted") && ageVerification.scope == QLatin1String("track") && !ageVerification.retryable);
    // In-code classification variants.
    {
        QJsonObject st;
        st.insert(QStringLiteral("status"), QStringLiteral("AGE_CHECK_REQUIRED"));
        QJsonObject resp; resp.insert(QStringLiteral("playabilityStatus"), st);
        CHECK(playabilityError(st).code == QLatin1String("age-restricted"));
    }
    {
        QJsonObject st;
        st.insert(QStringLiteral("status"), QStringLiteral("LOGIN_REQUIRED"));
        st.insert(QStringLiteral("desktopLegacyAgeGateReason"), 1);
        CHECK(playabilityError(st).code == QLatin1String("age-restricted"));
    }
    {
        QJsonObject st;
        st.insert(QStringLiteral("status"), QStringLiteral("LOGIN_REQUIRED"));
        st.insert(QStringLiteral("reason"), QStringLiteral("This video is inappropriate for some viewers"));
        CHECK(playabilityError(st).code == QLatin1String("age-restricted"));
    }
    {
        QJsonObject st;
        st.insert(QStringLiteral("status"), QStringLiteral("LOGIN_REQUIRED"));
        st.insert(QStringLiteral("reason"), QStringLiteral("Sign in to view this video"));
        CHECK(playabilityError(st).code == QLatin1String("authentication-required"));
    }
    const ProviderError bot = verdict("player-bot.json");
    CHECK(bot.code == QLatin1String("provider-verification-required") && bot.scope == QLatin1String("provider")
          && !bot.retryable);
    CHECK(verdict("player-region.json").code == QLatin1String("region-restricted"));
    const ProviderError check = verdict("player-content-check.json");
    CHECK(check.code == QLatin1String("content-confirmation-required") && !check.message.contains(QLatin1String("http")));
    const ProviderError gone = verdict("player-unplayable.json");
    CHECK(gone.code == QLatin1String("content-unavailable") && gone.message == QLatin1String("Video unavailable"));
    CHECK(parsePlayer(QJsonObject{}, production).error.code == QLatin1String("provider-response-incompatible"));
    // No audio at all.
    QJsonObject videoOnly = fixture("player-ok.json");
    QJsonObject sd = videoOnly.value(QStringLiteral("streamingData")).toObject();
    sd.insert(QStringLiteral("adaptiveFormats"), QJsonArray{});
    videoOnly.insert(QStringLiteral("streamingData"), sd);
    CHECK(parsePlayer(videoOnly, production).error.code == QLatin1String("unsupported-media-representation"));
}

// the content confirmation flags exist only on the explicit
// confirmed-confirmation request body; the verdict for the fixture is
// unchanged. paths: fallbacks and sanitizing spot checks.
void testContentConfirmationAndDownloadPaths()
{
    using namespace innertube;
    const ClientProfile profile = playbackProfile();
    const QByteArray plain = QJsonDocument(
        playerRequestBody(profile, QStringLiteral("abcdefghijk"), QStringLiteral("v1")))
                                 .toJson(QJsonDocument::Compact);
    CHECK(!plain.contains("contentCheckOk") && !plain.contains("racyCheckOk"));
    const QByteArray confirmed = QJsonDocument(
        playerRequestBody(profile, QStringLiteral("abcdefghijk"), QStringLiteral("v1"), true))
                                     .toJson(QJsonDocument::Compact);
    CHECK(confirmed.contains("\"contentCheckOk\":true"));
    CHECK(confirmed.contains("\"racyCheckOk\":true"));
    const MediaUrlPolicy production;
    CHECK(parsePlayer(fixture("player-content-check.json"), production).error.code
          == QLatin1String("content-confirmation-required"));

    // Signed playback pure layer: TV profile tuple, signed body, raw
    // ciphered format parsing, and deciphered-URL policy validation.
    const ClientProfile signedProfile = signedPlaybackProfile();
    CHECK(signedProfile.clientName == QLatin1String("TVHTML5"));
    CHECK(signedProfile.clientId == QByteArray("7"));
    CHECK(signedProfile.clientVersion == QLatin1String("5.20260707"));
    CHECK(signedProfile.origin == QLatin1String("https://www.youtube.com"));
    CHECK(signedProfile.acceptsSignedSession && signedProfile.includeUserAgentInContext);
    const QJsonObject signedBody = playerRequestBodySigned(
        signedProfile, QStringLiteral("abcdefghijk"), QStringLiteral("v1"), 20802001);
    const QJsonObject signedPlaybackContext = signedBody.value(QStringLiteral("playbackContext"))
                                                  .toObject()
                                                  .value(QStringLiteral("contentPlaybackContext")).toObject();
    CHECK(signedPlaybackContext.value(QStringLiteral("signatureTimestamp")).toInt() == 20802001);
    CHECK(signedBody.value(QStringLiteral("contentCheckOk")).toBool());
    CHECK(signedBody.value(QStringLiteral("racyCheckOk")).toBool());
    CHECK(signedBody.value(QStringLiteral("context")).toObject().value(QStringLiteral("client")).toObject()
              .value(QStringLiteral("userAgent")).toString() == signedProfile.userAgent);

    // Anonymous parse keeps rejecting the protected format.
    CHECK(parsePlayer(fixture("player-age-signed.json"), production).error.code
          == QLatin1String("provider-integration-unsupported"));
    const PlayerResult signedParsed = parsePlayerSigned(fixture("player-age-signed.json"), production);
    CHECK(signedParsed.error.isEmpty() && signedParsed.format.has_value());
    CHECK(signedParsed.format && signedParsed.format->ciphered
          && signedParsed.format->cipherSignature == QLatin1String("ENCRYPTED_SIG")
          && signedParsed.format->cipherParam == QLatin1String("sig")
          && signedParsed.format->nChallenge == QLatin1String("CHALLENGE_N"));
    AudioFormat applied = signedParsed.format ? *signedParsed.format : AudioFormat{};
    CHECK(!applyDecipheredUrl(applied, QString(), QStringLiteral("N"), production));
    CHECK(!applyDecipheredUrl(applied, QStringLiteral("bad&sig"), QStringLiteral("N"), production));
    CHECK(applyDecipheredUrl(applied, QStringLiteral("DECIPHERED_SIG"),
                             QStringLiteral("DECIPHERED_N"), production));
    CHECK(applied.url.contains(QStringLiteral("n=DECIPHERED_N"))
          && applied.url.contains(QStringLiteral("sig=DECIPHERED_SIG"))
          && !applied.ciphered && applied.nChallenge.isEmpty());
    CHECK(production.accepts(applied.url));
    AudioFormat outside = signedParsed.format ? *signedParsed.format : AudioFormat{};
    outside.url = QStringLiteral("https://evil.example/videoplayback?n=CHALLENGE_N");
    CHECK(!applyDecipheredUrl(outside, QStringLiteral("SIG"), QStringLiteral("N"), production));

    Track t;
    t.id = QStringLiteral("abcdefghijk");
    t.title = QStringLiteral("Song/One");
    CHECK(downloadPath(QStringLiteral("/music"), t, QStringLiteral("opus"))
          == QLatin1String("/music/Unknown Artist/Singles/Song_One.opus"));
    t.artist = QStringLiteral("AC/DC");
    t.album = QStringLiteral("Back\\In Black");
    CHECK(downloadPath(QStringLiteral("/music"), t, QStringLiteral("m4a"))
          == QLatin1String("/music/AC_DC/Back_In Black/Song_One.m4a"));
    t.title = QStringLiteral(".Hidden");
    CHECK(downloadPath(QString{}, t, QString{}) == QLatin1String("AC_DC/Back_In Black/Hidden"));
    CHECK(downloadPath(QStringLiteral("/music"), t, QStringLiteral(".opus"))
          == QLatin1String("/music/AC_DC/Back_In Black/Hidden.opus"));
    t.title = QString(200, QChar(u'x'));
    CHECK(downloadPath(QStringLiteral("/music"), t, QStringLiteral("opus"))
          == QStringLiteral("/music/AC_DC/Back_In Black/") + QString(120, QChar(u'x')) + QLatin1String(".opus"));
    CHECK(sanitizePathComponent(QString{}, QStringLiteral("Fallback")) == QLatin1String("Fallback"));
    CHECK(sanitizePathComponent(QStringLiteral("a/b"), QStringLiteral("Fallback")) == QLatin1String("a_b"));
}

// coordinator flag: retryCurrent succeeds only from Error
// with a current entry, the confirmation reaches exactly that one
// resolution, and it never leaks into a later different track load.
// The signed retry flag follows the same one-shot discipline.
void testRetryCurrentFlag()
{
    using Completion = std::function<void(std::optional<SourceDesc>, ProviderError)>;
    QList<bool> flags;
    QList<bool> signedFlags;
    QList<bool> autoFlags;
    QList<Completion> completions;
    PlaybackCoordinator coordinator([&](const Track &, quint64, bool confirmed, bool signedRetry,
                                        bool signedAuto, Completion completion) {
        flags.append(confirmed);
        signedFlags.append(signedRetry);
        autoFlags.append(signedAuto);
        completions.append(std::move(completion));
        return std::function<void()>{};
    });
    coordinator.startAudio(QStringLiteral("null"));
    const auto denied = ProviderError::make(QStringLiteral("content-confirmation-required"),
                                            QStringLiteral("confirm"), QStringLiteral("track"), false);
    const auto ageDenied = ProviderError::make(QStringLiteral("age-restricted"),
                                               QStringLiteral("age"), QStringLiteral("track"), false);
    CHECK(coordinator.playTracks({trk("a"), trk("b")}, 0) != 0);
    CHECK(flags == (QList<bool>{false}));
    CHECK(signedFlags == (QList<bool>{false}));
    CHECK(autoFlags == (QList<bool>{true})); // foreground asks for auto signed
    CHECK(!coordinator.retryCurrent(true)); // not in Error yet
    completions.at(0)(std::nullopt, denied);
    CHECK(coordinator.state() == PlayState::Error);
    CHECK(coordinator.retryCurrent(true));
    CHECK(flags == (QList<bool>{false, true}) && coordinator.state() == PlayState::Resolving);
    CHECK(signedFlags == (QList<bool>{false, false}));
    CHECK(autoFlags == (QList<bool>{true, true}));
    completions.at(1)(std::nullopt, denied);
    CHECK(coordinator.retryCurrent(false));
    CHECK(flags == (QList<bool>{false, true, false}));
    CHECK(signedFlags == (QList<bool>{false, false, false}));
    CHECK(autoFlags == (QList<bool>{true, true, true}));
    completions.at(2)(std::nullopt, ageDenied);
    CHECK(coordinator.retryCurrentSigned()); // one-shot signed retry
    CHECK(flags == (QList<bool>{false, true, false, false}));
    CHECK(signedFlags == (QList<bool>{false, false, false, true}));
    CHECK(autoFlags == (QList<bool>{true, true, true, true}));
    completions.at(3)(std::nullopt, ageDenied);
    coordinator.next(); // a different entry: neither flag may leak
    CHECK(flags == (QList<bool>{false, true, false, false, false}));
    CHECK(signedFlags == (QList<bool>{false, false, false, true, false}));
    CHECK(autoFlags == (QList<bool>{true, true, true, true, true}));
    CHECK(!coordinator.retryCurrent(true)); // Resolving, not Error
    coordinator.stop();
}

void testTypedResolution()
{
    using Completion = std::function<void(std::optional<SourceDesc>, ProviderError)>;
    QList<Completion> completions;
    int cancellations = 0;
    PlaybackCoordinator coordinator([&](const Track &, quint64, bool, bool, bool, Completion completion) {
        completions.append(std::move(completion));
        return [&] { ++cancellations; };
    });
    coordinator.startAudio(QStringLiteral("null"));
    const auto denial = ProviderError::make(QStringLiteral("playback-unsupported"), QStringLiteral("no"),
                                            QStringLiteral("provider"), false);

    // A typed failure is surfaced verbatim; the queue does not advance and
    // nothing is re-requested (no retry storm, no loop under repeat-all).
    coordinator.setRepeat(RepeatMode::All);
    CHECK(coordinator.playTracks({trk("a"), trk("b"), trk("c")}, 0) != 0);
    const quint64 first = coordinator.currentEntryId();
    CHECK(completions.size() == 1);
    completions.at(0)(std::nullopt, denial);
    CHECK(coordinator.state() == PlayState::Error && !coordinator.wantPlay());
    CHECK(coordinator.errorCode() == QLatin1String("playback-unsupported")
          && coordinator.errorScope() == QLatin1String("provider") && !coordinator.errorRetryable());
    const QJsonObject snap = coordinator.snapshot();
    CHECK(str(snap, "errorCode") == QLatin1String("playback-unsupported")
          && str(snap, "errorScope") == QLatin1String("provider")
          && snap.value(QStringLiteral("errorRetryable")) == QJsonValue(false));
    CHECK(coordinator.currentEntryId() == first && completions.size() == 1);

    // A superseded resolution cannot overwrite the newer decision, whether
    // it completes with a failure or a source.
    coordinator.next();
    CHECK(completions.size() == 2 && coordinator.state() == PlayState::Resolving);
    CHECK(coordinator.errorCode().isEmpty() && !snap.isEmpty());
    coordinator.next();
    CHECK(completions.size() == 3 && cancellations >= 1);
    completions.at(1)(std::nullopt, denial);
    CHECK(coordinator.state() == PlayState::Resolving && coordinator.errorCode().isEmpty());
    SourceDesc stale;
    stale.url = QStringLiteral("file:///nonexistent-stale.m4a");
    stale.trustedLocal = true;
    completions.at(1)(stale, {});
    CHECK(coordinator.state() == PlayState::Resolving);

    // Stop during resolution cancels it; a late result is ignored.
    const int before = cancellations;
    coordinator.stop();
    CHECK(cancellations == before + 1 && coordinator.state() == PlayState::Idle);
    completions.at(2)(std::nullopt, denial);
    CHECK(coordinator.state() == PlayState::Idle && coordinator.errorCode().isEmpty());

    // Track-scoped content failure keeps its scope; an untyped failure is
    // reported as a generic track-scoped resolve failure.
    coordinator.play();
    completions.last()(std::nullopt, ProviderError::make(QStringLiteral("content-unavailable"),
        QStringLiteral("gone"), QStringLiteral("track"), false));
    CHECK(coordinator.errorScope() == QLatin1String("track"));
    coordinator.play();
    completions.last()(std::nullopt, ProviderError{});
    CHECK(coordinator.errorCode() == QLatin1String("resolve-failed")
          && coordinator.errorScope() == QLatin1String("track"));
}


void testTypedSearchParsing()
{
    // unfiltered search keeps typed shelves instead of
    // flattening everything into track-shaped rows.
    const innertube::Page page = innertube::parseSearchPage(fixture("search-typed.json"));
    CHECK(page.recognized && !page.tooLarge);
    CHECK(page.continuation == QLatin1String("fixture-continuation-search-typed-0"));
    CHECK(page.sections.size() == 5);
    const auto itemsOf = [](const QJsonArray &sections, qsizetype i) {
        return sections.at(i).toObject().value(QStringLiteral("items")).toArray();
    };
    if (page.sections.size() == 5) {
        CHECK(page.sections.at(0).toObject().value(QStringLiteral("title")).toString()
              == QLatin1String("Top results"));
        CHECK(page.sections.at(1).toObject().value(QStringLiteral("title")).toString()
              == QLatin1String("Songs"));
        const QJsonArray top = itemsOf(page.sections, 0);
        CHECK(top.size() == 1
              && top.at(0).toObject().value(QStringLiteral("kind")).toString() == QLatin1String("track")
              && top.at(0).toObject().value(QStringLiteral("id")).toString() == QLatin1String("fixtureTopS1")
              && top.at(0).toObject().value(QStringLiteral("albumId")).toString()
                     == QLatin1String("MPREb_fixtureTyped01"));
        const QJsonArray songs = itemsOf(page.sections, 1);
        CHECK(songs.size() == 2
              && songs.at(0).toObject().value(QStringLiteral("artist")).toString()
                     == QLatin1String("Typed Artist & Guest Artist")
              && songs.at(0).toObject().value(QStringLiteral("durationSec")).toDouble() == 201);
        // (3) linked-separator-linked shape unchanged: both linked
        // artists keep their UC ids, the album link is not a credit.
        const QJsonArray typedCredits = songs.at(0).toObject().value(QStringLiteral("artists")).toArray();
        CHECK(typedCredits.size() == 2
              && typedCredits.at(0).toObject().value(QStringLiteral("name")).toString()
                     == QLatin1String("Typed Artist")
              && typedCredits.at(0).toObject().value(QStringLiteral("id")).toString()
                     == QLatin1String("UCfixtureTyped01")
              && typedCredits.at(1).toObject().value(QStringLiteral("name")).toString()
                     == QLatin1String("Guest Artist")
              && typedCredits.at(1).toObject().value(QStringLiteral("id")).toString()
                     == QLatin1String("UCfixtureTyped02"));
        const QJsonArray artists = itemsOf(page.sections, 2);
        CHECK(artists.size() == 2
              && artists.at(0).toObject().value(QStringLiteral("kind")).toString() == QLatin1String("artist")
              && artists.at(0).toObject().value(QStringLiteral("id")).toString()
                     == QLatin1String("UCfixtureTyped01")
              && artists.at(0).toObject().value(QStringLiteral("artistId")).toString()
                     == QLatin1String("UCfixtureTyped01"));
        const QJsonArray albums = itemsOf(page.sections, 3);
        CHECK(albums.size() == 2
              && albums.at(0).toObject().value(QStringLiteral("kind")).toString() == QLatin1String("album")
              && albums.at(0).toObject().value(QStringLiteral("albumId")).toString()
                     == QLatin1String("MPREb_fixtureTyped01"));
        const QJsonArray playlists = itemsOf(page.sections, 4);
        // The RD radio seed in that shelf is not browseable and must not
        // be offered as a playlist (isPlaylistId: VL only).
        CHECK(playlists.size() == 1
              && playlists.at(0).toObject().value(QStringLiteral("kind")).toString()
                     == QLatin1String("playlist")
              && playlists.at(0).toObject().value(QStringLiteral("id")).toString()
                     == QLatin1String("VLfixturePlaylist1"));
    }
    // Untitled live shelves: titles derive from homogeneous item
    // kinds at emission (search pages only).
    const innertube::Page untitled = innertube::parseSearchPage(fixture("live-search-untitled.json"));
    CHECK(untitled.sections.size() == 5
          && untitled.sections.at(1).toObject().value(QStringLiteral("title")).toString()
                 == QLatin1String("Songs")
          && untitled.sections.at(2).toObject().value(QStringLiteral("title")).toString()
                 == QLatin1String("Artists")
          && untitled.sections.at(3).toObject().value(QStringLiteral("title")).toString()
                 == QLatin1String("Albums")
          && untitled.sections.at(4).toObject().value(QStringLiteral("title")).toString()
                 == QLatin1String("Playlists"));

    // Date-only bylines (episode/podcast rows) are descriptive:
    // they must never be picked up as the artist.
    const innertube::Page dateByline = innertube::parseSearchPage(
        fixture("live-search-date-byline.json"));
    bool dateArtistEmpty = false;
    for (const QJsonObject &it : items(dateByline)) {
        if (str(it, "title") == QLatin1String("Typed Top Song"))
            dateArtistEmpty = str(it, "artist").isEmpty();
    }
    CHECK(dateArtistEmpty);

    // Filtered-search params mapping (ytmusicapi parsers/search.py
    // get_search_params composition; songs keeps our live-verified
    // constant, which differs from upstream's trailing segment).
    CHECK(innertube::searchParamsForType(QStringLiteral("songs"))
          == QLatin1String(innertube::kSongsSearchParams));
    CHECK(innertube::searchParamsForType(QStringLiteral("videos"))
          == QLatin1String("EgWKAQIQAWoMEA4QChADEAQQCRAF"));
    CHECK(innertube::searchParamsForType(QStringLiteral("albums"))
          == QLatin1String("EgWKAQIYAWoMEA4QChADEAQQCRAF"));
    CHECK(innertube::searchParamsForType(QStringLiteral("artists"))
          == QLatin1String("EgWKAQIgAWoMEA4QChADEAQQCRAF"));
    CHECK(innertube::searchParamsForType(QStringLiteral("playlists"))
          == QLatin1String("Eg-KAQwIABAAGAAgACgBMABqChAEEAMQCRAFEAo%3D"));
    // Podcasts/episodes: ytmusicapi "JQ"/"JI" composition, live-verified.
    CHECK(innertube::searchParamsForType(QStringLiteral("podcasts"))
          == QLatin1String("EgWKAQJQAWoMEA4QChADEAQQCRAF"));
    CHECK(innertube::searchParamsForType(QStringLiteral("episodes"))
          == QLatin1String("EgWKAQJIAWoMEA4QChADEAQQCRAF"));
    CHECK(innertube::searchParamsForType(QStringLiteral("profiles"))
          == QLatin1String(innertube::kSongsSearchParams));
    CHECK(innertube::searchParamsForType(QStringLiteral("all"))
          == QLatin1String(innertube::kSongsSearchParams));
}

// Deterministic structural mutation of every fixture through both
// parsers. YouTube changes renderer shapes without notice; whatever
// arrives, parsing must stay bounded and keep its security invariants:
// a chosen media URL always satisfies the URL policy, a player verdict
// is either an error or a format, provider text never carries a URL,
// continuation tokens and item counts stay within their bounds.
static QJsonValue mutateJson(const QJsonValue &v, QRandomGenerator &rng, int depth)
{
    const int r = int(rng.bounded(100));
    if (depth > 48)
        return v;
    if (v.isObject()) {
        QJsonObject o = v.toObject();
        if (r < 4 && !o.isEmpty())
            o.remove(o.keys().at(int(rng.bounded(quint32(o.size())))));
        for (auto it = o.begin(); it != o.end(); ++it)
            if (rng.bounded(4) == 0)
                it.value() = mutateJson(it.value(), rng, depth + 1);
        if (r == 50)
            return QJsonArray{o};
        if (r == 51)
            return QJsonValue(QString(4096, QChar(u'•')));
        return o;
    }
    if (v.isArray()) {
        QJsonArray a = v.toArray();
        for (qsizetype i = 0; i < a.size(); ++i)
            if (rng.bounded(4) == 0)
                a[i] = mutateJson(a.at(i), rng, depth + 1);
        if (r < 4 && !a.isEmpty())
            a.removeAt(qsizetype(rng.bounded(quint32(a.size()))));
        if (r == 7 && !a.isEmpty())
            for (int i = 0; i < 20; ++i)
                a.append(a.at(0));
        return a;
    }
    switch (r % 12) {
    case 0: return QJsonValue(42);
    case 1: return QJsonValue(QJsonObject{});
    case 2: return QJsonValue(QStringLiteral(" • "));
    case 3: return QJsonValue(QStringLiteral("http://evil.example/x?n=1"));
    case 4: return v.isString() ? QJsonValue(v.toString().repeated(64)) : v;
    default: return v;
    }
}

void testAlbumDiscs()
{
    using namespace vb::ytmusic::discs;
    CHECK(normalize(QStringLiteral("The Beatles (Remastered 2009)")) == QStringLiteral("beatles"));
    CHECK(normalize(QStringLiteral("Smashing Pumpkins")) == normalize(QStringLiteral("The Smashing Pumpkins")));
    CHECK(normalize(QStringLiteral("Sigur Rós & Friends [Deluxe]")) == QStringLiteral("sigur ros and friends"));
    const QUrl url = releaseSearchUrl(QStringLiteral("https://mb.test/ws/2"),
                                      QStringLiteral("The Wall (Remastered)"), QStringLiteral("Pink \"Floyd\""));
    const QString query = QUrlQuery(url).queryItemValue(QStringLiteral("query"), QUrl::FullyDecoded);
    CHECK(url.path() == QStringLiteral("/ws/2/release"));
    CHECK(query == QStringLiteral("release:\"The Wall\" AND artist:\"Pink \\\"Floyd\\\"\""));

    // Real MusicBrainz search (trimmed): 42 editions say 13+13, four
    // digital editions say 26 on one disc, others differ in count.
    const QJsonObject wall = fixture("musicbrainz-release-the-wall.json");
    CHECK(pickLayout(wall, QStringLiteral("The Wall"), QStringLiteral("Pink Floyd"), 26) == QList<int>({13, 13}));
    CHECK(pickLayout(wall, QStringLiteral("The Wall (Remastered)"), QStringLiteral("Pink Floyd"), 26)
          == QList<int>({13, 13}));
    // Track count that no edition has (a deluxe with bonus tracks): none.
    CHECK(pickLayout(wall, QStringLiteral("The Wall"), QStringLiteral("Pink Floyd"), 27).isEmpty());
    // Wrong artist or title: none.
    CHECK(pickLayout(wall, QStringLiteral("The Wall"), QStringLiteral("Someone Else"), 26).isEmpty());
    CHECK(pickLayout(wall, QStringLiteral("Animals"), QStringLiteral("Pink Floyd"), 26).isEmpty());

    const auto release = [](const QString &title, QList<int> media) {
        QJsonArray m;
        for (int n : media)
            m.append(QJsonObject{{QStringLiteral("track-count"), n}});
        return QJsonObject{{QStringLiteral("title"), title},
                           {QStringLiteral("artist-credit"),
                            QJsonArray{QJsonObject{{QStringLiteral("name"), QStringLiteral("A")}}}},
                           {QStringLiteral("media"), m}};
    };
    // Mostly single-disc editions: none.
    CHECK(pickLayout(QJsonObject{{QStringLiteral("releases"),
                                  QJsonArray{release("X", {20}), release("X", {20}), release("X", {20}),
                                             release("X", {10, 10}), release("X", {10, 10})}}},
                     QStringLiteral("X"), QStringLiteral("A"), 20).isEmpty());
    // Two multi-disc splits too close to call: none.
    CHECK(pickLayout(QJsonObject{{QStringLiteral("releases"),
                                  QJsonArray{release("X", {10, 10}), release("X", {10, 10}), release("X", {10, 10}),
                                             release("X", {12, 8}), release("X", {12, 8})}}},
                     QStringLiteral("X"), QStringLiteral("A"), 20).isEmpty());
    // The only matching release is enough (digital-only albums; live:
    // F*CK LOVE 3+: OVER YOU, 13+7+15), and "3+" is not "3".
    CHECK(pickLayout(QJsonObject{{QStringLiteral("releases"),
                                  QJsonArray{release("F*CK LOVE 3+: OVER YOU", {13, 7, 15}),
                                             release("F*CK LOVE 3: OVER YOU", {7, 7, 15})}}},
                     QStringLiteral("F*CK LOVE 3+: OVER YOU"), QStringLiteral("A"), 35)
          == QList<int>({13, 7, 15}));
    CHECK(normalize(QStringLiteral("F*CK LOVE 3+")) != normalize(QStringLiteral("F*CK LOVE 3")));
    // "+" must reach the server encoded, or it reads as a space.
    const QUrl plusUrl = releaseSearchUrl(QStringLiteral("https://mb.test/ws/2"),
                                          QStringLiteral("F*CK LOVE 3+: OVER YOU"), QStringLiteral("A"));
    CHECK(plusUrl.toEncoded().contains("3%2B"));
    CHECK(!plusUrl.toEncoded().contains("3+"));
    CHECK(QUrlQuery(plusUrl).queryItemValue(QStringLiteral("query"), QUrl::FullyDecoded)
          == QStringLiteral("release:\"F*CK LOVE 3+: OVER YOU\" AND artist:\"A\""));
    // One release that disagrees with another of the same count: none.
    CHECK(pickLayout(QJsonObject{{QStringLiteral("releases"),
                                  QJsonArray{release("X", {10, 10}), release("X", {12, 8})}}},
                     QStringLiteral("X"), QStringLiteral("A"), 20).isEmpty());
    // Clear majority with a dissenting split: the majority wins.
    CHECK(pickLayout(QJsonObject{{QStringLiteral("releases"),
                                  QJsonArray{release("X", {10, 10}), release("X", {10, 10}), release("X", {10, 10}),
                                             release("X", {5, 5, 5, 5})}}},
                     QStringLiteral("X"), QStringLiteral("A"), 20) == QList<int>({10, 10}));
    // discNumber survives the Track JSON round trip.
    Track t;
    t.id = QStringLiteral("v");
    t.title = QStringLiteral("t");
    t.trackNumber = 1;
    t.discNumber = 2;
    CHECK(Track::fromJson(t.toJson()).discNumber == 2);
}

void testParserRobustness()
{
    QList<QJsonObject> seeds;
    for (const QFileInfo &f : QDir(QStringLiteral(VB_YT_FIXTURE_DIR)).entryInfoList({QStringLiteral("*.json")})) {
        QFile file(f.filePath());
        if (file.open(QIODevice::ReadOnly))
            if (const QJsonDocument d = QJsonDocument::fromJson(file.readAll()); d.isObject())
                seeds.append(d.object());
    }
    CHECK(seeds.size() >= 15);
    QRandomGenerator rng(20261214);
    const innertube::MediaUrlPolicy policy;
    static const QRegularExpression url(QStringLiteral("[a-z]+://"));
    const QStringList kinds{QStringLiteral("home"), QStringLiteral("search"), QStringLiteral("artist"),
                            QStringLiteral("album"), QStringLiteral("playlist")};
    int violations = 0;
    int items = 0;
    for (int i = 0; i < 1500 && !seeds.isEmpty(); ++i) {
        const QJsonObject m = mutateJson(seeds.at(i % seeds.size()), rng, 0).toObject();
        const innertube::Page page = innertube::parsePage(kinds.at(i % kinds.size()), QStringLiteral("MPREbx"), m);
        int count = 0;
        for (const QJsonValue &sec : page.sections)
            count += int(sec.toObject().value(QStringLiteral("items")).toArray().size());
        items += count;
        if (count > innertube::kMaxItemsPerPage || page.continuation.size() > innertube::kMaxTokenLength)
            ++violations;
        for (const auto quality : {innertube::QualityPolicy::Automatic, innertube::QualityPolicy::BandwidthConscious}) {
            const innertube::PlayerResult player = innertube::parsePlayer(m, policy, quality);
            if (player.format.has_value() == !player.error.isEmpty())
                ++violations; // exactly one of error / format
            if (player.format && !policy.accepts(player.format->url))
                ++violations;
            if (player.error.message.contains(url))
                ++violations;
        }
    }
    CHECK(violations == 0);
    CHECK(items > 0); // the mutations still leave most structure parseable
}

void testBrowseCoverage()
{
    using innertube::parsePage;
    // Explore: navigation buttons become page items (params kept), an
    // unsupported destination (podcast) is dropped, carousels expose
    // their "see all" target, and the section list continues the page.
    const auto explore = parsePage(QStringLiteral("page"), QStringLiteral("FEmusic_explore"),
                                   fixture("live-explore.json"));
    const auto buttons = items(explore);
    // The untitled navigation grid stays untitled (no synthesized
    // "Results" heading); the carousel keeps its real title.
    CHECK(sectionTitles(explore) == (QStringList{QString(), QStringLiteral("New albums & singles")}));
    CHECK(explore.continuation == QLatin1String("fixture-explore-sections-2"));
    CHECK(buttons.size() == 4); // 3 buttons + 1 album tile; the podcast button is dropped
    if (buttons.size() == 4) {
        CHECK(str(buttons[0], "kind") == QLatin1String("page") && str(buttons[0], "id") == QLatin1String("FEmusic_new_releases")
              && !buttons[0].contains(QStringLiteral("params")));
        CHECK(str(buttons[1], "id") == QLatin1String("FEmusic_charts")
              && str(buttons[1], "params") == QLatin1String("fixtureChartsParams"));
        CHECK(str(buttons[2], "title") == QLatin1String("Chill") && str(buttons[2], "params") == QLatin1String("fixtureChill"));
        CHECK(str(buttons[3], "kind") == QLatin1String("album"));
        // Solid tile color rides along as #RRGGBB (alpha FF dropped).
        CHECK(str(buttons[0], "tileColor") == QLatin1String("#000000"));
    }
    // Untitled mood-tile grid derives its heading from the shared
    // category destination.
    const auto moodsGrid = parsePage(QStringLiteral("page"), QStringLiteral("FEmusic_explore"),
                                     fixture("live-moods-grid.json"));
    CHECK(sectionTitles(moodsGrid).contains(QStringLiteral("Moods & genres")));
    // Two-row mood tiles carry their solid color on the row itself.
    const auto moodRows = items(parsePage(QStringLiteral("page"), QStringLiteral("FEmusic_explore"),
                                          fixture("live-mood-row.json")));
    bool moodColorOk = false;
    for (const QJsonObject &it : moodRows) {
        if (str(it, "id") == QLatin1String("FEmusic_moods_and_genres_category"))
            moodColorOk = moodColorOk || str(it, "tileColor") == QLatin1String("#FFC000"); // two tiles share this id
    }
    CHECK(moodColorOk);
    QJsonObject more;
    for (const QJsonValue &sec : explore.sections)
        if (sec.toObject().value(QStringLiteral("title")).toString() == QLatin1String("New albums & singles"))
            more = sec.toObject().value(QStringLiteral("more")).toObject();
    CHECK(str(more, "kind") == QLatin1String("page") && str(more, "id") == QLatin1String("FEmusic_new_releases_albums"));

    // Moods page: each gridRenderer section carries its real title in
    // header.gridHeaderRenderer.title (ytmusicapi get_mood_categories
    // shape); tiles keep label + verbatim params.
    const auto moods = parsePage(QStringLiteral("page"), QStringLiteral("FEmusic_moods_and_genres"),
                                 fixture("live-moods.json"));
    const auto moodTiles = items(moods);
    CHECK(sectionTitles(moods) == (QStringList{QStringLiteral("Moods & moments"),
                                               QStringLiteral("Moods & genres")}));
    CHECK(moodTiles.size() == 3
          && str(moodTiles[0], "title") == QLatin1String("Chill")
          && str(moodTiles[0], "params") == QLatin1String("fixtureChillParams")
          && str(moodTiles[1], "title") == QLatin1String("Commute")
          && str(moodTiles[2], "title") == QLatin1String("African"));

    // Charts: ranked rows expose rank/trend extras from
    // customIndexColumn, keep typed track identity, and the shelf
    // token continues the page within its own scope.
    const auto charts = parsePage(QStringLiteral("page"), QStringLiteral("FEmusic_charts"),
                                  fixture("live-charts.json"));
    const auto chartRows = items(charts);
    CHECK(charts.recognized && charts.continuation == QLatin1String("fixture-charts-shelf-2"));
    CHECK(sectionTitles(charts) == (QStringList{QStringLiteral("Top songs")}));
    CHECK(chartRows.size() == 2);
    if (chartRows.size() == 2) {
        CHECK(str(chartRows[0], "kind") == QLatin1String("track")
              && chartRows[0].value(QStringLiteral("rank")).toInt() == 1
              && str(chartRows[0], "trend") == QLatin1String("up")
              && chartRows[0].value(QStringLiteral("durationSec")).toDouble() == 181);
        CHECK(chartRows[1].value(QStringLiteral("rank")).toInt() == 2
              && str(chartRows[1], "trend") == QLatin1String("down"));
    }

    // Radio (`next`): queue entries with byline artist/album, duration and
    // artwork; the radio token continues, the unrelated tab token never.
    const auto radio = parsePage(QStringLiteral("radio"), QStringLiteral("fixtureRad1"), fixture("live-radio.json"));
    const auto queue = items(radio);
    CHECK(radio.continuation == QLatin1String("fixture-radio-2") && queue.size() == 2);
    if (queue.size() == 2) {
        CHECK(str(queue[0], "id") == QLatin1String("fixtureRad1") && str(queue[0], "artist") == QLatin1String("Seed Artist")
              && str(queue[0], "artistId") == QLatin1String("UCfixtureSeed")
              && str(queue[0], "album") == QLatin1String("Seed Album")
              && queue[0].value(QStringLiteral("durationSec")).toDouble() == 238
              && str(queue[0], "artworkUrl").endsWith(QLatin1String("fixtureRad1-544.jpg")));
        CHECK(queue[1].value(QStringLiteral("durationSec")).toDouble() == 404);
    }

    // Suggestions: completion queries + rich rows.
    const innertube::Suggestions sugg = innertube::parseSuggestions(fixture("live-suggestions.json"));
    CHECK(sugg.queries == (QStringList{QStringLiteral("fixture artist"), QStringLiteral("fixture artist song")}));
    CHECK(sugg.items.size() == 1 && str(sugg.items.at(0).toObject(), "id") == QLatin1String("fixtureSg01"));

    // Artist info from the header, and the albums "see all" target.
    const auto artist = parsePage(QStringLiteral("artist"), QStringLiteral("UCfixtureSynthetic"),
                                  fixture("live-artist.json"));
    CHECK(!artist.info.contains(QStringLiteral("description"))
          && artist.info.value(QStringLiteral("monthlyListeners")).toDouble() == 71400000.0
          && str(artist.info, "subscribersText") == QLatin1String("7.24M"));
    // Artist info.artworkUrl is the immersive header's largest
    // thumbnail (1200w fixture variant over the 60w one): the field
    // the frontend banner relies on. No distinct banner exists.
    CHECK(str(artist.info, "artworkUrl")
          == QLatin1String("https://example.invalid/art/artist-photo-1200.jpg"));
    QJsonObject albumsMore;
    for (const QJsonValue &sec : artist.sections)
        if (sec.toObject().value(QStringLiteral("title")).toString() == QLatin1String("Albums"))
            albumsMore = sec.toObject().value(QStringLiteral("more")).toObject();
    CHECK(str(albumsMore, "kind") == QLatin1String("page") && str(albumsMore, "id") == QLatin1String("MPADUCfixtureSynthetic")
          && str(albumsMore, "params") == QLatin1String("fixtureAlbumsParams"));
    // Collection facts from the same album response.
    const QJsonObject albumInfo = parsePage(QStringLiteral("album"), {}, fixture("live-album.json")).info;
    CHECK(str(albumInfo, "type") == QLatin1String("album") && albumInfo.value(QStringLiteral("year")).toInt() == 2001
          && albumInfo.value(QStringLiteral("trackCount")).toInt() == 3
          && str(albumInfo, "durationText") == QLatin1String("12 minutes")
          && str(albumInfo, "artist") == QLatin1String("Album Artist"));
    // Playlist collection facts incl. likes (synthetic header modeled
    // on the evidenced secondSubtitle shape).
    const QJsonObject playlistInfo =
        parsePage(QStringLiteral("playlist"), {}, fixture("live-playlist-likes.json")).info;
    CHECK(playlistInfo.value(QStringLiteral("views")).toDouble() == 33000
          && playlistInfo.value(QStringLiteral("trackCount")).toInt() == 686
          && str(playlistInfo, "durationText") == QLatin1String("38 hours")
          && playlistInfo.value(QStringLiteral("likes")).toDouble() == 1200
          && str(playlistInfo, "likesText") == QLatin1String("1.2K likes"));
    // Item display facts: play counts and type labels from row subtitles.
    const auto homeRows = items(parsePage(QStringLiteral("home"), {}, fixture("live-home.json")),
                                QStringLiteral("Quick picks"));
    CHECK(!homeRows.isEmpty() && homeRows[0].value(QStringLiteral("plays")).toDouble() == 2.5e9
          && str(homeRows[0], "playsText") == QLatin1String("2.5B plays"));
    const auto homeTiles = items(parsePage(QStringLiteral("home"), {}, fixture("live-home.json")),
                                 QStringLiteral("New releases"));
    CHECK(!homeTiles.isEmpty() && str(homeTiles[0], "itemType") == QLatin1String("single"));
    // Song-mix tile: watchEndpoint playlistId RD... beside the seed
    // song's videoId — the mix (radio kind), not the song, is the item.
    const auto mixTiles = items(parsePage(QStringLiteral("home"), {}, fixture("live-mix-tile.json")));
    bool mixOk = false;
    for (const QJsonObject &it : mixTiles) {
        if (str(it, "kind") == QLatin1String("radio"))
            mixOk = str(it, "id") == QLatin1String("RDAMVMdQw4w9WgXcQ")
                && str(it, "seedVideoId") == QLatin1String("dQw4w9WgXcQ");
    }
    CHECK(mixOk);

    using innertube::parseAudienceCount;
    CHECK(parseAudienceCount(QStringLiteral("71.4 million monthly audience")) == 71400000);
    CHECK(parseAudienceCount(QStringLiteral("71.4M monthly audience")) == 71400000);
    CHECK(parseAudienceCount(QStringLiteral("1,234,567 monthly listeners")) == 1234567);
    CHECK(parseAudienceCount(QStringLiteral("850K monthly audience")) == 850000);
    CHECK(parseAudienceCount(QStringLiteral("monthly audience")) == 0);
}

// Download core: container choice, a real stream-copy remux of the tone
// fixture into a tagged file, cancellation, and the verifier catching a
// duration mismatch (how a truncated transfer is rejected).
void testRemux()
{
    CHECK(QString::fromLatin1(containerForCodec(QStringLiteral("opus")).extension) == QLatin1String("opus"));
    CHECK(QString::fromLatin1(containerForCodec(QStringLiteral("mp4a.40.2")).muxer) == QLatin1String("ipod"));
    CHECK(QString::fromLatin1(containerForCodec(QStringLiteral("flac")).extension) == QLatin1String("mka"));
    const QString tone = qEnvironmentVariable("VB_YT_TEST_TONE1");
    if (tone.isEmpty())
        return;
    QTemporaryDir dir;
    SourceDesc source;
    source.url = QUrl::fromLocalFile(tone).toString();
    source.trustedLocal = true;
    RemuxTags tags;
    tags.title = QStringLiteral("Tone Title");
    tags.artist = QStringLiteral("Tone Artist");
    tags.album = QStringLiteral("Tone Album");
    tags.comment = QStringLiteral("https://music.youtube.com/watch?v=fixture");
    const std::atomic<bool> keepGoing{false};
    double lastProgress = 0;
    const QString out = dir.filePath(QStringLiteral("tone.m4a.part"));
    const RemuxResult ok = remuxToFile(source, out, containerForCodec(QStringLiteral("aac")), tags, 6.0, keepGoing,
                                       [&](double p) { lastProgress = p; });
    CHECK(ok.ok && ok.bytes > 1000 && qAbs(ok.durationSec - 6.0) < 0.5 && lastProgress == 1.0);
    AVFormatContext *ctx = nullptr;
    if (avformat_open_input(&ctx, ("file:" + QFile::encodeName(out)).constData(), nullptr, nullptr) == 0) {
        const AVDictionaryEntry *title = av_dict_get(ctx->metadata, "title", nullptr, 0);
        const AVDictionaryEntry *artist = av_dict_get(ctx->metadata, "artist", nullptr, 0);
        CHECK(title && QString::fromUtf8(title->value) == QLatin1String("Tone Title"));
        CHECK(artist && QString::fromUtf8(artist->value) == QLatin1String("Tone Artist"));
        avformat_close_input(&ctx);
    } else {
        CHECK(false);
    }
    // Embedded metadata: lyrics tag and a front cover (MP4 covr
    // via an attached-picture stream); the picture block for Ogg.
    {
        static const char kJpeg[] = "\xff\xd8\xff\xe0\x00\x10\x4a\x46\x49\x46\x00\x01\x02\x00\x00\x01\x00\x01\x00\x00\xff\xfe\x00\x10\x4c\x61\x76\x63\x36\x33\x2e\x32\x34\x2e\x31\x30\x30\x00\xff\xdb\x00\x43\x00\x08\x3e\x3e\x49\x3e\x49\x55\x55\x55\x55\x55\x55\x64\x5d\x64\x68\x68\x68\x64\x64\x64\x64\x68\x68\x68\x70\x70\x70\x83\x83\x83\x70\x70\x70\x68\x68\x70\x70\x7c\x7c\x83\x83\x8f\x93\x8f\x87\x87\x83\x87\x93\x93\x9b\x9b\x9b\xba\xba\xb2\xb2\xd9\xd9\xe0\xff\xff\xff\xff\xc4\x00\x4c\x00\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x06\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x06\x07\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xc0\x00\x11\x08\x00\x08\x00\x08\x03\x01\x22\x00\x02\x11\x00\x03\x11\x00\xff\xda\x00\x0c\x03\x01\x00\x02\x11\x03\x11\x00\x3f\x00\x8b\x00\x4d\x7f\x7f\xff\xd9";
        const QByteArray jpeg(kJpeg, sizeof(kJpeg) - 1);
        RemuxTags rich = tags;
        rich.lyrics = QStringLiteral("[00:01.00]First line\n[00:02.50]Second line\n");
        rich.coverJpeg = jpeg;
        const QString richOut = dir.filePath(QStringLiteral("rich.m4a.part"));
        const RemuxResult r = remuxToFile(source, richOut, containerForCodec(QStringLiteral("aac")), rich, 6.0, keepGoing, {});
        CHECK(r.ok);
        CHECK(readEmbeddedLyrics(richOut).contains(QLatin1String("Second line")));
        AVFormatContext *rc = nullptr;
        bool cover = false;
        if (avformat_open_input(&rc, ("file:" + QFile::encodeName(richOut)).constData(), nullptr, nullptr) == 0) {
            for (unsigned i = 0; i < rc->nb_streams; ++i)
                cover = cover || (rc->streams[i]->disposition & AV_DISPOSITION_ATTACHED_PIC);
            avformat_close_input(&rc);
        }
        CHECK(cover);
        const QByteArray block = QByteArray::fromBase64(pictureBlockBase64(jpeg));
        CHECK(block.size() == 32 + 10 + jpeg.size() && block.mid(8, 10) == "image/jpeg"
              && quint8(block[3]) == 3 && quint8(block[25]) == 8 && quint8(block[29]) == 8); // width, height (8x8)
    }
    const std::atomic<bool> cancelled{true};
    const RemuxResult stopped = remuxToFile(source, dir.filePath(QStringLiteral("c.m4a.part")),
                                            containerForCodec(QStringLiteral("aac")), tags, 6.0, cancelled, {});
    CHECK(!stopped.ok && stopped.code == QLatin1String("download-cancelled"));
    const RemuxResult mismatch = remuxToFile(source, dir.filePath(QStringLiteral("m.m4a.part")),
                                             containerForCodec(QStringLiteral("aac")), tags, 60.0, keepGoing, {});
    CHECK(!mismatch.ok && mismatch.code == QLatin1String("verify-failed")
          && !mismatch.message.contains(QLatin1String("file:")));
}

// Output deadline rule: an interval above 1.5 quanta is a missed slot.
void testLateCallbackRule()
{
    // 1024 frames at 48 kHz = 21.33 ms; threshold 32 ms.
    CHECK(!PipeWireOut::isLateCallback(21'333'333, 1024));
    CHECK(!PipeWireOut::isLateCallback(31'900'000, 1024));
    CHECK(PipeWireOut::isLateCallback(32'100'000, 1024));
    // 2048 frames (the requested node latency) = 42.7 ms; threshold 64 ms.
    CHECK(!PipeWireOut::isLateCallback(60'000'000, 2048) && PipeWireOut::isLateCallback(65'000'000, 2048));
    CHECK(!PipeWireOut::isLateCallback(1'000'000'000, 0)); // idle callbacks never count
}

// Sidecar naming follows the music-player convention (Song.lrc beside
// Song.opus); only the last suffix is stripped.
void testSidecarNaming()
{
    CHECK(lyricsSidecarBase(QStringLiteral("/m/A/B/Song.opus")) == QLatin1String("/m/A/B/Song"));
    CHECK(lyricsSidecarBase(QStringLiteral("/m/A/Vol. 2/Track 1.0.m4a")) == QLatin1String("/m/A/Vol. 2/Track 1.0"));
    CHECK(lyricsSidecarBase(QStringLiteral("/m/A/noext")) == QLatin1String("/m/A/noext"));
}

// Account writes: one validated request per command, exact wire
// bodies, idempotency, invalidation scopes, reply checks, and the
// read-side facts writes target.
void testAccountWrites()
{
    using namespace innertube;
    const QString vid = QStringLiteral("dQw4w9WgXcQ");
    auto plan = [](const char *cmd, const QJsonObject &args) { return planMutation(QLatin1String(cmd), args); };
    const auto target = [](const MutationPlan &p) { return p.body.value(QStringLiteral("target")).toObject(); };

    MutationPlan p = plan("like", {{QStringLiteral("videoId"), vid}, {QStringLiteral("status"), QStringLiteral("like")}});
    CHECK(p.ok && p.endpoint == QLatin1String("like/like") && target(p).value(QStringLiteral("videoId")).toString() == vid
          && p.idempotent && p.invalidates.contains(QStringLiteral("library:liked")));
    CHECK(plan("like", {{QStringLiteral("videoId"), vid}, {QStringLiteral("status"), QStringLiteral("none")}}).endpoint
          == QLatin1String("like/removelike"));
    CHECK(plan("like", {{QStringLiteral("videoId"), vid}, {QStringLiteral("status"), QStringLiteral("dislike")}}).endpoint
          == QLatin1String("like/dislike"));
    // Exact like body vector (ytmusicapi rate_song shape): the
    // planner body is only {target:{videoId}}; context is added by
    // the provider at send time.
    CHECK(QJsonDocument(p.body).toJson(QJsonDocument::Compact)
          == QByteArray(R"({"target":{"videoId":"dQw4w9WgXcQ"}})"));
    CHECK(!plan("like", {{QStringLiteral("videoId"), QStringLiteral("bad/id")}, {QStringLiteral("status"), QStringLiteral("like")}}).ok);
    CHECK(!plan("like", {{QStringLiteral("videoId"), vid}, {QStringLiteral("status"), QStringLiteral("love")}}).ok);

    p = plan("librarySave", {{QStringLiteral("playlistId"), QStringLiteral("VLOLAK5uy_abc123")}, {QStringLiteral("saved"), true}});
    CHECK(p.ok && p.endpoint == QLatin1String("like/like")
          && target(p).value(QStringLiteral("playlistId")).toString() == QLatin1String("OLAK5uy_abc123"));
    CHECK(plan("librarySave", {{QStringLiteral("playlistId"), QStringLiteral("PLx1")}, {QStringLiteral("saved"), false}}).endpoint
          == QLatin1String("like/removelike"));
    CHECK(!plan("librarySave", {{QStringLiteral("playlistId"), QStringLiteral("PLx1")}}).ok); // saved missing

    p = plan("playlistCreate", {{QStringLiteral("title"), QStringLiteral("  Road trip ")},
                                {QStringLiteral("videoIds"), QJsonArray{vid}}});
    CHECK(p.ok && p.endpoint == QLatin1String("playlist/create") && !p.idempotent
          && p.body.value(QStringLiteral("title")).toString() == QLatin1String("Road trip")
          && p.body.value(QStringLiteral("privacyStatus")).toString() == QLatin1String("PRIVATE")
          && p.body.value(QStringLiteral("videoIds")).toArray().size() == 1);
    CHECK(!plan("playlistCreate", {{QStringLiteral("title"), QStringLiteral("a\nb")}}).ok);
    CHECK(!plan("playlistCreate", {{QStringLiteral("title"), QString(151, QLatin1Char('x'))}}).ok);
    CHECK(!plan("playlistCreate", {{QStringLiteral("title"), QStringLiteral("x")}, {QStringLiteral("privacy"), QStringLiteral("secret")}}).ok);

    p = plan("playlistEdit", {{QStringLiteral("playlistId"), QStringLiteral("VLPLown1")},
                              {QStringLiteral("add"), QJsonArray{vid}},
                              {QStringLiteral("remove"), QJsonArray{QJsonObject{{QStringLiteral("videoId"), vid},
                                                                                {QStringLiteral("setVideoId"), QStringLiteral("SET1")}}}},
                              {QStringLiteral("title"), QStringLiteral("New name")},
                              {QStringLiteral("privacy"), QStringLiteral("unlisted")}});
    const QJsonArray actions = p.body.value(QStringLiteral("actions")).toArray();
    CHECK(p.ok && p.endpoint == QLatin1String("browse/edit_playlist") && p.idempotent
          && p.body.value(QStringLiteral("playlistId")).toString() == QLatin1String("PLown1") && actions.size() == 4
          && actions[0].toObject().value(QStringLiteral("dedupeOption")).toString() == QLatin1String("DEDUPE_OPTION_SKIP")
          && actions[1].toObject().value(QStringLiteral("action")).toString() == QLatin1String("ACTION_REMOVE_VIDEO")
          && actions[3].toObject().value(QStringLiteral("playlistPrivacy")).toString() == QLatin1String("UNLISTED")
          && p.invalidates.contains(QStringLiteral("playlist:VLPLown1")));
    p = plan("playlistEdit", {{QStringLiteral("playlistId"), QStringLiteral("PLown1")},
                              {QStringLiteral("move"), QJsonObject{{QStringLiteral("setVideoId"), QStringLiteral("SET2")},
                                                                   {QStringLiteral("beforeSetVideoId"), QStringLiteral("SET1")}}}});
    CHECK(p.ok && !p.idempotent); // a reorder is never retried
    CHECK(!plan("playlistEdit", {{QStringLiteral("playlistId"), QStringLiteral("PLown1")}}).ok); // no changes
    CHECK(!plan("playlistEdit", {{QStringLiteral("playlistId"), QStringLiteral("LM")}, {QStringLiteral("add"), QJsonArray{vid}}}).ok);
    CHECK(!plan("playlistEdit", {{QStringLiteral("playlistId"), QStringLiteral("PLown1")},
                                 {QStringLiteral("remove"), QJsonArray{QJsonObject{{QStringLiteral("videoId"), vid}}}}}).ok);
    // Custom thumbnail: the planner only shapes the action around the
    // uploaded blob id (the upload itself is provider work).
    p = plan("playlistEdit", {{QStringLiteral("playlistId"), QStringLiteral("PLown1")},
                              {QStringLiteral("title"), QStringLiteral("New name")},
                              {QStringLiteral("thumbnailBlobId"), QStringLiteral("blob-fixture-123")}});
    const QJsonArray thumbActions = p.body.value(QStringLiteral("actions")).toArray();
    CHECK(p.ok && thumbActions.size() == 2
          && thumbActions.at(1).toObject().value(QStringLiteral("action")).toString()
                 == QLatin1String("ACTION_SET_CUSTOM_THUMBNAIL")
          && thumbActions.at(1).toObject().value(QStringLiteral("addedCustomThumbnail")).toObject()
                 .value(QStringLiteral("playlistScottyEncryptedBlobId")).toString()
                 == QLatin1String("blob-fixture-123")
          && thumbActions.at(1).toObject().value(QStringLiteral("addedCustomThumbnail")).toObject()
                 .value(QStringLiteral("imageKey")).toObject()
                 .value(QStringLiteral("type")).toString()
                 == QLatin1String("PLAYLIST_IMAGE_TYPE_CUSTOM_THUMBNAIL"));
    CHECK(!plan("playlistEdit", {{QStringLiteral("playlistId"), QStringLiteral("PLown1")},
                                 {QStringLiteral("thumbnailBlobId"), QStringLiteral("has space")}}).ok);
    CHECK(!plan("playlistEdit", {{QStringLiteral("playlistId"), QStringLiteral("PLown1")},
                                 {QStringLiteral("thumbnailBlobId"), QStringLiteral("")}}).ok);

    p = plan("playlistDelete", {{QStringLiteral("playlistId"), QStringLiteral("VLPLown1")}});
    CHECK(p.ok && p.endpoint == QLatin1String("playlist/delete") && !p.idempotent
          && p.body.value(QStringLiteral("playlistId")).toString() == QLatin1String("PLown1"));
    CHECK(!plan("playlistDelete", {{QStringLiteral("playlistId"), QStringLiteral("../x")}}).ok);

    const QString channel = QStringLiteral("UC_kRDKYrUlrbtrSiyu5Tflg");
    p = plan("subscribe", {{QStringLiteral("channelId"), channel}, {QStringLiteral("subscribed"), true}});
    CHECK(p.ok && p.endpoint == QLatin1String("subscription/subscribe")
          && p.body.value(QStringLiteral("channelIds")).toArray() == QJsonArray{channel});
    CHECK(!plan("subscribe", {{QStringLiteral("channelId"), QStringLiteral("UCshort")}, {QStringLiteral("subscribed"), true}}).ok);

    p = plan("historyRemove", {{QStringLiteral("feedbackTokens"), QJsonArray{QStringLiteral("AB_fixtureHistoryToken_0000")}}});
    CHECK(p.ok && p.endpoint == QLatin1String("feedback") && p.invalidates == QStringList{QStringLiteral("history")});
    CHECK(!plan("historyRemove", {{QStringLiteral("feedbackTokens"), QJsonArray{QStringLiteral("bad token!")}}}).ok);
    CHECK(!plan("delete", {}).ok && !isWriteCommand(QStringLiteral("browse")) && isWriteCommand(QStringLiteral("like")));

    // Server replies.
    const MutationPlan create = plan("playlistCreate", {{QStringLiteral("title"), QStringLiteral("x")}});
    MutationResult r = parseMutationResult(create, {{QStringLiteral("playlistId"), QStringLiteral("PLnew123")}});
    CHECK(r.ok && r.result.value(QStringLiteral("browseId")).toString() == QLatin1String("VLPLnew123"));
    CHECK(!parseMutationResult(create, {}).ok);
    CHECK(!parseMutationResult(create, {{QStringLiteral("error"), QJsonObject{{QStringLiteral("code"), 401}}}}).ok);
    const MutationPlan edit = plan("playlistEdit", {{QStringLiteral("playlistId"), QStringLiteral("PLown1")},
                                                    {QStringLiteral("add"), QJsonArray{vid}}});
    r = parseMutationResult(edit, QJsonDocument::fromJson(R"({"status":"STATUS_SUCCEEDED","playlistEditResults":
        [{"playlistEditVideoAddedResultData":{"videoId":"dQw4w9WgXcQ","setVideoId":"SETNEW"}}]})").object());
    CHECK(r.ok && r.result.value(QStringLiteral("added")).toArray().size() == 1);
    CHECK(!parseMutationResult(edit, {{QStringLiteral("status"), QStringLiteral("STATUS_FAILED")}}).ok);

    // Read side: what the writes target.
    const Page owned = parsePage(QStringLiteral("playlist"), QStringLiteral("VLPLfixtureSynthetic"),
                                 fixture("live-playlist-owned.json"));
    const auto ownedRows = items(owned);
    CHECK(owned.info.value(QStringLiteral("editable")).toBool()
          && str(owned.info, "privacy") == QLatin1String("private")
          && str(owned.info, "libraryTarget") == QLatin1String("PLfixtureSynthetic"));
    // Description shelf injected into the owned header parses into info.
    {
        QJsonObject root = fixture("live-playlist-owned.json");
        QJsonObject contents = root.value(QStringLiteral("contents")).toObject();
        QJsonObject twoCol = contents.value(QStringLiteral("twoColumnBrowseResultsRenderer")).toObject();
        QJsonArray tabs = twoCol.value(QStringLiteral("tabs")).toArray();
        QJsonObject tab = tabs.at(0).toObject();
        QJsonObject tabRenderer = tab.value(QStringLiteral("tabRenderer")).toObject();
        QJsonObject content = tabRenderer.value(QStringLiteral("content")).toObject();
        QJsonObject sectionList = content.value(QStringLiteral("sectionListRenderer")).toObject();
        QJsonArray items = sectionList.value(QStringLiteral("contents")).toArray();
        QJsonObject editable = items.at(0).toObject().value(QStringLiteral("musicEditablePlaylistDetailHeaderRenderer")).toObject();
        QJsonObject header = editable.value(QStringLiteral("header")).toObject();
        QJsonObject responsive = header.value(QStringLiteral("musicResponsiveHeaderRenderer")).toObject();
        QJsonArray descRuns;
        descRuns.append(QJsonObject{{QStringLiteral("text"), QStringLiteral("Owned fixture ")}});
        descRuns.append(QJsonObject{{QStringLiteral("text"), QStringLiteral("description")}});
        const QJsonObject descShelf{{QStringLiteral("description"),
                                     QJsonObject{{QStringLiteral("runs"), descRuns}}}};
        responsive.insert(QStringLiteral("description"),
                          QJsonObject{{QStringLiteral("descriptionShelfRenderer"), descShelf}});
        header.insert(QStringLiteral("musicResponsiveHeaderRenderer"), responsive);
        editable.insert(QStringLiteral("header"), header);
        items.replace(0, QJsonObject{{QStringLiteral("musicEditablePlaylistDetailHeaderRenderer"), editable}});
        sectionList.insert(QStringLiteral("contents"), items);
        content.insert(QStringLiteral("sectionListRenderer"), sectionList);
        tabRenderer.insert(QStringLiteral("content"), content);
        tab.insert(QStringLiteral("tabRenderer"), tabRenderer);
        tabs.replace(0, tab);
        twoCol.insert(QStringLiteral("tabs"), tabs);
        contents.insert(QStringLiteral("twoColumnBrowseResultsRenderer"), twoCol);
        root.insert(QStringLiteral("contents"), contents);
        const Page described = parsePage(QStringLiteral("playlist"), QStringLiteral("VLPLfixtureSynthetic"),
                                         root);
        CHECK(str(described.info, "description") == QLatin1String("Owned fixture description"));
    }
    CHECK(ownedRows.size() == 2 && str(ownedRows[0], "likeStatus") == QLatin1String("like")
          && str(ownedRows[1], "likeStatus") == QLatin1String("indifferent")
          && str(ownedRows[0], "setVideoId") == QLatin1String("SETFIXTURE000000")
          && !ownedRows[0].contains(QStringLiteral("feedbackToken"))); // only on history pages
    const auto history = items(parsePage(QStringLiteral("history"), {}, fixture("live-history.json")));
    CHECK(history.size() == 2 && str(history[1], "feedbackToken") == QLatin1String("AB_fixtureHistoryToken_0001"));
    CHECK(history.at(0).value(QStringLiteral("durationSec")).toDouble() == 241); // fixed column
    const QJsonObject saved = parsePage(QStringLiteral("album"), {}, fixture("live-album-saved.json")).info;
    CHECK(str(saved, "libraryTarget") == QLatin1String("OLAK5uy_fixtureAlbumAudio0001")
          && saved.value(QStringLiteral("inLibrary")).toBool());
    const QJsonObject plainAlbum = parsePage(QStringLiteral("album"), {}, fixture("live-album.json")).info;
    CHECK(!plainAlbum.contains(QStringLiteral("editable")) && !plainAlbum.contains(QStringLiteral("inLibrary")));
    const QJsonObject artist = parsePage(QStringLiteral("artist"), {}, fixture("live-artist.json")).info;
    CHECK(str(artist, "channelId") == QLatin1String("UCfixtureChannelSubscrib")
          && artist.contains(QStringLiteral("subscribed")) && !artist.value(QStringLiteral("subscribed")).toBool());
}

// Output gap detector: flags only short silent runs between audible PCM,
// across callback boundaries.
void testGapDetector()
{
    std::vector<float> pcm;
    const auto tone = [&](int frames) { for (int i = 0; i < frames; ++i) { pcm.push_back(0.3f); pcm.push_back(-0.3f); } };
    const auto hole = [&](int frames) { pcm.insert(pcm.end(), size_t(frames) * 2, 0.0f); };
    hole(4800);  // leading silence (100 ms): not a gap
    tone(480);
    hole(240);   // 5 ms hole: a gap
    tone(480);
    hole(10);    // 0.2 ms: zero crossing, below 1 ms
    tone(480);
    hole(9600);  // 200 ms pause: too long to be a dropout
    tone(480);
    QList<qsizetype> gaps;
    PipeWireOut::GapDetector detector;
    // Feed in uneven chunks to cross callback boundaries mid-run.
    const qsizetype total = qsizetype(pcm.size() / 2);
    for (qsizetype at = 0; at < total;) {
        const qsizetype n = qMin<qsizetype>(333, total - at);
        detector.feed(pcm.data() + at * 2, n, [&](qsizetype f) { gaps.append(f); });
        at += n;
    }
    CHECK(gaps == QList<qsizetype>{240});
}

// Action model: structural item/page actions, global availability,
// share links; plus song-library tokens and artwork identity.
void testActionsAndArtwork()
{
    using namespace innertube;
    const auto has = [](const QJsonArray &a, const char *id) { return a.contains(QJsonValue(QLatin1String(id))); };
    const QJsonObject track{{QStringLiteral("kind"), QStringLiteral("track")}, {QStringLiteral("id"), QStringLiteral("dQw4w9WgXcQ")},
                            {QStringLiteral("artistId"), QStringLiteral("UCx")}, {QStringLiteral("setVideoId"), QStringLiteral("SET1")},
                            {QStringLiteral("feedbackToken"), QStringLiteral("AB_token_00001")}};
    actions::Context ctx;
    ctx.pageKind = QStringLiteral("album");
    QJsonArray a = actions::itemActions(track, ctx, false);
    CHECK(has(a, "play") && has(a, "playNext") && has(a, "like") && has(a, "addToPlaylist") && has(a, "openArtist")
          && has(a, "download") && !has(a, "removeDownload") && !has(a, "openAlbum")
          && !has(a, "removeFromPlaylist") && !has(a, "removeFromHistory") && !has(a, "songLibrary"));
    ctx.pageKind = QStringLiteral("playlist");
    ctx.playlistEditable = true;
    CHECK(has(actions::itemActions(track, ctx, true), "removeFromPlaylist")
          && has(actions::itemActions(track, ctx, true), "removeDownload"));
    ctx.playlistEditable = false;
    CHECK(!has(actions::itemActions(track, ctx, false), "removeFromPlaylist"));
    ctx.pageKind = QStringLiteral("history");
    CHECK(has(actions::itemActions(track, ctx, false), "removeFromHistory"));
    QJsonObject greyed = track;
    greyed.insert(QStringLiteral("playable"), false);
    CHECK(!has(actions::itemActions(greyed, ctx, false), "play") && !has(actions::itemActions(greyed, ctx, false), "download"));
    const QJsonObject liked{{QStringLiteral("kind"), QStringLiteral("playlist")}, {QStringLiteral("id"), QStringLiteral("VLLM")}};
    CHECK(has(actions::itemActions(liked, ctx, false), "play") && !has(actions::itemActions(liked, ctx, false), "saveToLibrary"));
    // Library-page owned playlists carry deletePlaylist; the auto
    // playlists and other surfaces' playlists do not.
    ctx.pageKind = QStringLiteral("library");
    const QJsonObject ownPlaylist{{QStringLiteral("kind"), QStringLiteral("playlist")}, {QStringLiteral("id"), QStringLiteral("VLPLowned123")}};
    CHECK(has(actions::itemActions(ownPlaylist, ctx, false), "deletePlaylist")
          && !has(actions::itemActions(liked, ctx, false), "deletePlaylist"));
    ctx.pageKind = QStringLiteral("home");
    CHECK(!has(actions::itemActions(ownPlaylist, ctx, false), "deletePlaylist"));
    // Saved catalog playlists (VLOLAK ids) are not owned: no delete.
    ctx.pageKind = QStringLiteral("library");
    const QJsonObject savedPlaylist{{QStringLiteral("kind"), QStringLiteral("playlist")}, {QStringLiteral("id"), QStringLiteral("VLOLAKsaved123")}};
    CHECK(!has(actions::itemActions(savedPlaylist, ctx, false), "deletePlaylist"));
    CHECK(has(actions::pageActions(QStringLiteral("playlist"), QStringLiteral("VLPLx"),
                                   {{QStringLiteral("editable"), true}, {QStringLiteral("libraryTarget"), QStringLiteral("PLx")}}),
              "deletePlaylist")
          && !has(actions::pageActions(QStringLiteral("playlist"), QStringLiteral("VLPLx"), {{QStringLiteral("editable"), true}}),
                  "saveToLibrary"));
    CHECK(has(actions::pageActions(QStringLiteral("artist"), QStringLiteral("UCx"), {{QStringLiteral("channelId"), QStringLiteral("UCy")}}),
              "subscribe"));

    actions::State state;
    state.playback = true;
    state.signInAvailable = true;
    QJsonObject avail = actions::availability(state);
    CHECK(avail.value(QStringLiteral("play")).toObject().value(QStringLiteral("available")).toBool()
          && !avail.value(QStringLiteral("like")).toObject().value(QStringLiteral("available")).toBool()
          && avail.value(QStringLiteral("like")).toObject().value(QStringLiteral("reason")).toString() == QLatin1String("sign-in-required")
          && !avail.value(QStringLiteral("like")).toObject().contains(QStringLiteral("hidden")));
    state.accountWrites = true;
    CHECK(actions::availability(state).value(QStringLiteral("deletePlaylist")).toObject().value(QStringLiteral("available")).toBool());
    state = {};
    CHECK(actions::availability(state).value(QStringLiteral("like")).toObject().value(QStringLiteral("hidden")).toBool());
    CHECK(!actions::commandFor(QStringLiteral("removeFromHistory")).isEmpty());
    // Songs only: videos hidden except on albums and the user's collections.
    const QJsonObject videoItem{{QStringLiteral("kind"), QStringLiteral("track")}, {QStringLiteral("videoType"), QStringLiteral("officialVideo")}};
    const QJsonObject songItem{{QStringLiteral("kind"), QStringLiteral("track")}, {QStringLiteral("videoType"), QStringLiteral("song")}};
    CHECK(actions::hiddenBySongsOnly(videoItem, QStringLiteral("search")) && actions::hiddenBySongsOnly(videoItem, QStringLiteral("artist"))
          && !actions::hiddenBySongsOnly(videoItem, QStringLiteral("page"))
          && !actions::hiddenBySongsOnly(videoItem, QStringLiteral("album")) && !actions::hiddenBySongsOnly(videoItem, QStringLiteral("playlist"))
          && !actions::hiddenBySongsOnly(videoItem, QStringLiteral("history")) && !actions::hiddenBySongsOnly(songItem, QStringLiteral("search"))
          && actions::hiddenBySongsOnly({{QStringLiteral("kind"), QStringLiteral("track")}, {QStringLiteral("itemType"), QStringLiteral("video")}},
                                        QStringLiteral("home")));
    CHECK(actions::shareUrl(QStringLiteral("track"), QStringLiteral("dQw4w9WgXcQ")) == QLatin1String("https://music.youtube.com/watch?v=dQw4w9WgXcQ"));
    CHECK(actions::shareUrl(QStringLiteral("playlist"), QStringLiteral("VLPLx1")) == QLatin1String("https://music.youtube.com/playlist?list=PLx1"));

    // Song library toggle tokens (swapped when the song is already saved).
    const auto rows = items(parsePage(QStringLiteral("playlist"), QStringLiteral("VLPLfixtureSynthetic"),
                                      fixture("live-playlist-owned.json")));
    CHECK(rows.size() == 2 && rows[0].value(QStringLiteral("inLibrary")).toBool()
          && str(rows[0], "libraryRemoveToken") == QLatin1String("AB_fixtureRemoveToken_0000")
          && str(rows[0], "libraryAddToken") == QLatin1String("AB_fixtureAddToken_00000")
          && !rows[1].value(QStringLiteral("inLibrary")).toBool()
          && str(rows[1], "libraryAddToken") == QLatin1String("AB_fixtureAddToken_00001"));
    CHECK(has(actions::itemActions(rows[0], ctx, false), "songLibrary"));
    const MutationPlan song = planMutation(QStringLiteral("songLibrarySave"),
                                           {{QStringLiteral("feedbackToken"), QStringLiteral("AB_fixtureAddToken_00001")}});
    CHECK(song.ok && song.endpoint == QLatin1String("feedback") && song.invalidates.contains(QStringLiteral("library:songs")));
    CHECK(!planMutation(QStringLiteral("songLibrarySave"), {}).ok);

    // Artwork identity: size suffixes and signed queries do not split the cache.
    const ArtworkSource a1 = artworkSource(QStringLiteral("https://lh3.googleusercontent.com/abcDEF=w120-h120-l90-rj"), 160);
    const ArtworkSource a2 = artworkSource(QStringLiteral("https://lh3.googleusercontent.com/abcDEF=w544-h544-l90-rj"), 80);
    const ArtworkSource a3 = artworkSource(QStringLiteral("https://yt3.ggpht.com/abcDEF=s576"), 320);
    CHECK(a1.identity == a2.identity && a1.identity == a3.identity && !a1.large
          && a1.fetchUrl == QLatin1String("https://lh3.googleusercontent.com/abcDEF=w320-h320-l90-rj"));
    const ArtworkSource big = artworkSource(QStringLiteral("https://lh3.googleusercontent.com/abcDEF=w120-h120"), 640);
    CHECK(big.large && big.identity != a1.identity && big.fetchUrl.endsWith(QLatin1String("=w1200-h1200-l90-rj")));
    const ArtworkSource p1 = artworkSource(QStringLiteral("https://i.ytimg.com/pl_c/PLx/studio_square_thumbnail.jpg?sqp=AAA&rs=1"), 160);
    const ArtworkSource p2 = artworkSource(QStringLiteral("https://i.ytimg.com/pl_c/PLx/studio_square_thumbnail.jpg?sqp=BBB&rs=2"), 160);
    CHECK(p1.identity == p2.identity && p1.fetchUrl.contains(QLatin1String("sqp=AAA")));
    const ArtworkSource other = artworkSource(QStringLiteral("https://example.invalid/a.jpg"), 160);
    CHECK(other.identity == QLatin1String("https://example.invalid/a.jpg"));
}

void testMusicUris()
{
    const struct {
        const char *uri;
        const char *kind;
        const char *id;
    } cases[]{
        {" https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=PLx1&si=shared ",
         "track", "dQw4w9WgXcQ"},
        {"ytmusic://watch?v=dQw4w9WgXcQ", "track", "dQw4w9WgXcQ"},
        {"ytmusic:watch?v=dQw4w9WgXcQ", "track", "dQw4w9WgXcQ"},
        {"ytmusic:///playlist?list=PLx1", "playlist", "VLPLx1"},
        {"https://music.youtube.com/playlist?list=OLAK5uy_ab#share", "playlist", "VLOLAK5uy_ab"},
        {"https://music.youtube.com/browse/VLPLx1", "playlist", "VLPLx1"},
        {"https://music.youtube.com/browse/MPREfixture/", "album", "MPREfixture"},
        {"https://music.youtube.com/channel/UCfixtureHost00000000001", "artist", "UCfixtureHost00000000001"},
        {"https://music.youtube.com/@TDWP/?si=shared", "artistHandle", "@TDWP"},
        {"https://music.youtube.com/%40TDWP", "artistHandle", "@TDWP"},
        {"ytmusic:///@TDWP", "artistHandle", "@TDWP"},
        {"https://music.youtube.com/browse/MPSPPLfixtureShow0001", "podcast", "MPSPPLfixtureShow0001"},
        {"https://music.youtube.com/browse/MPEDdQw4w9WgXcQ", "episode", "MPEDdQw4w9WgXcQ"},
        {"https://music.youtube.com/", "home", ""},
    };
    for (const auto &test : cases) {
        const auto target = actions::resolveUri(QString::fromLatin1(test.uri));
        CHECK(str(target, "kind") == QLatin1String(test.kind) && str(target, "id") == QLatin1String(test.id));
    }

    for (const char *uri : {
             "https://music.youtube.com.example/watch?v=dQw4w9WgXcQ",
             "https://music.youtube.com@elsewhere.test/watch?v=dQw4w9WgXcQ",
             "https://user@music.youtube.com/watch?v=dQw4w9WgXcQ",
             "https://music.youtube.com:8443/watch?v=dQw4w9WgXcQ",
             "https://music.youtube.com/watch?v=dQw4w9WgXcQ&v=aaaaaaaaaaa",
             "https://music.youtube.com/watch?v=short",
             "https://music.youtube.com/watch?list=PLx1",
             "https://music.youtube.com/playlist?list=PL%2Fx1",
             "https://music.youtube.com/browse/MPREa/extra",
             "https://music.youtube.com/@name%2Fvideos",
             "https://music.youtube.com/@name%0A",
             "https://music.youtube.com/@",
             "file:///tmp/watch?v=dQw4w9WgXcQ",
             "ytmusic://other/watch?v=dQw4w9WgXcQ",
         })
        CHECK(actions::resolveUri(QString::fromLatin1(uri)).isEmpty());
    CHECK(actions::resolveUri(QString(8193, QLatin1Char('x'))).isEmpty());
}

// Recommendation feedback, mixes, chips, podcasts, credits and playlist
// suggestions: the read side (menus, new page kinds), the write planner
// and the action model. Fixtures mirror shapes live-observed 2026-12-14.
void testMenusPodcastsSuggestions()
{
    using namespace innertube;
    const auto has = [](const QJsonArray &a, const char *id) { return a.contains(QJsonValue(QLatin1String(id))); };

    // Home: chips (only FEmusic_home filters) and menu facts.
    const Page home = parsePage(QStringLiteral("home"), {}, fixture("live-home-menus.json"));
    const QJsonArray chips = home.info.value(QStringLiteral("chips")).toArray();
    CHECK(chips.size() == 2 && str(chips[0].toObject(), "title") == QLatin1String("Podcasts")
          && str(chips[0].toObject(), "params") == QLatin1String("ggNfixturePodcasts")
          && str(chips[0].toObject(), "deselectParams") == QLatin1String("ggNfixtureBack")
          && !chips[0].toObject().value(QStringLiteral("selected")).toBool());
    const auto rows = items(home);
    CHECK(rows.size() == 3);
    const QJsonObject song = rows.value(0);
    CHECK(str(song, "notInterestedToken") == QLatin1String("AB_fixtureNotInterested_01")
          && str(song, "notInterestedUndoToken") == QLatin1String("AB_fixtureNotInterestedUndo_01")
          && str(song, "hideArtistToken") == QLatin1String("AB_fixtureHideArtist_0001")
          && str(song, "unhideArtistToken") == QLatin1String("AB_fixtureUnhideArtist_001")
          && str(song, "hideArtistLabel") == QLatin1String("Hide artist recommendations")
          && !song.value(QStringLiteral("artistHidden")).toBool()
          && str(song, "radioId") == QLatin1String("RDAMVMfixtureVid1")
          && str(song, "creditsId") == QLatin1String("MPTCfixtureVid1")
          && !song.contains(QStringLiteral("feedbackToken"))); // Not interested is not "remove from history"
    const QJsonObject album = rows.value(1);
    CHECK(str(album, "kind") == QLatin1String("album") && str(album, "radioId") == QLatin1String("RDAMPLOLAK5uy_fixtureAlbum01")
          && str(album, "shuffleId") == QLatin1String("OLAK5uy_fixtureAlbum01")
          && str(album, "shuffleParams") == QLatin1String("wAEB8gECKAE%3D")
          && str(album, "notInterestedToken") == QLatin1String("AB_fixtureNotInterested_02"));
    const QJsonObject show = rows.value(2);
    CHECK(str(show, "kind") == QLatin1String("podcast") && str(show, "id") == QLatin1String("MPSPPLfixtureShow0001")
          && str(show, "libraryTarget") == QLatin1String("PLfixtureShow0001") && str(show, "artist") == QLatin1String("Fixture Host"));

    actions::Context homeCtx;
    homeCtx.pageKind = QStringLiteral("home");
    const QJsonArray songActions = actions::itemActions(song, homeCtx, false);
    CHECK(has(songActions, "notInterested") && has(songActions, "hideArtist") && has(songActions, "viewCredits")
          && has(songActions, "startRadio") && has(songActions, "dislike") && !has(songActions, "saveEpisode"));
    const QJsonArray albumActions = actions::itemActions(album, homeCtx, false);
    CHECK(has(albumActions, "startRadio") && has(albumActions, "shuffle") && has(albumActions, "notInterested")
          && !has(albumActions, "hideArtist"));
    // A mix tile with a creditsId offers credits too (live "Song mixes").
    const QJsonObject mix{{QStringLiteral("kind"), QStringLiteral("radio")}, {QStringLiteral("id"), QStringLiteral("RDAMVMfixtureVid1")},
                          {QStringLiteral("creditsId"), QStringLiteral("MPTCfixtureVid1")}};
    const QJsonArray mixActions = actions::itemActions(mix, homeCtx, false);
    CHECK(has(mixActions, "startRadio") && has(mixActions, "viewCredits") && std::count(mixActions.begin(), mixActions.end(), QJsonValue(QStringLiteral("viewCredits"))) == 1);
    { const QJsonArray sa = actions::itemActions(song, homeCtx, false); CHECK(std::count(sa.begin(), sa.end(), QJsonValue(QStringLiteral("viewCredits"))) == 1); }
    const QJsonArray showActions = actions::itemActions(show, homeCtx, false);
    CHECK(has(showActions, "open") && has(showActions, "play") && has(showActions, "saveToLibrary"));
    CHECK(actions::shareUrl(QStringLiteral("podcast"), QStringLiteral("MPSPPLfixtureShow0001"))
          == QLatin1String("https://music.youtube.com/playlist?list=PLfixtureShow0001"));

    // Podcast show page: header facts, episodes as playable tracks.
    const Page podcast = parsePage(QStringLiteral("podcast"), QStringLiteral("MPSPPLfixtureShow0001"),
                                   fixture("live-podcast.json"));
    CHECK(podcast.recognized && podcast.title == QLatin1String("Fixture Show")
          && str(podcast.info, "author") == QLatin1String("Fixture Host")
          && str(podcast.info, "authorId") == QLatin1String("UCfixtureHost00000000001")
          && str(podcast.info, "description") == QLatin1String("A synthetic show about fixtures.")
          && str(podcast.info, "libraryTarget") == QLatin1String("PLfixtureShow0001")
          && podcast.info.contains(QStringLiteral("inLibrary")) && !podcast.info.value(QStringLiteral("inLibrary")).toBool()
          && podcast.continuation == QLatin1String("fixturePodcastNext"));
    const auto episodes = items(podcast);
    CHECK(episodes.size() == 2);
    const QJsonObject ep1 = episodes.value(0);
    CHECK(str(ep1, "kind") == QLatin1String("track") && str(ep1, "id") == QLatin1String("fixtureEp01")
          && str(ep1, "itemType") == QLatin1String("episode") && str(ep1, "videoType") == QLatin1String("episode")
          && str(ep1, "episodeId") == QLatin1String("MPEDfixtureEp01")
          && str(ep1, "podcastId") == QLatin1String("MPSPPLfixtureShow0001") && str(ep1, "podcast") == QLatin1String("Fixture Show")
          && str(ep1, "artist") == QLatin1String("Fixture Show") && str(ep1, "date") == QLatin1String("2h ago")
          && ep1.value(QStringLiteral("durationSec")).toDouble() == 4020 && ep1.value(QStringLiteral("plays")).toDouble() == 11000
          && str(ep1, "description") == QLatin1String("A synthetic episode description.")
          && !ep1.contains(QStringLiteral("progress")));
    CHECK(episodes.value(1).value(QStringLiteral("progress")).toInt() == 40
          && str(episodes.value(1), "date") == QLatin1String("May 18")
          && episodes.value(1).value(QStringLiteral("durationSec")).toDouble() == 51 * 60);
    actions::Context podcastCtx;
    podcastCtx.pageKind = QStringLiteral("podcast");
    const QJsonArray epActions = actions::itemActions(ep1, podcastCtx, false);
    CHECK(has(epActions, "play") && has(epActions, "saveEpisode") && has(epActions, "openEpisode")
          && !has(epActions, "openPodcast") && !has(epActions, "startRadio") && has(epActions, "download"));
    CHECK(has(actions::pageActions(QStringLiteral("podcast"), QStringLiteral("MPSPPLfixtureShow0001"), podcast.info), "saveToLibrary")
          && has(actions::pageActions(QStringLiteral("podcast"), QStringLiteral("MPSPPLfixtureShow0001"), podcast.info), "openArtist"));
    CHECK(!actions::hiddenBySongsOnly(ep1, QStringLiteral("home")));

    // Episode page: the episode, its show and its saved/progress state.
    const Page episode = parsePage(QStringLiteral("episode"), QStringLiteral("MPEDfixtureEp01"), fixture("live-episode.json"));
    const QJsonObject epTrack = episode.info.value(QStringLiteral("track")).toObject();
    CHECK(episode.recognized && str(epTrack, "id") == QLatin1String("fixtureEp01")
          && str(epTrack, "artist") == QLatin1String("Fixture Show") && str(epTrack, "podcastId") == QLatin1String("MPSPPLfixtureShow0001")
          && epTrack.value(QStringLiteral("durationSec")).toDouble() == 82 * 60
          && str(episode.info, "description") == QLatin1String("Full episode notes, line two.")
          && str(episode.info, "date") == QLatin1String("Aug 24, 2025")
          && episode.info.value(QStringLiteral("views")).toDouble() == 3200000
          && episode.info.value(QStringLiteral("progress")).toInt() == 25
          && episode.info.value(QStringLiteral("savedForLater")).toBool());
    CHECK(has(actions::pageActions(QStringLiteral("episode"), QStringLiteral("MPEDfixtureEp01"), episode.info), "saveEpisode")
          && has(actions::pageActions(QStringLiteral("episode"), QStringLiteral("MPEDfixtureEp01"), episode.info), "openPodcast"));
    CHECK(!parsePage(QStringLiteral("episode"), QStringLiteral("MPEDfixtureEp01"), fixture("live-home-menus.json")).recognized);

    // Credits dialog.
    const Page credits = parsePage(QStringLiteral("credits"), QStringLiteral("MPTCfixtureVid1"), fixture("live-credits.json"));
    const QJsonArray creditList = credits.info.value(QStringLiteral("credits")).toArray();
    CHECK(credits.recognized && credits.title == QLatin1String("Song credits") && creditList.size() == 2
          && str(creditList[1].toObject(), "title") == QLatin1String("Written by")
          && creditList[1].toObject().value(QStringLiteral("names")).toArray()
                 == QJsonArray({QStringLiteral("Writer One"), QStringLiteral("Writer Two")})
          && str(credits.info.value(QStringLiteral("track")).toObject(), "artistId") == QLatin1String("UCfixtureArtist000000001"));
    CHECK(!parsePage(QStringLiteral("credits"), {}, fixture("live-podcast.json")).recognized);

    // Playlist suggestions: step-1 token, the shelf, its refresh token, and
    // a related-playlists answer yields nothing.
    CHECK(playlistSectionContinuation(fixture("live-playlist-owned.json")) == QLatin1String("fixture-related-playlists"));
    CHECK(playlistSectionContinuation(fixture("live-home-menus.json")).isEmpty());
    const Page sug = parsePage(QStringLiteral("playlistSuggestions"), QStringLiteral("VLPLfixtureSynthetic"),
                               fixture("live-playlist-suggestions.json"));
    const auto sugRows = items(sug);
    CHECK(sug.recognized && sugRows.size() == 2 && str(sugRows[0], "id") == QLatin1String("fixtureSug1")
          && sug.sections.at(0).toObject().value(QStringLiteral("title")).toString() == QLatin1String("Suggestions")
          && sug.continuation == QLatin1String("fixtureSuggestionsReload")
          && str(sug.info, "playlistId") == QLatin1String("PLfixtureSynthetic"));
    actions::Context sugCtx;
    sugCtx.pageKind = QStringLiteral("playlistSuggestions");
    CHECK(has(actions::itemActions(sugRows[0], sugCtx, false), "addSuggestion"));
    CHECK(items(parsePage(QStringLiteral("playlistSuggestions"), QStringLiteral("VLPLx"), fixture("live-playlist-related.json"))).isEmpty());

    // Mix/shuffle on collection pages: header buttons, else composed.
    const QJsonObject playlistInfo = parsePage(QStringLiteral("playlist"), QStringLiteral("VLPLfixtureSynthetic"),
                                               fixture("live-playlist-owned.json")).info;
    CHECK(str(playlistInfo, "radioId") == QLatin1String("RDAMPLPLfixtureSynthetic")
          && str(playlistInfo, "shuffleId") == QLatin1String("PLfixtureSynthetic")
          && str(playlistInfo, "shuffleParams") == QLatin1String(kShuffleParams));
    const QJsonArray playlistHeader = actions::pageActions(QStringLiteral("playlist"), QStringLiteral("VLPLfixtureSynthetic"), playlistInfo);
    CHECK(has(playlistHeader, "shuffle") && has(playlistHeader, "startRadio"));
    CHECK(!parsePage(QStringLiteral("playlist"), QStringLiteral("VLLM"), fixture("live-playlist-likes.json"))
               .info.contains(QStringLiteral("radioId")));

    // Spoken durations and relative dates.
    CHECK(parseSpokenDuration(QStringLiteral("1 hr 7 min")) == 4020 && parseSpokenDuration(QStringLiteral("51 min")) == 3060
          && parseSpokenDuration(QStringLiteral("2 hours")) == 7200 && parseSpokenDuration(QStringLiteral("45 sec")) == 45
          && parseSpokenDuration(QStringLiteral("34 min left")) == 0 && parseSpokenDuration(QStringLiteral("Fixture")) == 0
          && parseSpokenDuration(QString()) == 0);

    // Suggestion history entries carry their removal token.
    const QJsonObject suggestRoot = QJsonDocument::fromJson(R"({"contents":[{"searchSuggestionsSectionRenderer":{"contents":[
        {"historySuggestionRenderer":{"suggestion":{"runs":[{"text":"old query"}]},
          "navigationEndpoint":{"searchEndpoint":{"query":"old query"}},
          "serviceEndpoint":{"feedbackEndpoint":{"feedbackToken":"AB_fixtureSuggestHistory1"}}}},
        {"searchSuggestionRenderer":{"navigationEndpoint":{"searchEndpoint":{"query":"new query"}}}}]}}]})").object();
    const Suggestions suggestions = parseSuggestions(suggestRoot);
    CHECK(suggestions.queries == QStringList({QStringLiteral("old query"), QStringLiteral("new query")})
          && suggestions.history.size() == 1
          && str(suggestions.history[0].toObject(), "feedbackToken") == QLatin1String("AB_fixtureSuggestHistory1"));

    // Unfiltered search "Top result" card: the card's own entity is the
    // exact match and comes first in its section (live "lil tecca": the
    // artist was otherwise only an artistId of the card's songs, and
    // YouTube's Artists shelf leaves it out).
    {
        const Page top = parseSearchPage(QJsonDocument::fromJson(R"({"contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
          {"musicCardShelfRenderer":{
            "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://lh3.googleusercontent.com/fixtureTop=w120-h120","width":120}]}}},
            "title":{"runs":[{"text":"Fixture Artist","navigationEndpoint":{"browseEndpoint":{"browseId":"UCfixtureArtist000000001"}}}]},
            "subtitle":{"runs":[{"text":"Artist"},{"text":" • "},{"text":"65.2M monthly audience"}]},
            "onTap":{"browseEndpoint":{"browseId":"UCfixtureArtist000000001"}},
            "contents":[{"musicResponsiveListItemRenderer":{"flexColumns":[
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Top Song","navigationEndpoint":{"watchEndpoint":{"videoId":"fixtureTop1"}}}]}}},
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Fixture Artist","navigationEndpoint":{"browseEndpoint":{"browseId":"UCfixtureArtist000000001"}}}]}}}]}}]}},
          {"musicShelfRenderer":{"title":{"runs":[{"text":"Artists"}]},"contents":[{"musicResponsiveListItemRenderer":{
            "navigationEndpoint":{"browseEndpoint":{"browseId":"UCfixtureOtherArtist0001"}},
            "flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Someone Else"}]}}}]}}]}}
        ]}}}}]}}})").object());
        const QJsonArray topItems = top.sections.at(0).toObject().value(QStringLiteral("items")).toArray();
        const QJsonObject first = topItems.at(0).toObject();
        CHECK(topItems.size() == 2 && str(first, "kind") == QLatin1String("artist")
              && str(first, "id") == QLatin1String("UCfixtureArtist000000001") && first.value(QStringLiteral("topResult")).toBool()
              && !str(first, "artworkUrl").isEmpty() && str(topItems.at(1).toObject(), "id") == QLatin1String("fixtureTop1")
              && !topItems.at(1).toObject().contains(QStringLiteral("topResult")));
    }

    // An empty auto-generated episode list is a body with no page
    // structure (live VLRDPN without subscriptions): empty, not an error,
    // only on those library surfaces.
    {
        const QJsonObject bare = QJsonDocument::fromJson(
            R"({"responseContext":{},"microformat":{"microformatDataRenderer":{"noindex":true}}})").object();
        const Page none = parsePage(QStringLiteral("library"), QStringLiteral("newEpisodes"), bare);
        CHECK(none.recognized && none.sections.isEmpty() && none.continuation.isEmpty());
        CHECK(parsePage(QStringLiteral("library"), QStringLiteral("episodes"), bare).recognized);
        CHECK(!parsePage(QStringLiteral("library"), QStringLiteral("liked"), bare).recognized
              && !parsePage(QStringLiteral("playlist"), QStringLiteral("VLRDPN"), bare).recognized);
    }

    // Write planner.
    MutationPlan p = planMutation(QStringLiteral("recommendationFeedback"),
                                  {{QStringLiteral("feedbackToken"), QStringLiteral("AB_fixtureNotInterested_01")}});
    CHECK(p.ok && p.endpoint == QLatin1String("feedback") && p.idempotent && p.invalidates == QStringList{QStringLiteral("home")}
          && p.body.value(QStringLiteral("feedbackTokens")).toArray() == QJsonArray{QStringLiteral("AB_fixtureNotInterested_01")});
    CHECK(!planMutation(QStringLiteral("recommendationFeedback"), {{QStringLiteral("feedbackToken"), QStringLiteral("bad token!")}}).ok);
    CHECK(isWriteCommand(QStringLiteral("recommendationFeedback")) && isWriteCommand(QStringLiteral("episodeSave"))
          && isWriteCommand(QStringLiteral("suggestionRemove")));
    p = planMutation(QStringLiteral("suggestionRemove"), {{QStringLiteral("feedbackToken"), QStringLiteral("AB_fixtureSuggestHistory1")}});
    CHECK(p.ok && p.endpoint == QLatin1String("feedback") && p.invalidates.isEmpty());
    p = planMutation(QStringLiteral("episodeSave"), {{QStringLiteral("videoId"), QStringLiteral("dQw4w9WgXcQ")}, {QStringLiteral("saved"), true}});
    const QJsonObject addAction = p.body.value(QStringLiteral("actions")).toArray().at(0).toObject();
    CHECK(p.ok && p.endpoint == QLatin1String("browse/edit_playlist") && str(p.body, "playlistId") == QLatin1String("SE")
          && str(p.body, "params") == QLatin1String("cGQ%3D") && str(addAction, "action") == QLatin1String("ACTION_ADD_VIDEO")
          && str(addAction, "addedVideoId") == QLatin1String("dQw4w9WgXcQ") && p.idempotent
          && p.invalidates.contains(QStringLiteral("library:episodes")));
    p = planMutation(QStringLiteral("episodeSave"), {{QStringLiteral("videoId"), QStringLiteral("dQw4w9WgXcQ")}, {QStringLiteral("saved"), false}});
    CHECK(p.ok && str(p.body.value(QStringLiteral("actions")).toArray().at(0).toObject(), "action")
                      == QLatin1String("ACTION_REMOVE_VIDEO_BY_VIDEO_ID"));
    CHECK(!planMutation(QStringLiteral("episodeSave"), {{QStringLiteral("videoId"), QStringLiteral("x")}, {QStringLiteral("saved"), true}}).ok
          && !planMutation(QStringLiteral("episodeSave"), {{QStringLiteral("videoId"), QStringLiteral("dQw4w9WgXcQ")}}).ok);
    CHECK(planMutation(QStringLiteral("librarySave"), {{QStringLiteral("playlistId"), QStringLiteral("PLfixtureShow0001")},
                                                       {QStringLiteral("saved"), true}})
              .invalidates.contains(QStringLiteral("library:podcasts")));
    // Every new action id maps to a command.
    for (const char *id : {"notInterested", "hideArtist", "shuffle", "openPodcast", "openEpisode", "viewCredits",
                           "saveEpisode", "addSuggestion"})
        CHECK(!actions::commandFor(QLatin1String(id)).isEmpty());
    actions::State signedOut;
    signedOut.playback = true;
    signedOut.signInAvailable = true;
    const QJsonObject avail = actions::availability(signedOut);
    CHECK(!avail.value(QStringLiteral("notInterested")).toObject().value(QStringLiteral("available")).toBool()
          && avail.value(QStringLiteral("viewCredits")).toObject().value(QStringLiteral("available")).toBool()
          && avail.value(QStringLiteral("shuffle")).toObject().value(QStringLiteral("available")).toBool());
}

// Track page head: the song and its tab ids from `next`.
void testWatchNext()
{
    using namespace innertube;
    const WatchNext w = parseWatchNext(fixture("live-watch-next.json"), QStringLiteral("fixtureTrk1"));
    CHECK(w.found && str(w.track, "title") == QLatin1String("Synthetic Song")
          && str(w.track, "album") == QLatin1String("Synthetic Album") && w.track.value(QStringLiteral("year")).toInt() == 2001
          && w.track.value(QStringLiteral("durationSec")).toInt() == 225 && str(w.track, "videoType") == QLatin1String("song")
          && str(w.track, "likeStatus") == QLatin1String("like"));
    CHECK(w.relatedId == QLatin1String("MPTRt_fixtureTrk1") && w.lyricsId == QLatin1String("MPLYt_fixtureTrk1"));
    const Track song = Track::fromJson(Track::fromJson(w.track).toJson());
    CHECK(song.videoType == QLatin1String("song") && song.canPlayOriginalInSongsOnly());
    QJsonObject clip = w.track;
    clip.insert(QStringLiteral("videoType"), QStringLiteral("officialVideo"));
    CHECK(!Track::fromJson(clip).canPlayOriginalInSongsOnly());
    clip.remove(QStringLiteral("videoType"));
    CHECK(!Track::fromJson(clip).canPlayOriginalInSongsOnly());
    CHECK(!parseWatchNext(fixture("live-watch-next.json"), QStringLiteral("otherVideo1")).found);
    CHECK(!parseWatchNext({}, QStringLiteral("fixtureTrk1")).found);

    const QJsonObject wrapper = QJsonDocument::fromJson(R"({
        "contents": {
            "playlistPanelVideoWrapperRenderer": {
                "primaryRenderer": {"playlistPanelVideoRenderer": {
                    "videoId": "fixtureVid1",
                    "title": {"runs": [{"text": "Clip with an intro"}]},
                    "navigationEndpoint": {"watchEndpoint": {
                        "videoId": "fixtureVid1", "watchEndpointMusicSupportedConfigs": {
                            "watchEndpointMusicConfig": {"musicVideoType": "MUSIC_VIDEO_TYPE_OMV"}
                        }
                    }}
                }},
                "counterpart": [
                    {"counterpartRenderer": {"playlistPanelVideoRenderer": {
                        "videoId": "fixtureUnP1", "unplayableText": {"simpleText": "Unavailable"},
                        "title": {"runs": [{"text": "Unavailable audio"}]},
                        "navigationEndpoint": {"watchEndpoint": {
                            "videoId": "fixtureUnP1", "watchEndpointMusicSupportedConfigs": {
                                "watchEndpointMusicConfig": {"musicVideoType": "MUSIC_VIDEO_TYPE_ATV"}
                            }
                        }}
                    }}},
                    {"counterpartRenderer": {"playlistPanelVideoRenderer": {
                        "videoId": "fixtureTrk1", "lengthText": {"runs": [{"text": "2:22"}]},
                        "title": {"runs": [{"text": "Paired song"}]},
                        "navigationEndpoint": {"watchEndpoint": {
                            "videoId": "fixtureTrk1", "watchEndpointMusicSupportedConfigs": {
                                "watchEndpointMusicConfig": {"musicVideoType": "MUSIC_VIDEO_TYPE_ATV"}
                            }
                        }}
                    }}}
                ]
            }
        }
    })").object();
    const WatchNext video = parseWatchNext(wrapper, QStringLiteral("fixtureVid1"));
    CHECK(video.found && str(video.track, "id") == QLatin1String("fixtureVid1")
          && video.songCounterpart && video.songCounterpart->id == QLatin1String("fixtureTrk1")
          && video.songCounterpart->durationSec == 142);
    const WatchNext audio = parseWatchNext(wrapper, QStringLiteral("fixtureTrk1"));
    CHECK(audio.found && str(audio.track, "id") == QLatin1String("fixtureTrk1") && !audio.songCounterpart);
    const WatchNext other = parseWatchNext(wrapper, QStringLiteral("otherVideo1"));
    CHECK(!other.found && !other.songCounterpart);
}

// Individual artist credits: linked feats split per link, unlinked names
// between links split on, and &, an unlinked act stays one name.
void testArtistCredits()
{
    using namespace innertube;
    const auto credits = [](const char *bylineJson) {
        const QString doc = QStringLiteral(R"({"contents":{"singleColumnMusicWatchNextResultsRenderer":{"tabbedRenderer":
            {"watchNextTabbedResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"musicQueueRenderer":{"content":
            {"playlistPanelRenderer":{"contents":[{"playlistPanelVideoRenderer":{"videoId":"creditVid01",
            "title":{"runs":[{"text":"Song"}]},"longBylineText":%1}}]}}}}}}]}}}}})").arg(QString::fromUtf8(bylineJson));
        const WatchNext w = parseWatchNext(QJsonDocument::fromJson(doc.toUtf8()).object(), QStringLiteral("creditVid01"));
        QStringList out;
        for (const QJsonValue &v : w.track.value(QStringLiteral("artists")).toArray())
            out.append(v.toObject().value(QStringLiteral("name")).toString() + QLatin1Char('|')
                       + v.toObject().value(QStringLiteral("id")).toString());
        return out;
    };
    const auto link = [](const char *name, const char *id) {
        return QStringLiteral(R"({"text":"%1","navigationEndpoint":{"browseEndpoint":{"browseId":"%2"}}})")
            .arg(QLatin1String(name), QLatin1String(id));
    };
    const QString feats = QStringLiteral(R"({"runs":[%1,{"text":", "},%2,{"text":" & "},%3,{"text":" • "},{"text":"2013"}]})")
                              .arg(link("Daft Punk", "UCaaaaaaaaaaaaaaaaaaaaaa"), link("Pharrell Williams", "UCbbbbbbbbbbbbbbbbbbbbbb"),
                                   link("Nile Rodgers", "UCcccccccccccccccccccccc"));
    CHECK(credits(feats.toUtf8().constData())
          == QStringList({QStringLiteral("Daft Punk|UCaaaaaaaaaaaaaaaaaaaaaa"),
                          QStringLiteral("Pharrell Williams|UCbbbbbbbbbbbbbbbbbbbbbb"),
                          QStringLiteral("Nile Rodgers|UCcccccccccccccccccccccc")}));
    const QString mixed = QStringLiteral(R"({"runs":[%1,{"text":" & Guest Singer, Other Guest"}]})")
                              .arg(link("Main Act", "UCdddddddddddddddddddddd"));
    CHECK(credits(mixed.toUtf8().constData())
          == QStringList({QStringLiteral("Main Act|UCdddddddddddddddddddddd"), QStringLiteral("Guest Singer|"),
                          QStringLiteral("Other Guest|")}));
    // Panel-video byline: two linked artist runs keep both ids; the
    // linked album run is not a credit.
    const QString panelByline = QStringLiteral(R"({"runs":[%1,{"text":", "},%2,{"text":" • "},%3,{"text":" • "},{"text":"2024"}]})")
                                    .arg(link("nothing, nowhere.", "UCeeeeeeeeeeeeeeeeeeeeee"),
                                         link("Juice WRLD", "UCffffffffffffffffffffff"),
                                         link("Feat Album", "MPREbfixtureFeatAlbum0"));
    CHECK(credits(panelByline.toUtf8().constData())
          == QStringList({QStringLiteral("nothing, nowhere.|UCeeeeeeeeeeeeeeeeeeeeee"),
                          QStringLiteral("Juice WRLD|UCffffffffffffffffffffff")}));
    // Panel byline with artists in successive segments: both kept,
    // album/year segments after them excluded.
    const QString panelMulti = QStringLiteral(R"({"runs":[%1,{"text":" • "},%2,{"text":" • "},%3,{"text":" • "},{"text":"2024"}]})")
                                   .arg(link("Juice WRLD", "UCgggggggggggggggggggggg"),
                                        link("Marshmello", "UChhhhhhhhhhhhhhhhhhhhhh"),
                                        link("Panel Album", "MPREbfixturePanel0000"));
    CHECK(credits(panelMulti.toUtf8().constData())
          == QStringList({QStringLiteral("Juice WRLD|UCgggggggggggggggggggggg"),
                          QStringLiteral("Marshmello|UChhhhhhhhhhhhhhhhhhhhhh")}));
    // An unlinked run still uses the composite-byline heuristic.
    CHECK(credits(R"({"runs":[{"text":"Simon & Garfunkel"}]})")
          == QStringList({QStringLiteral("Simon|"), QStringLiteral("Garfunkel|")}));
    // A linked run that collapses co-artists splits on the spaced
    // ampersand; the first name keeps the artist id.
    CHECK(credits(R"({"runs":[{"text":"Josh A & Iamjakehill","navigationEndpoint":{"browseEndpoint":{"browseId":"UCiiiiiiiiiiiiiiiiiiiiii"}}}]})")
          == QStringList({QStringLiteral("Josh A|UCiiiiiiiiiiiiiiiiiiiiii"),
                          QStringLiteral("Iamjakehill|")}));
    // A comma-bearing linked name keeps its ampersand (one artist).
    CHECK(credits(R"({"runs":[{"text":"Earth, Wind & Fire","navigationEndpoint":{"browseEndpoint":{"browseId":"UCjjjjjjjjjjjjjjjjjjjjjj"}}}]})")
          == QStringList({QStringLiteral("Earth, Wind & Fire|UCjjjjjjjjjjjjjjjjjjjjjj")}));
    // Every item with an artist line has credits, including items whose
    // artist was inherited (artist-page tiles) or is the item itself.
    for (const char *name : {"live-artist.json", "live-home.json", "live-explore.json", "live-album.json"}) {
        const Page page = parsePage(QString::fromLatin1(name).contains(QLatin1String("artist")) ? QStringLiteral("artist")
                                    : QString::fromLatin1(name).contains(QLatin1String("album")) ? QStringLiteral("album")
                                    : QString::fromLatin1(name).contains(QLatin1String("explore")) ? QStringLiteral("page")
                                                                                                   : QStringLiteral("home"),
                                    {}, fixture(name));
        bool all = true;
        for (const QJsonObject &it : items(page))
            all = all && (str(it, "artist").isEmpty() || !it.value(QStringLiteral("artists")).toArray().isEmpty());
        CHECK(all);
    }
    // Round trip through the queue/persistence shape.
    Track t;
    t.id = QStringLiteral("x");
    t.title = QStringLiteral("y");
    t.artists = QJsonArray{QJsonObject{{QStringLiteral("name"), QStringLiteral("A")}, {QStringLiteral("id"), QStringLiteral("UCa")}},
                           QJsonObject{{QStringLiteral("name"), QStringLiteral("B")}, {QStringLiteral("id"), QStringLiteral("../evil")}}};
    const Track back = Track::fromJson(t.toJson());
    CHECK(back.artists.size() == 2 && !back.artists[1].toObject().contains(QStringLiteral("id")));
    // Release type persists with the queue entry (title-click rule).
    t.itemType = QStringLiteral("single");
    CHECK(Track::fromJson(t.toJson()).itemType == QLatin1String("single"));
    t.itemType.clear();
    CHECK(Track::fromJson(t.toJson()).itemType.isEmpty());
}

// Session rotation merge: only names already in the session,
// valid values, same generation; the refreshed signal fires.
void testSessionRotation()
{
    AccountManager account;
    CHECK(account.signIn(QStringLiteral("SAPISID=sapi1; __Secure-1PSIDTS=old1; OTHER=keep")));
    const quint64 generation = account.session()->generation;
    int refreshed = 0;
    QObject::connect(&account, &AccountManager::sessionRefreshed, [&refreshed] { ++refreshed; });
    const int changed = account.mergeSessionUpdates({{"__Secure-1PSIDTS", "new2"}, {"TRACKER", "t"}, {"OTHER", "bad;value"}});
    const QByteArray cookie = account.session()->cookie;
    CHECK(changed == 1 && refreshed == 1 && cookie.contains("__Secure-1PSIDTS=new2") && !cookie.contains("TRACKER")
          && cookie.contains("OTHER=keep") && account.session()->generation == generation && account.refreshCount() == 1);
    CHECK(account.mergeSessionUpdates({{"__Secure-1PSIDTS", "new2"}}) == 0 && refreshed == 1); // unchanged value
    CHECK(account.mergeSessionUpdates({{"SAPISID", "sapi2"}}) == 1 && account.session()->sapisid == "sapi2");
}


void testShellSettings()
{
    bool ok = false;
    const QJsonObject parsed = ShellSettings::parseJsonc(
        "{ // top\n \"data\": { /* block*/ \"x\": {\"url\": \"http://a//b\"} } }", &ok);
    CHECK(ok && parsed.value(QStringLiteral("data")).toObject().value(QStringLiteral("x")).toObject()
                        .value(QStringLiteral("url")).toString() == QLatin1String("http://a//b"));
    ShellSettings::parseJsonc("{ broken", &ok);
    CHECK(!ok);
    QTemporaryDir dir;
    const QString path = dir.filePath(QStringLiteral("shell.jsonc"));
    {
        QFile f(path);
        CHECK(f.open(QIODevice::WriteOnly));
        f.write("{\n  // shell\n \"data\": {\"fileManager\": {\"columns\": 3}}\n}\n");
    }
    qputenv("VB_YT_MUSIC_SETTINGS_FILE", path.toUtf8());
    ShellSettings settings;
    CHECK(settings.save({{QStringLiteral("songsOnly"), true}}));
    bool loaded = false;
    CHECK(settings.load(&loaded).value(QStringLiteral("songsOnly")).toBool() && loaded);
    QFile f(path);
    CHECK(f.open(QIODevice::ReadOnly));
    const QJsonObject root = ShellSettings::parseJsonc(f.readAll(), &ok);
    CHECK(root.value(QStringLiteral("data")).toObject().value(QStringLiteral("fileManager")).toObject()
              .value(QStringLiteral("columns")).toInt() == 3);
    qunsetenv("VB_YT_MUSIC_SETTINGS_FILE");
}


static QString canonicalObjectJson(const QJsonObject &object)
{
    return QString::fromUtf8(QJsonDocument(object).toJson(QJsonDocument::Compact));
}

static void checkMsg(bool condition, const std::string &message)
{
    ++checks;
    if (!condition) {
        ++failures;
        std::cerr << "FAIL: " << message << "\n";
    }
}

void testBrowseTypedParity()
{
    QJSEngine engine;
    struct FixtureCase {
        const char *file;
        const char *kind;
        const char *id;
        bool searchAll;
    };
    const FixtureCase cases[] = {
        {"live-home.json", "home", "", false},
        {"live-home-menus.json", "home", "", false},
        {"live-mix-tile.json", "home", "", false},
        {"live-search-date-byline.json", "search", "", false},
        {"live-search-untitled.json", "search", "", false},
        {"search-typed.json", "search", "", true},
        {"artist.json", "artist", "UCfixtureSynthetic", false},
        {"live-artist.json", "artist", "UCfixtureSynthetic", false},
        {"album.json", "album", "MPREfixture", false},
        {"live-album.json", "album", "", false},
        {"live-album-saved.json", "album", "", false},
        {"playlist.json", "playlist", "VLPLfixtureSynthetic", false},
        {"live-playlist.json", "playlist", "VLPLfixtureSynthetic", false},
        {"live-playlist-likes.json", "playlist", "", false},
        {"live-playlist-owned.json", "playlist", "VLPLfixtureSynthetic", false},
        {"live-playlist-continuation.json", "playlist", "VLPLfixtureSynthetic", false},
        {"live-podcast.json", "podcast", "MPSPPLfixtureShow0001", false},
        {"live-episode.json", "episode", "MPEDfixtureEp01", false},
        {"live-credits.json", "credits", "MPTCfixtureVid1", false},
        {"live-playlist-suggestions.json", "playlistSuggestions", "VLPLfixtureSynthetic", false},
        {"live-radio.json", "radio", "fixtureRad1", false},
        {"live-explore.json", "page", "FEmusic_explore", false},
        {"live-charts.json", "page", "FEmusic_charts", false},
        {"live-moods.json", "page", "FEmusic_moods_and_genres", false},
        {"live-moods-grid.json", "page", "FEmusic_moods_and_genres", false},
        {"live-mood-row.json", "page", "FEmusic_moods_and_genres_category", false},
        {"live-library-playlists.json", "library", "playlists", false},
        {"live-history.json", "history", "", false},
    };
    for (const FixtureCase &c : cases) {
        const QString kind = QString::fromLatin1(c.kind);
        const innertube::Page parsed = c.searchAll
            ? innertube::parseSearchPage(fixture(c.file))
            : innertube::parsePage(kind, QString::fromLatin1(c.id), fixture(c.file));
        if (!parsed.recognized)
            continue;
        QJsonObject expected{{"kind", kind}, {"title", parsed.title}, {"sections", parsed.sections}};
        if (!parsed.continuation.isEmpty())
            expected.insert(QStringLiteral("continuation"), parsed.continuation);
        if (!parsed.info.isEmpty())
            expected.insert(QStringLiteral("info"), parsed.info);
        const BrowsePage typed = browsePageFromParsed(kind, parsed.title, parsed.sections,
                                                      parsed.continuation, parsed.info);
        const QJsonObject actual = browsePageToJsonObject(typed);
        const std::string label = std::string(c.file) + " typed page JSON parity";
        checkMsg(canonicalObjectJson(expected) == canonicalObjectJson(actual), label.c_str());
        const BrowsePage roundTrip = browsePageFromJsonObject(actual);
        checkMsg(canonicalObjectJson(actual) == canonicalObjectJson(browsePageToJsonObject(roundTrip)),
              std::string(c.file) + " typed page JSON roundtrip");
        const QJsonValue fromJs =
            QJsonValue::fromVariant(browsePageToJsValue(&engine, typed).toVariant());
        checkMsg(canonicalObjectJson(actual) == canonicalObjectJson(fromJs.toObject()),
              std::string(c.file) + " bridge QJSValue parity");
    }

    // Fixture-provider browse replies through both adapters.
    FixtureProvider provider;
    auto makeRequest = [](const QString &kind, const QString &id, const QString &query,
                          const QString &searchType) {
        BrowseRequest request;
        request.kind = kind;
        request.id = id;
        request.query = query;
        request.searchType = searchType;
        return request;
    };
    const QList<BrowseRequest> requests = {
        makeRequest(QStringLiteral("home"), {}, {}, QStringLiteral("songs")),
        makeRequest(QStringLiteral("search"), {}, QStringLiteral("fixture"), QStringLiteral("songs")),
        makeRequest(QStringLiteral("search"), {}, QStringLiteral("fixture"), QStringLiteral("all")),
        makeRequest(QStringLiteral("artist"), QStringLiteral("fixture-artist-vb"), {}, QStringLiteral("songs")),
        makeRequest(QStringLiteral("album"), QStringLiteral("fixture-album-signals"), {}, QStringLiteral("songs")),
        makeRequest(QStringLiteral("playlist"), QStringLiteral("fixture-playlist-signals"), {}, QStringLiteral("songs")),
    };
    for (const BrowseRequest &request : requests) {
        BrowseReply reply;
        bool done = false;
        provider.browse(request, [&](BrowseReply value) {
            reply = std::move(value);
            done = true;
        });
        checkMsg(done && reply.ok, "fixture browse parity reply");
        if (!reply.ok)
            continue;
        const QJsonObject json = browsePageToJsonObject(reply.page);
        const QJsonValue fromJs =
            QJsonValue::fromVariant(browsePageToJsValue(&engine, reply.page).toVariant());
        checkMsg(canonicalObjectJson(json) == canonicalObjectJson(fromJs.toObject()),
              "fixture browse adapter parity");
        const BrowsePage parsedPage = browsePageFromJsonObject(json);
        checkMsg(canonicalObjectJson(json) == canonicalObjectJson(browsePageToJsonObject(parsedPage)),
              "fixture browse JSON roundtrip");

        QJsonObject requestJson{{"cmd", QStringLiteral("browse")},
                                {"kind", request.kind},
                                {"browseId", request.id},
                                {"query", request.query},
                                {"searchType", request.searchType}};
        const BrowseCommandRequest fromJson = browseCommandRequestFromJson(requestJson);
        QVariantMap requestVariant;
        for (auto it = requestJson.constBegin(); it != requestJson.constEnd(); ++it)
            requestVariant.insert(it.key(), it.value().toVariant());
        const BrowseCommandRequest fromVariant = browseCommandRequestFromVariant(requestVariant);
        checkMsg(fromJson.kind == fromVariant.kind && fromJson.browseId == fromVariant.browseId
                  && fromJson.query == fromVariant.query
                  && fromJson.searchType == fromVariant.searchType,
              "fixture browse request JSON/variant parity");
    }

    // Reply envelope/error adapters.
    BrowseCommandReply failure = BrowseCommandReply::failure(QStringLiteral("invalid-argument"),
                                                             QStringLiteral("bad request"));
    const QJsonObject failureJson = browseCommandReplyToJsonObject(failure);
    const QJsonValue failureJs =
        QJsonValue::fromVariant(browseCommandReplyEnvelopeToJsValue(&engine, 7, failure).toVariant());
    QJsonObject failureJsObject = failureJs.toObject();
    checkMsg(failureJsObject.value(QStringLiteral("id")).toInt() == 7
              && failureJsObject.value(QStringLiteral("ok")) == QJsonValue(false)
              && failureJsObject.value(QStringLiteral("error")).toObject().value(QStringLiteral("code")).toString()
                     == QLatin1String("invalid-argument")
              && failureJson.value(QStringLiteral("ok")) == QJsonValue(false),
          "browse error reply parity");
}

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    // Provider tests must never reach YouTube: pin every InnerTube
    // endpoint to a closed loopback port before any provider exists.
    qputenv("VB_YT_MUSIC_INNERTUBE_BASE", "http://127.0.0.1:9/youtubei/v1/");
    qunsetenv("VB_YT_MUSIC_PLAYER_BASE");
    // AccountManager tests must never reach a real session bus or
    // keyring: pin the bus address to a path that does not exist
    // before anything can create the session connection.
    qputenv("DBUS_SESSION_BUS_ADDRESS", "unix:path=/tmp/vb-yt-unit-no-session-bus");
    testAccount();
    testQueue();
    testRing();
    testReadAhead();
    testConcurrentFlush();
    testClock();
    testStateNames();
    testVolumeScale();
    testPlaybackTransitions();
    testCrossfadeMixer();
    testCrossfadePlayback();
    testPauseFade();
    testManualSwitchFade();
    testRestoreDuration();
    testInnerTubeParsing();
    testTransportClassification();
    testProviderCapabilities();
    testPlayerParsing();
    testParserRobustness();
    testAlbumDiscs();
    testBrowseCoverage();
    testRemux();
    testLateCallbackRule();
    testSidecarNaming();
    testAccountWrites();
    testGapDetector();
    testActionsAndArtwork();
    testMusicUris();
    testMenusPodcastsSuggestions();
    testWatchNext();
    testArtistCredits();
    testSessionRotation();
    testShellSettings();
    testBrowseTypedParity();
    testTypedSearchParsing();
    testContentConfirmationAndDownloadPaths();
    testRetryCurrentFlag();
    testTypedResolution();
    testDecoderSamples();
    std::printf("%d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
