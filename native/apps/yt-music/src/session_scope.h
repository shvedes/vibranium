#pragma once

// Session independence for the daemonized backend (ARCHITECTURE.md
// "Surviving shell restarts").
//
// `--daemonize` detaches from the launcher's process session, but systemd
// still accounts the process to the unit that started it: the shell's
// `vibranium-shell.service` (KillMode=control-group). A shell reload or a
// Vibranium update restarts that unit and kills every process in its
// cgroup, so playback stopped. With `keepPlayingOnShellRestart` the daemon
// asks the systemd user manager for its own transient scope (what
// `systemd-run --scope` does), over D-Bus and asynchronously: no process
// is spawned and the main thread never waits. The scope is
// PartOf=graphical-session.target, so ending the session still stops it.
//
// Pure helpers are separate from the D-Bus call so they are unit-tested.

#include <QString>

#include <functional>
#include <sys/types.h>

namespace vb::ytmusic::session {

// The unit owning a process, from the text of /proc/<pid>/cgroup (cgroup v2
// line "0::/user.slice/.../app.slice/vibranium-shell.service"): the last path
// component that names a unit (".service" or ".scope"), else empty.
QString unitFromCgroup(const QString &procCgroupText);

// The scope this daemon creates for itself.
QString scopeNameFor(pid_t pid);

// True when `unit` is already a scope of ours (nothing to do), so a second
// start or a settings toggle never stacks scopes.
bool isOwnScope(const QString &unit);

// The unit this process belongs to right now (reads /proc/self/cgroup).
QString currentUnit();

// Asks the systemd user manager (session bus) to move this process into
// its own transient scope. Completes once, on the caller's thread, with an
// empty error on success. Without a session bus or a systemd user manager
// (tests pin the bus to a dead address) it completes with the D-Bus error.
void moveToOwnScope(pid_t pid, std::function<void(const QString &error)> done);

// Update handoff: the build the launch path points to now, compared with
// the executable this process runs. True only when both resolve and differ
// and the new one is executable.
bool buildReplaced(const QString &launchPath, const QString &runningExe);

} // namespace vb::ytmusic::session
