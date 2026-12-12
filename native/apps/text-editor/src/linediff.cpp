#include "linediff.h"

#include <algorithm>
#include <vector>

namespace {

constexpr int MiddleLimit = 1200;
constexpr int EditLimit = 300;

// A forward/backward cursor over the lines of a block list. `current()`
// returns a view into the owning block for ordinary lines; a line
// spanning block boundaries is materialized once into `owned` (bounded
// by that one line). No whole-document string is built.
struct LineCursor {
    const QVector<QString> *blocks = nullptr;
    int block = 0;
    int inner = 0; // offset of the current line's start within `block`
    QString owned{};

    void toStart()
    {
        block = 0;
        inner = 0;
        owned.clear();
    }

    void toEnd()
    {
        block = int(blocks->size()) - 1;
        if (block < 0) {
            block = 0;
            inner = 0;
            return;
        }
        inner = 0;
        // Walk to the last line start.
        while (true) {
            const QString &text = blocks->at(block);
            const int nl = text.lastIndexOf(QLatin1Char('\n'));
            if (nl >= 0) {
                inner = nl + 1;
                break;
            }
            if (block == 0) {
                inner = 0;
                break;
            }
            --block;
        }
    }

    QStringView current()
    {
        if (block >= int(blocks->size()))
            return QStringView{};
        const QString &text = blocks->at(block);
        const int nl = text.indexOf(QLatin1Char('\n'), inner);
        if (nl >= 0)
            return QStringView(text).sliced(inner, nl - inner);
        if (block + 1 >= int(blocks->size()))
            return QStringView(text).sliced(inner);
        return QStringView(materialize());
    }

    // Copy of the current line, used only when it spans blocks. The
    // caller (current()) returns a view over `owned`.
    const QString &materialize()
    {
        owned = blocks->at(block).sliced(inner);
        for (int b = block + 1; b < int(blocks->size()); ++b) {
            const QString &text = blocks->at(b);
            const int nl = text.indexOf(QLatin1Char('\n'));
            if (nl >= 0) {
                owned.append(text.sliced(0, nl));
                break;
            }
            owned += text;
        }
        return owned;
    }

    // Move to the next line; false when the current line was the last.
    bool advance()
    {
        while (block < int(blocks->size())) {
            const QString &text = blocks->at(block);
            const int nl = text.indexOf(QLatin1Char('\n'), inner);
            if (nl >= 0) {
                inner = nl + 1;
                owned.clear();
                return true;
            }
            ++block;
            inner = 0;
        }
        return false;
    }

    // Move to the previous line; false when at the first line.
    bool retreat()
    {
        if (block == 0 && inner == 0)
            return false;
        int b = block;
        int o = inner;
        if (o == 0) {
            do {
                if (b == 0)
                    return false;
                --b;
                o = int(blocks->at(b).size());
            } while (o == 0);
        }
        // The previous line ends just before `o` (its delimiter sits at
        // o-1, the current line's own start); search before that.
        while (true) {
            const int from = o - 2;
            if (from >= 0) {
                const int nl = blocks->at(b).lastIndexOf(QLatin1Char('\n'), from);
                if (nl >= 0) {
                    block = b;
                    inner = nl + 1;
                    owned.clear();
                    return true;
                }
            }
            if (b == 0) {
                block = 0;
                inner = 0;
                owned.clear();
                return true;
            }
            --b;
            o = int(blocks->at(b).size());
            if (o == 0)
                continue;
        }
    }
};

qint64 totalChars(const QVector<QString> &blocks)
{
    qint64 total = 0;
    for (const QString &block : blocks)
        total += block.size();
    return total;
}

int lineTotal(const QVector<QString> &blocks)
{
    qint64 lines = 1;
    for (const QString &block : blocks)
        lines += block.count(QLatin1Char('\n'));
    return int(lines);
}

bool blocksIdentical(const QVector<QString> &a, const QVector<QString> &b)
{
    if (a.size() != b.size())
        return false;
    for (qsizetype i = 0; i < a.size(); ++i) {
        if (a.at(i).data() != b.at(i).data() || a.at(i) != b.at(i))
            return false;
    }
    return true;
}

bool cancelledNow(const std::atomic<bool> *cancelled, int counter)
{
    return cancelled && (counter & 1023) == 0 && cancelled->load(std::memory_order_relaxed);
}

struct Op {
    enum Kind { Equal, Insert, Delete } kind = Equal;
    int ai = -1;
    int bi = -1;
};

// Myers' shortest edit script over trimmed line views. Returns false
// when the edit distance exceeds `limit` (wholesale fallback signal).
bool shortestEdit(const std::vector<QStringView> &a, const std::vector<QStringView> &b,
                  int limit, std::vector<std::vector<int>> *trace, int *offsetOut)
{
    const int n = int(a.size());
    const int m = int(b.size());
    const int max = n + m;
    if (max == 0)
        return true;
    const int offset = max;
    std::vector<int> v(size_t(2 * max + 1), 0);
    const int cap = std::min(max, limit);
    trace->clear();
    for (int d = 0; d <= cap; ++d) {
        trace->push_back(v);
        for (int k = -d; k <= d; k += 2) {
            int x = 0;
            if (k == -d || (k != d && v[size_t(offset + k - 1)] < v[size_t(offset + k + 1)]))
                x = v[size_t(offset + k + 1)];
            else
                x = v[size_t(offset + k - 1)] + 1;
            int y = x - k;
            while (x < n && y < m && a[size_t(x)] == b[size_t(y)]) {
                ++x;
                ++y;
            }
            v[size_t(offset + k)] = x;
            if (x >= n && y >= m) {
                *offsetOut = offset;
                return true;
            }
        }
    }
    return false;
}

std::vector<Op> backtrace(const std::vector<std::vector<int>> &trace, int n, int m, int offset)
{
    int x = n;
    int y = m;
    std::vector<Op> ops;
    for (int d = int(trace.size()) - 1; d >= 0; --d) {
        const std::vector<int> &v = trace[size_t(d)];
        const int k = x - y;
        int prevK = 0;
        if (k == -d || (k != d && v[size_t(offset + k - 1)] < v[size_t(offset + k + 1)]))
            prevK = k + 1;
        else
            prevK = k - 1;
        const int prevX = v[size_t(offset + prevK)];
        const int prevY = prevX - prevK;
        while (x > prevX && y > prevY) {
            ops.push_back({Op::Equal, x - 1, y - 1});
            --x;
            --y;
        }
        if (d > 0) {
            if (x == prevX) {
                ops.push_back({Op::Insert, -1, y - 1});
                --y;
            } else {
                ops.push_back({Op::Delete, x - 1, -1});
                --x;
            }
        }
    }
    std::reverse(ops.begin(), ops.end());
    return ops;
}

} // namespace

const char *markName(DiffMark mark)
{
    switch (mark) {
    case DiffMark::Modified:
        return "modified";
    case DiffMark::Added:
        return "added";
    case DiffMark::Deleted:
        return "deleted";
    case DiffMark::DeletedEnd:
        return "deletedEnd";
    case DiffMark::None:
        break;
    }
    return "";
}

QVector<DiffMark> lineMarksBlocks(const QVector<QString> &beforeBlocks,
                                  const QVector<QString> &afterBlocks,
                                  const std::atomic<bool> *cancelled)
{
    const int beforeLines = lineTotal(beforeBlocks);
    const int afterLines = lineTotal(afterBlocks);
    QVector<DiffMark> marks(afterLines, DiffMark::None);
    if (blocksIdentical(beforeBlocks, afterBlocks))
        return marks;
    if (totalChars(beforeBlocks) == 0) {
        LineCursor cursor{&afterBlocks};
        cursor.toStart();
        for (int i = 0; i < afterLines; ++i) {
            if (!cursor.current().isEmpty())
                marks[i] = DiffMark::Added;
            if (i + 1 < afterLines)
                cursor.advance();
        }
        return marks;
    }

    LineCursor a{&beforeBlocks};
    LineCursor b{&afterBlocks};
    a.toStart();
    b.toStart();
    int head = 0;
    int counter = 0;
    while (head < beforeLines && head < afterLines) {
        if (cancelledNow(cancelled, ++counter))
            return marks;
        if (a.current() != b.current())
            break;
        ++head;
        const bool aMore = head < beforeLines && a.advance();
        const bool bMore = head < afterLines && b.advance();
        if (!aMore || !bMore)
            break;
    }
    // Tail trim from the ends (cursors walk backwards).
    LineCursor aTail{&beforeBlocks};
    LineCursor bTail{&afterBlocks};
    aTail.toEnd();
    bTail.toEnd();
    int tail = 0;
    while (tail < beforeLines - head && tail < afterLines - head) {
        if (cancelledNow(cancelled, ++counter))
            return marks;
        if (aTail.current() != bTail.current())
            break;
        ++tail;
        const bool aMore = aTail.retreat();
        const bool bMore = bTail.retreat();
        if (!aMore || !bMore)
            break;
    }

    const int midA = beforeLines - head - tail;
    const int midB = afterLines - head - tail;

    // Materialize only the bounded middle as views (owned storage lives
    // in the cursors' materialized lines, collected here).
    std::vector<QString> ownedStorage;
    std::vector<QStringView> aLines;
    std::vector<QStringView> bLines;
    const auto collectMiddle = [&](LineCursor *cursor, int count, std::vector<QStringView> *out) {
        out->reserve(size_t(count));
        for (int i = 0; i < count; ++i) {
            const QStringView view = cursor->current();
            const bool spanning = cursor->owned.size() > 0
                && !cursor->blocks->at(cursor->block).isEmpty()
                && view.data() == cursor->owned.data();
            if (spanning)
                ownedStorage.push_back(cursor->owned);
            out->push_back(spanning ? QStringView(ownedStorage.back()) : view);
            if (i + 1 < count)
                cursor->advance();
        }
    };
    std::vector<std::vector<int>> trace;
    int offset = 0;
    bool aligned = false;
    if (midA + midB <= MiddleLimit && !cancelledNow(cancelled, ++counter)) {
        collectMiddle(&a, midA, &aLines);
        collectMiddle(&b, midB, &bLines);
        aligned = shortestEdit(aLines, bLines, EditLimit, &trace, &offset);
    }

    if (!aligned) {
        for (int i = 0; i < midB; ++i)
            marks[head + i] = DiffMark::Modified;
        if (midB == 0) {
            if (head < afterLines)
                marks[head] = DiffMark::Deleted;
            else if (!marks.isEmpty() && marks.last() == DiffMark::None)
                marks[afterLines - 1] = DiffMark::DeletedEnd;
        }
        return marks;
    }

    const std::vector<Op> ops = backtrace(trace, midA, midB, offset);
    size_t i = 0;
    while (i < ops.size()) {
        if (ops[i].kind == Op::Equal) {
            ++i;
            continue;
        }
        QVector<int> inserted;
        int deleted = 0;
        while (i < ops.size() && ops[i].kind != Op::Equal) {
            if (ops[i].kind == Op::Insert)
                inserted.append(ops[i].bi);
            else
                ++deleted;
            ++i;
        }
        const int paired = std::min(int(inserted.size()), deleted);
        for (int j = 0; j < inserted.size(); ++j) {
            marks[head + inserted.at(j)] = j < paired ? DiffMark::Modified : DiffMark::Added;
        }
        if (deleted > int(inserted.size())) {
            const int next = i < ops.size() ? ops[i].bi : midB;
            const int at = head + next;
            if (at < afterLines) {
                if (marks.at(at) == DiffMark::None)
                    marks[at] = DiffMark::Deleted;
            } else if (!marks.isEmpty() && marks.last() == DiffMark::None) {
                marks[afterLines - 1] = DiffMark::DeletedEnd;
            }
        }
    }
    return marks;
}

QVector<DiffRun> diffRunsBlocks(const QVector<QString> &beforeBlocks,
                                const QVector<QString> &afterBlocks,
                                const std::atomic<bool> *cancelled)
{
    const QVector<DiffMark> marks = lineMarksBlocks(beforeBlocks, afterBlocks, cancelled);
    QVector<DiffRun> runs;
    int start = 0;
    for (int i = 1; i <= marks.size(); ++i) {
        if (i < marks.size() && marks.at(i) == marks.at(start))
            continue;
        if (marks.at(start) != DiffMark::None)
            runs.append({start, i, QString::fromLatin1(markName(marks.at(start)))});
        start = i;
    }
    return runs;
}
