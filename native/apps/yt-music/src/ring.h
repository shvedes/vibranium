#pragma once

// Bounded single-producer/single-consumer PCM ring (interleaved float32
// frames). The decoder thread is the sole producer; the PipeWire process
// callback (or the null consumer) is the sole consumer. Indices are
// lock-free atomics and storage is preallocated. A
// consumer either acquires the flush gate immediately or returns without
// touching the PCM. The producer holds it only while resetting indices.
// Storage is deliberately uninitialized (malloc): the ring indices
// alone govern which frames are valid, and untouched capacity pages
// stay out of RSS until the producer actually writes them, so a
// minutes-long ring costs address space, not resident memory, idle.

#include <QtGlobal>

#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <new>
#include <thread>

namespace vb::ytmusic {

static_assert(std::atomic<qsizetype>::is_always_lock_free);

class PcmRing {
public:
    explicit PcmRing(qsizetype capacityFrames)
        : _capacity(capacityFrames)
        , _data(static_cast<float *>(std::malloc(
              static_cast<size_t>(capacityFrames) * 2 * sizeof(float))), // stereo interleaved
              &std::free)
    {
        if (!_data)
            throw std::bad_alloc();
    }
    PcmRing(const PcmRing &) = delete;
    PcmRing &operator=(const PcmRing &) = delete;

    qsizetype capacityFrames() const { return _capacity; }

    // Producer side. Returns frames written (may be partial).
    qsizetype write(const float *samples, qsizetype frames)
    {
        const qsizetype head = _writeIdx.load(std::memory_order_relaxed);
        const qsizetype tail = _readIdx.load(std::memory_order_acquire);
        const qsizetype freeFrames = _capacity - (head - tail);
        const qsizetype n = frames < freeFrames ? frames : freeFrames;
        if (n <= 0)
            return 0;
        const qsizetype pos = head % _capacity;
        const qsizetype first = _capacity - pos < n ? _capacity - pos : n;
        std::memcpy(&_data[static_cast<size_t>(pos) * 2], samples,
                    static_cast<size_t>(first) * 2 * sizeof(float));
        if (n > first)
            std::memcpy(&_data[0], samples + static_cast<size_t>(first) * 2,
                        static_cast<size_t>(n - first) * 2 * sizeof(float));
        _writeIdx.store(head + n, std::memory_order_release);
        return n;
    }

    // Consumer side. A reader never waits for a concurrent flush.
    qsizetype read(float *out, qsizetype frames)
    {
        if (_flushGate.test_and_set(std::memory_order_acquire))
            return 0;
        const qsizetype tail = _readIdx.load(std::memory_order_relaxed);
        const qsizetype head = _writeIdx.load(std::memory_order_acquire);
        const qsizetype avail = head - tail;
        const qsizetype n = frames < avail ? frames : avail;
        if (n <= 0) {
            _flushGate.clear(std::memory_order_release);
            return 0;
        }
        const qsizetype pos = tail % _capacity;
        const qsizetype first = _capacity - pos < n ? _capacity - pos : n;
        std::memcpy(out, &_data[static_cast<size_t>(pos) * 2],
                    static_cast<size_t>(first) * 2 * sizeof(float));
        if (n > first)
            std::memcpy(out + static_cast<size_t>(first) * 2, &_data[0],
                        static_cast<size_t>(n - first) * 2 * sizeof(float));
        _readIdx.store(tail + n, std::memory_order_release);
        _flushGate.clear(std::memory_order_release);
        return n;
    }

    // Producer side. Reclaim stale frames only once any in-progress
    // consumer copy has finished. The write index never moves backward.
    void flush()
    {
        while (_flushGate.test_and_set(std::memory_order_acquire))
            std::this_thread::yield();
        _readIdx.store(_writeIdx.load(std::memory_order_relaxed), std::memory_order_release);
        _flushGate.clear(std::memory_order_release);
    }

    qsizetype availableFrames() const
    {
        const qsizetype head = _writeIdx.load(std::memory_order_acquire);
        const qsizetype tail = _readIdx.load(std::memory_order_acquire);
        const qsizetype n = head - tail;
        return qBound(qsizetype(0), n, _capacity);
    }
private:
    const qsizetype _capacity;
    std::unique_ptr<float[], decltype(&std::free)> _data;
    alignas(64) std::atomic<qsizetype> _writeIdx{0};
    alignas(64) std::atomic<qsizetype> _readIdx{0};
    alignas(64) std::atomic_flag _flushGate = ATOMIC_FLAG_INIT;
};

} // namespace vb::ytmusic
