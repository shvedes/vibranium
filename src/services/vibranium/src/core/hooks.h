#pragma once

// Race-suite instrumentation. Compiled in only with -DVB_TEST_HOOKS
// (the tests/vibranium-hooks binary); the release binary contains none
// of these strings or code paths, which the contract suite asserts.
//
//   VB_TEST_HOLDER_LOG       JSONL acquire/release of the lifetime lock
//   VB_TEST_HOLDER_PID_FILE  pid of the current lock holder
//   VB_TEST_RENAME_LOG       JSONL of every commit rename
//   VB_TEST_CRASH_AT=<name>  SIGKILL self at the named commit point:
//                            after-data, after-revision, after-pub1,
//                            before-manifest, after-manifest,
//                            before-signal

#include <string>

namespace vb::hooks {

#ifdef VB_TEST_HOOKS
void lockAcquired();
void lockReleased();
void renaming(const std::string &targetPath);
void point(const char *name);
#else
inline void lockAcquired() {}
inline void lockReleased() {}
inline void renaming(const std::string &) {}
#endif

} // namespace vb::hooks

// Crash points are a macro so the point names never reach the release
// binary's string table.
#ifdef VB_TEST_HOOKS
#define VB_HOOK_POINT(name) ::vb::hooks::point(name)
#else
#define VB_HOOK_POINT(name) ((void)0)
#endif
