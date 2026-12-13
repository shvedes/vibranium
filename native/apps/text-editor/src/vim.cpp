#include "vim.h"

#include <QRegularExpression>
#include <QTextBoundaryFinder>

#include <algorithm>
#include <regex>

namespace {

constexpr int WordClass = 1;
constexpr int SpaceClass = 0;

// JavaScript's \s set over one UTF-16 code unit, the same rule the word
// counter uses. Surrogate halves are ordinary non-space units here, exactly
// as charAt-based scanning treated them.
bool isSpaceUnit(char16_t code)
{
    if (code == 32 || (code >= 9 && code <= 13))
        return true;
    return code == 0x00A0 || code == 0x1680
        || (code >= 0x2000 && code <= 0x200A)
        || code == 0x2028 || code == 0x2029 || code == 0x202F
        || code == 0x205F || code == 0x3000 || code == 0xFEFF;
}

bool isWordUnit(char16_t code)
{
    return (code >= 'A' && code <= 'Z') || (code >= 'a' && code <= 'z')
        || (code >= '0' && code <= '9') || code == '_';
}

// "a\r\nb" / "a\rb" -> "a\nb", the editor's one spelling of a newline.
QString normalizeNewlines(const QString &text)
{
    QString out;
    out.reserve(text.size());
    for (int i = 0, step = 1; i < text.size(); i += step) {
        step = 1;
        const QChar ch = text.at(i);
        if (ch == QLatin1Char('\r')) {
            out += QLatin1Char('\n');
            if (i + 1 < text.size() && text.at(i + 1) == QLatin1Char('\n'))
                step = 2;
        } else {
            out += ch;
        }
    }
    return out;
}

std::wstring toWideText(const QString &text)
{
    static_assert(sizeof(wchar_t) == 4, "wide regex path assumes 32-bit wchar_t (Linux)");
    std::wstring out;
    out.reserve(size_t(text.size()));
    for (int i = 0; i < text.size();) {
        char32_t cp = text.at(i).unicode();
        if (QChar::isHighSurrogate(text.at(i).unicode()) && i + 1 < text.size()
            && QChar::isLowSurrogate(text.at(i + 1).unicode())) {
            cp = QChar::surrogateToUcs4(text.at(i), text.at(i + 1));
            i += 2;
        } else {
            ++i;
        }
        out.push_back(wchar_t(cp));
    }
    return out;
}

QString fromWideText(const std::wstring &text)
{
    return QString::fromUcs4(reinterpret_cast<const char32_t *>(text.data()),
                             qsizetype(text.size()));
}

// Sequential unit access for the scanning motions. unitAt() locates via
// the Fenwick index on every call, which makes a word motion across a
// megabyte-long word quadratic in locate steps; a sliding 4 Ki-unit
// window keeps each step O(1) amortized (one locate per window refill).
struct CharWindow {
    const Document &doc;
    int start = 0;
    QString text;
    explicit CharWindow(const Document &document) : doc(document) {}
    QChar at(int pos)
    {
        if (pos < start || pos >= start + int(text.size())) {
            start = std::max(0, pos - 16);
            text = doc.slice(start, std::min(doc.length(), start + 4096));
            if (pos < start || pos >= start + int(text.size()))
                return QChar();
        }
        return text.at(pos - start);
    }
};

int windowClassAt(CharWindow &window, int offset, bool big)
{
    if (offset < 0 || offset >= window.doc.length())
        return 0;
    int at = offset;
    if (QChar::isLowSurrogate(window.at(at).unicode()) && at > 0
        && QChar::isHighSurrogate(window.at(at - 1).unicode()))
        --at;
    const QChar first = window.at(at);
    char32_t cp = first.unicode();
    if (QChar::isHighSurrogate(first.unicode()) && at + 1 < window.doc.length()
        && QChar::isLowSurrogate(window.at(at + 1).unicode()))
        cp = QChar::surrogateToUcs4(first, window.at(at + 1));
    if (cp < 0x10000 && isSpaceUnit(char16_t(cp)))
        return 0;
    if (big)
        return 1;
    return cp < 128 && isWordUnit(char16_t(cp)) ? 1 : 2;
}

bool startsWithDigitCountKey(const QString &key)
{
    return key.size() == 1 && key.at(0) >= QLatin1Char('1') && key.at(0) <= QLatin1Char('9');
}

} // namespace

VimState VimEngine::initialState(int cursor)
{
    VimState state;
    state.cursor = std::max(0, cursor);
    state.anchor = state.cursor;
    return state;
}

QString VimEngine::modeName(VimState::Mode mode)
{
    switch (mode) {
    case VimState::Mode::Insert: return QStringLiteral("insert");
    case VimState::Mode::Visual: return QStringLiteral("visual");
    case VimState::Mode::VisualLine: return QStringLiteral("visualLine");
    case VimState::Mode::Command: return QStringLiteral("command");
    case VimState::Mode::Normal: return QStringLiteral("normal");
    }
    return QStringLiteral("normal");
}

void VimEngine::syncCursor(int cursor)
{
    if (_state.mode == VimState::Mode::Visual || _state.mode == VimState::Mode::VisualLine
        || _state.mode == VimState::Mode::Command)
        return;
    _state.cursor = clampPos(cursor);
    _state.anchor = _state.cursor;
}

bool VimEngine::applySplice(int start, int end, const QString &text)
{
    const int a = clampPos(start);
    const int b = clampPos(end);
    if (b < a)
        return false;
    const QString removed = slice(a, b);
    if (removed == text)
        return false;
    _doc.splice(a, b, text);
    _edits.append({a, removed, text});
    return true;
}

void VimEngine::setTextCursor(int cursor)
{
    _state.cursor = cursor;
    normaliseCursor();
}

void VimEngine::normaliseCursor()
{
    _state.cursor = clampPos(_state.cursor);
    if (len() == 0) {
        _state.cursor = 0;
        return;
    }
    if (_state.mode == VimState::Mode::Normal || _state.mode == VimState::Mode::Visual
        || _state.mode == VimState::Mode::VisualLine) {
        if (_state.cursor == len() && unitAt(len() - 1) != QLatin1Char('\n'))
            _state.cursor = len() - 1;
    }
}

int VimEngine::lineIndexOf(int offset) const
{
    return _doc.lineForOffset(clampPos(offset)) - 1;
}

int VimEngine::lineStartOf(int offset) const
{
    return _doc.offsetForLine(_doc.lineForOffset(clampPos(offset)));
}

int VimEngine::lineEndOf(int offset) const
{
    const int at = clampPos(offset);
    const int nl = _doc.offsetOfNewline(_doc.lineForOffset(at));
    return nl < 0 ? len() : nl;
}

int VimEngine::firstNonBlankOf(int offset) const
{
    const int start = lineStartOf(offset);
    const int end = lineEndOf(start);
    int at = start;
    while (at < end && (unitAt(at) == QLatin1Char(' ') || unitAt(at) == QLatin1Char('\t')))
        ++at;
    return at;
}

int VimEngine::columnOf(int offset) const
{
    return clampPos(offset) - lineStartOf(offset);
}

int VimEngine::offsetAtLine1(int line) const
{
    return _doc.offsetForLine(line);
}

int VimEngine::countOf() const
{
    bool ok = false;
    const int value = _state.count.toInt(&ok);
    return ok && value > 0 ? value : 1;
}

int VimEngine::codeClassAt(int offset, bool big) const
{
    if (offset < 0 || offset >= len())
        return SpaceClass;
    // Classify by the code point containing this unit, so a surrogate
    // pair is one class and no motion can stop between its halves.
    int at = offset;
    if (QChar::isLowSurrogate(unitAt(at).unicode()) && at > 0
        && QChar::isHighSurrogate(unitAt(at - 1).unicode()))
        --at;
    const char32_t cp = cpAt(at);
    if (cp < 0x10000 && isSpaceUnit(char16_t(cp)))
        return SpaceClass;
    if (big)
        return WordClass;
    return cp < 128 && isWordUnit(char16_t(cp)) ? WordClass : 2;
}

char32_t VimEngine::cpAt(int pos) const
{
    const int at = clampPos(pos);
    if (at >= len())
        return 0;
    const QChar first = unitAt(at);
    if (QChar::isHighSurrogate(first.unicode()) && at + 1 < len()
        && QChar::isLowSurrogate(unitAt(at + 1).unicode()))
        return QChar::surrogateToUcs4(first, unitAt(at + 1));
    return first.unicode();
}

int VimEngine::cpForwardFrom(int pos) const
{
    const int at = clampPos(pos);
    if (at >= len())
        return len();
    if (QChar::isHighSurrogate(unitAt(at).unicode()) && at + 1 < len()
        && QChar::isLowSurrogate(unitAt(at + 1).unicode()))
        return at + 2;
    return at + 1;
}

int VimEngine::cpBackwardFrom(int pos) const
{
    const int at = clampPos(pos);
    if (at <= 0)
        return 0;
    if (QChar::isLowSurrogate(unitAt(at - 1).unicode()) && at >= 2
        && QChar::isHighSurrogate(unitAt(at - 2).unicode()))
        return at - 2;
    return at - 1;
}

namespace {

// Code points whose grapheme-breaking rules depend on context far from
// the cursor (ZWJ emoji sequences GB11, regional-indicator pairing
// GB12/13, Indic conjuncts GB9c, tag characters). A windowed finder
// starting mid-sequence segments these differently from a full-context
// sequential walk, so steps near them take the sequential path.
bool graphemeSensitive(char32_t cp)
{
    if (cp == 0x200D || cp == 0xFE0E || cp == 0xFE0F)
        return true;
    if (cp >= 0x1F000 && cp <= 0x1FAFF)
        return true;
    if (cp >= 0xE0020 && cp <= 0xE007F)
        return true;
    // Indic blocks where GB9c linker/consonant context matters.
    static constexpr char32_t indicRanges[][2] = {
        {0x0900, 0x0D7F}, {0x1000, 0x109F}, {0x1780, 0x17FF}, {0x1800, 0x18AF},
        {0x1A00, 0x1C4F}, {0xA980, 0xA9DF}, {0xAA60, 0xAA7F},
    };
    for (const auto &range : indicRanges) {
        if (cp >= range[0] && cp <= range[1])
            return true;
    }
    return false;
}

// Restart point for a sequential walk: an ASCII printable is a grapheme
// cluster start (GB9b Prepend sequences excepted, rejected below), and a
// full-line finder positioned there segments identically to a walk from
// the line start. Restarting a sliced substring is not equivalent.
int graphemeAnchorBefore(const Document &doc, int start, int at, bool strictBefore)
{
    const int limit = std::max(start, at - 8192);
    const int begin = strictBefore ? at - 1 : at;
    for (int i = std::min(begin, doc.length() - 1); i >= limit; --i) {
        const char32_t cp = doc.unitAt(i).unicode();
        if (cp < 0x20 || cp > 0x7E)
            continue;
        if (i > start) {
            const char32_t prev = doc.unitAt(i - 1).unicode();
            if ((prev >= 0x0600 && prev <= 0x0605) || prev == 0x06DD || prev == 0x070F
                || prev == 0x0890 || prev == 0x0891 || prev == 0x08E2)
                continue;
        }
        return i;
    }
    return start;
}

bool windowHasSensitive(const Document &doc, int from, int to)
{
    const QString text = doc.slice(from, to);
    for (int i = 0; i < text.size();) {
        char32_t cp = text.at(i).unicode();
        if (QChar::isHighSurrogate(text.at(i).unicode()) && i + 1 < text.size()
            && QChar::isLowSurrogate(text.at(i + 1).unicode())) {
            cp = QChar::surrogateToUcs4(text.at(i), text.at(i + 1));
            i += 2;
        } else {
            ++i;
        }
        if (graphemeSensitive(cp))
            return true;
    }
    return false;
}

} // namespace

int VimEngine::graphemeForwardFrom(int pos) const
{
    const int at = clampPos(pos);
    if (at >= len())
        return len();
    const int start = lineStartOf(at);
    const int end = lineEndOf(at);
    const int probeFrom = std::max(start, at - 256);
    const int probeTo = std::min(end, at + 256);
    if (windowHasSensitive(_doc, probeFrom, probeTo)) {
        // Sequential walk over the full line from a cluster-start anchor:
        // the reference segmentation without re-walking a plain prefix.
        const int anchor = graphemeAnchorBefore(_doc, start, at, false);
        const QString line = slice(start, end);
        QTextBoundaryFinder finder(QTextBoundaryFinder::Grapheme, line);
        finder.setPosition(anchor - start);
        int prev = anchor;
        for (int guard = 0; guard < line.size() + 2; ++guard) {
            if (!finder.toNextBoundary())
                return end;
            const int finderPos = int(finder.position());
            if (finderPos < 0 || finderPos > line.size())
                return end;
            const int boundary = start + finderPos;
            if (boundary > at)
                return std::min(end, boundary);
            if (boundary <= prev)
                break;
            prev = boundary;
        }
        return end;
    }
    // No context-sensitive code points near the caret: segmentation in
    // the window matches full context (all remaining rules are local to
    // the previous code point, which the window includes). Grow the
    // window only while the cluster reaches past its right edge.
    int span = 256;
    for (int attempt = 0; attempt < 24; ++attempt) {
        const int winStart = std::max(start, at - span);
        const int winEnd = std::min(end, at + span);
        const QString window = slice(winStart, winEnd);
        QTextBoundaryFinder finder(QTextBoundaryFinder::Grapheme, window);
        finder.setPosition(at - winStart);
        const bool found = finder.toNextBoundary();
        const int finderPos = int(finder.position());
        if (found && (finderPos < 0 || finderPos > window.size())) {
            if (winEnd >= end)
                return end;
            span *= 4;
            continue;
        }
        const int boundary = found ? winStart + finderPos : winEnd;
        if (boundary < winEnd || winEnd >= end)
            return std::min(end, boundary);
        span *= 4;
    }
    const QString line = slice(start, end);
    QTextBoundaryFinder finder(QTextBoundaryFinder::Grapheme, line);
    finder.setPosition(at - start);
    if (!finder.toNextBoundary())
        return end;
    const int finderPos = int(finder.position());
    return finderPos < 0 || finderPos > line.size() ? end : std::min(end, start + finderPos);
}

int VimEngine::graphemeBackwardFrom(int pos) const
{
    const int at = clampPos(pos);
    if (at <= 0)
        return 0;
    const int start = lineStartOf(at);
    const int end = lineEndOf(at);
    const int probeFrom = std::max(start, at - 256);
    const int probeTo = std::min(end, at + 256);
    if (windowHasSensitive(_doc, probeFrom, probeTo)) {
        const int anchor = graphemeAnchorBefore(_doc, start, at, true);
        const QString line = slice(start, end);
        QTextBoundaryFinder finder(QTextBoundaryFinder::Grapheme, line);
        finder.setPosition(anchor - start);
        int prev = anchor;
        for (int guard = 0; guard < line.size() + 2; ++guard) {
            const int boundary = start + int(finder.position());
            if (boundary >= at)
                return std::max(start, prev);
            prev = boundary;
            if (!finder.toNextBoundary())
                break;
            const int finderPos = int(finder.position());
            if (finderPos < 0 || finderPos > line.size())
                break;
        }
        return std::max(start, prev);
    }
    int span = 256;
    for (int attempt = 0; attempt < 24; ++attempt) {
        const int winStart = std::max(start, at - span);
        const int winEnd = std::min(end, at + span);
        const QString window = slice(winStart, winEnd);
        QTextBoundaryFinder finder(QTextBoundaryFinder::Grapheme, window);
        finder.setPosition(at - winStart);
        const bool found = finder.toPreviousBoundary();
        const int finderPos = int(finder.position());
        if (found && (finderPos < 0 || finderPos > window.size())) {
            if (winStart <= start)
                return start;
            span *= 4;
            continue;
        }
        const int boundary = found ? winStart + finderPos : winStart;
        if (boundary > winStart || winStart <= start)
            return std::max(start, boundary);
        span *= 4;
    }
    const QString line = slice(start, end);
    QTextBoundaryFinder finder(QTextBoundaryFinder::Grapheme, line);
    finder.setPosition(at - start);
    if (!finder.toPreviousBoundary())
        return start;
    const int finderPos = int(finder.position());
    return finderPos < 0 || finderPos > line.size() ? start : std::max(start, start + finderPos);
}

int VimEngine::graphemeAdvanceFrom(int pos, int count) const
{
    int at = clampPos(pos);
    for (int i = 0; i < count && at < len(); ++i) {
        const int next = graphemeForwardFrom(at);
        if (next <= at)
            break;
        at = next;
    }
    return at;
}

int VimEngine::wordForwardFrom(int at, int count, bool big) const
{
    CharWindow window(_doc);
    int p = clampPos(at);
    for (int n = 0; n < count && p < len(); ++n) {
        const int first = windowClassAt(window, p, big);
        if (first != SpaceClass) {
            while (p < len() && windowClassAt(window, p, big) == first)
                ++p;
        }
        while (p < len() && windowClassAt(window, p, big) == SpaceClass)
            ++p;
    }
    return p;
}

int VimEngine::wordBackwardFrom(int at, int count, bool big) const
{
    CharWindow window(_doc);
    int p = clampPos(at);
    for (int n = 0; n < count && p > 0; ++n) {
        --p;
        while (p > 0 && windowClassAt(window, p, big) == SpaceClass)
            --p;
        const int cls = windowClassAt(window, p, big);
        while (p > 0 && windowClassAt(window, p - 1, big) == cls)
            --p;
    }
    return p;
}

int VimEngine::wordEndFrom(int at, int count, bool big) const
{
    CharWindow window(_doc);
    int p = clampPos(at);
    for (int n = 0; n < count && p < len(); ++n) {
        const int startClass = windowClassAt(window, p, big);
        if (startClass != SpaceClass
            && (p + 1 >= len() || windowClassAt(window, p + 1, big) != startClass))
            ++p;
        while (p < len() && windowClassAt(window, p, big) == SpaceClass)
            ++p;
        if (p >= len())
            break;
        const int cls = windowClassAt(window, p, big);
        while (p + 1 < len() && windowClassAt(window, p + 1, big) == cls)
            ++p;
        if (n + 1 < count)
            ++p;
    }
    return p;
}

int VimEngine::previousWordEndFrom(int at, int count, bool big) const
{
    CharWindow window(_doc);
    int p = clampPos(at);
    for (int n = 0; n < count && p > 0; ++n) {
        --p;
        while (p > 0 && windowClassAt(window, p, big) == SpaceClass)
            --p;
        while (p > 0 && window.at(p) == QLatin1Char('\n'))
            --p;
        p = wordEndFrom(p, 1, big);
        if (n + 1 < count)
            p = std::max(0, p + 1);
    }
    return p;
}

int VimEngine::paragraphForwardFrom(int offset) const
{
    CharWindow window(_doc);
    int p = clampPos(offset);
    while (p < len() && window.at(p) != QLatin1Char('\n'))
        ++p;
    while (p < len()) {
        if (window.at(p) == QLatin1Char('\n')
            && (p + 1 >= len() || window.at(p + 1) == QLatin1Char('\n'))) {
            ++p;
            break;
        }
        ++p;
    }
    return std::min(len(), p);
}

int VimEngine::paragraphBackwardFrom(int offset) const
{
    CharWindow window(_doc);
    int p = std::max(0, clampPos(offset) - 1);
    while (p > 0 && window.at(p) == QLatin1Char('\n'))
        --p;
    while (p > 0 && window.at(p) != QLatin1Char('\n'))
        --p;
    if (p > 0)
        --p;
    while (p > 0 && window.at(p) == QLatin1Char('\n'))
        --p;
    return p;
}

int VimEngine::bracketForwardFrom(int offset, int count) const
{
    CharWindow window(_doc);
    static const QString brackets = QStringLiteral("()[]{}");
    int p = clampPos(offset);
    for (int n = 0; n < count; ++n) {
        ++p;
        while (p < len() && !brackets.contains(window.at(p)))
            ++p;
    }
    return std::min(p, len());
}

int VimEngine::bracketBackwardFrom(int offset, int count) const
{
    CharWindow window(_doc);
    static const QString brackets = QStringLiteral("()[]{}");
    int p = clampPos(offset);
    for (int n = 0; n < count; ++n) {
        --p;
        while (p > 0 && !brackets.contains(window.at(p)))
            --p;
    }
    return std::max(0, p);
}

int VimEngine::matchBracketAt(int offset) const
{
    const QString open = QStringLiteral("([{");
    const QString close = QStringLiteral(")]}");
    int p = clampPos(offset);
    while (p < len() && !open.contains(unitAt(p)) && !close.contains(unitAt(p)))
        ++p;
    if (p >= len())
        return offset;
    const QChar ch = unitAt(p);
    const bool isOpen = open.contains(ch);
    const QChar pair = isOpen ? close.at(open.indexOf(ch)) : open.at(close.indexOf(ch));
    int depth = 0;
    for (int i = p; i >= 0 && i < len(); i += isOpen ? 1 : -1) {
        if (unitAt(i) == ch) {
            ++depth;
        } else if (unitAt(i) == pair) {
            if (--depth == 0)
                return i;
        }
    }
    return offset;
}

QString VimEngine::wordUnderCursor() const
{
    if (len() == 0)
        return QString();
    int p = std::min(clampPos(_state.cursor), len() - 1);
    if (codeClassAt(p, false) != WordClass) {
        while (p < len() && codeClassAt(p, false) != WordClass)
            ++p;
    }
    const int start = wordBackwardFrom(p + 1, 1, false);
    int end = start;
    while (end < len() && codeClassAt(end, false) == WordClass)
        ++end;
    return slice(start, end);
}

std::optional<int> VimEngine::searchIn(const QString &query, int from, int direction,
                                         bool matchCase) const
{
    if (query.isEmpty())
        return std::nullopt;
    // A capital in the query asks for a case-sensitive scan (smartcase).
    const bool sensitive = matchCase || query.contains(QRegularExpression(QStringLiteral("[A-Z]")));
    if (direction >= 0) {
        const Document::Match found = _doc.findForward(query, sensitive, from);
        if (found.length > 0)
            return found.start;
        if (from > 0) {
            const Document::Match wrapped = _doc.findForward(query, sensitive, 0);
            if (wrapped.length > 0)
                return wrapped.start;
        }
        return std::nullopt;
    }
    const Document::Match before = _doc.findBackward(query, sensitive, from);
    if (before.length > 0)
        return before.start;
    if (from < len()) {
        const QVector<Document::Match> all = _doc.findAll(query, sensitive, INT_MAX);
        if (!all.isEmpty())
            return all.last().start;
    }
    return std::nullopt;
}

bool VimEngine::yankRange(int start, int end, bool linewise)
{
    const int a = clampPos(start);
    const int b = clampPos(end);
    if (b <= a)
        return false;
    const QString value = slice(a, b);
    _state.registerText = value;
    _state.registerLinewise = linewise;
    _state.registers[QStringLiteral("\"")] = value;
    _state.registers[QStringLiteral("0")] = value;
    if (!_state.registerName.isEmpty()) {
        const QString name = _state.registerName;
        const bool upper = name.size() == 1 && name.at(0) >= QLatin1Char('A')
            && name.at(0) <= QLatin1Char('Z');
        if (upper) {
            const QString lower = name.toLower();
            const QString prior = _state.registers.value(lower);
            _state.registers[lower] = prior + value;
            _state.registerText = _state.registers[lower];
        } else {
            _state.registers[name] = value;
        }
        _state.registerName.clear();
    }
    return true;
}

bool VimEngine::deleteRange(int start, int end)
{
    const int a = clampPos(start);
    const int b = clampPos(end);
    if (b <= a)
        return false;
    applySplice(a, b, QString());
    setTextCursor(a);
    return true;
}

bool VimEngine::pasteRegister(bool before, bool linewiseHint)
{
    const QString name = _state.registerName;
    QString lookup = name;
    if (name.size() == 1 && name.at(0) >= QLatin1Char('A') && name.at(0) <= QLatin1Char('Z'))
        lookup = name.toLower();
    const QString value = name.isEmpty() ? _state.registerText : _state.registers.value(lookup);
    _state.registerName.clear();
    if (value.isEmpty())
        return false;
    const bool asLinewise = name.isEmpty() ? linewiseHint
                                           : value.endsWith(QLatin1Char('\n'));
    if (asLinewise) {
        int at = _state.cursor;
        if (before) {
            at = lineStartOf(at);
        } else {
            const int end = lineEndOf(at);
            at = end < len() ? end + 1 : end;
        }
        QString body = value.endsWith(QLatin1Char('\n')) ? value : value + QLatin1Char('\n');
        QString insert = body;
        if (at == len() && len() > 0 && unitAt(len() - 1) != QLatin1Char('\n'))
            insert = QStringLiteral("\n") + body;
        const int cursorAt = at + (insert.size() - body.size());
        applySplice(at, at, insert);
        setTextCursor(cursorAt);
        return true;
    }
    const int at = before ? _state.cursor
                           : graphemeForwardFrom(_state.cursor);
    applySplice(at, at, value);
    setTextCursor(at);
    return true;
}

bool VimEngine::indentRange(int start, int end, bool outdent)
{
    const int firstLine = lineIndexOf(start);
    const int lastLine = lineIndexOf(std::max(start, end - 1));
    const int rangeStart = offsetAtLine1(firstLine + 1);
    const int rangeEnd = lineEndOf(offsetAtLine1(lastLine + 1));
    const QString original = slice(rangeStart, rangeEnd);
    QStringList lines = original.split(QLatin1Char('\n'));
    for (int i = 0; i < lines.size(); ++i) {
        if (outdent) {
            if (lines.at(i).startsWith(QLatin1Char(' ')))
                lines[i] = lines.at(i).sliced(1);
            if (lines.at(i).startsWith(QLatin1Char(' ')))
                lines[i] = lines.at(i).sliced(1);
        } else {
            lines[i] = QStringLiteral("  ") + lines.at(i);
        }
    }
    const QString next = lines.join(QLatin1Char('\n'));
    if (next == original)
        return false;
    applySplice(rangeStart, rangeEnd, next);
    setTextCursor(rangeStart);
    return true;
}

bool VimEngine::joinLines(int joins, bool withSpace)
{
    bool changed = false;
    for (int n = 0; n < joins; ++n) {
        const int end = lineEndOf(_state.cursor);
        if (end >= len())
            break;
        int next = end + 1;
        while (next < len() && (unitAt(next) == QLatin1Char(' ')
                                || unitAt(next) == QLatin1Char('\t')))
            ++next;
        const QString spacer = (withSpace && next < len()) ? QStringLiteral(" ") : QString();
        const bool spliced = applySplice(end, next, spacer);
        setTextCursor(end);
        if (!spliced)
            break;
        changed = true;
    }
    return changed;
}

QString VimEngine::transformCase(const QString &input, int mode) const
{
    // Per code point, with whole-string casing so expansions such as
    // ß→SS work the way they did in the JavaScript engine.
    QString out;
    out.reserve(input.size());
    for (int i = 0; i < input.size();) {
        int step = 1;
        if (QChar::isHighSurrogate(input.at(i).unicode()) && i + 1 < input.size()
            && QChar::isLowSurrogate(input.at(i + 1).unicode()))
            step = 2;
        const QString part = input.sliced(i, step);
        if (mode > 0)
            out += part.toUpper();
        else if (mode == 0)
            out += part.toLower();
        else
            out += (part == part.toLower()) ? part.toUpper() : part.toLower();
        i += step;
    }
    return out;
}

std::optional<VimEngine::Motion> VimEngine::motion(const QString &key)
{
    const int at = _state.cursor;
    const int count = countOf();
    int pos = at;
    bool linewise = false;
    bool inclusive = false;
    // Motions only compute a target plus the linewise/inclusive
    // flags an operator needs; they never edit. Counts repeat
    // the step (per grapheme for h/l, per line for j/k). A lone
    // `g` returns no motion: pendingKey owns gg, while G below
    // is the linewise end-of-document motion.

    if (key == QLatin1String("h") || key == QLatin1String("Left")) {
        for (int i = 0; i < count; ++i) {
            const int prev = graphemeBackwardFrom(pos);
            if (prev < pos && prev >= lineStartOf(pos))
                pos = prev;
            else
                break;
        }
    } else if (key == QLatin1String("l") || key == QLatin1String("Right")) {
        for (int i = 0; i < count; ++i) {
            const int next = graphemeForwardFrom(pos);
            if (next > pos && next <= lineEndOf(pos))
                pos = next;
            else
                break;
        }
    } else if (key == QLatin1String("j") || key == QLatin1String("Down")) {
        if (_state.desiredColumn < 0)
            _state.desiredColumn = columnOf(at);
        const int target = std::clamp(lineIndexOf(at) + 1 + count, 1, _doc.lineCount());
        const int lineStart = offsetAtLine1(target);
        pos = std::min(lineEndOf(lineStart), lineStart + std::max(0, _state.desiredColumn));
        linewise = true;
    } else if (key == QLatin1String("k") || key == QLatin1String("Up")) {
        if (_state.desiredColumn < 0)
            _state.desiredColumn = columnOf(at);
        const int target = std::clamp(lineIndexOf(at) + 1 - count, 1, _doc.lineCount());
        const int lineStart = offsetAtLine1(target);
        pos = std::min(lineEndOf(lineStart), lineStart + std::max(0, _state.desiredColumn));
        linewise = true;
    } else if (key == QLatin1String("0") || key == QLatin1String("Home")) {
        pos = lineStartOf(at);
    } else if (key == QLatin1String("^")) {
        pos = firstNonBlankOf(at);
    } else if (key == QLatin1String("$") || key == QLatin1String("End")) {
        pos = lineEndOf(at);
        if (pos > lineStartOf(at))
            --pos;
        inclusive = true;
    } else if (key == QLatin1String("w")) {
        pos = wordForwardFrom(at, count, false);
    } else if (key == QLatin1String("W")) {
        pos = wordForwardFrom(at, count, true);
    } else if (key == QLatin1String("b")) {
        pos = wordBackwardFrom(at, count, false);
    } else if (key == QLatin1String("B")) {
        pos = wordBackwardFrom(at, count, true);
    } else if (key == QLatin1String("e")) {
        pos = wordEndFrom(at, count, false);
        inclusive = true;
    } else if (key == QLatin1String("E")) {
        pos = wordEndFrom(at, count, true);
        inclusive = true;
    } else if (key == QLatin1String("g")) {
        return std::nullopt;
    } else if (key == QLatin1String("G")) {
        const int line = _state.count.isEmpty() ? _doc.lineCount() : count;
        pos = firstNonBlankOf(offsetAtLine1(line));
        linewise = true;
    } else if (key == QLatin1String("{")) {
        pos = bracketBackwardFrom(at, count);
    } else if (key == QLatin1String("}")) {
        pos = bracketForwardFrom(at, count);
    } else if (key == QLatin1String("[")) {
        pos = paragraphBackwardFrom(at);
    } else if (key == QLatin1String("]")) {
        pos = paragraphForwardFrom(at);
    } else if (key == QLatin1String("%")) {
        pos = matchBracketAt(at);
        inclusive = true;
    } else if (key == QLatin1String("PageDown") || key == QLatin1String("C-f")) {
        if (_state.desiredColumn < 0)
            _state.desiredColumn = columnOf(at);
        const int rows = std::max(1, _state.viewBottomLine - _state.viewTopLine);
        const int target = std::clamp(lineIndexOf(at) + 1 + rows, 1, _doc.lineCount());
        const int lineStart = offsetAtLine1(target);
        pos = std::min(lineEndOf(lineStart), lineStart + std::max(0, _state.desiredColumn));
        linewise = true;
    } else if (key == QLatin1String("PageUp") || key == QLatin1String("C-b")) {
        if (_state.desiredColumn < 0)
            _state.desiredColumn = columnOf(at);
        const int rows = std::max(1, _state.viewBottomLine - _state.viewTopLine);
        const int target = std::clamp(lineIndexOf(at) + 1 - rows, 1, _doc.lineCount());
        const int lineStart = offsetAtLine1(target);
        pos = std::min(lineEndOf(lineStart), lineStart + std::max(0, _state.desiredColumn));
        linewise = true;
    } else if (key == QLatin1String("H")) {
        pos = firstNonBlankOf(offsetAtLine1(_state.viewTopLine));
        linewise = true;
    } else if (key == QLatin1String("M")) {
        pos = firstNonBlankOf(offsetAtLine1((_state.viewTopLine + _state.viewBottomLine) / 2));
        linewise = true;
    } else if (key == QLatin1String("L")) {
        pos = firstNonBlankOf(offsetAtLine1(_state.viewBottomLine));
        linewise = true;
    } else {
        return std::nullopt;
    }

    if (key != QLatin1String("j") && key != QLatin1String("k") && key != QLatin1String("Down")
        && key != QLatin1String("Up") && key != QLatin1String("PageDown")
        && key != QLatin1String("PageUp") && key != QLatin1String("C-f")
        && key != QLatin1String("C-b"))
        _state.desiredColumn = -1;
    clearCount();
    return Motion{clampPos(pos), linewise, inclusive};
}

std::optional<VimEngine::Motion> VimEngine::findCharacter(const QString &key,
                                                            const QString &character,
                                                            int count, int from)
{
    const int lineStartAt = lineStartOf(_state.cursor);
    const int lineEndAt = lineEndOf(_state.cursor);
    const bool forward = key == QLatin1String("f") || key == QLatin1String("t");
    const char32_t target = character.isEmpty() ? 0 : [&character]() {
        if (character.size() > 1 && QChar::isHighSurrogate(character.at(0).unicode())
            && QChar::isLowSurrogate(character.at(1).unicode()))
            return QChar::surrogateToUcs4(character.at(0), character.at(1));
        return char32_t(character.at(0).unicode());
    }();
    int at = clampPos(from);
    int found = -1;
    for (int n = 0; n < count; ++n) {
        found = -1;
        at = forward ? cpForwardFrom(at) : cpBackwardFrom(at);
        while (at >= lineStartAt && at <= lineEndAt) {
            if (at >= 0 && at < len() && cpAt(at) == target) {
                found = at;
                break;
            }
            at = forward ? cpForwardFrom(at) : cpBackwardFrom(at);
            if (at == lineStartAt - 1 || at == lineEndAt + 1)
                break;
        }
        if (found < 0) {
            // A failed search still consumed the count the user typed.
            clearCount();
            return std::nullopt;
        }
    }
    const int destination = key == QLatin1String("t") ? cpBackwardFrom(found)
        : key == QLatin1String("T") ? cpForwardFrom(found) : found;
    _state.cursor = destination;
    _state.desiredColumn = -1;
    clearCount();
    return Motion{clampPos(destination), false,
                  key == QLatin1String("f") || key == QLatin1String("F")};
}

VimEngine::Range VimEngine::rangeForMotion(int start, const Motion &motionValue,
                                             bool linewiseOverride)
{
    int a = start;
    int b = motionValue.pos;
    const bool linewise = linewiseOverride || motionValue.linewise;
    if (linewise) {
        a = lineStartOf(std::min(a, b));
        const int last = lineEndOf(std::max(a, b));
        b = last < len() ? last + 1 : last;
    } else {
        if (b < a)
            std::swap(a, b);
        if (motionValue.inclusive)
            b = std::min(len(), b + 1);
    }
    return {clampPos(a), clampPos(b), linewise};
}

VimEngine::Range VimEngine::lineRangeOf(int firstLine0, int lastLine0)
{
    const int a = std::clamp(firstLine0, 0, _doc.lineCount() - 1);
    const int b = std::clamp(lastLine0, 0, _doc.lineCount() - 1);
    const int start = offsetAtLine1(a + 1);
    const int end = lineEndOf(offsetAtLine1(b + 1));
    return {start, end < len() ? end + 1 : end, false};
}

bool VimEngine::applyOperator(const QString &key, int start, int end, bool linewise)
{
    const int a = clampPos(start);
    const int b = clampPos(end);
    if (b <= a && key != QLatin1String("c") && key != QLatin1String("s"))
        return false;
    if (key == QLatin1String("y")) {
        yankRange(a, b, linewise);
        _state.clipboard = slice(a, b);
        _state.yankSerial += 1;
        _state.cursor = a;
        return false;
    }
    if (key == QLatin1String("d")) {
        yankRange(a, b, linewise);
        return deleteRange(a, b);
    }
    if (key == QLatin1String("c")) {
        yankRange(a, b, linewise);
        deleteRange(a, b);
        _state.mode = VimState::Mode::Insert;
        _state.cursor = a;
        _state.message = QStringLiteral("-- INSERT --");
        return true;
    }
    if (key == QLatin1String(">") || key == QLatin1String("<")) {
        return indentRange(a, b, key == QLatin1String("<"));
    }
    if (key == QLatin1String("gu") || key == QLatin1String("gU") || key == QLatin1String("g~")) {
        const int mode = key == QLatin1String("gU") ? 1 : key == QLatin1String("gu") ? 0 : -1;
        const QString before = slice(a, b);
        const QString after = transformCase(before, mode);
        if (after == before)
            return false;
        applySplice(a, b, after);
        setTextCursor(a);
        return true;
    }
    return false;
}

std::optional<VimResult> VimEngine::operatorKey(const QString &key)
{
    if (key == QLatin1String("Escape")) {
        _state.op.clear();
        _state.pending.clear();
        clearCount();
        return std::nullopt;
    }
    if (key == QLatin1String("i") || key == QLatin1String("a")) {
        _state.pending = QStringLiteral("textObject");
        _state.pendingArg = key;
        return std::nullopt;
    }
    if (startsWithDigitCountKey(key) || (key == QLatin1String("0") && !_state.count.isEmpty())) {
        _state.count += key;
        return std::nullopt;
    }
    if (key == QLatin1String("g")
        && (_state.op == QLatin1String("gu") || _state.op == QLatin1String("gU")
            || _state.op == QLatin1String("g~")))
        return std::nullopt;
    if (key == QLatin1String("g")) {
        _state.pending = QStringLiteral("operatorG");
        return std::nullopt;
    }
    const int count = countOf();
    Range range;
    const QString lastChar = _state.op.sliced(_state.op.size() - 1);
    if (key == lastChar) {
        const int line = lineIndexOf(_state.cursor);
        const int last = line + count * _state.opCount - 1;
        if (_state.op == QLatin1String("c")) {
            range = {lineStartOf(offsetAtLine1(line + 1)),
                     lineEndOf(offsetAtLine1(last + 1)), true};
        } else {
            range = lineRangeOf(line, last);
            range.linewise = true;
        }
    } else {
        const auto m = motion(key);
        if (!m) {
            _state.op.clear();
            clearCount();
            return std::nullopt;
        }
        range = rangeForMotion(_state.cursor, *m);
    }
    const QString op = _state.op;
    const int start = range.start;
    const bool changed = applyOperator(op, range.start, range.end, range.linewise);
    _state.op.clear();
    clearCount();
    _state.pending.clear();
    _state.opCount = 1;
    _state.anchor = start;
    if (_state.mode != VimState::Mode::Insert)
        normaliseCursor();
    return finish(changed);
}

std::optional<VimEngine::Range> VimEngine::textObject(bool around, const QString &key)
{
    int start = _state.cursor;
    int end = _state.cursor;
    if (key == QLatin1String("w")) {
        if (len() == 0)
            return std::nullopt;
        const int cls = codeClassAt(_state.cursor, false);
        if (cls == SpaceClass) {
            while (start > 0 && codeClassAt(start - 1, false) == SpaceClass)
                --start;
            while (end < len() && codeClassAt(end, false) == SpaceClass)
                ++end;
            if (around) {
                while (end < len() && codeClassAt(end, false) != SpaceClass)
                    ++end;
            }
        } else {
            while (start > 0 && codeClassAt(start - 1, false) == cls)
                --start;
            while (end < len() && codeClassAt(end, false) == cls)
                ++end;
            if (around) {
                while (end < len() && codeClassAt(end, false) == SpaceClass)
                    ++end;
            }
        }
    } else if (key == QLatin1String("p")) {
        int first = lineStartOf(_state.cursor);
        start = first;
        if (around) {
            while (start > 0 && unitAt(start - 1) == QLatin1Char('\n')
                   && start - 1 > 0 && unitAt(start - 2) == QLatin1Char('\n'))
                --start;
        }
        while (end < len()) {
            const int nl = _doc.offsetOfNewline(lineIndexOf(end) + 1);
            if (nl < 0) {
                end = len();
                break;
            }
            if (nl + 1 < len() && unitAt(nl + 1) == QLatin1Char('\n')) {
                end = around ? nl + 2 : nl;
                break;
            }
            end = nl + 1;
        }
        if (end == _state.cursor)
            end = len();
    } else {
        const QHash<QString, QString> pairs{{QStringLiteral("\""), QStringLiteral("\"")},
                                            {QStringLiteral("'"), QStringLiteral("'")},
                                            {QStringLiteral("`"), QStringLiteral("`")},
                                            {QStringLiteral("("), QStringLiteral(")")},
                                            {QStringLiteral("["), QStringLiteral("]")},
                                            {QStringLiteral("{"), QStringLiteral("}")},
                                            {QStringLiteral("<"), QStringLiteral(">")}};
        const QString open = key == QLatin1String("(") ? QStringLiteral("(")
            : key == QLatin1String("[") ? QStringLiteral("[")
            : key == QLatin1String("{") ? QStringLiteral("{") : key;
        if (!pairs.contains(open))
            return std::nullopt;
        const QChar closeCh = pairs.value(open).at(0);
        const QChar openCh = open.at(0);
        int left = _state.cursor;
        while (left >= 0 && unitAt(left) != openCh)
            --left;
        int right = _state.cursor;
        while (right < len() && unitAt(right) != closeCh)
            ++right;
        if (left < 0 || right >= len())
            return std::nullopt;
        start = around ? left : left + 1;
        end = around ? right + 1 : right;
    }
    return Range{clampPos(start), clampPos(end), false};
}

std::optional<VimResult> VimEngine::applyTextObject(bool around, const QString &key)
{
    const auto range = textObject(around, key);
    if (!range || range->end <= range->start) {
        _state.op.clear();
        _state.pending.clear();
        clearCount();
        return std::nullopt;
    }
    const bool changed = applyOperator(_state.op, range->start, range->end, range->linewise);
    _state.op.clear();
    _state.pending.clear();
    clearCount();
    _state.opCount = 1;
    if (_state.mode != VimState::Mode::Insert)
        normaliseCursor();
    return finish(changed);
}

VimResult VimEngine::enterInsert(const QString &command)
{
    const int at = _state.cursor;
    int target = at;
    bool spliced = false;
    if (command == QLatin1String("a")) {
        target = std::min(lineEndOf(at), at + 1);
    } else if (command == QLatin1String("I")) {
        target = firstNonBlankOf(at);
    } else if (command == QLatin1String("A")) {
        target = lineEndOf(at);
    } else if (command == QLatin1String("o")) {
        const int end = lineEndOf(at);
        spliced = applySplice(end, end, QStringLiteral("\n"));
        setTextCursor(end + 1);
        target = _state.cursor;
    } else if (command == QLatin1String("O")) {
        const int start = lineStartOf(at);
        const QString prefix = (start > 0 || len() > 0) ? QStringLiteral("\n") : QString();
        spliced = applySplice(start, start, prefix);
        setTextCursor(start);
        target = start;
    }
    _state.mode = VimState::Mode::Insert;
    _state.replace = false;
    _state.anchor = target;
    _state.cursor = target;
    _state.desiredColumn = -1;
    clearCount();
    _state.message = QStringLiteral("-- INSERT --");
    return finish(spliced);
}

VimResult VimEngine::insertEscapeResult()
{
    _state.mode = VimState::Mode::Normal;
    _state.replace = false;
    _state.anchor = _state.cursor;
    normaliseCursor();
    _state.desiredColumn = -1;
    _state.message.clear();
    return finish(false);
}

VimEngine::Range VimEngine::visualRangeOf() const
{
    int start = std::min(_state.anchor, _state.cursor);
    int end = std::max(_state.anchor, _state.cursor);
    start = clampPos(start);
    end = clampPos(end);
    if (_state.mode == VimState::Mode::VisualLine) {
        start = lineStartOf(start);
        const int last = lineEndOf(end);
        end = last < len() ? last + 1 : last;
    } else {
        end = std::min(len(), end + 1);
    }
    return {start, end, _state.mode == VimState::Mode::VisualLine};
}

std::optional<VimResult> VimEngine::visualKey(const QString &key)
{
    if (key == QLatin1String("v") || key == QLatin1String("V")) {
        _state.mode = VimState::Mode::Normal;
        _state.anchor = _state.cursor;
        _state.message.clear();
        return finish(false);
    }
    if (key == QLatin1String("o")) {
        std::swap(_state.anchor, _state.cursor);
        return finish(false);
    }
    if (key == QLatin1String("x") || key == QLatin1String("d")) {
        const Range range = visualRangeOf();
        yankRange(range.start, range.end, _state.mode == VimState::Mode::VisualLine);
        deleteRange(range.start, range.end);
        _state.mode = VimState::Mode::Normal;
        _state.anchor = _state.cursor;
        normaliseCursor();
        return finish(true);
    }
    if (key == QLatin1String("y")) {
        const Range range = visualRangeOf();
        yankRange(range.start, range.end, _state.mode == VimState::Mode::VisualLine);
        _state.clipboard = slice(range.start, range.end);
        _state.yankSerial += 1;
        _state.cursor = range.start;
        _state.mode = VimState::Mode::Normal;
        _state.anchor = _state.cursor;
        return finish(false);
    }
    if (key == QLatin1String("c")) {
        const Range range = visualRangeOf();
        yankRange(range.start, range.end, _state.mode == VimState::Mode::VisualLine);
        deleteRange(range.start, range.end);
        _state.mode = VimState::Mode::Insert;
        _state.cursor = range.start;
        _state.anchor = _state.cursor;
        _state.message = QStringLiteral("-- INSERT --");
        return finish(true);
    }
    if (key == QLatin1String("~") || key == QLatin1String("u") || key == QLatin1String("U")) {
        const Range range = visualRangeOf();
        const int mode = key == QLatin1String("U") ? 1 : key == QLatin1String("u") ? 0 : -1;
        const QString after = transformCase(slice(range.start, range.end), mode);
        applySplice(range.start, range.end, after);
        setTextCursor(range.start);
        _state.mode = VimState::Mode::Normal;
        _state.anchor = _state.cursor;
        return finish(true);
    }
    if (key == QLatin1String(">") || key == QLatin1String("<")) {
        const Range range = visualRangeOf();
        const bool changed = indentRange(range.start, range.end, key == QLatin1String("<"));
        _state.mode = VimState::Mode::Normal;
        _state.anchor = _state.cursor;
        return finish(changed);
    }
    if (key == QLatin1String("J")) {
        const Range range = visualRangeOf();
        const QString original = slice(range.start, range.end);
        QString joined;
        joined.reserve(original.size());
        for (int i = 0, step = 1; i < original.size(); i += step) {
            step = 1;
            if (original.at(i) == QLatin1Char('\n')) {
                joined += QLatin1Char(' ');
                int skipped = 0;
                while (i + 1 + skipped < original.size()
                       && isSpaceUnit(original.at(i + 1 + skipped).unicode()))
                    ++skipped;
                step = 1 + skipped;
            } else {
                joined += original.at(i);
            }
        }
        applySplice(range.start, range.end, joined);
        setTextCursor(range.start);
        _state.mode = VimState::Mode::Normal;
        _state.anchor = _state.cursor;
        return finish(joined != original);
    }
    const auto m = motion(key);
    if (!m)
        return std::nullopt;
    _state.cursor = m->pos;
    return finish(false);
}

VimResult VimEngine::startCommand(const QString &prefix)
{
    _state.mode = VimState::Mode::Command;
    _state.commandPrefix = prefix;
    _state.command.clear();
    _state.commandCursor = 0;
    _state.op.clear();
    _state.pending.clear();
    clearCount();
    return finish(false);
}

std::optional<VimResult> VimEngine::substitute(const QString &command)
{
    // Grammar: [range]s<delim>pattern<delim>replacement<delim>[flags].
    // The pattern is a regular expression over each affected line; the
    // replacement is literal text.
    QString rangePart;
    int index = 0;
    if (command.startsWith(QLatin1Char('%'))) {
        rangePart = QStringLiteral("%");
        index = 1;
    } else {
        while (index < command.size() && command.at(index).isDigit())
            ++index;
        if (index > 0 && index < command.size() && command.at(index) == QLatin1Char(',')) {
            ++index;
            while (index < command.size() && command.at(index).isDigit())
                ++index;
        }
        rangePart = command.sliced(0, index);
    }
    if (index + 1 >= command.size() || command.at(index) != QLatin1Char('s'))
        return std::nullopt;
    ++index;
    if (index >= command.size())
        return std::nullopt;
    const QChar delimiter = command.at(index);
    if (delimiter.isLetterOrNumber() || delimiter == QLatin1Char('\\'))
        return std::nullopt;
    ++index;
    QStringList parts;
    QString current;
    for (int step = 1; index < command.size(); index += step) {
        step = 1;
        const QChar ch = command.at(index);
        if (ch == QLatin1Char('\\') && index + 1 < command.size()) {
            current += ch;
            current += command.at(index + 1);
            step = 2;
        } else if (ch == delimiter) {
            parts.append(current);
            current.clear();
        } else {
            current += ch;
        }
    }
    parts.append(current);
    if (parts.size() < 2)
        return std::nullopt;
    const QString patternText = parts.at(0).isEmpty() ? _state.lastSearch : parts.at(0);
    if (patternText.isEmpty()) {
        _state.message = QStringLiteral("E35: No previous regular expression");
        return finish(false);
    }
    const QString replacement = parts.at(1);
    QString flags;
    if (parts.size() > 2) {
        for (const QChar ch : parts.at(2)) {
            if (ch == QLatin1Char('g') || ch == QLatin1Char('i'))
                flags += ch;
        }
    }
    std::wregex expression;
    try {
        auto mode = std::regex_constants::ECMAScript;
        if (flags.contains(QLatin1Char('i')))
            mode |= std::regex_constants::icase;
        expression = std::wregex(toWideText(patternText), mode);
    } catch (const std::regex_error &) {
        _state.message = QStringLiteral("E486: Pattern not found: ") + patternText;
        return finish(false);
    }
    const bool global = flags.contains(QLatin1Char('g'));
    const int lineCount = _doc.lineCount();
    int first = lineIndexOf(_state.cursor);
    int last = first;
    if (rangePart == QLatin1String("%")) {
        first = 0;
        last = lineCount - 1;
    } else if (!rangePart.isEmpty()) {
        const QStringList bounds = rangePart.split(QLatin1Char(','));
        first = std::clamp(bounds.at(0).toInt() - 1, 0, lineCount - 1);
        last = std::clamp((bounds.size() > 1 ? bounds.at(1) : bounds.at(0)).toInt() - 1,
                          0, lineCount - 1);
    }
    const int rangeStart = offsetAtLine1(first + 1);
    const int rangeEnd = lineEndOf(offsetAtLine1(last + 1));
    QStringList lines = slice(rangeStart, rangeEnd).split(QLatin1Char('\n'));
    const std::wstring replacementStd = toWideText(replacement);
    int changed = 0;
    for (QString &line : lines) {
        const std::wstring text = toWideText(line);
        std::wstring out;
        std::wstring::size_type at = 0;
        bool matched = false;
        while (true) {
            std::wsmatch match;
            const auto begin = text.cbegin() + static_cast<long>(at);
            if (!std::regex_search(begin, text.cend(), match, expression))
                break;
            matched = true;
            ++changed;
            out.append(text.substr(at, size_t(match.position(0))));
            out.append(replacementStd);
            at += size_t(match.position(0) + match.length(0));
            if (!global)
                break;
            if (match.length(0) == 0) {
                if (at < text.size())
                    out.append(text.substr(at++, 1));
                else
                    break;
            }
        }
        if (matched) {
            out.append(text.substr(at));
            line = fromWideText(out);
        }
    }
    if (changed == 0) {
        _state.message = QStringLiteral("E486: Pattern not found: ") + patternText;
        return finish(false);
    }
    applySplice(rangeStart, rangeEnd, lines.join(QLatin1Char('\n')));
    _state.cursor = firstNonBlankOf(rangeStart);
    _state.message = QStringLiteral("%1 %2").arg(changed)
                         .arg(changed == 1 ? QStringLiteral("substitution")
                                           : QStringLiteral("substitutions"));
    return finish(true);
}

VimResult VimEngine::searchAccept(bool backward)
{
    const QString query = _state.command;
    if (query.isEmpty()) {
        _state.message = QStringLiteral("E35: No previous regular expression");
        return finish(false);
    }
    const int direction = backward ? -1 : 1;
    const auto at = searchIn(query, direction > 0 ? _state.cursor + 1 : _state.cursor,
                             direction, false);
    _state.lastSearch = query;
    _state.lastSearchDirection = direction;
    _state.mode = VimState::Mode::Normal;
    _state.command.clear();
    _state.commandCursor = 0;
    if (!at) {
        _state.message = QStringLiteral("E486: Pattern not found: ") + query;
        return finish(false);
    }
    _state.highlightSearch = query;
    _state.cursor = *at;
    _state.anchor = *at;
    _state.message = QStringLiteral("%1%2").arg(direction > 0 ? QLatin1Char('/') : QLatin1Char('?'), query);
    return finish(false);
}

VimResult VimEngine::repeatSearch(bool backward)
{
    if (_state.lastSearch.isEmpty()) {
        _state.message = QStringLiteral("E35: No previous regular expression");
        return finish(false);
    }
    int direction = _state.lastSearchDirection;
    if (backward)
        direction = -direction;
    const int times = std::min(countOf(), len() + 1);
    int moved = 0;
    for (int i = 0; i < times; ++i) {
        const auto at = searchIn(_state.lastSearch,
                                 direction > 0 ? _state.cursor + 1 : _state.cursor,
                                 direction, false);
        if (!at)
            break;
        _state.cursor = *at;
        ++moved;
    }
    if (moved == 0) {
        _state.message = QStringLiteral("E486: Pattern not found: ") + _state.lastSearch;
        return finish(false);
    }
    _state.anchor = _state.cursor;
    _state.highlightSearch = _state.lastSearch;
    _state.message = QStringLiteral("%1%2").arg(direction > 0 ? QLatin1Char('/') : QLatin1Char('?'),
                                                 _state.lastSearch);
    return finish(false);
}

VimResult VimEngine::executeCommand()
{
    const QString command = _state.command.trimmed();
    const QString prefix = _state.commandPrefix;
    _state.command.clear();
    _state.commandCursor = 0;
    _state.mode = VimState::Mode::Normal;

    // The command line is consumed exactly once, here: search
    // prefixes run a search and remember it as lastSearch, a
    // bare number is a goto-line, and substitute heads delegate
    // to substitute(). File actions (w/q/wq) are returned as
    // VimAction values for the service layer to perform, never
    // against the document directly.
    if (prefix == QLatin1String("/") || prefix == QLatin1String("?")) {
        if (command.isEmpty())
            return finish(false);
        _state.commandCursor = command.size();
        const int direction = prefix == QLatin1String("/") ? 1 : -1;
        const auto at = searchIn(command, direction > 0 ? _state.cursor + 1 : _state.cursor,
                                 direction, false);
        _state.lastSearch = command;
        _state.lastSearchDirection = direction;
        if (!at) {
            _state.message = QStringLiteral("E486: Pattern not found: ") + command;
            return finish(false);
        }
        _state.highlightSearch = command;
        _state.cursor = *at;
        _state.anchor = *at;
        _state.message = prefix + command;
        return finish(false);
    }

    static const QRegularExpression numericOnly(QStringLiteral("^\\d+$"));
    if (numericOnly.match(command).hasMatch()) {
        _state.cursor = firstNonBlankOf(offsetAtLine1(command.toInt()));
        return finish(false);
    }
    static const QRegularExpression substituteHead(
        QStringLiteral("^(%|\\d+(?:,\\d+)?)?s([^A-Za-z0-9\\\\])"));
    if (substituteHead.match(command).hasMatch()) {
        const auto replaced = substitute(command);
        if (replaced)
            return *replaced;
    }
    const auto action = [this](const QString &type) {
        VimResult result = finish(false);
        result.action = VimAction{type};
        return result;
    };
    if (command == QLatin1String("w") || command == QLatin1String("write"))
        return action(QStringLiteral("save"));
    if (command.startsWith(QStringLiteral("w ")) || command.startsWith(QStringLiteral("write "))) {
        VimResult result = action(QStringLiteral("saveAs"));
        result.action->path = command.sliced(command.indexOf(QLatin1Char(' ')) + 1).trimmed();
        return result;
    }
    if (command == QLatin1String("q") || command == QLatin1String("quit")
        || command == QLatin1String("qa") || command == QLatin1String("qall")) {
        VimResult result = action(QStringLiteral("quit"));
        result.action->force = false;
        return result;
    }
    if (command == QLatin1String("q!") || command == QLatin1String("quit!")
        || command == QLatin1String("qa!") || command == QLatin1String("qall!")) {
        VimResult result = action(QStringLiteral("quit"));
        result.action->force = true;
        return result;
    }
    if (command == QLatin1String("wq") || command == QLatin1String("x")
        || command == QLatin1String("xit"))
        return action(QStringLiteral("saveQuit"));
    if (command.startsWith(QStringLiteral("e ")) || command.startsWith(QStringLiteral("edit "))) {
        VimResult result = action(QStringLiteral("open"));
        result.action->path = command.sliced(command.indexOf(QLatin1Char(' ')) + 1).trimmed();
        return result;
    }
    if (command.startsWith(QStringLiteral("set "))) {
        const QString option = command.sliced(4).trimmed();
        static const QRegularExpression numericOption(
            QStringLiteral("^(scrolloff|so|undolevels|ul)=(\\d+)$"));
        const QRegularExpressionMatch numeric = numericOption.match(option);
        if (numeric.hasMatch()) {
            const QString raw = numeric.captured(1);
            const QString name = raw == QLatin1String("so") ? QStringLiteral("scrolloff")
                : raw == QLatin1String("ul") ? QStringLiteral("undolevels") : raw;
            const int high = name == QLatin1String("scrolloff") ? 50 : 500;
            VimResult result = action(QStringLiteral("option"));
            result.action->name = name;
            result.action->value = std::clamp(numeric.captured(2).toInt(), 0, high);
            return result;
        }
        static const QHash<QString, QPair<QString, bool>> toggles{
            {QStringLiteral("number"), {QStringLiteral("lineNumbers"), true}},
            {QStringLiteral("nonumber"), {QStringLiteral("lineNumbers"), false}},
            {QStringLiteral("wrap"), {QStringLiteral("wrap"), true}},
            {QStringLiteral("nowrap"), {QStringLiteral("wrap"), false}},
            {QStringLiteral("list"), {QStringLiteral("ruledLines"), true}},
            {QStringLiteral("nolist"), {QStringLiteral("ruledLines"), false}},
            {QStringLiteral("cursorline"), {QStringLiteral("cursorLine"), true}},
            {QStringLiteral("nocursorline"), {QStringLiteral("cursorLine"), false}}};
        if (toggles.contains(option)) {
            VimResult result = action(QStringLiteral("option"));
            result.action->name = toggles.value(option).first;
            result.action->value = toggles.value(option).second;
            return result;
        }
        _state.message = QStringLiteral("E518: Unknown option: ") + option;
        return finish(false);
    }
    if (command == QLatin1String("noh") || command == QLatin1String("nohlsearch")) {
        _state.highlightSearch.clear();
        _state.message.clear();
        return finish(false);
    }
    _state.message = QStringLiteral("E492: Not an editor command: ") + command;
    return finish(false);
}

std::optional<VimResult> VimEngine::normalKey(const QString &key)
{
    // One-key normal commands live here. Keys that need a second
    // key (operators, r, Z, register ", g prefix, f/F/t/T find)
    // record state and return nullopt so press() routes the next
    // key to pendingKey/operatorKey instead of treating it as a
    // fresh command. Motion-only keys fall through below.
    if (key == QLatin1String("i") || key == QLatin1String("a") || key == QLatin1String("I")
        || key == QLatin1String("A") || key == QLatin1String("o") || key == QLatin1String("O"))
        return enterInsert(key);
    if (key == QLatin1String("R")) {
        _state.mode = VimState::Mode::Insert;
        _state.replace = true;
        _state.message = QStringLiteral("-- REPLACE --");
        return finish(false);
    }
    if (key == QLatin1String(":"))
        return startCommand(QStringLiteral(":"));
    if (key == QLatin1String("/") || key == QLatin1String("?"))
        return startCommand(key);
    if (key == QLatin1String("v")) {
        _state.mode = VimState::Mode::Visual;
        _state.anchor = _state.cursor;
        _state.message = QStringLiteral("-- VISUAL --");
        return finish(false);
    }
    if (key == QLatin1String("V")) {
        _state.mode = VimState::Mode::VisualLine;
        _state.anchor = _state.cursor;
        _state.message = QStringLiteral("-- VISUAL LINE --");
        return finish(false);
    }
    if (key == QLatin1String("u")) {
        VimResult result = finish(false);
        result.action = VimAction{QStringLiteral("undo")};
        result.action->count = countOf();
        clearCount();
        return result;
    }
    if (key == QLatin1String("C-r") || key == QLatin1String("C-R")) {
        VimResult result = finish(false);
        result.action = VimAction{QStringLiteral("redo")};
        result.action->count = countOf();
        clearCount();
        return result;
    }
    if (key == QLatin1String("n") || key == QLatin1String("N"))
        return repeatSearch(key == QLatin1String("N"));
    if (key == QLatin1String("Enter") || key == QLatin1String("S-Enter"))
        return repeatSearch(key == QLatin1String("S-Enter"));
    if (key == QLatin1String("*") || key == QLatin1String("#")) {
        const QString word = wordUnderCursor();
        if (word.isEmpty())
            return std::nullopt;
        _state.lastSearch = word;
        _state.lastSearchDirection = key == QLatin1String("*") ? 1 : -1;
        const int times = std::min(countOf(), len() + 1);
        int moved = 0;
        for (int i = 0; i < times; ++i) {
            const auto at = searchIn(word,
                                     _state.lastSearchDirection > 0 ? _state.cursor + 1
                                                                    : _state.cursor,
                                     _state.lastSearchDirection, false);
            if (!at)
                break;
            _state.cursor = *at;
            ++moved;
        }
        if (moved == 0) {
            _state.message = QStringLiteral("E486: Pattern not found: ") + word;
            return finish(false);
        }
        _state.message = QStringLiteral("/") + word;
        _state.highlightSearch = word;
        return finish(false);
    }
    if (key == QLatin1String("x")) {
        const int end = graphemeAdvanceFrom(_state.cursor, countOf());
        if (!deleteRange(_state.cursor, end))
            return std::nullopt;
        clearCount();
        return finish(true);
    }
    if (key == QLatin1String("X")) {
        int start = _state.cursor;
        for (int i = 0; i < countOf(); ++i) {
            const int prev = graphemeBackwardFrom(start);
            if (prev >= start)
                break;
            start = prev;
        }
        start = std::max(lineStartOf(_state.cursor), start);
        if (!deleteRange(start, _state.cursor))
            return std::nullopt;
        clearCount();
        return finish(true);
    }
    if (key == QLatin1String("D") || key == QLatin1String("C")) {
        const int count = countOf();
        const int line = lineIndexOf(_state.cursor);
        const int end = lineEndOf(offsetAtLine1(line + count));
        const bool changed = end > _state.cursor;
        if (changed) {
            yankRange(_state.cursor, end, false);
            deleteRange(_state.cursor, end);
        }
        if (key == QLatin1String("C")) {
            _state.mode = VimState::Mode::Insert;
            _state.message = QStringLiteral("-- INSERT --");
        } else {
            normaliseCursor();
        }
        clearCount();
        return finish(changed);
    }
    if (key == QLatin1String("s")) {
        const int end = graphemeAdvanceFrom(_state.cursor, countOf());
        yankRange(_state.cursor, end, false);
        deleteRange(_state.cursor, end);
        _state.mode = VimState::Mode::Insert;
        _state.message = QStringLiteral("-- INSERT --");
        clearCount();
        return finish(true);
    }
    if (key == QLatin1String("S")) {
        const int line = lineIndexOf(_state.cursor);
        const int count = countOf();
        const Range range{lineStartOf(offsetAtLine1(line + 1)),
                          lineEndOf(offsetAtLine1(line + count)), true};
        yankRange(range.start, range.end, true);
        const bool changed = deleteRange(range.start, range.end);
        _state.cursor = range.start;
        _state.mode = VimState::Mode::Insert;
        _state.message = QStringLiteral("-- INSERT --");
        clearCount();
        return finish(changed);
    }
    if (key == QLatin1String("Y")) {
        const int line = lineIndexOf(_state.cursor);
        const Range range = lineRangeOf(line, line + countOf() - 1);
        yankRange(range.start, range.end, true);
        _state.clipboard = slice(range.start, range.end);
        _state.yankSerial += 1;
        clearCount();
        return finish(false);
    }
    if (key == QLatin1String("p") || key == QLatin1String("P")) {
        if (_state.registerText.isEmpty() && _state.registerName.isEmpty())
            return std::nullopt;
        const bool changed = pasteRegister(key == QLatin1String("P"), _state.registerLinewise);
        return changed ? std::optional<VimResult>(finish(true)) : std::nullopt;
    }
    if (key == QLatin1String("J")) {
        const bool changed = joinLines(std::max(1, countOf() - 1), true);
        clearCount();
        return finish(changed);
    }
    if (key == QLatin1String("~")) {
        const int end = graphemeAdvanceFrom(_state.cursor, countOf());
        applySplice(_state.cursor, end, transformCase(slice(_state.cursor, end), -1));
        setTextCursor(end);
        clearCount();
        return finish(true);
    }
    if (key == QLatin1String("r")) {
        _state.pending = QStringLiteral("replace");
        return std::nullopt;
    }
    if (key == QLatin1String("Z")) {
        _state.pending = QStringLiteral("Z");
        return std::nullopt;
    }
    if (key == QLatin1String("\"")) {
        _state.pending = QStringLiteral("register");
        return std::nullopt;
    }
    if (key == QLatin1String("g")) {
        _state.pending = QStringLiteral("g");
        return std::nullopt;
    }
    if (key == QLatin1String("f") || key == QLatin1String("F") || key == QLatin1String("t")
        || key == QLatin1String("T")) {
        _state.pending = QStringLiteral("find");
        _state.pendingArg = key;
        return std::nullopt;
    }
    if (key == QLatin1String(";") || key == QLatin1String(",")) {
        if (!_state.hasLastFind)
            return std::nullopt;
        const bool backward = _state.lastFindKey == QLatin1String("f")
            || _state.lastFindKey == QLatin1String("t");
        QString nextKey;
        if (key == QLatin1String(";")) {
            nextKey = _state.lastFindKey;
        } else if (backward) {
            nextKey = _state.lastFindKey == QLatin1String("f") ? QStringLiteral("F")
                : _state.lastFindKey == QLatin1String("t") ? QStringLiteral("T")
                                                           : _state.lastFindKey;
        } else {
            nextKey = _state.lastFindKey == QLatin1String("F") ? QStringLiteral("f")
                : _state.lastFindKey == QLatin1String("T") ? QStringLiteral("t")
                                                           : _state.lastFindKey;
        }
        const int repeatFrom = (_state.lastFindKey == QLatin1String("t")
                                || _state.lastFindKey == QLatin1String("T"))
            ? _state.cursor + (nextKey == QLatin1String("t") ? 1 : -1)
            : _state.cursor;
        return findCharacter(nextKey, _state.lastFindChar, countOf(), repeatFrom)
            ? finish(false)
            : std::optional<VimResult>(std::nullopt);
    }
    // Operators do not execute yet: record the operator and the
    // count it was given, then let the target key complete it.
    if (key == QLatin1String("d") || key == QLatin1String("c") || key == QLatin1String("y")
        || key == QLatin1String(">") || key == QLatin1String("<")) {
        _state.op = key;
        _state.opCount = countOf();
        clearCount();
        return std::nullopt;
    }
    const auto m = motion(key);
    if (!m)
        return std::nullopt;
    _state.cursor = m->pos;
    return finish(false);
}

std::optional<VimResult> VimEngine::pendingKey(const QString &key)
{
    const QString pending = _state.pending;
    _state.pending.clear();
    // Completes the two-key sequences normalKey deferred: find
    // (f/F/t/T), replace (r), the Z prefix, a register, the g
    // prefix, text objects, and operator-g/G. Escape cancels the
    // find and replace forms; an inapplicable second key returns
    // nullopt, which press() reports as a no-op.
    if (pending == QLatin1String("find")) {
        if (key == QLatin1String("Escape")) {
            clearCount();
            return finish(false);
        }
        const auto found = findCharacter(_state.pendingArg, key, countOf(), _state.cursor);
        if (!found)
            return std::nullopt;
        _state.hasLastFind = true;
        _state.lastFindKey = _state.pendingArg;
        _state.lastFindChar = key;
        return finish(false);
    }
    if (pending == QLatin1String("replace")) {
        if (key == QLatin1String("Escape")) {
            clearCount();
            return finish(false);
        }
        const int lineEnd = lineEndOf(_state.cursor);
        int end = _state.cursor;
        int replaced = 0;
        for (int i = 0; i < countOf() && end < lineEnd; ++i) {
            end = graphemeForwardFrom(end);
            ++replaced;
        }
        if (end <= _state.cursor)
            return std::nullopt;
        QString replacementUnit = key.sliced(0, 1);
        if (key.size() > 1 && QChar::isHighSurrogate(key.at(0).unicode())
            && QChar::isLowSurrogate(key.at(1).unicode()))
            replacementUnit = key.sliced(0, 2);
        QString replacement;
        for (int i = 0; i < replaced; ++i)
            replacement += replacementUnit;
        applySplice(_state.cursor, end, replacement);
        setTextCursor(graphemeBackwardFrom(end));
        clearCount();
        return finish(true);
    }
    if (pending == QLatin1String("Z")) {
        if (key == QLatin1String("Q")) {
            VimResult result = finish(false);
            result.action = VimAction{QStringLiteral("quit")};
            result.action->force = true;
            return result;
        }
        if (key == QLatin1String("Z")) {
            VimResult result = finish(false);
            result.action = VimAction{QStringLiteral("saveQuit")};
            return result;
        }
        return std::nullopt;
    }
    if (pending == QLatin1String("register")) {
        static const QRegularExpression registerKey(QStringLiteral("^[a-zA-Z0-9\"]$"));
        if (registerKey.match(key).hasMatch()) {
            _state.registerName = key == QLatin1String("\"") ? QString() : key;
            return finish(false);
        }
        return std::nullopt;
    }
    if (pending == QLatin1String("g")) {
        if (key == QLatin1String("g")) {
            const int line = _state.count.isEmpty()
                ? 1 : std::clamp(_state.count.toInt(), 1, _doc.lineCount());
            _state.cursor = firstNonBlankOf(offsetAtLine1(line));
            clearCount();
            return finish(false);
        }
        if (key == QLatin1String("e")) {
            _state.cursor = previousWordEndFrom(_state.cursor, countOf(), false);
            clearCount();
            return finish(false);
        }
        if (key == QLatin1String("E")) {
            _state.cursor = previousWordEndFrom(_state.cursor, countOf(), true);
            clearCount();
            return finish(false);
        }
        if (key == QLatin1String("J")) {
            const bool changed = joinLines(std::max(1, countOf() - 1), false);
            clearCount();
            return finish(changed);
        }
        if (key == QLatin1String("u") || key == QLatin1String("U") || key == QLatin1String("~")) {
            _state.op = QStringLiteral("g") + key;
            _state.opCount = countOf();
            clearCount();
            return std::nullopt;
        }
        return std::nullopt;
    }
    if (pending == QLatin1String("textObject")) {
        return applyTextObject(_state.pendingArg == QLatin1String("a"), key);
    }
    if (pending == QLatin1String("operatorG")) {
        if (_state.op == QLatin1String("d") || _state.op == QLatin1String("c")
            || _state.op == QLatin1String("y")) {
            const int line = lineIndexOf(_state.cursor);
            const int count = countOf();
            Range range;
            if (key == QLatin1String("g")) {
                range = lineRangeOf(0, count * _state.opCount - 1);
            } else if (key == QLatin1String("G")) {
                range = lineRangeOf(line, _doc.lineCount() - 1);
            } else {
                return std::nullopt;
            }
            const bool changed = applyOperator(_state.op, range.start, range.end, true);
            _state.op.clear();
            clearCount();
            return finish(changed);
        }
        return std::nullopt;
    }
    return std::nullopt;
}

VimResult VimEngine::finish(bool edited)
{
    if (_state.mode == VimState::Mode::Insert)
        _state.highlightSearch.clear();
    VimResult result;
    result.edited = edited;
    result.edits = _edits;
    result.cursor = clampPos(_state.cursor);
    if (_state.mode == VimState::Mode::Visual || _state.mode == VimState::Mode::VisualLine) {
        const Range range = visualRangeOf();
        result.selectionStart = range.start;
        result.selectionEnd = range.end;
        result.linewise = _state.mode == VimState::Mode::VisualLine;
    }
    return result;
}

VimResult VimEngine::press(const QString &key)
{
    _edits.clear();
    _editedFlag = false;
    _state.cursor = clampPos(_state.cursor);
    _state.anchor = clampPos(_state.anchor);
    // Single entry point for every key: edits are cleared per
    // keypress and the cursor is clamped before dispatch, so a
    // stale cursor from a shrinking document never reaches a
    // handler. Routing is by mode (insert, command, then
    // normal); in normal mode a pending sequence or operator
    // takes the key before normalKey, and digits accumulate a
    // count instead of dispatching.

    if (_state.mode == VimState::Mode::Insert) {
        if (key == QLatin1String("Escape"))
            return insertEscapeResult();
        if (key == QLatin1String("C-w")) {
            const int at = clampPos(_state.cursor);
            int start = at;
            while (start > 0 && isSpaceUnit(unitAt(start - 1).unicode()))
                --start;
            while (start > 0 && !isSpaceUnit(unitAt(start - 1).unicode()))
                --start;
            if (start == at)
                return finish(false);
            deleteRange(start, at);
            return finish(true);
        }
        if (_state.replace) {
            if (key == QLatin1String("Backspace")) {
                const int start = std::max(lineStartOf(_state.cursor), _state.cursor - 1);
                deleteRange(start, _state.cursor);
                return finish(true);
            }
            if (key == QLatin1String("Enter") || key == QLatin1String("S-Enter")) {
                const int at = _state.cursor;
                applySplice(at, at, QStringLiteral("\n"));
                _state.cursor = at + 1;
                return finish(true);
            }
            static const QStringList namedKeys{QStringLiteral("Left"), QStringLiteral("Right"),
                                               QStringLiteral("Up"), QStringLiteral("Down"),
                                               QStringLiteral("Home"), QStringLiteral("End"),
                                               QStringLiteral("Delete"), QStringLiteral("Tab"),
                                               QStringLiteral("PageUp"), QStringLiteral("PageDown")};
            if (key.isEmpty() || namedKeys.contains(key))
                return finish(false);
            const int at = _state.cursor;
            const int end = std::min(lineEndOf(at), at + 1);
            applySplice(at, end, key);
            _state.cursor = at + key.size();
            return finish(true);
        }
        return finish(false);
    }

    if (_state.mode == VimState::Mode::Command) {
        if (key == QLatin1String("Escape")) {
            _state.mode = VimState::Mode::Normal;
            _state.command.clear();
            _state.commandCursor = 0;
            _state.message.clear();
            return finish(false);
        }
        if (key == QLatin1String("Enter") || key == QLatin1String("S-Enter")) {
            if (_state.commandPrefix == QLatin1String("/")
                || _state.commandPrefix == QLatin1String("?"))
                return searchAccept(key == QLatin1String("S-Enter"));
            return executeCommand();
        }
        const int at = std::clamp(_state.commandCursor, 0, int(_state.command.size()));
        _state.commandCursor = at;
        const auto boundaryBackward = [](const QString &text, int fromPos) {
            int i = std::clamp(fromPos, 0, int(text.size()));
            while (i > 0 && isSpaceUnit(text.at(i - 1).unicode()))
                --i;
            while (i > 0 && !isSpaceUnit(text.at(i - 1).unicode()))
                --i;
            return i;
        };
        const auto boundaryForward = [](const QString &text, int fromPos) {
            int i = std::clamp(fromPos, 0, int(text.size()));
            while (i < text.size() && !isSpaceUnit(text.at(i).unicode()))
                ++i;
            while (i < text.size() && isSpaceUnit(text.at(i).unicode()))
                ++i;
            return i;
        };
        if (key == QLatin1String("Backspace")) {
            if (at > 0)
                _state.command.remove(at - 1, 1);
            _state.commandCursor = std::max(0, at - 1);
            return finish(false);
        }
        if (key == QLatin1String("Delete")) {
            if (at < _state.command.size())
                _state.command.remove(at, 1);
            return finish(false);
        }
        if (key == QLatin1String("Left") || key == QLatin1String("C-b")) {
            _state.commandCursor = std::max(0, at - 1);
            return finish(false);
        }
        if (key == QLatin1String("Right") || key == QLatin1String("C-f")) {
            _state.commandCursor = std::min(int(_state.command.size()), at + 1);
            return finish(false);
        }
        if (key == QLatin1String("Home") || key == QLatin1String("C-a")) {
            _state.commandCursor = 0;
            return finish(false);
        }
        if (key == QLatin1String("End") || key == QLatin1String("C-e")) {
            _state.commandCursor = _state.command.size();
            return finish(false);
        }
        if (key == QLatin1String("C-w") || key == QLatin1String("C-d")) {
            const int start = boundaryBackward(_state.command, at);
            _state.command.remove(start, at - start);
            _state.commandCursor = start;
            return finish(false);
        }
        if (key == QLatin1String("A-b") || key == QLatin1String("A-a")) {
            _state.commandCursor = boundaryBackward(_state.command, at);
            return finish(false);
        }
        if (key == QLatin1String("A-f")) {
            _state.commandCursor = boundaryForward(_state.command, at);
            return finish(false);
        }
        if (key.size() == 1) {
            _state.command.insert(at, key);
            _state.commandCursor = at + 1;
        }
        return finish(false);
    }

    _state.message.clear();
    if (key == QLatin1String("Escape")) {
        _state.mode = VimState::Mode::Normal;
        _state.op.clear();
        _state.pending.clear();
        clearCount();
        _state.highlightSearch.clear();
        _state.anchor = _state.cursor;
        return finish(false);
    }
    if (!_state.pending.isEmpty()) {
        const auto out = pendingKey(key);
        return out ? *out : finish(false);
    }
    if (!_state.op.isEmpty()) {
        const auto out = operatorKey(key);
        return out ? *out : finish(false);
    }
    if (startsWithDigitCountKey(key) || (key == QLatin1String("0") && !_state.count.isEmpty())) {
        _state.count += key;
        return finish(false);
    }

    if (_state.mode == VimState::Mode::Visual || _state.mode == VimState::Mode::VisualLine) {
        const auto out = visualKey(key);
        if (out) {
            clearCount();
            return *out;
        }
    }

    const auto out = normalKey(key);
    if (out) {
        normaliseCursor();
        if (_state.mode == VimState::Mode::Normal)
            _state.anchor = _state.cursor;
        clearCount();
        // Preserve the produced edits and action while reporting the
        // dispatcher's edited flag.
        VimResult result = *out;
        result.edited = out->edited;
        result.cursor = clampPos(_state.cursor);
        if (_state.mode == VimState::Mode::Visual || _state.mode == VimState::Mode::VisualLine) {
            const Range range = visualRangeOf();
            result.selectionStart = range.start;
            result.selectionEnd = range.end;
            result.linewise = _state.mode == VimState::Mode::VisualLine;
        }
        return result;
    }
    return finish(false);
}

VimResult VimEngine::pasteSystemText(const QString &rawText)
{
    _edits.clear();
    const QString text = normalizeNewlines(rawText);
    if (_state.mode == VimState::Mode::Command) {
        QString line = text;
        line.replace(QStringLiteral("\r\n"), QStringLiteral(" "));
        line.replace(QLatin1Char('\n'), QLatin1Char(' '));
        const int at = std::clamp(_state.commandCursor, 0, int(_state.command.size()));
        _state.command.insert(at, line);
        _state.commandCursor = at + line.size();
        return finish(false);
    }
    if (_state.mode == VimState::Mode::Visual || _state.mode == VimState::Mode::VisualLine) {
        const Range range = visualRangeOf();
        applySplice(range.start, range.end, text);
        _state.cursor = range.start + text.size();
        _state.mode = VimState::Mode::Normal;
        _state.anchor = _state.cursor;
        _state.op.clear();
        _state.pending.clear();
        clearCount();
        _state.desiredColumn = -1;
        _state.message.clear();
        return finish(!_edits.isEmpty());
    }
    if (_state.mode == VimState::Mode::Insert && _state.replace) {
        const int at = _state.cursor;
        const int end = std::min(lineEndOf(at), at + int(text.size()));
        applySplice(at, end, text);
        _state.cursor = at + int(text.size());
        return finish(!_edits.isEmpty());
    }
    const int at = _state.cursor;
    applySplice(at, at, text);
    _state.cursor = std::min(len(), at + int(text.size()));
    if (_state.mode != VimState::Mode::Insert) {
        _state.anchor = _state.cursor;
        _state.desiredColumn = -1;
    }
    return finish(!_edits.isEmpty());
}
