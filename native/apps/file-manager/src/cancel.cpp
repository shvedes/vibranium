#include "cancel.h"

#ifdef HAVE_GIO
#include <gio/gio.h>
#endif

CancelToken::~CancelToken()
{
#ifdef HAVE_GIO
    if (auto *handle = _gio.load(std::memory_order_relaxed))
        g_object_unref(handle);
#endif
}

void CancelToken::cancel() noexcept
{
    _cancelled.store(true);
    __atomic_store_n(&_cupsCancel, 1, __ATOMIC_RELAXED);
#ifdef HAVE_GIO
    g_cancellable_cancel(_gio.load());
#endif
}

#ifdef HAVE_GIO
GCancellable *CancelToken::gio() const
{
    GCancellable *handle = _gio.load();
    if (handle != nullptr)
        return handle;

    auto *created = g_cancellable_new();
    if (!_gio.compare_exchange_strong(handle, created)) {
        g_object_unref(created);
        return handle;
    }
    // The ordered loads and stores cover cancellation racing installation.
    if (_cancelled.load())
        g_cancellable_cancel(created);
    return created;
}
#endif
