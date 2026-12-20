#pragma once

#include <QtGlobal>

#if defined(__GLIBC__)
#include <malloc.h>
#endif

namespace vb::host {

// Call after a large temporary workload has settled and released its
// objects. The app owns the timing because trim touches all arenas.
inline void trimAllocator()
{
#if defined(__GLIBC__)
    malloc_trim(0);
#endif
}

} // namespace vb::host
