#pragma once

#include "document.h"
#include "history.h"

#include <QHash>
#include <QString>
#include <QVariant>

#include <optional>

// The Vim editing engine, owned by the native service (ported from the
// grammar the frontend's TextEditorVim.js defined). The engine operates on
// the authoritative Document through the same splice primitive as plain
// editing: every text change is recorded as history edits in the order it
// was applied, so ordinary and Vim edits share one transaction system.
//
// The frontend translates physical key events into the logical key names
// press() expects ("Enter", "C-w", "Left", single characters, ...),
// supplies the document cursor when it moved outside Vim, and renders the
// returned mode/selection/message. Viewport line bounds ride along with
// each key because H/M/L and page motions are defined against them.

struct VimState {
    enum class Mode { Normal, Insert, Visual, VisualLine, Command };

    Mode mode = Mode::Normal;
    int cursor = 0;
    int anchor = 0;
    QString count;
    QString op;
    int opCount = 1;
    QString pending;
    QString pendingArg;
    int desiredColumn = -1;
    QString registerName;
    QString registerText;
    bool registerLinewise = false;
    QHash<QString, QString> registers;
    // A yank (never delete/change) publishes here for the system clipboard.
    QString clipboard;
    int yankSerial = 0;
    QString command;
    int commandCursor = 0;
    QString commandPrefix = QStringLiteral(":");
    QString lastSearch;
    int lastSearchDirection = 1;
    QString highlightSearch;
    bool replace = false;
    bool hasLastFind = false;
    QString lastFindKey;
    QString lastFindChar;
    int viewTopLine = 1;
    int viewBottomLine = 1;
    QString message;
};

struct VimAction {
    QString type{}; // save, saveAs, saveQuit, quit, open, option, undo, redo
    int count = 1;
    QString path{};
    bool force = false;
    QString name{};
    QVariant value{};
};

struct VimResult {
    bool edited = false;
    QVector<history::Edit> edits;
    int cursor = 0;
    int selectionStart = -1;
    int selectionEnd = -1;
    bool linewise = false;
    std::optional<VimAction> action;
};

class VimEngine
{
public:
    VimEngine(Document &doc, VimState &state) : _doc(doc), _state(state) {}

    static VimState initialState(int cursor = 0);

    VimResult press(const QString &key);
    // System-clipboard paste in the current mode: command line insertion,
    // visual replacement, replace-mode overwrite, or a plain insert.
    VimResult pasteSystemText(const QString &rawText);

    // The frontend cursor moved outside Vim (mouse, find, tab load). In
    // visual modes the engine's anchor/cursor stay authoritative.
    void syncCursor(int cursor);

    static QString modeName(VimState::Mode mode);

private:
    Document &_doc;
    VimState &_state;
    QVector<history::Edit> _edits;
    bool _editedFlag = false;

    int len() const { return _doc.length(); }
    QChar unitAt(int offset) const { return _doc.unitAt(offset); }
    QString slice(int start, int end) const { return _doc.slice(start, end); }
    int clampPos(int pos) const { return std::max(0, std::min(len(), pos)); }

    bool applySplice(int start, int end, const QString &text);
    void setTextCursor(int cursor); // splice-side cursor assignment + normalise

    int lineIndexOf(int offset) const; // 0-based
    int lineStartOf(int offset) const;
    int lineEndOf(int offset) const;
    int firstNonBlankOf(int offset) const;
    int columnOf(int offset) const;
    int offsetAtLine1(int line) const; // 1-based line -> offset, clamped

    void normaliseCursor();
    int countOf() const;
    void clearCount() { _state.count.clear(); }

    // Operators / ranges
    bool yankRange(int start, int end, bool linewise);
    bool deleteRange(int start, int end);
    bool pasteRegister(bool before, bool linewiseHint);
    bool indentRange(int start, int end, bool outdent);
    bool joinLines(int joins, bool withSpace);
    QString transformCase(const QString &input, int mode) const; // -1 toggle, 0 lower, 1 upper
    bool applyOperator(const QString &key, int start, int end, bool linewise);
    struct Motion {
        int pos = 0;
        bool linewise = false;
        bool inclusive = false;
    };
    std::optional<Motion> motion(const QString &key);
    std::optional<Motion> findCharacter(const QString &key, const QString &character,
                                         int count, int from);
    struct Range {
        int start = 0;
        int end = 0;
        bool linewise = false;
    };
    Range rangeForMotion(int start, const Motion &motion, bool linewiseOverride = false);
    Range lineRangeOf(int firstLine0, int lastLine0);
    std::optional<Range> textObject(bool around, const QString &key);
    std::optional<VimResult> operatorKey(const QString &key);
    std::optional<VimResult> applyTextObject(bool around, const QString &key);
    VimResult enterInsert(const QString &command);
    VimResult insertEscapeResult();
    Range visualRangeOf() const;
    std::optional<VimResult> visualKey(const QString &key);
    VimResult startCommand(const QString &prefix);
    std::optional<VimResult> substitute(const QString &command);
    VimResult searchAccept(bool backward);
    VimResult repeatSearch(bool backward);
    VimResult executeCommand();
    std::optional<VimResult> normalKey(const QString &key);
    std::optional<VimResult> pendingKey(const QString &key);
    VimResult finish(bool edited);

    // Character steps. User-facing character operations move by grapheme
    // cluster (Qt's boundary finder over the containing line), never by
    // raw UTF-16 unit, so a surrogate pair or combining sequence is one
    // character. Code-point steps serve findCharacter, whose target may
    // itself start mid-cluster.
    int cpForwardFrom(int pos) const;
    int cpBackwardFrom(int pos) const;
    char32_t cpAt(int pos) const;
    int graphemeForwardFrom(int pos) const;
    int graphemeBackwardFrom(int pos) const;
    int graphemeAdvanceFrom(int pos, int count) const;

    // Word helpers over code units.
    int codeClassAt(int offset, bool big) const;
    int wordForwardFrom(int at, int count, bool big) const;
    int wordBackwardFrom(int at, int count, bool big) const;
    int wordEndFrom(int at, int count, bool big) const;
    int previousWordEndFrom(int at, int count, bool big) const;
    int paragraphForwardFrom(int offset) const;
    int paragraphBackwardFrom(int offset) const;
    int bracketForwardFrom(int offset, int count) const;
    int bracketBackwardFrom(int offset, int count) const;
    int matchBracketAt(int offset) const;
    QString wordUnderCursor() const;
    std::optional<int> searchIn(const QString &query, int from, int direction, bool matchCase) const;
};
