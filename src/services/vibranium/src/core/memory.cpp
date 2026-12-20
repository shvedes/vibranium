#include "core/memory.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <malloc.h>
#include <sys/mman.h>
#include <unistd.h>
#include <utility>
#include <vector>

namespace vb::memory {
namespace {

struct Range {
    uintptr_t start = 0;
    std::size_t length = 0;
    bool executable = false;
    bool self = false;      // this binary's own mapping
    bool clean = true;      // no COW (anonymous) pages: safe to drop
};

std::vector<Range> fileBackedReadOnly()
{
    std::vector<Range> out;
    FILE *smaps = std::fopen("/proc/self/smaps", "re");
    if (smaps == nullptr)
        return out;
    char self[4096] = {0};
    const ssize_t n = ::readlink("/proc/self/exe", self, sizeof(self) - 1);
    const std::size_t selfLen = n > 0 ? static_cast<std::size_t>(n) : 0;
    char line[4096];
    Range *current = nullptr;
    while (std::fgets(line, sizeof(line), smaps) != nullptr) {
        char *end = nullptr;
        const unsigned long long lo = std::strtoull(line, &end, 16);
        if (end != nullptr && *end == '-' && end != line) {
            current = nullptr;
            const unsigned long long hi = std::strtoull(end + 1, &end, 16);
            while (*end == ' ')
                end++;
            // perms: r w x p
            if (std::strlen(end) < 4 || end[1] == 'w')
                continue;
            const char *path = std::strchr(end, '/');
            if (path == nullptr)
                continue;
            Range range;
            range.start = static_cast<uintptr_t>(lo);
            range.length = static_cast<std::size_t>(hi - lo);
            range.executable = end[2] == 'x';
            const std::size_t pathLen = std::strcspn(path, "\n");
            range.self = selfLen > 0 && pathLen == selfLen && std::strncmp(path, self, selfLen) == 0;
            out.push_back(range);
            current = &out.back();
        } else if (current != nullptr && std::strncmp(line, "Anonymous:", 10) == 0) {
            // Relocated (RELRO) pages are private copies; dropping them
            // would lose the relocations.
            current->clean = std::strtoull(line + 10, nullptr, 10) == 0;
        }
    }
    std::fclose(smaps);
    return out;
}

} // namespace

void trimResident()
{
    const std::vector<Range> ranges = fileBackedReadOnly();
    ::malloc_trim(0);
    // Every clean page of this binary (text, rodata, unwind tables) and
    // large library text.
    for (const Range &range : ranges) {
        if (range.clean && (range.self || (range.executable && range.length >= 128 * 1024)))
            ::madvise(reinterpret_cast<void *>(range.start), range.length, MADV_DONTNEED);
    }
}

} // namespace vb::memory
