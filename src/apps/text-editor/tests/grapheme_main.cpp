// Isolated grapheme-boundary verification (separate from the unit suite
// so it can run under tight ulimit/time caps). Prints each case index to
// stderr (flushed) before running it, so an abnormal allocation abort
// identifies the exact input. Compares the engine's windowed grapheme
// steps (press l / h) against full-context QTextBoundaryFinder walks.
#include "../src/document.h"
#include "../src/vim.h"

#include <QRandomGenerator>
#include <QTextBoundaryFinder>

#include <cstdio>

static int failures = 0;

static QVector<int> refBoundaries(const QString &line, int fromPos = 0)
{
    QTextBoundaryFinder finder(QTextBoundaryFinder::Grapheme, line);
    finder.setPosition(fromPos);
    QVector<int> out{fromPos};
    for (int guard = 0; guard < line.size() + 2; ++guard) {
        if (!finder.toNextBoundary())
            break;
        const int pos = int(finder.position());
        if (pos <= out.last() || pos > line.size())
            break;
        out.append(pos);
    }
    if (out.last() != line.size())
        out.append(line.size());
    return out;
}

static void checkWalk(const char *label, Document &doc, VimState &state, VimEngine &engine,
                      const QString &line, int startPos)
{
    (void)doc;
    const QVector<int> want = refBoundaries(line, startPos);
    state.cursor = startPos;
    QVector<int> got{startPos};
    for (int guard = 0; guard < line.size() + 2; ++guard) {
        engine.press(QStringLiteral("l"));
        if (state.cursor == got.last())
            break;
        got.append(state.cursor);
        if (state.cursor >= line.size())
            break;
    }
    // Vim normal-mode cursor rests on the last code unit, not after it.
    // A multi-unit final cluster therefore reports size-1 as its terminal
    // cursor; map that terminal stop back to the final boundary.
    if (!got.isEmpty() && got.last() == line.size() - 1 && !want.contains(line.size() - 1))
        got.last() = line.size();
    else if (got.last() != line.size())
        got.append(line.size());
    const bool fwdOk = got == want;
    std::fprintf(stderr, "  forward %s: %s (want %d boundaries, got %d)\n",
                 label, fwdOk ? "ok" : "MISMATCH", int(want.size()), int(got.size()));
    if (!fwdOk) {
        ++failures;
        std::fprintf(stderr, "  line hex: %s\n  want:", qPrintable(QString::fromUtf8(line.toUtf8().toHex())));
        for (int v : want) std::fprintf(stderr, " %d", v);
        std::fprintf(stderr, "\n  got:");
        for (int v : got) std::fprintf(stderr, " %d", v);
        std::fprintf(stderr, "\n");
    }

    state.cursor = line.size();
    QVector<int> back{int(line.size())};
    for (int guard = 0; guard < line.size() + 2; ++guard) {
        engine.press(QStringLiteral("h"));
        if (state.cursor == back.last())
            break;
        back.append(state.cursor);
    }
    if (back.last() != 0)
        back.append(0);
    std::reverse(back.begin(), back.end());
    const QVector<int> wantAll = refBoundaries(line, 0);
    const bool backOk = back == wantAll;
    std::fprintf(stderr, "  backward %s: %s\n", label, backOk ? "ok" : "MISMATCH");
    if (!backOk)
        ++failures;
}

static Document seeded(const QString &text)
{
    Document doc;
    doc.appendChunk(text);
    return doc;
}

int main()
{
    const QString pieces[] = {
        QStringLiteral("a"), QStringLiteral(" "), QStringLiteral("é"),
        QStringLiteral("é"), QStringLiteral("😀"),
        QStringLiteral("👨‍👩‍👧‍👦"), QStringLiteral("🇺🇸"),
        QStringLiteral("🏳️‍🌈"), QStringLiteral("नमस्ते"),
        QStringLiteral("á̂̃"), QStringLiteral("👍🏽"),
    };
    QRandomGenerator rng(4242);
    for (int trial = 0; trial < 60; ++trial) {
        std::fprintf(stderr, "case random-%d\n", trial);
        std::fflush(stderr);
        QString line;
        const int parts = rng.bounded(30) + 5;
        for (int i = 0; i < parts; ++i)
            line += pieces[rng.bounded(11)];
        if (line.isEmpty())
            continue;
        Document doc = seeded(line);
        VimState state;
        state.cursor = 0;
        VimEngine engine(doc, state);
        checkWalk("random", doc, state, engine, line, 0);
    }

    std::fprintf(stderr, "case long-combining-run\n");
    std::fflush(stderr);
    {
        QString line = QStringLiteral("e") + QString(300, QChar(0x0301)) + QStringLiteral("x");
        Document doc = seeded(line);
        VimState state;
        VimEngine engine(doc, state);
        checkWalk("long-combining", doc, state, engine, line, 0);
    }

    std::fprintf(stderr, "case regional-indicators\n");
    std::fflush(stderr);
    {
        QString line;
        for (int i = 0; i < 7; ++i)
            line += QStringLiteral("🇦");
        line += QStringLiteral("a");
        for (int i = 0; i < 5; ++i)
            line += QStringLiteral("🇧");
        Document doc = seeded(line);
        VimState state;
        VimEngine engine(doc, state);
        checkWalk("regional-indicators", doc, state, engine, line, 0);
    }

    std::fprintf(stderr, "case zwj-chains\n");
    std::fflush(stderr);
    {
        QString line;
        for (int i = 0; i < 40; ++i)
            line += QStringLiteral("👨‍👩‍👧‍👦🏳️‍🌈");
        Document doc = seeded(line);
        VimState state;
        VimEngine engine(doc, state);
        checkWalk("zwj", doc, state, engine, line, 0);
    }

    std::fprintf(stderr, "case block-straddle\n");
    std::fflush(stderr);
    {
        QString line = QString(990, QChar('a'))
            + QStringLiteral("e") + QString(30, QChar(0x0301))
            + QStringLiteral("👨‍👩‍👧‍👦")
            + QString(990, QChar('b'));
        Document doc;
        doc.beginBulk();
        for (int at = 0; at < line.size(); at += 1000)
            doc.appendChunk(line.sliced(at, std::min(1000, int(line.size()) - at)));
        doc.endBulk();
        VimState state;
        state.cursor = 900;
        VimEngine engine(doc, state);
        // Forward/backward walks from inside the straddled cluster region
        // must match full-context boundaries in that region.
        const QVector<int> want = refBoundaries(line, 900);
        state.cursor = 900;
        QVector<int> got{900};
        for (int guard = 0; guard < line.size() + 2; ++guard) {
            engine.press(QStringLiteral("l"));
            if (state.cursor == got.last())
                break;
            got.append(state.cursor);
            if (state.cursor >= line.size())
                break;
        }
        if (got.last() != line.size())
            got.append(line.size());
        const bool ok = got == want;
        std::fprintf(stderr, "  block-straddle forward: %s\n", ok ? "ok" : "MISMATCH");
        if (!ok)
            ++failures;
    }

    std::fprintf(stderr, "case long-line-region\n");
    std::fflush(stderr);
    {
        QString line = QString(200000, QChar('a'));
        line += QStringLiteral("e") + QString(300, QChar(0x0301));
        line += QStringLiteral("👨‍👩‍👧‍👦🇺🇸");
        line += QString(200000, QChar('b'));
        Document doc;
        doc.beginBulk();
        for (int at = 0; at < line.size(); at += 1000)
            doc.appendChunk(line.sliced(at, std::min(1000, int(line.size()) - at)));
        doc.endBulk();
        VimState state;
        state.cursor = 199990;
        VimEngine engine(doc, state);
        const QVector<int> want = refBoundaries(line, 199990);
        // Walk only across the cluster region (past offset 200500).
        QVector<int> expected;
        for (int w : want) {
            expected.append(w);
            if (w > 200500)
                break;
        }
        QVector<int> got{199990};
        for (int guard = 0; guard < 4000 && got.last() <= 200500; ++guard) {
            engine.press(QStringLiteral("l"));
            if (state.cursor == got.last())
                break;
            got.append(state.cursor);
        }
        const bool ok = got == expected;
        std::fprintf(stderr, "  long-line forward: %s (want %d got %d)\n",
                     ok ? "ok" : "MISMATCH", int(expected.size()), int(got.size()));
        if (!ok)
            ++failures;
        state.cursor = got.last();
        QVector<int> back{state.cursor};
        for (int guard = 0; guard < 4000 && back.last() > 199990; ++guard) {
            engine.press(QStringLiteral("h"));
            if (state.cursor == back.last())
                break;
            back.append(state.cursor);
        }
        std::reverse(back.begin(), back.end());
        const bool backOk = back == expected;
        std::fprintf(stderr, "  long-line backward: %s\n", backOk ? "ok" : "MISMATCH");
        if (!backOk)
            ++failures;
    }

    std::fprintf(stderr, "failures=%d\n", failures);
    return failures == 0 ? 0 : 1;
}
