#pragma once

// Process environment, clocks, logging and identifiers.

#include <cstdint>
#include <initializer_list>
#include <string>

namespace vb::env {

// Value of an environment variable, "" when unset or empty.
std::string get(const char *name);
// First non-empty value among the names (preferred spelling first,
// compatibility aliases after it).
std::string first(std::initializer_list<const char *> names);
bool isSet(const char *name);
int64_t getInt(std::initializer_list<const char *> names, int64_t fallback);

// $HOME, else the passwd entry.
std::string home();
// XDG base directory with its spec fallback under $HOME.
std::string xdg(const char *name, const char *homeTail);

int64_t nowMs();
void sleepMs(int ms);

// Random RFC 4122 v4 UUID, lowercase 8-4-4-4-12 (QUuid shape).
std::string uuid();

// Program name used in diagnostics (basename of argv[0]).
void setProgramName(const char *argv0);
const std::string &programName();
// "<prog>: <text>" on stderr, flushed.
void log(const std::string &text);
// Only with VB_VIBRANIUM_DEBUG set.
void debug(const std::string &text);

} // namespace vb::env
