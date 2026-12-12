#pragma once

#include <QString>
#include <QVector>

#include <atomic>
#include <cstdint>
#include <functional>

struct DocumentStats {
    qint64 lines = 1;
    qint64 words = 0;
    qint64 bytes = 0;
    int longestLine = 0;
    int columns = 0;
    int tabs = 0;
};

// One plain-text document, owned by the native service.
//
// Storage is a flat list of immutable-size text blocks (up to 32,768 UTF-16
// units) plus two Fenwick indexes over block lengths and newline counts.
// A keystroke edits one block in place: it copies at most one block and
// updates the indexes in O(log blocks). Structural changes (paste, block
// split/merge, multi-block deletion) rebuild the indexes in O(blocks),
// which is three orders of magnitude smaller than the text they index at
// editor scale. Line lookup and offset lookup are O(log blocks) through
// newline/length prefix sums; no line-offset array is shifted per edit.
//
// Offsets are UTF-16 code units, the unit QML's text widgets and QString
// both use. `lineStart(0)` is always 0.
class Document
{
public:
    void clear();

    // Seed path. Chunks append in order. Between beginBulk() and endBulk()
    // the Fenwick indexes are rebuilt once instead of per chunk.
    void beginBulk();
    void endBulk();
    void appendChunk(const QString &chunk);

    // Replace [start, end) with `inserted`, updating storage, indexes and
    // the UTF-8 byte count. Out-of-range bounds clamp like the old model.
    void splice(int start, int end, const QString &inserted);

    QString text() const;
    QString slice(int start, int end) const;
    QChar unitAt(int offset) const;
    bool isEmpty() const { return _length == 0; }
    int length() const { return int(_length); }
    qint64 utf8Bytes() const { return _bytes; }
    qint64 newlineCount() const { return _newlines; }

    int lineCount() const { return int(_newlines) + 1; }
    int lineStart(int index) const;
    int lineForOffset(int offset) const;
    int offsetForLine(int line) const;
    int newlinesBefore(int offset) const;
    // Offset of the (1-based) ordinal-th newline, or -1 when absent.
    int offsetOfNewline(int ordinal) const;

    // The block texts in document order. Copying the vector shares the
    // underlying QString data, so a snapshot for a worker thread or a save
    // costs O(blocks), not O(text).
    QVector<QString> blockTexts() const;
    // Replace the whole content with the given blocks (snapshot restore,
    // load path). The byte count is recomputed from the joined text.
    void setBlocks(const QVector<QString> &blocks);

    // Cooperative cancellation: when the flag flips, the scan stops at
    // the next block boundary and returns what it has (callers compare
    // their job token and discard partial results).
    DocumentStats stats(const std::atomic<bool> *cancelled = nullptr) const;
    QString digest() const;

    // Literal search over block storage. Matches are non-overlapping and in
    // document order, capped by `limit`. Case-insensitive search folds per
    // code unit inside the original text, so match offsets never shift.
    struct Match {
        int start = 0;
        int length = 0;
    };
    QVector<Match> findAll(const QString &query, bool matchCase, int limit,
                           const std::atomic<bool> *cancelled = nullptr) const;
    // Streaming variant for bulk consumers (replace-all): invokes the
    // callback per match in order until it returns false. Returns the
    // match count visited (INT_MAX-ish sentinel not used; check the
    // callback's own tally when cancellation matters).
    int findEach(const QString &query, bool matchCase,
                 const std::function<bool(int, int)> &onMatch,
                 const std::atomic<bool> *cancelled = nullptr) const;
    Match findNext(const QString &query, bool matchCase, int from) const;
    Match findPrevious(const QString &query, bool matchCase, int from) const;
    // First match at or after `from` without wrapping; start -1 when none.
    // findPrevious semantics: last match starting before `from`, unwrapped.
    Match findForward(const QString &query, bool matchCase, int from) const;
    Match findBackward(const QString &query, bool matchCase, int from) const;

private:
    struct Block {
        QString text{};
        int newlines = 0;
        // Offsets of '\n' inside `text`, ascending. Rebuilt only when this
        // block's text changes, so line lookup stays O(log blocks + log
        // newlines in block) instead of scanning the block prefix.
        QVector<int> newlineAt{};
    };

    static constexpr int MaxBlockUnits = 32768;
    static constexpr int TargetBlockUnits = 16384;
    static constexpr int MinBlockUnits = 8192;

    QVector<Block> _blocks{{QString(), 0}};
    qint64 _length = 0;
    qint64 _newlines = 0;
    qint64 _bytes = 0;

    // Fenwick trees over block lengths / newline counts, 1-based indexing.
    // Rebuilt lazily after structural changes; `_fenwickValid` gates them.
    mutable QVector<qint64> _bitLen;
    mutable QVector<qint64> _bitLines;
    mutable bool _fenwickValid = false;
    bool _bulk = false;

    void ensureFenwick() const;
    void rebuildFenwick() const;
    void fenwickAdd(int index, qint64 lenDelta, qint64 newlineDelta) const;
    qint64 fenwickPrefix(const QVector<qint64> &bit, int count) const; // first `count` blocks
    int fenwickFindLength(qint64 offset) const; // block index containing offset (clamped)
    int fenwickFindNewlines(qint64 ordinal) const; // block holding ordinal-th newline (1-based)

    struct Located {
        int block = 0;
        int inner = 0;
    };
    Located locate(int offset) const;

    void splitBlock(int index);
    void coalesceAround(int index);
    static int countNewlines(const QString &text);
    static void buildNewlineIndex(Block &block);
    static QVector<Block> chunkBlocks(const QString &text);
    enum class ScanMode { AllFrom, AllBefore, LastBefore, LastOverall };
    QVector<Match> scanMatches(const QString &query, bool matchCase, int limit,
                               int fromOffset, ScanMode mode,
                               const std::atomic<bool> *cancelled = nullptr) const;
    // Core block scanner behind scanMatches/findEach. Searches block
    // strings directly (no per-block concatenation); the only copies are
    // the qlen-1 boundary window where a match can straddle two blocks.
    // Returns false when the callback stopped iteration or cancelled.
    bool scanBlocks(const QString &query, bool matchCase, int fromOffset, ScanMode mode,
                    const std::atomic<bool> *cancelled,
                    const std::function<bool(int, int)> &onMatch) const;
};

// UTF-8 bytes for a piece list, joining surrogate pairs that straddle a
// piece boundary. Used by the save writer and the journal/digest paths that
// stream blocks instead of materializing the whole document.
QByteArray utf8OfBlocks(const QVector<QString> &blocks);
