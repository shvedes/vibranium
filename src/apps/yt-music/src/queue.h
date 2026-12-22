#pragma once

// Backend-owned playback queue authority. Pure logic (no threads, no
// I/O): the playback coordinator owns one instance on the main thread.
// Stable entry ids distinct from track ids; duplicate tracks allowed.
// Shuffle is a playback order over entries, never a mutation of the
// stored order; repeat interacts with next/previous deterministically.

#include "domain.h"

#include <QJsonDocument>
#include <QList>
#include <QSet>
#include <algorithm>
#include <cmath>
#include <random>

namespace vb::ytmusic {

enum class RepeatMode { Off, All, One };

inline constexpr int kMaxQueueEntries = 5000;
inline constexpr quint64 kMaxQueueEntryId = 9007199254740991ULL;

inline bool queueTrackFits(const Track &track)
{
    return track.isValid() && track.kind == QLatin1String("track")
        && track.id.size() <= 512 && track.title.size() <= 512
        && track.artist.size() <= 512 && track.album.size() <= 512
        && track.artistId.size() <= 512 && track.albumId.size() <= 512
        && track.artworkUrl.size() <= 2048 && std::isfinite(track.durationSec)
        && track.durationSec >= 0 && track.durationSec <= 7 * 86400
        && QJsonDocument(track.toJson()).toJson(QJsonDocument::Compact).size() <= 3072;
}

class Queue {
public:
    explicit Queue(quint64 seed = 0x5eedULL) : _rng(seed) {}

    const QList<QueueEntry> &entries() const { return _entries; }
    quint64 revision() const { return _revision; }
    quint64 currentEntryId() const { return _currentEntryId; }
    bool shuffle() const { return _shuffle; }
    RepeatMode repeat() const { return _repeat; }
    bool isEmpty() const { return _entries.isEmpty(); }
    qsizetype length() const { return _entries.size(); }
    bool canAdvance() const
    {
        if (_entries.isEmpty())
            return false;
        if (_repeat == RepeatMode::All)
            return true;
        if (_shuffle)
            return _shuffleOrder.indexOf(_currentEntryId) + 1 < _shuffleOrder.size();
        return indexOfEntry(_currentEntryId) + 1 < _entries.size();
    }
    bool canGoBack() const
    {
        return _shuffle ? !_history.isEmpty() : indexOfEntry(_currentEntryId) > 0;
    }

    int indexOfEntry(quint64 entryId) const
    {
        for (qsizetype i = 0; i < _entries.size(); ++i)
            if (_entries[i].entryId == entryId)
                return int(i);
        return -1;
    }
    const QueueEntry *current() const
    {
        const int i = indexOfEntry(_currentEntryId);
        return i >= 0 ? &_entries[i] : nullptr;
    }
    const QueueEntry *byEntry(quint64 entryId) const
    {
        const int i = indexOfEntry(entryId);
        return i >= 0 ? &_entries[i] : nullptr;
    }
    // Enriches an entry's duration from the opened stream (surfaces
    // like tiles and artist-page rows carry no duration at enqueue
    // time). Silent metadata update: no revision touch, so queue
    // movement expectations are unaffected; callers persist.
    bool setDuration(quint64 entryId, double sec)
    {
        if (!std::isfinite(sec) || sec <= 0 || sec > 7 * 86400)
            return false;
        const int i = indexOfEntry(entryId);
        if (i < 0 || _entries[i].track.durationSec == sec)
            return false;
        _entries[i].track.durationSec = sec;
        return true;
    }

    // At EOS, radio entries preserve provider order even in shuffle mode.
    // If the queue is full, they replace the oldest entry apart from the seed.
    quint64 append(const Track &track, bool continuation = false)
    {
        if ((!continuation && _entries.size() >= kMaxQueueEntries) || _nextEntryId > kMaxQueueEntryId
            || !queueTrackFits(track))
            return 0;
        if (_entries.size() == kMaxQueueEntries) {
            const int oldest = _entries.first().entryId == _currentEntryId ? 1 : 0;
            removeEntry(_entries.at(oldest).entryId);
        }
        QueueEntry e;
        e.entryId = _nextEntryId++;
        e.track = track;
        _entries.append(e);
        if (_shuffle && continuation) {
            _shuffleOrder.append(e.entryId);
        } else if (_shuffle) {
            const qsizetype start = _shuffleOrder.indexOf(_currentEntryId) + 1;
            std::uniform_int_distribution<qsizetype> insertion(start, _shuffleOrder.size());
            _shuffleOrder.insert(insertion(_rng), e.entryId);
        }
        touch();
        return e.entryId;
    }

    // Insert after the current entry (or at end when nothing current).
    quint64 playNext(const Track &track)
    {
        if (_entries.size() >= kMaxQueueEntries || _nextEntryId > kMaxQueueEntryId
            || !queueTrackFits(track))
            return 0;
        QueueEntry e;
        e.entryId = _nextEntryId++;
        e.track = track;
        const int cur = indexOfEntry(_currentEntryId);
        if (cur >= 0)
            _entries.insert(cur + 1, e);
        else
            _entries.append(e);
        if (_shuffle)
            _shuffleOrder.insert(_shuffleOrder.indexOf(_currentEntryId) + 1, e.entryId);
        touch();
        return e.entryId;
    }

    // Replace the whole queue; makes `startIndex` current (or first).
    // Returns entry id of the new current entry, 0 when empty.
    quint64 replaceAll(const QList<Track> &tracks, int startIndex = 0)
    {
        if (tracks.size() > kMaxQueueEntries
            || quint64(tracks.size()) > kMaxQueueEntryId + 1 - _nextEntryId
            || !std::all_of(tracks.cbegin(), tracks.cend(), queueTrackFits))
            return 0;
        _entries.clear();
        _entries.reserve(tracks.size());
        _history.clear();
        _shuffleOrder.clear();
        for (const Track &t : tracks) {
            QueueEntry e;
            e.entryId = _nextEntryId++;
            e.track = t;
            _entries.append(e);
        }
        if (_entries.isEmpty()) {
            _currentEntryId = 0;
            touch();
            return 0;
        }
        const int idx = qBound(0, startIndex, int(_entries.size()) - 1);
        _currentEntryId = _entries[idx].entryId;
        rebuildShuffle();
        touch();
        return _currentEntryId;
    }

    void clear()
    {
        _entries.clear();
        _currentEntryId = 0;
        _history.clear();
        _shuffleOrder.clear();
        touch();
    }

    bool removeEntry(quint64 entryId)
    {
        const int i = indexOfEntry(entryId);
        if (i < 0)
            return false;
        const bool wasCurrent = entryId == _currentEntryId;
        _entries.removeAt(i);
        _history.removeAll(entryId);
        _shuffleOrder.removeOne(entryId);
        if (wasCurrent) {
            // Current becomes the entry now at i (its successor), else last.
            if (_entries.isEmpty())
                _currentEntryId = 0;
            else
                _currentEntryId =
                    _entries[qMin(i, int(_entries.size()) - 1)].entryId;
        }
        touch();
        return true;
    }

    bool moveEntry(quint64 entryId, int toIndex)
    {
        const int from = indexOfEntry(entryId);
        if (from < 0)
            return false;
        const int to = qBound(0, toIndex, int(_entries.size()) - 1);
        if (from == to)
            return false;
        QueueEntry e = _entries.takeAt(from);
        _entries.insert(to, e);
        touch();
        return true;
    }

    bool setCurrent(quint64 entryId)
    {
        if (indexOfEntry(entryId) < 0)
            return false;
        const quint64 prev = _currentEntryId;
        _currentEntryId = entryId;
        remember(prev, entryId);
        touch();
        return true;
    }

    void setShuffle(bool on)
    {
        if (_shuffle == on)
            return;
        _shuffle = on;
        _history.clear();
        rebuildShuffle();
        touch();
    }
    void setRepeat(RepeatMode m)
    {
        if (_repeat == m)
            return;
        _repeat = m;
        touch();
    }

    // The entry playback should move to for automatic advance (track
    // ended) or explicit next. RepeatOne applies only to automatic
    // advance (ended=true). Returns 0 when playback should stop.
    quint64 advance(bool automaticEnd)
    {
        if (_entries.isEmpty())
            return 0;
        if (automaticEnd && _repeat == RepeatMode::One && _currentEntryId != 0)
            return _currentEntryId;
        if (_shuffle) {
            const int pos = _shuffleOrder.indexOf(_currentEntryId);
            if (pos < 0 && !_shuffleOrder.isEmpty())
                return takeNext(_shuffleOrder.first());
            if (pos >= 0 && pos + 1 < _shuffleOrder.size())
                return takeNext(_shuffleOrder[pos + 1]);
            if (_repeat == RepeatMode::All && !_shuffleOrder.isEmpty()) {
                rebuildShuffle();
                // Avoid immediately repeating the same entry on wrap when
                // the queue has more than one entry.
                if (_shuffleOrder.size() > 1
                    && _shuffleOrder.first() == _currentEntryId)
                    std::swap(_shuffleOrder[0], _shuffleOrder[1]);
                return takeNext(_shuffleOrder.first());
            }
            return 0;
        }
        const int cur = indexOfEntry(_currentEntryId);
        if (cur < 0)
            return takeNext(_entries.first().entryId);
        if (cur + 1 < _entries.size())
            return takeNext(_entries[cur + 1].entryId);
        if (_repeat == RepeatMode::All)
            return takeNext(_entries.first().entryId);
        return 0;
    }

    // Non-mutating preview of advance(false) for next-track
    // preparation. Shuffle+repeat-all wrap reshuffles on the real
    // advance, so a peeked wrap entry is advisory only; consumers
    // must re-validate by entry id before use.
    quint64 peekAdvance() const
    {
        if (_entries.isEmpty())
            return 0;
        if (_shuffle) {
            const int pos = _shuffleOrder.indexOf(_currentEntryId);
            if (pos < 0 && !_shuffleOrder.isEmpty())
                return _shuffleOrder.first();
            if (pos >= 0 && pos + 1 < _shuffleOrder.size())
                return _shuffleOrder[pos + 1];
            if (_repeat == RepeatMode::All && !_shuffleOrder.isEmpty())
                return _shuffleOrder.first();
            return 0;
        }
        const int cur = indexOfEntry(_currentEntryId);
        if (cur < 0)
            return _entries.first().entryId;
        if (cur + 1 < _entries.size())
            return _entries[cur + 1].entryId;
        if (_repeat == RepeatMode::All)
            return _entries.first().entryId;
        return 0;
    }

    // Non-mutating look-ahead for the track cache: up to `n` entry ids
    // that would play after the current one, following the same order
    // rules as advance (shuffle order, repeat-all wrap). Advisory only,
    // like peekAdvance.
    QList<quint64> upcoming(int n) const
    {
        QList<quint64> out;
        QList<quint64> order;
        if (_shuffle) {
            order = _shuffleOrder;
        } else {
            order.reserve(_entries.size());
            for (const QueueEntry &e : _entries)
                order.append(e.entryId);
        }
        if (order.isEmpty() || n <= 0)
            return out;
        const int pos = order.indexOf(_currentEntryId);
        for (int i = 1; out.size() < n && i <= order.size(); ++i) {
            int idx = pos + i;
            if (idx >= order.size()) {
                if (_repeat != RepeatMode::All)
                    break;
                idx %= order.size();
            }
            if (order[idx] == _currentEntryId)
                break;
            out.append(order[idx]);
        }
        return out;
    }

    // Non-mutating preview of previous (0 when there is none).
    quint64 peekPrevious() const
    {
        if (_shuffle) {
            for (qsizetype i = _history.size() - 1; i >= 0; --i) {
                if (_history[i] != _currentEntryId && indexOfEntry(_history[i]) >= 0)
                    return _history[i];
            }
            return 0;
        }
        const int cur = indexOfEntry(_currentEntryId);
        return cur > 0 ? _entries[cur - 1].entryId : 0;
    }

    // Previous: within-track restart is the caller's decision (position
    // threshold). Here: shuffle walks history; sequential steps back.
    quint64 previous()
    {
        if (_entries.isEmpty())
            return 0;
        if (_shuffle) {
            while (!_history.isEmpty()) {
                const quint64 h = _history.takeLast();
                if (indexOfEntry(h) >= 0 && h != _currentEntryId)
                    return takeNext(h, /*recordHistory=*/false);
            }
            return _currentEntryId;
        }
        const int cur = indexOfEntry(_currentEntryId);
        if (cur > 0)
            return takeNext(_entries[cur - 1].entryId);
        return _currentEntryId;
    }

    // Restore persisted state without bumping entry ids collision-wise.
    void restore(QList<QueueEntry> entries, quint64 currentEntryId, bool shuffleOn,
                 RepeatMode repeat, quint64 nextEntryId)
    {
        _entries.clear();
        _entries.reserve(qMin(entries.size(), kMaxQueueEntries));
        QSet<quint64> ids;
        quint64 maxId = 0;
        for (auto &entry : entries) {
            if (_entries.size() == kMaxQueueEntries)
                break;
            if (entry.entryId == 0 || entry.entryId > kMaxQueueEntryId
                || ids.contains(entry.entryId) || !queueTrackFits(entry.track))
                continue;
            maxId = qMax(maxId, entry.entryId);
            ids.insert(entry.entryId);
            _entries.append(std::move(entry));
        }
        _currentEntryId = indexOfEntry(currentEntryId) >= 0 ? currentEntryId : 0;
        _shuffle = shuffleOn;
        _repeat = repeat;
        _nextEntryId = qMax(maxId + 1, qMin(nextEntryId, kMaxQueueEntryId + 1));
        _history.clear();
        rebuildShuffle();
        touch();
    }
    quint64 nextEntryId() const { return _nextEntryId; }

    QJsonObject queueJson() const
    {
        QJsonObject o;
        o.insert(QStringLiteral("revision"), double(_revision));
        o.insert(QStringLiteral("currentEntryId"), double(_currentEntryId));
        o.insert(QStringLiteral("shuffle"), _shuffle);
        o.insert(QStringLiteral("repeat"),
                 _repeat == RepeatMode::All ? QStringLiteral("all")
                 : _repeat == RepeatMode::One ? QStringLiteral("one")
                                              : QStringLiteral("off"));
        o.insert(QStringLiteral("nextEntryId"), double(_nextEntryId));
        QJsonArray arr;
        for (const QueueEntry &e : _entries)
            arr.append(e.toJson());
        o.insert(QStringLiteral("entries"), arr);
        return o;
    }

private:
    void remember(quint64 previous, quint64 next)
    {
        if (previous == 0 || previous == next || !_shuffle)
            return;
        if (_history.size() >= kMaxQueueEntries)
            _history.removeFirst();
        _history.append(previous);
    }

    quint64 takeNext(quint64 entryId, bool recordHistory = true)
    {
        if (recordHistory)
            remember(_currentEntryId, entryId);
        _currentEntryId = entryId;
        touch();
        return entryId;
    }
    void rebuildShuffle()
    {
        _shuffleOrder.clear();
        if (!_shuffle)
            return;
        _shuffleOrder.reserve(_entries.size());
        for (const QueueEntry &e : _entries)
            _shuffleOrder.append(e.entryId);
        std::shuffle(_shuffleOrder.begin(), _shuffleOrder.end(), _rng);
        // Keep the current entry first so advance starts after it.
        const int pos = _shuffleOrder.indexOf(_currentEntryId);
        if (pos > 0)
            std::swap(_shuffleOrder[0], _shuffleOrder[pos]);
    }
    void touch() { ++_revision; }

    QList<QueueEntry> _entries;
    QList<quint64> _shuffleOrder;
    QList<quint64> _history;
    quint64 _currentEntryId = 0;
    quint64 _nextEntryId = 1;
    quint64 _revision = 0;
    bool _shuffle = false;
    RepeatMode _repeat = RepeatMode::Off;
    std::mt19937_64 _rng;
};

inline RepeatMode repeatFromString(const QString &s)
{
    if (s == QLatin1String("all"))
        return RepeatMode::All;
    if (s == QLatin1String("one"))
        return RepeatMode::One;
    return RepeatMode::Off;
}

} // namespace vb::ytmusic
