#include "vim.h"
#include "vimutil.h"

#include <QRegularExpression>

#include <algorithm>

// Vim key dispatch and mode routing. press is the single entry point for
// logical key names: it clears the per-press edit list, clamps the cursor,
// routes insert/command keys to their handlers, and resolves normal-mode
// counts, pending sequences, operators and visual keys before falling back
// to normalKey. Every mutation lands through applySplice and is returned
// as one history transaction by finish.

namespace {

using vimdetail::isSpaceUnit;
using vimdetail::startsWithDigitCountKey;

} // namespace

std::optional<VimResult> VimEngine::normalKey(const QString &key)
{
    // One-key normal commands live here. Keys that need a second
    // key (operators, r, Z, register ", g prefix, f/F/t/T find)
    // record state and return nullopt so press routes the next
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
    // nullopt, which press reports as a no-op.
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
    const QString text = vimdetail::normalizeNewlines(rawText);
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
