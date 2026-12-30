#pragma once

// Structured-text geometry for glyph-accurate text selection on a MuPDF page.
// Declared at global scope to match the forward declaration in
// documentviewerdoc.h, so DocumentViewerDoc's destructor can see the complete
// type. Selection state itself is owned by DocumentViewerDoc.

#include <QChar>
#include <QString>
#include <QVariantList>
#include <QVariantMap>

#include <algorithm>
#include <cmath>
#include <vector>

extern "C" {
#include <mupdf/fitz.h>
}

#include "documentviewerpdf.h"

static inline bool selectionWordChar(int c)
{
    if (c <= 0)
        return false;
    if (c > 0xFFFF)
        return true;
    const QChar ch = QChar(ushort(c));
    return ch.isLetterOrNumber() || c == '_' || c == '\'';
}

static inline QString selectionCharText(int c)
{
    if (c <= 0)
        return QString();
    if (c <= 0xFFFF)
        return QString(QChar(ushort(c)));
    const char32_t cp = char32_t(c);
    return QString::fromUcs4(&cp, 1);
}

// Geometry-based text selection over the page's structured text. Endpoints
// are placed by line and horizontal character boundary instead of MuPDF's
// distance snapping, so dragging between lines in one column never jumps to
// another line or column.
struct SelectionText {
    struct Item {
        int c = 0;
        fz_rect box = fz_empty_rect;
        fz_rect nbox = fz_empty_rect;
        int line = 0;
    };
    struct Line {
        int start = 0;
        int count = 0;
        fz_rect box = fz_empty_rect;
        int column = -1;
    };
    std::vector<Item> chars;
    std::vector<Line> lines;

    void build(fz_stext_page *st, const fz_rect &bound)
    {
        chars.clear();
        lines.clear();
        if (!st)
            return;
        struct RawLine {
            std::vector<Item> items;
            fz_rect box = fz_empty_rect;
        };
        std::vector<RawLine> raw;
        for (fz_stext_block *b = st->first_block; b; b = b->next) {
            if (b->type != FZ_STEXT_BLOCK_TEXT)
                continue;
            for (fz_stext_line *l = b->u.t.first_line; l; l = l->next) {
                RawLine rl;
                for (fz_stext_char *ch = l->first_char; ch; ch = ch->next) {
                    fz_rect r = fz_rect_from_quad(ch->quad);
                    r = fz_make_rect(qMin(r.x0, r.x1), qMin(r.y0, r.y1),
                                     qMax(r.x0, r.x1), qMax(r.y0, r.y1));
                    Item it;
                    it.c = ch->c;
                    it.box = r;
                    // Tighten markup/selection height around the baseline and
                    // font size rather than the full ascender-to-descender
                    // line box, so highlights on adjacent lines stay separate
                    // and hug the visible text.
                    fz_rect tight = r;
                    if (ch->size > 0.5f && r.y1 - r.y0 > r.x1 - r.x0) {
                        const float base = ch->origin.y;
                        if (base > r.y0 && base < r.y1) {
                            const float top = base - 0.85f * ch->size;
                            const float bot = base + 0.28f * ch->size;
                            if (top < bot) {
                                tight.y0 = qMax(r.y0, top);
                                tight.y1 = qMin(r.y1, bot);
                            }
                        }
                    }
                    it.nbox = fz_make_rect(tight.x0 - bound.x0, tight.y0 - bound.y0,
                                           tight.x1 - bound.x0, tight.y1 - bound.y0);
                    rl.items.push_back(it);
                    if (rl.items.size() == 1)
                        rl.box = r;
                    else
                        rl.box = fz_make_rect(qMin(rl.box.x0, r.x0), qMin(rl.box.y0, r.y0),
                                              qMax(rl.box.x1, r.x1), qMax(rl.box.y1, r.y1));
                }
                if (!rl.items.empty())
                    raw.push_back(std::move(rl));
            }
        }
        if (raw.empty())
            return;

        // Find a wide vertical gutter to tell two-column pages apart. A
        // visual-order rebuild keeps selection inside the column the drag
        // started in instead of jumping through the document's content order.
        struct Span { float x0; float x1; };
        std::vector<Span> spans;
        float minRawX0 = 1e30f;
        float maxRawX1 = -1e30f;
        for (const RawLine &rl : raw) {
            minRawX0 = qMin(minRawX0, rl.box.x0);
            maxRawX1 = qMax(maxRawX1, rl.box.x1);
        }
        const float contentW = qMax(1.0f, maxRawX1 - minRawX0);
        // Ignore full-width headings and running headers when looking for a
        // column gutter: a column line stays below roughly half the content
        // width plus the gutter, while a spanning line crosses both columns.
        for (const RawLine &rl : raw) {
            const float rw = rl.box.x1 - rl.box.x0;
            if (rw > 1.0f && rw <= contentW * 0.58f)
                spans.push_back({rl.box.x0, rl.box.x1});
        }
        float split = -1.0f;
        float bestGap = 0.0f;
        if (spans.size() >= 4) {
            std::sort(spans.begin(), spans.end(), [](const Span &a, const Span &b) {
                return a.x0 < b.x0;
            });
            float curEnd = spans.front().x1;
            for (size_t i = 1; i < spans.size(); ++i) {
                if (spans[i].x0 > curEnd + 1.0f) {
                    const float gap = spans[i].x0 - curEnd;
                    if (gap > bestGap) {
                        bestGap = gap;
                        split = (curEnd + spans[i].x0) * 0.5f;
                    }
                }
                curEnd = qMax(curEnd, spans[i].x1);
            }
        }
        int leftCount = 0;
        int rightCount = 0;
        if (split > 0.0f) {
            for (const RawLine &rl : raw) {
                if (rl.box.x1 <= split + 2.0f)
                    ++leftCount;
                else if (rl.box.x0 >= split - 2.0f)
                    ++rightCount;
            }
        }
        const bool twoColumn = split > 0.0f && bestGap >= 24.0f
            && leftCount >= 2 && rightCount >= 2;
        std::vector<size_t> order;
        order.reserve(raw.size());
        if (!twoColumn) {
            for (size_t i = 0; i < raw.size(); ++i)
                order.push_back(i);
            std::sort(order.begin(), order.end(), [&](size_t a, size_t b) {
                const float ay = raw[a].box.y0, by = raw[b].box.y0;
                if (qAbs(ay - by) > 0.5f)
                    return ay < by;
                return raw[a].box.x0 < raw[b].box.x0;
            });
        } else {
            struct Band { float y0; float y1; std::vector<size_t> items; };
            std::vector<size_t> left, right, spanning;
            for (size_t i = 0; i < raw.size(); ++i) {
                const fz_rect &b = raw[i].box;
                if (b.x0 < split - 2.0f && b.x1 > split + 2.0f)
                    spanning.push_back(i);
                else if (b.x1 <= split + 2.0f)
                    left.push_back(i);
                else
                    right.push_back(i);
            }
            auto byY = [&](size_t a, size_t b) {
                const float ay = raw[a].box.y0, by = raw[b].box.y0;
                if (qAbs(ay - by) > 0.5f)
                    return ay < by;
                return raw[a].box.x0 < raw[b].box.x0;
            };
            auto byY2 = [&](size_t a, size_t b) {
                const float ay = (raw[a].box.y0 + raw[a].box.y1) * 0.5f;
                const float by = (raw[b].box.y0 + raw[b].box.y1) * 0.5f;
                if (qAbs(ay - by) > 0.5f)
                    return ay < by;
                return raw[a].box.x0 < raw[b].box.x0;
            };
            std::sort(spanning.begin(), spanning.end(), byY);
            std::sort(left.begin(), left.end(), byY2);
            std::sort(right.begin(), right.end(), byY2);
            float top = -1e30f;
            size_t leftAt = 0, rightAt = 0;
            for (size_t si = 0; si < spanning.size(); ++si) {
                const float edge = raw[spanning[si]].box.y0;
                while (leftAt < left.size() && raw[left[leftAt]].box.y0 < edge)
                    order.push_back(left[leftAt++]);
                while (rightAt < right.size() && raw[right[rightAt]].box.y0 < edge)
                    order.push_back(right[rightAt++]);
                const float spanBottom = raw[spanning[si]].box.y1;
                order.push_back(spanning[si]);
                top = spanBottom;
                Q_UNUSED(top);
            }
            while (leftAt < left.size())
                order.push_back(left[leftAt++]);
            while (rightAt < right.size())
                order.push_back(right[rightAt++]);
            // Bands before a spanning line may have mixed tall lines with a
            // top above the divider; the pass above is already stable because
            // lines are sorted by their vertical centre.
        }
        int lineIndex = 0;
        for (size_t idx : order) {
            const RawLine &rl = raw[idx];
            Line ln;
            ln.start = int(chars.size());
            ln.count = int(rl.items.size());
            ln.box = rl.box;
            if (twoColumn) {
                if (rl.box.x0 < split - 2.0f && rl.box.x1 > split + 2.0f)
                    ln.column = -1;
                else if (rl.box.x1 <= split + 2.0f)
                    ln.column = 0;
                else
                    ln.column = 1;
            }
            for (Item it : rl.items) {
                it.line = lineIndex;
                chars.push_back(it);
            }
            lines.push_back(ln);
            ++lineIndex;
        }
    }

    int lineAt(fz_point p) const
    {
        if (lines.empty())
            return -1;
        float minDy = 1e30f;
        for (const Line &ln : lines) {
            float dy = 0.f;
            if (p.y < ln.box.y0)
                dy = ln.box.y0 - p.y;
            else if (p.y > ln.box.y1)
                dy = p.y - ln.box.y1;
            if (dy < minDy)
                minDy = dy;
        }
        int best = -1;
        float bestDx = 1e30f;
        float bestCenter = 1e30f;
        const float tol = 1.0f;
        for (int i = 0; i < int(lines.size()); ++i) {
            const Line &ln = lines[size_t(i)];
            float dy = 0.f;
            if (p.y < ln.box.y0)
                dy = ln.box.y0 - p.y;
            else if (p.y > ln.box.y1)
                dy = p.y - ln.box.y1;
            if (dy > minDy + tol)
                continue;
            // The horizontal distance separates parallel columns whose lines
            // share the same vertical band.
            float dx = 0.f;
            if (p.x < ln.box.x0)
                dx = ln.box.x0 - p.x;
            else if (p.x > ln.box.x1)
                dx = p.x - ln.box.x1;
            const float cy = (ln.box.y0 + ln.box.y1) * 0.5f;
            const float dc = qAbs(p.y - cy);
            if (dx < bestDx - 0.01f || (qAbs(dx - bestDx) <= 0.01f && dc < bestCenter)) {
                best = i;
                bestDx = dx;
                bestCenter = dc;
            }
        }
        return best < 0 ? int(lines.size()) - 1 : best;
    }

    // Index of the character cell containing x, clamped to the line. Drag
    // endpoints use the actual character under the pointer so selecting from
    // one letter to another includes exactly those characters.
    int charIndexInLine(int li, float x) const
    {
        if (li < 0 || li >= int(lines.size()))
            return 0;
        const Line &ln = lines[size_t(li)];
        if (ln.count <= 0)
            return 0;
        int best = 0;
        float bestDist = 1e30f;
        for (int i = 0; i < ln.count; ++i) {
            const Item &it = chars[size_t(ln.start + i)];
            if (x >= it.box.x0 && x <= it.box.x1)
                return i;
            const float dx = x < it.box.x0 ? it.box.x0 - x : x - it.box.x1;
            if (dx < bestDist) {
                bestDist = dx;
                best = i;
            }
        }
        return best;
    }

    static bool gapChar(int c)
    {
        return c <= 32 || (c <= 0xFFFF && QChar(ushort(c)).isSpace());
    }

    void selectRange(int lo, int hi, QVariantList *quads, QVariantList *rects,
                     QString *text) const
    {
        const int n = int(chars.size());
        lo = qBound(0, lo, n);
        hi = qBound(lo, hi, n);
        int i = lo;
        while (i < hi) {
            const int line = chars[size_t(i)].line;
            int j = i;
            fz_rect run = fz_empty_rect;
            bool hasRun = false;
            auto flushRun = [&]() {
                if (!hasRun)
                    return;
                const fz_quad q = vb::documentviewer::detail::makeQuad(fz_make_point(run.x0, run.y0), fz_make_point(run.x1, run.y0),
                                           fz_make_point(run.x0, run.y1), fz_make_point(run.x1, run.y1));
                if (quads)
                    quads->append(QVariant(vb::documentviewer::detail::quadList(q)));
                if (rects)
                    rects->append(QVariant(vb::documentviewer::detail::rectList(run)));
                hasRun = false;
                run = fz_empty_rect;
            };
            for (; j < hi && chars[size_t(j)].line == line; ++j) {
                const Item &it = chars[size_t(j)];
                if (text)
                    text->append(selectionCharText(it.c));
                if (gapChar(it.c))
                {
                    flushRun();
                    continue;
                }
                const fz_rect &b = it.nbox;
                if (hasRun) {
                    const float h = qMax(1.0f, run.y1 - run.y0);
                    const float gap = b.x0 - run.x1;
                    // A gap without a space character (some PDFs position words
                    // by advance only) also ends a highlight run.
                    if (gap > qMax(1.5f, h * 0.22f))
                        flushRun();
                }
                if (!hasRun) {
                    run = b;
                    hasRun = true;
                } else {
                    run = fz_make_rect(qMin(run.x0, b.x0), qMin(run.y0, b.y0),
                                       qMax(run.x1, b.x1), qMax(run.y1, b.y1));
                }
            }
            flushRun();
            if (j < hi && text)
                text->append(QLatin1Char('\n'));
            i = j;
        }
    }

    QVariantMap between(fz_point a, fz_point b) const
    {
        QVariantMap result;
        if (chars.empty())
            return result;
        int la = lineAt(a);
        int lb = lineAt(b);
        if (la < 0 || lb < 0)
            return result;
        // A drag across the gutter stays in the column where it started
        // instead of sweeping through the opposite column. The endpoint is
        // projected onto the nearest line of that column.
        bool crossClamped = false;
        if (lines[size_t(la)].column >= 0 && lines[size_t(lb)].column >= 0
            && lines[size_t(la)].column != lines[size_t(lb)].column) {
            const int col = lines[size_t(la)].column;
            int best = la;
            float bestDy = 1e30f;
            for (int i = 0; i < int(lines.size()); ++i) {
                if (lines[size_t(i)].column != col)
                    continue;
                const float cy = (lines[size_t(i)].box.y0 + lines[size_t(i)].box.y1) * 0.5f;
                const float dy = qAbs(cy - b.y);
                if (dy < bestDy) {
                    bestDy = dy;
                    best = i;
                }
            }
            lb = best;
            crossClamped = true;
        }
        int ca = lines[size_t(la)].start + charIndexInLine(la, a.x);
        int cb;
        if (crossClamped) {
            const Line &lnb = lines[size_t(lb)];
            const int off = b.y >= a.y ? qMax(0, lnb.count - 1) : 0;
            cb = lnb.start + off;
        } else {
            cb = lines[size_t(lb)].start + charIndexInLine(lb, b.x);
        }
        const int lo = qMin(ca, cb);
        const int hi = qMax(ca, cb) + 1;
        QString text;
        QVariantList ql;
        QVariantList rl;
        selectRange(lo, hi, &ql, &rl, &text);
        result.insert(QStringLiteral("text"), text);
        result.insert(QStringLiteral("quads"), ql);
        result.insert(QStringLiteral("rects"), rl);
        return result;
    }

    QVariantMap word(fz_point p) const
    {
        QVariantMap result;
        if (chars.empty())
            return result;
        const int li = lineAt(p);
        if (li < 0)
            return result;
        const Line &ln = lines[size_t(li)];
        if (ln.count <= 0)
            return result;
        int idx = ln.start + charIndexInLine(li, p.x);
        if (!selectionWordChar(chars[size_t(idx)].c)) {
            int prev = idx;
            while (prev >= ln.start && !selectionWordChar(chars[size_t(prev)].c))
                --prev;
            int next = idx;
            while (next < ln.start + ln.count && !selectionWordChar(chars[size_t(next)].c))
                ++next;
            const bool hasPrev = prev >= ln.start;
            const bool hasNext = next < ln.start + ln.count;
            if (hasPrev && hasNext) {
                const float dPrev = qAbs(p.x - chars[size_t(prev)].box.x1);
                const float dNext = qAbs(chars[size_t(next)].box.x0 - p.x);
                idx = dPrev <= dNext ? prev : next;
            } else if (hasPrev) {
                idx = prev;
            } else if (hasNext) {
                idx = next;
            }
        }
        int start = idx;
        int end = idx + 1;
        if (selectionWordChar(chars[size_t(idx)].c)) {
            while (start > ln.start && selectionWordChar(chars[size_t(start - 1)].c))
                --start;
            while (end < ln.start + ln.count && selectionWordChar(chars[size_t(end)].c))
                ++end;
        }
        QString text;
        QVariantList ql;
        QVariantList rl;
        selectRange(start, qMin(end, start + ln.count), &ql, &rl, &text);
        result.insert(QStringLiteral("text"), text);
        result.insert(QStringLiteral("quads"), ql);
        result.insert(QStringLiteral("rects"), rl);
        return result;
    }
};

