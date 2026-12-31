#include "vim.h"
#include "vimutil.h"

#include <QRegularExpression>

#include <algorithm>
#include <climits>
#include <regex>

// Vim command-line and search/substitute operations. The command line is
// consumed once in executeCommand: search prefixes and :substitute mutate
// the document through VimEngine's splice primitive, while file actions
// (:w, :q, :e, :set) return VimAction values for the service to perform.

namespace {

QString replaceAllInLine(const QString &line, const std::wregex &expression,
                         const std::wstring &replacement, bool global, int &changed)
{
    const std::wstring text = vimdetail::toWideText(line);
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
        out.append(replacement);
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
    if (!matched)
        return line;
    out.append(text.substr(at));
    return vimdetail::fromWideText(out);
}

} // namespace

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
        expression = std::wregex(vimdetail::toWideText(patternText), mode);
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
    const std::wstring replacementStd = vimdetail::toWideText(replacement);
    int changed = 0;
    for (QString &line : lines)
        line = replaceAllInLine(line, expression, replacementStd, global, changed);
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
    // to substitute. File actions (w/q/wq) are returned as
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

