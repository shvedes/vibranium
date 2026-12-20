#pragma once

// Idle-footprint hygiene for the resident daemon (the clipboard
// service's pattern): return free heap pages and drop resident clean
// file-backed pages (this binary's text and read-only data, large
// shared-library text). Ranges holding relocated private copies are
// skipped. Dropped pages refault from the page cache on next use, so
// the call is cheap to undo and safe at any quiet point.

namespace vb::memory {

void trimResident();

} // namespace vb::memory
