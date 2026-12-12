#pragma once

#include <QHash>
#include <QJsonArray>
#include <QJsonValue>
#include <QString>
#include <QVector>

#include <functional>
#include <optional>

// Undo transactions and the on-disk journal, ported from the document
// semantics the JavaScript history module defined. The journal format is
// unchanged (version 1), so journals written by the older frontend keep
// restoring here.
//
// A transaction is [cursorBefore, cursorAfter, edits]. An edit is
// [offset, removed, inserted]; offsets are relative to the document at
// that step of the transaction: redo applies edits in order, undo applies
// them reversed with removed/inserted swapped.

namespace history {

inline constexpr int DiskLimit = 4 * 1024 * 1024;
inline constexpr int FileLimit = 512 * 1024;
inline constexpr int Version = 1;
// In-memory budget in the cost units cost() returns (the old frontend's
// 16M-character history allowance).
inline constexpr int MemoryBudget = 16000000;

struct Edit {
    int offset = 0;
    QString removed;
    QString inserted;
};

struct Transaction {
    int cursorBefore = 0;
    int cursorAfter = 0;
    QVector<Edit> edits;
    // Document state ids this transaction moves between. Live-only
    // bookkeeping for dirty tracking; never serialized into the journal.
    qint64 beforeState = -1;
    qint64 afterState = -1;
};

struct PositionRecord {
    QString fingerprint;
    int line = 0;
};

struct JournalEntry {
    QString path;
    QString fingerprint;
    QVector<Transaction> undo;
    QVector<Transaction> redo;
};

int cost(const Transaction &transaction);
QVector<Transaction> trim(const QVector<Transaction> &stack, int limit, int budget);
// Merge one edit into the transaction's last edit where the adjacency
// rules allow it, updating the after-cursor. Mirrors the old append().
void appendMerge(Transaction *transaction, const Edit &edit, int cursorAfter);

bool validStack(const QVector<Transaction> &stack);

// Serialized record for one transaction: [before, after, [[off, rem, ins]]].
QJsonArray transactionJson(const Transaction &transaction);
std::optional<Transaction> transactionFromJson(const QJsonValue &value);
QJsonArray entryJson(const JournalEntry &entry);

// The checkpoint for one file: retain a contiguous suffix of each stack up
// to the per-file byte budget, nearest the current document first.
std::optional<JournalEntry> checkpoint(const QString &path, const QString &fingerprint,
                                       const QVector<Transaction> &undo,
                                       const QVector<Transaction> &redo);
// {"version":1,"files":[...]} within the global disk budget; least recent
// entries (the tail) are evicted first.
QString serialize(const QVector<JournalEntry> &entries);
// With remembered cursor positions: adds a "positions" section of
// [path, fingerprint, line] rows. Readers that predates positions ignore
// the extra key, so the file stays readable by older builds.
QString serialize(const QVector<JournalEntry> &entries,
                  const QHash<QString, PositionRecord> &positions);
struct ParsedJournal {
    QVector<JournalEntry> entries;
    QHash<QString, PositionRecord> positions;
};

// Parse and validate a journal. Invalid rows are dropped, never partially
// applied.
ParsedJournal parse(const QString &text);

struct Plan {
    int start = 0;
    int end = 0; // offset in the pre-edit document
    QString inserted;
};

// Validate a transaction against the live document and fold it into one
// splice, or nullopt when any recorded text no longer matches. `read`
// returns doc[start, end). This is the old replay() contract.
std::optional<Plan> replay(const Transaction &transaction, bool redo, int length,
                           const std::function<QString(int, int)> &read);

} // namespace history
