#pragma once

#include <cstddef>
#include <string>

namespace vb::mediainfo {

// MediaInfo's default Details report for `path`, the same text the
// `mediainfo` CLI prints, truncated to `maxBytes`. This entry point uses
// only standard C++ types so non-Qt services can link the archive.
bool mediaInfoTextDump(const std::string &path, std::string *dump,
                       std::size_t maxBytes = 512 * 1024);

} // namespace vb::mediainfo
