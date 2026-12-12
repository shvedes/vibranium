#pragma once

#include <atomic>

#ifdef HAVE_GIO
typedef struct _GCancellable GCancellable;
#endif

// Each job owns a flag for native loops and, when needed, a GIO cancellation
// handle for I/O already in flight.
class CancelToken {
public:
    CancelToken() = default;
    ~CancelToken();

    CancelToken(const CancelToken &) = delete;
    CancelToken &operator=(const CancelToken &) = delete;

    void cancel() noexcept;

    bool cancelled() const noexcept
    {
        return _cancelled.load(std::memory_order_relaxed);
    }

    explicit operator bool() const noexcept { return cancelled(); }

    // libcups takes a pointer to an integer cancellation flag and polls it
    // cooperatively while connecting or enumerating. The storage belongs to
    // this token, so the pointer stays valid for every operation that holds
    // the token. CUPS reads it as a plain int; cancel() publishes with an
    // atomic store so the worker thread observes the change.
    int *cupsCancel() const noexcept
    {
        return const_cast<int *>(&_cupsCancel);
    }

#ifdef HAVE_GIO
    // Borrowed for the job's lifetime.
    GCancellable *gio() const;
#endif

private:
    std::atomic_bool _cancelled{false};
    mutable int _cupsCancel = 0;
#ifdef HAVE_GIO
    mutable std::atomic<GCancellable *> _gio{nullptr};
#endif
};
