#pragma once

#include <QElapsedTimer>
#include <QtGlobal>

#include <algorithm>

// One instance per operation. The policy turns observed execution into a
// single notification decision and latches it: a progress card either never
// appears or stays the same card through completion. It never scans ahead,
// so the decision costs one elapsed-time check per progress publish.
class NotificationPolicy {
public:
    struct Snapshot {
        bool preparing = false;
        qint64 done = 0;
        qint64 total = 0;
        qint64 bytesDone = 0;
        qint64 bytesTotal = 0;
        qint64 filesDone = 0;
        qint64 filesTotal = 0;
        qint64 foldersDone = 0;
        qint64 foldersTotal = 0;
    };

    NotificationPolicy()
    {
        _clock.start();
    }

    // True once the operation should own a visible notification. Every later
    // call returns true without re-evaluating, so the decision cannot reverse
    // when a transfer slows down, speeds up or enters its final chunk.
    bool observe(const Snapshot &work)
    {
        if (_eligible)
            return true;

        const qint64 elapsed = _clock.elapsed();
        if (work.preparing) {
            if (elapsed >= PreparingQuietMs)
                _eligible = true;
            return _eligible;
        }
        if (elapsed < RunningQuietMs)
            return false;

        const qint64 etaMs = _remainingMs(work, elapsed);
        if (etaMs >= 0) {
            // A card that would only live for the last few hundred
            // milliseconds is worse than no card. Keep the operation silent
            // when the observed rate says it is already finishing.
            if (etaMs < SettleQuietMs)
                return false;
            _eligible = true;
            return true;
        }

        const qint64 remainingBytes = std::max<qint64>(0, work.bytesTotal - work.bytesDone);
        const qint64 remainingEntries =
            std::max<qint64>(0, work.filesTotal - work.filesDone)
            + std::max<qint64>(0, work.foldersTotal - work.foldersDone);
        const bool genericUnits = work.bytesTotal == 0 && work.filesTotal == 0
            && work.foldersTotal == 0;
        const qint64 remainingUnits = std::max<qint64>(0, work.total - work.done);

        if (remainingBytes >= SubstantialBytes
            || remainingEntries >= SubstantialEntries
            || (genericUnits && remainingUnits >= SubstantialEntries)) {
            _eligible = true;
            return true;
        }

        // A slow network copy can spend a long time on one source without
        // reporting meaningful totals. Elapsed execution is the fallback.
        if (elapsed >= UnknownQuietMs)
            _eligible = true;
        return _eligible;
    }

    // Called when the terminal reply is built. An operation that produced no
    // progress at all still gets a summary if it ran long enough to matter.
    bool settle()
    {
        if (!_eligible && _clock.elapsed() >= UnknownQuietMs)
            _eligible = true;
        return _eligible;
    }

    bool eligible() const { return _eligible; }

private:
    static qint64 _remainingMs(const Snapshot &work, qint64 elapsed)
    {
        // Bytes are the better signal while data moves. Entry counts carry
        // deletes, trash operations and archive members.
        if (work.bytesDone > 0 && work.bytesTotal > work.bytesDone)
            return elapsed * (work.bytesTotal - work.bytesDone) / work.bytesDone;
        if (work.done > 0 && work.total > work.done)
            return elapsed * (work.total - work.done) / work.done;
        return -1;
    }

    // Quiet windows are deliberately short enough to catch a slow first read
    // and long enough that an ordinary same-filesystem move or a tiny copy
    // never creates a card. These are execution reactions, not estimates of
    // the whole run.
    static constexpr qint64 RunningQuietMs = 450;
    static constexpr qint64 PreparingQuietMs = 700;
    static constexpr qint64 SettleQuietMs = 600;
    static constexpr qint64 UnknownQuietMs = 1200;
    // Totals are evidence only after the quiet window. A same-filesystem move
    // never reaches that point, regardless of its byte count.
    static constexpr qint64 SubstantialBytes = 4 * 1024 * 1024;
    static constexpr qint64 SubstantialEntries = 64;

    QElapsedTimer _clock;
    bool _eligible = false;
};
