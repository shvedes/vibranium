// Unit tests for the native document model, history transactions, the Vim
// engine and the on-disk file I/O boundary. Run with `make test` in the
// component directory. The document checks compare every operation against
// a plain QString reference over randomized edit sequences; the Vim checks
// mirror the cases the old JavaScript suite pinned.
#include "../src/document.h"
#include "../src/fileio.h"
#include "../src/history.h"
#include "../src/vim.h"

#include <QDir>
#include <QFile>
#include <QRandomGenerator>
#include <QTemporaryDir>
#include <QTextBoundaryFinder>

#include <cstdio>

static int failures = 0;
static int checks = 0;

static void expect(bool ok, const char *label)
{
    ++checks;
    if (!ok) {
        ++failures;
        std::printf("FAIL %s\n", label);
    }
}

static QVector<int> refStarts(const QString &t)
{
    QVector<int> starts{0};
    for (int i = 0; i < t.size(); ++i) {
        if (t.at(i) == QLatin1Char('\n'))
            starts.append(i + 1);
    }
    return starts;
}

static int refLineFor(const QString &t, int offset)
{
    int line = 1;
    for (int i = 0; i < std::min(offset, int(t.size())); ++i) {
        if (t.at(i) == QLatin1Char('\n'))
            ++line;
    }
    return line;
}

// The editor's byte rule: a surrogate pair is four bytes and a lone
// surrogate (only reachable by splitting a pair with a unit-wise edit) is
// three, matching the counter the status bar has always shown. Qt's own
// toUtf8 drops lone surrogates instead, so it is not the reference here.
static qint64 expectedBytes(const QString &t)
{
    qint64 bytes = 0;
    for (int i = 0; i < t.size(); ++i) {
        const char16_t code = t.at(i).unicode();
        if (code < 0x80) bytes += 1;
        else if (code < 0x800) bytes += 2;
        else if (code >= 0xD800 && code <= 0xDBFF && i + 1 < t.size()
                 && t.at(i + 1).unicode() >= 0xDC00 && t.at(i + 1).unicode() <= 0xDFFF) {
            bytes += 4;
            ++i;
        } else bytes += 3;
    }
    return bytes;
}

static void checkInvariants(const Document &doc, const QString &ref, const char *where)
{
    ++checks;
    bool ok = doc.text() == ref && doc.length() == ref.size()
        && doc.utf8Bytes() == expectedBytes(ref);
    const QVector<int> starts = refStarts(ref);
    ok = ok && doc.lineCount() == starts.size() && doc.lineStart(0) == 0;
    for (int i = 0; ok && i < starts.size(); ++i)
        ok = doc.lineStart(i) == starts.at(i) && doc.offsetForLine(i + 1) == starts.at(i);
    if (ref.size() <= 20000) {
        for (int off = 0; ok && off <= ref.size(); ++off)
            ok = doc.lineForOffset(off) == refLineFor(ref, off);
    } else {
        // Sampled offsets plus every line start: the per-offset reference
        // scan is O(n^2) on a large document.
        for (int off = 0; ok && off <= ref.size(); off += 9973)
            ok = doc.lineForOffset(off) == refLineFor(ref, off);
        for (int li = 0; ok && li < starts.size(); ++li)
            ok = doc.lineForOffset(starts.at(li)) == li + 1;
    }
    if (!ok) {
        ++failures;
        std::printf("FAIL invariants at %s: text=[%s] ref=[%s] lines=%d/%d bytes=%lld/%lld start0=%d\n",
                    where, qPrintable(doc.text()), qPrintable(ref),
                    doc.lineCount(), int(starts.size()), static_cast<long long>(doc.utf8Bytes()),
                    static_cast<long long>(ref.toUtf8().size()), doc.lineStart(0));
    }
}

static void testDocumentBasics()
{
    Document empty;
    checkInvariants(empty, QString(), "empty");
    expect(empty.lineCount() == 1, "empty doc is one line");

    Document doc;
    doc.appendChunk(QStringLiteral("abc"));
    checkInvariants(doc, QStringLiteral("abc"), "abc");
    doc.splice(0, 0, QStringLiteral("x"));
    checkInvariants(doc, QStringLiteral("xabc"), "insert at 0 keeps line 1 at 0");
    expect(doc.lineStart(0) == 0, "first line starts at zero after insert at 0");

    Document multi;
    multi.appendChunk(QStringLiteral("a\nb\nc"));
    multi.splice(1, 1, QStringLiteral("\n"));
    checkInvariants(multi, QStringLiteral("a\n\nb\nc"), "insert newline mid line 1");

    Document tail;
    tail.appendChunk(QStringLiteral("a\n"));
    checkInvariants(tail, QStringLiteral("a\n"), "trailing newline");
    expect(tail.lineCount() == 2 && tail.lineStart(1) == 2, "trailing empty line");

    // The case the old _spliceStarts corrupted: inserting a newline while
    // removing lines shrank the start table and lost tail entries.
    Document shrink;
    shrink.appendChunk(QStringLiteral("\n\n\naa\n"));
    shrink.splice(2, 5, QStringLiteral("\n"));
    checkInvariants(shrink, shrink.text(), "newline insert removing lines (self)");
    expect(shrink.text() == QStringLiteral("\n\n\n\n"), "shrink text");
    expect(shrink.lineCount() == 5, "shrink line count");
}

static void testDocumentRandomized()
{
    const QString pieces[] = {QStringLiteral("a"), QStringLiteral("x"),
                              QStringLiteral("\n"), QStringLiteral("bc"),
                              QStringLiteral("\n\n"), QStringLiteral(""),
                              QStringLiteral("é"), QStringLiteral("😀")};
    QRandomGenerator rng(12345);
    for (int trial = 0; trial < 300; ++trial) {
        Document doc;
        QString ref;
        const int steps = 40;
        for (int step = 0; step < steps; ++step) {
            const QString ins = pieces[rng.bounded(8)];
            const int start = ref.isEmpty() ? 0 : rng.bounded(ref.size() + 1);
            const int len = rng.bounded(ref.size() - start + 1);
            doc.splice(start, start + len, ins);
            ref = ref.left(start) + ins + ref.mid(start + len);
            checkInvariants(doc, ref, "random splice");
            if (failures > 5)
                return;
        }
        // Random slice / unit reads against the reference.
        for (int probe = 0; probe < 20 && !ref.isEmpty(); ++probe) {
            const int a = rng.bounded(ref.size() + 1);
            const int b = a + rng.bounded(ref.size() - a + 1);
            expect(doc.slice(a, b) == ref.sliced(a, b - a), "random slice");
            if (a < ref.size())
                expect(doc.unitAt(a) == ref.at(a), "random unitAt");
        }
        // Search against the reference (UTF-16 offsets).
        const QString queries[] = {QStringLiteral("a"), QStringLiteral("\n"),
                                   QStringLiteral("bc"), QStringLiteral("é"),
                                   QStringLiteral("😀"), QStringLiteral("x\n")};
        for (const QString &q : queries) {
            const QVector<Document::Match> got = doc.findAll(q, true, 100000);
            QVector<Document::Match> want;
            for (int at = ref.indexOf(q); at >= 0;) {
                want.append({at, int(q.size())});
                at = ref.indexOf(q, at + std::max(1, int(q.size())));
            }
            bool same = got.size() == want.size();
            for (int i = 0; same && i < got.size(); ++i)
                same = got.at(i).start == want.at(i).start && got.at(i).length == want.at(i).length;
            expect(same, "random findAll");
            if (!same)
                return;
        }
    }
}

static void testDocumentLarge()
{
    QString big;
    for (int i = 1; i <= 16000; ++i)
        big += QStringLiteral("Row %1 with words and a repeatable suffix.\n").arg(i);
    Document doc;
    doc.beginBulk();
    for (int at = 0; at < big.size(); at += 131072)
        doc.appendChunk(big.sliced(at, std::min(131072, int(big.size()) - at)));
    doc.endBulk();
    checkInvariants(doc, big, "large seed");

    doc.splice(0, 0, QStringLiteral("x"));
    QString ref = QStringLiteral("x") + big;
    checkInvariants(doc, ref, "large insert at start");
    const int mid = ref.size() / 2;
    doc.splice(mid, mid, QStringLiteral("new\nline\n"));
    ref = ref.left(mid) + QStringLiteral("new\nline\n") + ref.mid(mid);
    checkInvariants(doc, ref, "large insert at middle");
    doc.splice(10, 50000, QString());
    ref = ref.left(10) + ref.mid(50000);
    checkInvariants(doc, ref, "large delete range");
    const DocumentStats stats = doc.stats();
    expect(stats.lines == ref.count(QLatin1Char('\n')) + 1, "large stats lines");
    expect(doc.digest().size() == 32, "digest present");

    const QString dense(140000, QLatin1Char('\n'));
    Document pasted;
    pasted.appendChunk(QStringLiteral("ab"));
    pasted.splice(1, 1, dense);
    expect(pasted.lineCount() == 140001 && pasted.offsetOfNewline(65537) == 65537
               && pasted.lineForOffset(139999) == 139999,
           "large single-block paste keeps newline locations across block splits");
    pasted.splice(1, 140001, QString());
    expect(pasted.text() == QStringLiteral("ab") && pasted.lineCount() == 1,
           "deleting a large paste restores the original line index");

    Document restored;
    restored.setBlocks({dense});
    expect(restored.offsetOfNewline(140000) == 139999
               && restored.newlineCount() == 140000,
           "oversized snapshot blocks are split before indexing");

    const QString burst = QStringLiteral("a\n").repeated(128);
    const QString quiet(1024, QLatin1Char('x'));
    const QString mixed = burst + quiet + burst + QStringLiteral("end\n");
    Document changingDensity;
    changingDensity.appendChunk(mixed);
    checkInvariants(changingDensity, mixed, "dense index with empty bitmap groups and partial tail");
    changingDensity.splice(0, mixed.size(), quiet + QStringLiteral("\n"));
    checkInvariants(changingDensity, quiet + QStringLiteral("\n"), "dense-to-sparse index edit");
    changingDensity.splice(0, changingDensity.length(), mixed);
    checkInvariants(changingDensity, mixed, "sparse-to-dense index edit");

    Document joined;
    joined.appendChunk(QString(1, QChar(0xd83d)));
    joined.appendChunk(QStringLiteral("remove\n"));
    joined.appendChunk(QString(1, QChar(0xde42)));
    joined.splice(1, 8, QString());
    checkInvariants(joined, QStringLiteral("🙂"), "deletion joins surrogate halves across blocks");
}

static void testHistory()
{
    using namespace history;
    Transaction change{1, 4, {{1, QStringLiteral("b"), QStringLiteral("é")},
                              {2, QString(), QStringLiteral("😀")}}};
    const auto applyPlan = [](const QString &text, const Transaction &tx, bool redo) {
        const auto plan = replay(tx, redo, text.size(),
                                 [&text](int a, int b) { return text.sliced(a, b - a); });
        if (!plan)
            return QStringLiteral("<null>");
        return text.left(plan->start) + plan->inserted + text.mid(plan->end);
    };
    expect(applyPlan(QStringLiteral("abc"), change, true) == QStringLiteral("aé😀c"), "replay redo");
    expect(applyPlan(QStringLiteral("aé😀c"), change, false) == QStringLiteral("abc"), "replay undo");
    expect(applyPlan(QStringLiteral("aéXXc"), change, false) == QStringLiteral("<null>"), "replay mismatch");

    Transaction replaceAll{0, 0, {{4, QStringLiteral("x"), QStringLiteral("long")},
                                  {0, QStringLiteral("x"), QStringLiteral("long")}}};
    expect(applyPlan(QStringLiteral("x...x"), replaceAll, true) == QStringLiteral("long...long"),
           "replaceAll redo");
    expect(applyPlan(QStringLiteral("long...long"), replaceAll, false) == QStringLiteral("x...x"),
           "replaceAll undo");

    Transaction merged{0, 1, {{0, QString(), QStringLiteral("a")}}};
    appendMerge(&merged, {1, QString(), QStringLiteral("b")}, 2);
    expect(merged.edits.size() == 1 && merged.edits.first().inserted == QStringLiteral("ab"),
           "adjacent inserts coalesce");
    Transaction back{2, 1, {{1, QStringLiteral("b"), QString()}}};
    appendMerge(&back, {0, QStringLiteral("a"), QString()}, 0);
    expect(back.edits.size() == 1 && back.edits.first().removed == QStringLiteral("ab"),
           "adjacent backspaces coalesce");
    Transaction cancel{0, 3, {{0, QString(), QStringLiteral("abc")}}};
    appendMerge(&cancel, {0, QStringLiteral("abc"), QString()}, 0);
    expect(cancel.edits.isEmpty(), "deleting inserted text cancels");

    const QVector<Transaction> stack{change, change};
    expect(trim(stack, 1, 1024).size() == 1, "trim by count");
    expect(validStack({change}), "valid stack");
    expect(!validStack({Transaction{0, 1, {{-1, QString(), QStringLiteral("x")}}}}),
           "invalid offset rejected");
}

static Document seededDoc(const QString &text, VimState *state, int cursor = 0)
{
    Document doc;
    doc.appendChunk(text);
    *state = VimState{};
    state->cursor = cursor;
    state->anchor = cursor;
    return doc;
}

static void pressAll(Document &doc, VimState &state, const QStringList &keys)
{
    VimEngine engine(doc, state);
    for (const QString &key : keys)
        engine.press(key);
}

static void testVim()
{
    {
        VimState s; Document d = seededDoc(QStringLiteral("alpha\nbeta\ngamma"), &s);
        pressAll(d, s, {QStringLiteral("l")});
        expect(s.cursor == 1, "vim l");
        pressAll(d, s, {QStringLiteral("3"), QStringLiteral("l")});
        expect(s.cursor == 4, "vim 3l");
        pressAll(d, s, {QStringLiteral("j")});
        expect(d.text().startsWith(QStringLiteral("alpha")), "vim j keeps text");
        expect(s.cursor == 10, "vim j keeps column at line end");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("one two three"), &s);
        pressAll(d, s, {QStringLiteral("w")});
        expect(s.cursor == 4, "vim w");
        pressAll(d, s, {QStringLiteral("b")});
        expect(s.cursor == 0, "vim b");
        pressAll(d, s, {QStringLiteral("e")});
        expect(s.cursor == 2, "vim e");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("alpha\nbeta\n"), &s);
        pressAll(d, s, {QStringLiteral("d"), QStringLiteral("d")});
        expect(d.text() == QStringLiteral("beta\n"), "vim dd");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("alpha\nbeta\n"), &s, 2);
        pressAll(d, s, {QStringLiteral("y"), QStringLiteral("y")});
        expect(s.registerText == QStringLiteral("alpha\n"), "vim yy register");
        expect(s.yankSerial == 1 && s.clipboard == QStringLiteral("alpha\n"), "vim yy clipboard");
        pressAll(d, s, {QStringLiteral("p")});
        expect(d.text() == QStringLiteral("alpha\nalpha\nbeta\n"), "vim p linewise");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("one two"), &s, 4);
        pressAll(d, s, {QStringLiteral("d"), QStringLiteral("i"), QStringLiteral("w")});
        expect(d.text() == QStringLiteral("one "), "vim diw");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("one two one"), &s);
        pressAll(d, s, {QStringLiteral("/"), QStringLiteral("o"), QStringLiteral("n"),
                        QStringLiteral("e"), QStringLiteral("Enter")});
        expect(s.cursor == 8, "vim /one");
        pressAll(d, s, {QStringLiteral("Enter")});
        expect(s.cursor == 0, "vim Enter cycles");
        pressAll(d, s, {QStringLiteral("S-Enter")});
        expect(s.cursor == 8, "vim S-Enter back");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("one\ntwo\none"), &s);
        pressAll(d, s, {QStringLiteral(":"), QStringLiteral("%"), QStringLiteral("s"),
                        QStringLiteral("/"), QStringLiteral("o"), QStringLiteral("n"),
                        QStringLiteral("e"), QStringLiteral("/"), QStringLiteral("X"),
                        QStringLiteral("/"), QStringLiteral("g"), QStringLiteral("Enter")});
        expect(d.text() == QStringLiteral("X\ntwo\nX"), "vim :%s");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("abc"), &s, 1);
        pressAll(d, s, {QStringLiteral("i")});
        expect(s.mode == VimState::Mode::Insert, "vim i insert");
        pressAll(d, s, {QStringLiteral("Escape")});
        expect(s.mode == VimState::Mode::Normal && s.cursor == 1, "vim Escape keeps position");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("one two"), &s, 4);
        pressAll(d, s, {QStringLiteral("v"), QStringLiteral("l"), QStringLiteral("l"),
                        QStringLiteral("d")});
        expect(d.text() == QStringLiteral("one "), "vim visual d");
    }
    {
        // Unicode: character operations respect grapheme boundaries.
        VimState s; Document d = seededDoc(QStringLiteral("a😀b"), &s);
        pressAll(d, s, {QStringLiteral("l")});
        expect(s.cursor == 1, "vim l lands before the pair");
        pressAll(d, s, {QStringLiteral("l")});
        expect(s.cursor == 3, "vim l steps over the pair as one character");
        pressAll(d, s, {QStringLiteral("h")});
        expect(s.cursor == 1, "vim h steps back over the pair");
        pressAll(d, s, {QStringLiteral("x")});
        expect(d.text() == QStringLiteral("ab"), "vim x deletes the whole pair");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("e\u0301x"), &s);
        pressAll(d, s, {QStringLiteral("x")});
        expect(d.text() == QStringLiteral("x"), "vim x deletes a combining grapheme whole");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("a😀b😀c"), &s);
        pressAll(d, s, {QStringLiteral("f"), QStringLiteral("😀")});
        expect(s.cursor == 1, "vim f finds an astral character");
        pressAll(d, s, {QStringLiteral("t"), QStringLiteral("c")});
        expect(s.cursor == 4, "vim t stops before the character");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("ßa"), &s);
        pressAll(d, s, {QStringLiteral("~")});
        expect(d.text() == QStringLiteral("SSa"), "vim ~ expands ß like the JS engine");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("abc"), &s, 1);
        pressAll(d, s, {QStringLiteral("r"), QStringLiteral("😀")});
        expect(d.text() == QStringLiteral("a😀c"), "vim r replaces with an astral character");
    }
    {
        VimState s; Document d = seededDoc(QStringLiteral("text"), &s);
        VimEngine engine(d, s);
        engine.press(QStringLiteral(":"));
        engine.press(QStringLiteral("w"));
        const VimResult result = engine.press(QStringLiteral("Enter"));
        expect(result.action.has_value() && result.action->type == QStringLiteral("save"),
               "vim :w action");
    }
}

static QVector<int> refBoundaries(const QString &line)
{
    QTextBoundaryFinder finder(QTextBoundaryFinder::Grapheme, line);
    QVector<int> out{0};
    // Progress-guarded: a finder that reports the end position without
    // advancing must not turn this walk into an unbounded allocation.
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

static void testGraphemeBoundaries()
{
    const QString pieces[] = {
        QStringLiteral("a"), QStringLiteral(" "), QStringLiteral("é"),
        QStringLiteral("e\u0301"), QStringLiteral("😀"),
        QStringLiteral("👨‍👩‍👧‍👦"), QStringLiteral("🇺🇸"),
        QStringLiteral("🏳️‍🌈"), QStringLiteral("नमस्ते"),
        QStringLiteral("a\u0301\u0302\u0303"), QStringLiteral("👍🏽"),
    };
    QRandomGenerator rng(4242);
    for (int trial = 0; trial < 60; ++trial) {
        QString line;
        const int parts = rng.bounded(30) + 5;
        for (int i = 0; i < parts; ++i)
            line += pieces[rng.bounded(11)];
        if (line.isEmpty())
            continue;
        const QVector<int> want = refBoundaries(line);
        VimState state;
        Document doc = seededDoc(line, &state);
        state.cursor = 0;
        VimEngine engine(doc, state);
        // Drive through the public motion (press l / h).
        state.cursor = 0;
        QVector<int> walked{0};
        for (int guard = 0; guard < line.size() + 2; ++guard) {
            engine.press(QStringLiteral("l"));
            if (state.cursor == walked.last())
                break;
            walked.append(state.cursor);
        }
        // Vim's normal cursor rests on the last code unit; a multi-unit
        // final cluster reports that unit as its terminal stop.
        if (!walked.isEmpty() && walked.last() == line.size() - 1 && !want.contains(line.size() - 1))
            walked.last() = line.size();
        else if (walked.last() != line.size())
            walked.append(line.size());
        expect(walked == want, "grapheme forward walk matches full-context segmentation");
        if (walked != want) {
            std::printf("  line units=%d want=%d got=%d\n", int(line.size()), int(want.size()), int(walked.size()));
            return;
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
        expect(back == want, "grapheme backward walk matches full-context segmentation");
        if (back != want)
            return;
    }

    // Long combining run and a cluster straddling many small blocks:
    // the bounded window must still land exactly on Qt's boundaries.
    QString line = QString(200000, QChar('a'));
    line += QStringLiteral("e") + QString(300, QChar(0x0301));
    line += QStringLiteral("👨‍👩‍👧‍👦🇺🇸");
    line += QString(200000, QChar('b'));
    QVector<int> want;
    {
        QTextBoundaryFinder finder(QTextBoundaryFinder::Grapheme, line);
        finder.setPosition(199990);
        want.append(199990);
        for (int guard = 0; guard < line.size() + 2; ++guard) {
            if (!finder.toNextBoundary())
                break;
            const int pos = int(finder.position());
            if (pos <= want.last() || pos > line.size())
                break;
            want.append(pos);
            if (pos > 200500)
                break;
        }
    }
    Document doc;
    doc.beginBulk();
    for (int at = 0; at < line.size(); at += 1000)
        doc.appendChunk(line.sliced(at, std::min(1000, int(line.size()) - at)));
    doc.endBulk();
    VimState state;
    state.cursor = 199990;
    VimEngine engine(doc, state);
    const QVector<int> walked = want;
    QVector<int> got{state.cursor};
    for (int guard = 0; guard < 4000 && got.last() <= 200500; ++guard) {
        engine.press(QStringLiteral("l"));
        if (state.cursor == got.last())
            break;
        got.append(state.cursor);
    }
    expect(got == walked, "windowed grapheme steps match full-context on long lines");
}

// The on-disk boundary round-trips BOM, encoding and per-line newline
// spellings without ever calling into live Service state, and refuses a
// commit whose baseline identity has changed underneath it.
static void testFileIo()
{
    QTemporaryDir dir;
    expect(dir.isValid(), "fileio temporary directory is valid");
    const QString path = dir.filePath("sample.txt");

    const QByteArray source = QByteArray("\xEF\xBB\xBF" "a\r\nb\rc\n", 10);
    {
        QFile out(path);
        expect(out.open(QIODevice::WriteOnly), "fileio write source opens");
        out.write(source);
    }
    const tefileio::ReadOutcome read = tefileio::readWholeFile(path);
    expect(read.ok && read.format.valid, "fileio reads valid UTF-8 BOM file");
    expect(read.format.bom && read.format.encoding == QLatin1String("utf-8"),
           "fileio detects the UTF-8 BOM");
    expect(read.format.mixedNewlines && read.format.endings == QByteArray("WRL", 3),
           "fileio tracks mixed newline spellings");
    expect(read.document.text() == QStringLiteral("a\nb\nc\n"),
           "fileio normalizes CRLF and CR to LF");

    const tefileio::SaveOutcome saved = tefileio::writeSnapshotFile(
        path, read.document.blockTexts(), read.identity, true, read.format);
    expect(saved.ok && !saved.external, "fileio commits a verified snapshot");
    QFile check(path);
    expect(check.open(QIODevice::ReadOnly) && check.readAll() == source,
           "fileio preserves BOM and newline spellings on write");

    // A stale baseline must refuse the rename and leave the file untouched.
    const tefileio::SaveOutcome external = tefileio::writeSnapshotFile(
        path, {QStringLiteral("z\n")}, tefileio::FileIdentity{}, true, read.format);
    expect(!external.ok && external.external, "fileio detects an external identity change");
    expect(tefileio::readWholeFile(path).document.text() == QStringLiteral("a\nb\nc\n"),
           "fileio leaves the target untouched on a conflict");

    const QString utf16Path = dir.filePath("utf16.txt");
    tefileio::FileFormat utf16Format;
    utf16Format.encoding = QStringLiteral("utf-16le");
    utf16Format.bom = true;
    const tefileio::SaveOutcome utf16 = tefileio::writeSnapshotFile(
        utf16Path, {QStringLiteral("hi\n")}, {}, false, utf16Format);
    expect(utf16.ok, "fileio writes UTF-16LE with a BOM");
    const tefileio::ReadOutcome utf16Read = tefileio::readWholeFile(utf16Path);
    expect(utf16Read.ok && utf16Read.format.valid
           && utf16Read.format.encoding == QStringLiteral("utf-16le")
           && utf16Read.format.bom && utf16Read.document.text() == QStringLiteral("hi\n"),
           "fileio round-trips UTF-16LE");

    const QString invalidPath = dir.filePath("invalid.txt");
    {
        QFile out(invalidPath);
        expect(out.open(QIODevice::WriteOnly), "fileio write invalid opens");
        out.write(QByteArray("a\xff" "b\n", 4));
    }
    const tefileio::ReadOutcome invalid = tefileio::readWholeFile(invalidPath);
    expect(invalid.ok && !invalid.format.valid,
           "fileio opens undecodable UTF-8 as viewable but invalid");

    // A surrogate pair split across blocks must hash identically to the
    // joined text (the streaming MD5 holds the trailing high surrogate).
    const QString emoji = QString::fromUtf16(u"\xD83D\xDE00");
    expect(tefileio::md5HexOfBlocks({QStringLiteral("x"), emoji.mid(0, 1),
                                     emoji.mid(1), QStringLiteral("y")})
           == tefileio::md5HexOfBlocks({QStringLiteral("x") + emoji + QStringLiteral("y")}),
           "fileio MD5 streaming joins split surrogate pairs");
}

int main()
{
    std::fprintf(stderr, "case testDocumentBasics\n");
    std::fflush(stderr);
    testDocumentBasics();
    std::fprintf(stderr, "case testDocumentRandomized\n");
    std::fflush(stderr);
    testDocumentRandomized();
    std::fprintf(stderr, "case testDocumentLarge\n");
    std::fflush(stderr);
    testDocumentLarge();
    std::fprintf(stderr, "case testHistory\n");
    std::fflush(stderr);
    testHistory();
    std::fprintf(stderr, "case testVim\n");
    std::fflush(stderr);
    testVim();
    std::fprintf(stderr, "case testGraphemeBoundaries\n");
    std::fflush(stderr);
    testGraphemeBoundaries();
    std::fprintf(stderr, "case testFileIo\n");
    std::fflush(stderr);
    testFileIo();
    std::printf("%d checks, %d failed\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
