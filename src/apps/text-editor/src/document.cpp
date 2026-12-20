#include "document.h"

#include <QCryptographicHash>
#include <QStringView>

#include <algorithm>
#include <utility>

namespace {

qint64 utf8Length(QStringView text)
{
    qint64 bytes = 0;
    for (qsizetype i = 0, step = 1; i < text.size(); i += step) {
        step = 1;
        const char16_t code = text.at(i).unicode();
        if (code < 0x80) {
            bytes += 1;
        } else if (code < 0x800) {
            bytes += 2;
        } else if (QChar::isHighSurrogate(code) && i + 1 < text.size()
                   && QChar::isLowSurrogate(text.at(i + 1).unicode())) {
            bytes += 4;
            step = 2;
        } else {
            bytes += 3;
        }
    }
    return bytes;
}

// The whitespace set the status bar counts words with: ASCII space, tab
// through carriage return, and the Unicode separators JavaScript treats as
// \s. Deliberately not QChar::isSpace, which would change the counts the
// editor has always shown.
bool isSpace(ushort code)
{
    if (code == 32 || (code >= 9 && code <= 13))
        return true;
    return code == 0x00A0 || code == 0x1680
        || (code >= 0x2000 && code <= 0x200A)
        || code == 0x2028 || code == 0x2029 || code == 0x202F
        || code == 0x205F || code == 0x3000 || code == 0xFEFF;
}

} // namespace

int Document::countNewlines(const QString &text)
{
    int count = 0;
    for (const QChar ch : text) {
        if (ch == QLatin1Char('\n'))
            ++count;
    }
    return count;
}

void Document::buildNewlineIndex(Block &block)
{
    Q_ASSERT(block.text.size() <= MaxBlockUnits);
    block.newlineAt.clear();
    block.newlineAt.reserve(size_t(block.newlines));
    for (int i = 0; i < block.text.size(); ++i) {
        if (block.text.at(i) == QLatin1Char('\n'))
            block.newlineAt.append(quint16(i));
    }
    block.newlines = int(block.newlineAt.size());
}

QVector<Document::Block> Document::chunkBlocks(const QString &text)
{
    QVector<Block> out;
    if (text.isEmpty())
        return out;
    for (qsizetype at = 0; at < text.size(); at += TargetBlockUnits) {
        Block block;
        block.text = text.sliced(at, std::min<qsizetype>(TargetBlockUnits, text.size() - at));
        buildNewlineIndex(block);
        out.append(std::move(block));
    }
    return out;
}

void Document::clear()
{
    _blocks = {{QString(), 0}};
    _length = 0;
    _newlines = 0;
    _bytes = 0;
    _fenwickValid = false;
}

void Document::beginBulk()
{
    _bulk = true;
}

void Document::endBulk()
{
    _bulk = false;
    _fenwickValid = false;
}

void Document::appendChunk(const QString &chunk)
{
    if (chunk.isEmpty())
        return;
    const QString context = _length > 0 && !_blocks.isEmpty() && !_blocks.last().text.isEmpty()
        ? QString(1, _blocks.last().text.back()) : QString();
    _bytes += utf8Length(QStringView(context + chunk)) - utf8Length(QStringView(context));
    QVector<Block> blocks = chunkBlocks(chunk);
    _length += chunk.size();
    const int appendAt = (_blocks.size() == 1 && _blocks.first().text.isEmpty())
        ? 0 : _blocks.size();
    if (appendAt == 0)
        _blocks.clear();
    for (Block &block : blocks) {
        _newlines += block.newlines;
        _blocks.append(std::move(block));
    }
    if (_blocks.isEmpty())
        _blocks.append(Block{QString(), 0});
    _fenwickValid = false;
}

void Document::setBlocks(const QVector<QString> &blocks)
{
    _blocks.clear();
    _length = 0;
    _newlines = 0;
    for (const QString &text : blocks) {
        if (text.isEmpty())
            continue;
        _length += text.size();
        if (text.size() <= MaxBlockUnits) {
            Block block;
            block.text = text;
            buildNewlineIndex(block);
            _newlines += block.newlines;
            _blocks.append(std::move(block));
        } else {
            auto chunks = chunkBlocks(text);
            for (Block &block : chunks) {
                _newlines += block.newlines;
                _blocks.append(std::move(block));
            }
        }
    }
    if (_blocks.isEmpty())
        _blocks.append(Block{QString(), 0});
    // Measure the exact Qt encoding without allocating a joined UTF-8 copy.
    _bytes = 0;
    QString pending;
    for (const Block &block : std::as_const(_blocks)) {
        QString part = pending.isEmpty() ? block.text : pending + block.text;
        pending.clear();
        if (!part.isEmpty() && part.back().isHighSurrogate()) {
            pending = part.back();
            part.chop(1);
        }
        _bytes += part.toUtf8().size();
    }
    _bytes += pending.toUtf8().size();
    _fenwickValid = false;
}

QVector<QString> Document::blockTexts() const
{
    QVector<QString> out;
    out.reserve(_blocks.size());
    for (const Block &block : _blocks)
        out.append(block.text);
    return out;
}

void Document::rebuildFenwick() const
{
    const int n = int(_blocks.size());
    _bitLen.assign(size_t(n) + 1, 0);
    _bitLines.assign(size_t(n) + 1, 0);
    for (int i = 0; i < n; ++i) {
        _bitLen[size_t(i + 1)] += _blocks.at(i).text.size();
        _bitLines[size_t(i + 1)] += _blocks.at(i).newlines;
    }
    for (int i = 1; i <= n; ++i) {
        const int j = i + (i & -i);
        if (j <= n) {
            _bitLen[size_t(j)] += _bitLen[size_t(i)];
            _bitLines[size_t(j)] += _bitLines[size_t(i)];
        }
    }
    _fenwickValid = true;
}

void Document::ensureFenwick() const
{
    if (!_fenwickValid)
        rebuildFenwick();
}

void Document::fenwickAdd(int index, qint64 lenDelta, qint64 newlineDelta) const
{
    const int n = int(_blocks.size());
    for (int i = index + 1; i <= n; i += i & -i) {
        _bitLen[size_t(i)] += lenDelta;
        _bitLines[size_t(i)] += newlineDelta;
    }
}

qint64 Document::fenwickPrefix(const QVector<qint64> &bit, int count) const
{
    qint64 sum = 0;
    for (int i = count; i > 0; i -= i & -i)
        sum += bit[size_t(i)];
    return sum;
}

int Document::fenwickFindLength(qint64 offset) const
{
    // Smallest block whose cumulative length exceeds `offset`.
    const int n = int(_blocks.size());
    int index = 0;
    int step = 1;
    while (step <= n)
        step <<= 1;
    for (int delta = step; delta > 0; delta >>= 1) {
        const int next = index + delta;
        if (next <= n && _bitLen[size_t(next)] <= offset) {
            offset -= _bitLen[size_t(next)];
            index = next;
        }
    }
    return std::min(index, n - 1);
}

int Document::fenwickFindNewlines(qint64 ordinal) const
{
    // Smallest block whose cumulative newline count reaches `ordinal`
    // (1-based). Caller guarantees 1 <= ordinal <= total newlines.
    const int n = int(_blocks.size());
    int index = 0;
    int step = 1;
    while (step <= n)
        step <<= 1;
    for (int delta = step; delta > 0; delta >>= 1) {
        const int next = index + delta;
        if (next <= n && _bitLines[size_t(next)] < ordinal) {
            ordinal -= _bitLines[size_t(next)];
            index = next;
        }
    }
    return std::min(index, n - 1);
}

Document::Located Document::locate(int offset) const
{
    ensureFenwick();
    const int clamped = std::clamp(offset, 0, int(_length));
    if (clamped >= _length && _length > 0) {
        const int last = int(_blocks.size()) - 1;
        return {last, int(_blocks.at(last).text.size())};
    }
    const int block = fenwickFindLength(clamped);
    const qint64 before = fenwickPrefix(_bitLen, block);
    return {block, int(clamped - before)};
}

void Document::splitBlock(int index)
{
    Block &block = _blocks[index];
    const int half = int(block.text.size()) / 2;
    Block right;
    right.text = block.text.sliced(half);
    buildNewlineIndex(right);
    block.text = block.text.sliced(0, half);
    buildNewlineIndex(block);
    _blocks.insert(index + 1, std::move(right));
    _fenwickValid = false;
}

void Document::coalesceAround(int index)
{
    // Merge a tiny block with a neighbour so a long editing session cannot
    // fragment storage into per-keystroke blocks. Structural; callers
    // rebuild the Fenwick indexes afterwards.
    for (int pass = 0; pass < 2; ++pass) {
        bool changed = false;
        for (int i = std::max(0, index - 1); i < int(_blocks.size()) && i <= index + 1; ++i) {
            if (int(_blocks.at(i).text.size()) >= MinBlockUnits)
                continue;
            const int with = (i + 1 < _blocks.size()) ? i + 1 : i - 1;
            if (with < 0 || with >= _blocks.size() || with == i)
                continue;
            const int lo = std::min(i, with);
            if (_blocks.at(lo).text.size() + _blocks.at(lo + 1).text.size() > MaxBlockUnits)
                continue;
            _blocks[lo].text += _blocks.at(lo + 1).text;
            _blocks.remove(lo + 1);
            buildNewlineIndex(_blocks[lo]);
            _fenwickValid = false;
            changed = true;
            if (lo < index)
                --index;
            break;
        }
        if (!changed)
            break;
    }
    if (_blocks.isEmpty())
        _blocks.append(Block{QString(), 0});
}

void Document::splice(int start, int end, const QString &inserted)
{
    const int oldLength = int(_length);
    start = std::clamp(start, 0, oldLength);
    end = std::clamp(end, start, oldLength);
    if (start == end && inserted.isEmpty())
        return;

    const QString removed = slice(start, end);
    const QString leftUnit = start > 0 ? QString(1, unitAt(start - 1)) : QString();
    const QString rightUnit = end < oldLength ? QString(1, unitAt(end)) : QString();
    const qint64 byteDelta = utf8Length(QStringView(leftUnit + inserted + rightUnit))
        - utf8Length(QStringView(leftUnit + removed + rightUnit));
    const int insertedNewlines = countNewlines(inserted);
    const int removedNewlines = countNewlines(removed);
    const qint64 lenDelta = qint64(inserted.size()) - (end - start);

    const Located first = locate(start);
    const Located last = locate(end);

    if (first.block == last.block && !_bulk
        && _blocks.at(first.block).text.size() + lenDelta <= 2 * MaxBlockUnits) {
        // The common keystroke: one block changes in place.
        Block &block = _blocks[first.block];
        block.text.replace(first.inner, last.inner - first.inner, inserted);
        _length += lenDelta;
        _newlines += insertedNewlines - removedNewlines;
        _bytes += byteDelta;
        if (_fenwickValid)
            fenwickAdd(first.block, lenDelta, insertedNewlines - removedNewlines);
        if (block.text.size() > MaxBlockUnits) {
            splitBlock(first.block);
        } else {
            buildNewlineIndex(block);
            coalesceAround(first.block);
        }
        return;
    }

    const QString prefix = _blocks.at(first.block).text.sliced(0, first.inner);
    const QString suffix = _blocks.at(last.block).text.sliced(last.inner);
    const QString replacement = prefix + inserted + suffix;
    QVector<Block> fresh = chunkBlocks(replacement);
    const int removeCount = last.block - first.block + 1;
    if (fresh.isEmpty() && _blocks.size() == removeCount) {
        _blocks = {{QString(), 0}};
    } else {
        _blocks.erase(_blocks.begin() + first.block,
                      _blocks.begin() + first.block + removeCount);
        if (!fresh.isEmpty()) {
            _blocks.insert(first.block, fresh.size(), Block{});
            std::move(fresh.begin(), fresh.end(), _blocks.begin() + first.block);
        }
    }
    _length += lenDelta;
    _newlines += insertedNewlines - removedNewlines;
    _bytes += byteDelta;
    if (_bytes < 0)
        _bytes = 0;
    _fenwickValid = false;
    coalesceAround(first.block);
}

QString Document::text() const
{
    QString out;
    out.reserve(size_t(_length));
    for (const Block &block : _blocks)
        out += block.text;
    return out;
}

QString Document::slice(int start, int end) const
{
    const int clampedStart = std::clamp(start, 0, int(_length));
    const int clampedEnd = std::clamp(end, clampedStart, int(_length));
    if (clampedStart >= clampedEnd)
        return QString();
    const Located first = locate(clampedStart);
    QString out;
    out.reserve(size_t(clampedEnd - clampedStart));
    qint64 position = clampedStart;
    for (int i = first.block; i < int(_blocks.size()) && position < clampedEnd; ++i) {
        const QString &blockText = _blocks.at(i).text;
        const int innerStart = (i == first.block) ? first.inner : 0;
        const int take = int(std::min<qint64>(blockText.size() - innerStart, clampedEnd - position));
        if (take > 0)
            out += blockText.sliced(innerStart, take);
        position += take;
    }
    return out;
}

QChar Document::unitAt(int offset) const
{
    if (offset < 0 || offset >= _length)
        return QChar();
    const Located at = locate(offset);
    return _blocks.at(at.block).text.at(at.inner);
}

int Document::lineForOffset(int offset) const
{
    return int(newlinesBefore(offset)) + 1;
}

int Document::newlinesBefore(int offset) const
{
    const int clamped = std::clamp(offset, 0, int(_length));
    if (clamped == 0)
        return 0;
    ensureFenwick();
    const Located at = locate(clamped);
    qint64 count = fenwickPrefix(_bitLines, at.block);
    const auto &index = _blocks.at(at.block).newlineAt;
    count += std::lower_bound(index.begin(), index.end(), at.inner) - index.begin();
    return int(count);
}

int Document::offsetOfNewline(int ordinal) const
{
    if (ordinal < 1 || ordinal > _newlines)
        return -1;
    ensureFenwick();
    const int block = fenwickFindNewlines(ordinal);
    const qint64 before = fenwickPrefix(_bitLines, block);
    const qint64 position = fenwickPrefix(_bitLen, block);
    const auto &index = _blocks.at(block).newlineAt;
    const int within = int(ordinal - before - 1);
    if (within < 0 || within >= index.size())
        return -1;
    return int(position + index.at(within));
}

int Document::offsetForLine(int line) const
{
    const int wanted = std::clamp(line, 1, lineCount());
    if (wanted <= 1)
        return 0;
    const int at = offsetOfNewline(wanted - 1);
    return at < 0 ? 0 : at + 1;
}

int Document::lineStart(int index) const
{
    return offsetForLine(std::clamp(index, 0, lineCount() - 1) + 1);
}

DocumentStats Document::stats(const std::atomic<bool> *cancelled) const
{
    DocumentStats out;
    out.lines = _newlines + 1;
    out.bytes = _bytes;

    bool inWord = false;
    int lineLength = 0;
    int lineTabs = 0;
    const auto finishLine = [&] {
        out.longestLine = std::max(out.longestLine, lineLength);
        out.columns = std::max(out.columns, lineLength + lineTabs * 7);
        lineLength = 0;
        lineTabs = 0;
    };
    for (const Block &block : _blocks) {
        if (cancelled && cancelled->load(std::memory_order_relaxed))
            break;
        for (const QChar ch : block.text) {
            const ushort code = ch.unicode();
            if (isSpace(code)) {
                inWord = false;
            } else if (!inWord) {
                ++out.words;
                inWord = true;
            }
            if (ch == QLatin1Char('\n')) {
                finishLine();
            } else {
                ++lineLength;
                if (ch == QLatin1Char('\t')) {
                    ++lineTabs;
                    ++out.tabs;
                }
            }
        }
    }
    finishLine();
    return out;
}

QString Document::digest() const
{
    // Streaming digest over blocks, holding a trailing high surrogate
    // back for its pair; identical bytes to hashing the joined text.
    QCryptographicHash hash(QCryptographicHash::Md5);
    QString pending;
    for (const Block &block : _blocks) {
        QString part = pending + block.text;
        pending.clear();
        if (!part.isEmpty() && QChar::isHighSurrogate(part.back().unicode())) {
            pending = part.back();
            part.chop(1);
        }
        hash.addData(part.toUtf8());
    }
    if (!pending.isEmpty())
        hash.addData(pending.toUtf8());
    return QString::fromLatin1(hash.result().toHex());
}

bool Document::scanBlocks(const QString &query, bool matchCase, int fromOffset,
                          ScanMode mode, const std::atomic<bool> *cancelled,
                          const std::function<bool(int, int)> &onMatch) const
{
    if (query.isEmpty())
        return true;
    const bool backwards = mode == ScanMode::AllBefore || mode == ScanMode::LastBefore;
    const Qt::CaseSensitivity cs = matchCase ? Qt::CaseSensitive : Qt::CaseInsensitive;
    const int qlen = int(query.size());

    int block = 0;
    int inner = 0;
    QString tail;
    qint64 segmentStart = 0;
    if (!backwards && fromOffset > 0) {
        const Located at = locate(fromOffset);
        block = at.block;
        inner = at.inner;
        const int tailStart = std::max(0, fromOffset - (qlen - 1));
        tail = slice(tailStart, fromOffset);
        segmentStart = fromOffset;
    }

    qint64 nextAllowed = 0;
    bool stop = false;
    const auto accept = [&](qint64 global) {
        if (backwards && global >= fromOffset)
            return false; // starts only grow from here
        if (!backwards && global < fromOffset)
            return true;
        if (global < nextAllowed)
            return true;
        nextAllowed = global + qlen;
        return onMatch(int(global), qlen);
    };

    for (; block < int(_blocks.size()) && !stop; ++block) {
        if (cancelled && cancelled->load(std::memory_order_relaxed))
            return false;
        const QString segment = inner > 0 ? _blocks.at(block).text.sliced(inner)
                                          : _blocks.at(block).text;
        inner = 0;
        // Matches straddling the previous boundary live in a small window:
        // the carried tail plus this block's head. Only starts before this
        // block can be new here; the rest belong to the segment scan.
        if (!tail.isEmpty() && qlen > 1) {
            const QString window = tail + segment.left(qlen - 1);
            const qint64 windowStart = segmentStart - tail.size();
            int at = 0;
            while (!stop) {
                const int found = int(window.indexOf(query, at, cs));
                if (found < 0)
                    break;
                const qint64 global = windowStart + found;
                at = found + 1;
                if (global >= segmentStart)
                    break;
                if (backwards && global >= fromOffset) {
                    stop = true;
                    break;
                }
                if (!accept(global))
                    stop = true;
            }
        }
        if (stop)
            break;
        // Matches wholly inside this block, searched in place.
        int at = 0;
        while (!stop) {
            const int found = int(segment.indexOf(query, at, cs));
            if (found < 0)
                break;
            const qint64 global = segmentStart + found;
            at = found + 1;
            if (backwards && global >= fromOffset) {
                stop = true;
                break;
            }
            if (!accept(global))
                stop = true;
        }
        if (qlen > 1) {
            tail = int(segment.size()) >= qlen - 1
                ? segment.right(qlen - 1)
                : (tail + segment).right(qlen - 1);
        }
        segmentStart += segment.size();
    }
    return !stop;
}

QVector<Document::Match> Document::scanMatches(const QString &query, bool matchCase,
                                                 int limit, int fromOffset,
                                                 ScanMode mode,
                                                 const std::atomic<bool> *cancelled) const
{
    QVector<Match> out;
    if (query.isEmpty())
        return out;
    const int cap = std::max(1, limit);
    const bool keepLastOnly = mode == ScanMode::LastBefore || mode == ScanMode::LastOverall;
    scanBlocks(query, matchCase, fromOffset, mode, cancelled,
               [&out, cap, keepLastOnly](int start, int length) {
                   if (keepLastOnly)
                       out = {{start, length}};
                   else
                       out.append({start, length});
                   return keepLastOnly || int(out.size()) < cap;
               });
    return out;
}

int Document::findEach(const QString &query, bool matchCase,
                       const std::function<bool(int, int)> &onMatch,
                       const std::atomic<bool> *cancelled) const
{
    int count = 0;
    scanBlocks(query, matchCase, 0, ScanMode::AllFrom, cancelled,
               [&count, &onMatch](int start, int length) {
                   ++count;
                   return onMatch(start, length);
               });
    return count;
}

QVector<Document::Match> Document::findAll(const QString &query, bool matchCase, int limit,
                                         const std::atomic<bool> *cancelled) const
{
    return scanMatches(query, matchCase, limit, 0, ScanMode::AllFrom, cancelled);
}

Document::Match Document::findForward(const QString &query, bool matchCase, int from) const
{
    const QVector<Match> found = scanMatches(query, matchCase, 1, std::clamp(from, 0, int(_length)), ScanMode::AllFrom);
    return found.isEmpty() ? Match{} : found.first();
}

Document::Match Document::findBackward(const QString &query, bool matchCase, int from) const
{
    const int target = std::clamp(from, 0, int(_length));
    const QVector<Match> found = scanMatches(query, matchCase, 1, target, ScanMode::LastBefore);
    return found.isEmpty() ? Match{} : found.first();
}

Document::Match Document::findNext(const QString &query, bool matchCase, int from) const
{
    if (query.isEmpty())
        return Match{};
    const int start = std::clamp(from, 0, int(_length));
    Match at = findForward(query, matchCase, start);
    if (at.start == 0 && at.length == 0 && start > 0)
        at = findForward(query, matchCase, 0);
    return at;
}

Document::Match Document::findPrevious(const QString &query, bool matchCase, int from) const
{
    if (query.isEmpty())
        return Match{};
    const int before = std::clamp(from, 0, int(_length));
    const QVector<Match> prefix = scanMatches(query, matchCase, 1, before, ScanMode::LastBefore);
    if (!prefix.isEmpty())
        return prefix.first();
    const QVector<Match> all = scanMatches(query, matchCase, 1, 0, ScanMode::LastOverall);
    return all.isEmpty() ? Match{} : all.first();
}
