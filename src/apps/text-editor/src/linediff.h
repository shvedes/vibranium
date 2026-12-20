#pragma once

#include <QString>
#include <QVector>

#include <atomic>

// One changed run of document lines, in the shape the gutter paints.
struct DiffRun {
    int start = 0;   // 0-based first line, inclusive
    int end = 0;     // 0-based last line, exclusive
    QString kind;    // modified, added, deleted, deletedEnd
};

enum class DiffMark : quint8 {
    None = 0,
    Modified,
    Added,
    Deleted,
    DeletedEnd,
};

// The change table for a saved text against a live one. Both sides are
// document block lists (the service's snapshot representation), so the
// diff streams lines directly out of the blocks: common head/tail are
// trimmed by cursor walks, and only the bounded middle (≤1,200 lines
// total) is materialized as line views for the Myers alignment. A
// larger middle becomes one wholesale modification instead of a
// quadratic walk. `cancelled` is polled during the trims.
QVector<DiffMark> lineMarksBlocks(const QVector<QString> &beforeBlocks,
                                  const QVector<QString> &afterBlocks,
                                  const std::atomic<bool> *cancelled = nullptr);

// Runs of consecutive marked lines. Empty when the texts agree.
QVector<DiffRun> diffRunsBlocks(const QVector<QString> &beforeBlocks,
                                const QVector<QString> &afterBlocks,
                                const std::atomic<bool> *cancelled = nullptr);

const char *markName(DiffMark mark);
