// Document-engine benchmark. Usage: te-bench [MiB]
// Builds a deterministic document of roughly the requested size (default
// the historical ~0.7 MiB fixture) and measures localized edits at the
// start/middle/end, line lookups, search and stats. Latency operations
// report p50/p95/p99/max in microseconds from per-op samples.
#include "document.h"
#include "vim.h"

#include <QCoreApplication>
#include <QElapsedTimer>
#include <QRandomGenerator>
#include <QtGlobal>

#include <algorithm>
#include <cstdio>
#include <cstdlib>

static void percentiles(const char *label, QVector<double> samplesUs)
{
    if (samplesUs.isEmpty()) {
        std::printf("%-28s no samples\n", label);
        return;
    }
    std::sort(samplesUs.begin(), samplesUs.end());
    const auto at = [&samplesUs](double q) {
        const int i = std::min(int(samplesUs.size()) - 1, int(q * samplesUs.size()));
        return samplesUs.at(i);
    };
    std::printf("%-28s p50=%8.2f us p95=%8.2f us p99=%8.2f us max=%8.2f us (n=%d)\n",
                label, at(0.50), at(0.95), at(0.99), samplesUs.last(), int(samplesUs.size()));
}

template <typename Fn>
static QVector<double> sampleOps(int n, Fn fn)
{
    QVector<double> samples;
    samples.reserve(n);
    QElapsedTimer t;
    for (int i = 0; i < n; ++i) {
        t.start();
        fn(i);
        samples.append(t.nsecsElapsed() / 1000.0);
    }
    return samples;
}

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    const int targetMiB = argc > 1 ? std::atoi(argv[1]) : 0;
    const qsizetype target = targetMiB > 0 ? qsizetype(targetMiB) * 1024 * 1024 : 724894;

    QString chunk;
    chunk.reserve(size_t(target) + 64);
    const QByteArray corpus = qgetenv("TE_BENCH_CORPUS");
    if (corpus == "longline") {
        chunk = QString(qsizetype(target), QChar('x'));
        chunk += QLatin1Char('\n');
    } else if (corpus == "shortlines") {
        while (chunk.size() < target)
            chunk += QStringLiteral("a\n");
    } else if (corpus == "unicode") {
        for (int i = 1; chunk.size() < target; ++i)
            chunk += QStringLiteral("café 😀 e\u0301 word %1 \n").arg(i);
    } else if (corpus == "repetitive") {
        while (chunk.size() < target)
            chunk += QStringLiteral("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n");
    } else {
        for (int i = 1; chunk.size() < target; ++i)
            chunk += QStringLiteral("Row %1 with words and a repeatable suffix.\n").arg(i);
    }
    std::printf("doc chars=%d (target %lld) lines=%d qt=%s\n",
                int(chunk.size()), static_cast<long long>(target), chunk.count(QLatin1Char('\n')) + 1,
                qPrintable(QString::fromLatin1(qVersion())));

    {
        Document d;
        QElapsedTimer t;
        t.start();
        d.beginBulk();
        for (qsizetype at = 0; at < chunk.size(); at += 131072)
            d.appendChunk(chunk.sliced(at, std::min<qsizetype>(131072, chunk.size() - at)));
        d.endBulk();
        std::printf("seed appendChunk      %8.2f ms\n", t.nsecsElapsed() / 1e6);
    }
    {
        Document d;
        d.appendChunk(chunk);
        percentiles("insert char@start", sampleOps(2000, [&d](int) { d.splice(0, 0, QStringLiteral("x")); }));
    }
    {
        Document d;
        d.appendChunk(chunk);
        const int mid = d.length() / 2;
        percentiles("insert char@middle",
                    sampleOps(2000, [&d, mid](int) { d.splice(mid, mid, QStringLiteral("x")); }));
    }
    {
        Document d;
        d.appendChunk(chunk);
        percentiles("insert char@end", sampleOps(2000, [&d](int) {
                        const int e = d.length();
                        d.splice(e, e, QStringLiteral("x"));
                    }));
    }
    {
        Document d;
        d.appendChunk(chunk);
        percentiles("insert line@start", sampleOps(500, [&d](int) {
                        d.splice(0, 0, QStringLiteral("new line here\n"));
                    }));
    }
    {
        Document d;
        d.appendChunk(chunk);
        QRandomGenerator rng(7);
        percentiles("delete+undo splice@start", sampleOps(500, [&d, &rng](int) {
                        const int at = rng.bounded(d.length() - 200);
                        d.splice(at, at + 100, QString());
                        d.splice(at, at, [&] {
                            // reinsert a same-size run so the document is stable
                            return QString(100, QChar('y'));
                        }());
                    }));
    }
    {
        Document d;
        d.appendChunk(chunk);
        QRandomGenerator rng(11);
        percentiles("lineForOffset random", sampleOps(20000, [&d, &rng](int) {
                        volatile int sink = d.lineForOffset(rng.bounded(d.length() + 1));
                        Q_UNUSED(sink)
                    }));
        percentiles("offsetForLine random", sampleOps(20000, [&d, &rng](int) {
                        volatile int sink = d.offsetForLine(rng.bounded(d.lineCount()) + 1);
                        Q_UNUSED(sink)
                    }));
    }
    {
        Document d;
        d.appendChunk(chunk);
        QElapsedTimer t;
        t.start();
        long total = 0;
        for (int i = 0; i < 20; ++i)
            total += d.stats().words;
        std::printf("stats x20             %8.2f ms (words=%ld)\n", t.nsecsElapsed() / 1e6, total / 20);
    }
    {
        Document d;
        d.appendChunk(chunk);
        QElapsedTimer t;
        t.start();
        long total = 0;
        for (int i = 0; i < 20; ++i)
            total += d.findAll(QStringLiteral("repeatable"), false, 600).size();
        std::printf("findAll frequent ci   %8.2f ms (matches/run capped)\n", t.nsecsElapsed() / 1e6);
        t.start();
        for (int i = 0; i < 20; ++i)
            total += d.findAll(QStringLiteral("absent-needle-xyz"), false, 600).size();
        std::printf("findAll absent ci     %8.2f ms (total=%ld)\n", t.nsecsElapsed() / 1e6, total);
        t.start();
        for (int i = 0; i < 20; ++i)
            total += d.findAll(QStringLiteral("Row 999999"), true, 600).size();
        std::printf("findAll rare cs       %8.2f ms\n", t.nsecsElapsed() / 1e6);
    }
    {
        Document d;
        d.appendChunk(chunk);
        QString big(1000000, QChar('y'));
        QElapsedTimer t;
        t.start();
        for (int i = 0; i < 5; ++i) {
            const int m = d.length() / 2;
            d.splice(m, m, big);
        }
        std::printf("paste 1M@middle x5    %8.2f ms\n", t.nsecsElapsed() / 1e6);
    }
    {
        // Vim character operations (grapheme-windowed on long lines).
        Document d;
        d.appendChunk(chunk);
        VimState state = VimEngine::initialState(d.length() / 2);
        VimEngine engine(d, state);
        percentiles("vim l", sampleOps(2000, [&engine, &state, &d](int i) {
                        if (state.cursor >= d.length() - 2)
                            state.cursor = d.length() / 2;
                        engine.press(QStringLiteral("l"));
                        Q_UNUSED(i)
                    }));
        percentiles("vim x + undo-like", sampleOps(500, [&engine, &state, &d](int) {
                        state.cursor = d.length() / 2;
                        engine.press(QStringLiteral("x"));
                        d.splice(state.cursor, state.cursor, QStringLiteral("z"));
                    }));
        percentiles("vim w", sampleOps(2000, [&engine, &state, &d](int) {
                        if (state.cursor >= d.length() - 2)
                            state.cursor = d.length() / 2;
                        engine.press(QStringLiteral("w"));
                    }));
    }
    {
        Document d;
        d.appendChunk(chunk);
        // Fragmentation: tens of thousands of scattered one-char edits,
        // then the same latency probes.
        QRandomGenerator rng(23);
        QElapsedTimer t;
        t.start();
        for (int i = 0; i < 30000; ++i) {
            const int at = rng.bounded(d.length());
            d.splice(at, at, QStringLiteral("z"));
        }
        std::printf("30000 scattered edits %8.2f ms\n", t.nsecsElapsed() / 1e6);
        const int mid = d.length() / 2;
        percentiles("insert@middle fragmented",
                    sampleOps(1000, [&d, mid](int) { d.splice(mid, mid, QStringLiteral("x")); }));
        percentiles("lineForOffset fragmented",
                    sampleOps(10000, [&d, &rng](int) {
                        volatile int sink = d.lineForOffset(rng.bounded(d.length() + 1));
                        Q_UNUSED(sink)
                    }));
    }
    return 0;
}
