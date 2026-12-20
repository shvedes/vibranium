#pragma once

// Typed requests, results and events for the Text Editor document family.
// The Service fills these values directly; only the external JSON harness
// converts at its boundary, and the app bridge builds QJSValue from them.

#include "document.h"

#include <vb/ipc/reply.h>

#include <QJsonObject>
#include <QJsonValue>
#include <QString>
#include <QStringList>
#include <QVariant>
#include <QVariantMap>
#include <QVector>

#include <optional>

struct BackendError {
    QString code;
    QString message;
};

enum class DocumentCommand {
    Unknown,
    Ping,
    Shutdown,
    SetHistoryPath,
    SetUndoLimit,
    SetAutoSave,
    CreateDoc,
    Open,
    BlobBegin,
    BlobChunk,
    BlobEnd,
    Edit,
    VimKey,
    VimPaste,
    VimGet,
    VimSetEnabled,
    Undo,
    Redo,
    ReplaceAll,
    Analyse,
    Stats,
    FindAll,
    GetRange,
    Save,
    FlushHistory,
    ConflictResolve,
    SetPosition,
    Drop,
};

struct IntValue {
    bool present = false;
    bool valid = false;
    int value = 0;
};

struct Int64Value {
    bool present = false;
    bool valid = false;
    qint64 value = 0;
};

struct StringValue {
    bool present = false;
    bool valid = false;
    QString value;
};

struct BoolValue {
    bool present = false;
    bool valid = false;
    bool value = false;
};

struct DocumentRequest {
    DocumentCommand command = DocumentCommand::Unknown;
    QString rawCommand;
    QJsonValue id;

    QString doc;
    QString path;
    QString kind;
    QString key;
    QString query;
    QString replacement;
    QString action;
    QString format;
    QString encoding;
    QString newline;

    StringValue text;
    StringValue removed;

    IntValue limit;
    IntValue intervalMs;
    IntValue length;
    IntValue start;
    IntValue end;
    IntValue cursorBefore;
    IntValue cursorAfter;
    IntValue cursor;
    IntValue viewTopLine;
    IntValue viewBottomLine;
    IntValue count;
    IntValue line;

    Int64Value baseSeq;

    BoolValue enabled;

    int revision = 0;
    bool bom = false;
    bool clean = false;
    bool standalone = false;
    bool matchCase = false;
    bool wantStats = false;
    bool wantCount = false;
    bool wantDiff = false;
    bool force = false;
};

struct DocumentMeta {
    qint64 seq = 0;
    bool dirty = false;
    bool canUndo = false;
    bool canRedo = false;
    int undoDepth = 0;
    int redoDepth = 0;
    int length = 0;
    int lines = 0;
    qint64 bytes = 0;
    bool conflict = false;
    bool externalDiverged = false;
    QString encoding;
    bool bom = false;
    QString newline;
    bool formatValid = true;
    bool mixedNewlines = false;
};

struct EditChange {
    int offset = 0;
    int removedLength = 0;
    QString inserted;
};

struct VimProjection {
    QString mode;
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
    QString command;
    int commandCursor = 0;
    QString commandPrefix;
    QString lastSearch;
    int lastSearchDirection = 1;
    QString highlightSearch;
    bool replace = false;
    int yankSerial = 0;
    QString message;
};

struct VimActionValue {
    QString type;
    QString path;
    bool force = false;
    QString name;
    QVariant value;
};

struct DiffRunValue {
    int start = 0;
    int end = 0;
    QString kind;
};

struct MatchSpan {
    int start = 0;
    int length = 0;
};

enum class DocumentReplyKind {
    Pending,
    Empty,
    Error,
    Ping,
    State,
    UndoLimit,
    AutoSave,
    BlobLength,
    BlobSaved,
    BlobText,
    Edit,
    VimKey,
    VimPaste,
    VimGet,
    History,
    ReplaceAll,
    Analyse,
    Stats,
    FindAll,
    GetRange,
    Save,
    SaveSkipped,
    Journal,
    ConflictKeep,
    ConflictReload,
};

struct DocumentReply {
    DocumentReplyKind kind = DocumentReplyKind::Empty;
    BackendError error;

    DocumentMeta meta;
    bool hasMeta = false;

    int protocol = 0;
    QString version;
    bool busy = false;

    int limit = 0;
    bool enabled = false;
    int intervalMs = 0;
    int length = 0;

    int cursor = 0;
    bool hasCursor = false;
    QString hash;
    QString savedHash;

    bool stale = false;
    QVector<EditChange> changes;
    int selectionStart = 0;
    int selectionEnd = 0;
    bool linewise = false;
    bool edited = false;
    VimProjection vim;
    bool hasVim = false;
    QString clipboard;
    bool hasClipboard = false;
    std::optional<VimActionValue> action;
    bool vimActive = false;

    bool invalid = false;
    int applied = 0;
    QString message;
    bool hasMessage = false;

    int count = 0;
    bool needsFetch = false;

    int revision = 0;
    qint64 seq = 0;
    DocumentStats stats;
    bool hasStats = false;
    qint64 words = 0;
    bool hasWords = false;
    QStringList marks;
    bool hasMarks = false;
    QVector<DiffRunValue> runs;
    bool hasRuns = false;
    QString digest;
    QVector<MatchSpan> matches;

    int rangeStart = 0;
    int rangeEnd = 0;
    QString rangeText;
    int rangeLength = 0;

    QString savePath;
    qint64 saveBytes = 0;

    qint64 bytes = 0;
    bool hasBytes = false;

    static DocumentReply pending()
    {
        DocumentReply reply;
        reply.kind = DocumentReplyKind::Pending;
        return reply;
    }
    static DocumentReply empty()
    {
        DocumentReply reply;
        reply.kind = DocumentReplyKind::Empty;
        return reply;
    }
};

struct DocumentEvent {
    enum class Kind { JournalPending, Conflict, SaveError };
    Kind kind = Kind::JournalPending;
    bool pending = false;
    QString doc;
    QString path;
    QString message;
    bool dirty = false;
};

DocumentRequest documentRequestFromJson(const QJsonObject &request);
DocumentRequest documentRequestFromVariant(const QString &command, const QVariantMap &args);

QJsonObject documentReplyToJsonObject(const DocumentReply &reply);
QJsonObject documentEventToJsonObject(const DocumentEvent &event);
vb::ipc::Reply documentReplyToReply(const DocumentReply &reply);
