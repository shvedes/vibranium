#pragma once

// Reusable systemd-scope helpers, generalized from the salvage
// yt-music session_scope. A GUI app moves itself out of the
// launching unit's cgroup (the shell's service dies on reload) into
// its own transient user scope that is PartOf the graphical session,
// so logout still stops it. The pure helpers are separate from the
// D-Bus call so unit tests cover them without systemd.

#include <QString>

#include <functional>
#include <sys/types.h>

namespace vb::session {

// The unit owning a process, from the text of /proc/<pid>/cgroup
// (cgroup v2 line "0::/user.slice/.../app.slice/vibranium-shell.service"):
// the last path component that names a unit (".service" or ".scope"),
// else empty.
QString unitFromCgroup(const QString &procCgroupText);

// The scope name this process creates for itself under `prefix`
// (default "vibranium-"): prefix + pid + ".scope".
QString scopeNameFor(pid_t pid, const QString &prefix = QStringLiteral("vibranium-"));

// True when `unit` is a scope under `prefix` (nothing to do, so a
// second start never stacks scopes).
bool isOwnScope(const QString &unit, const QString &prefix = QStringLiteral("vibranium-"));

// True when `unit` is this application's own transient user unit
// (the systemd-run launch): already independent of the shell and of
// the runtime cgroups, so no scope move is needed or wanted.
bool isOwnUnit(const QString &unit, const QString &ownUnit);

// The unit this process belongs to right now (reads /proc/self/cgroup).
QString currentUnit();

// Asks the systemd user manager (session bus) to move `pid` into the
// scope `scopeName`. Completes once, on the caller's thread, with an
// empty error on success. Without a session bus or a systemd user
// manager it completes with the D-Bus error. The move is async: no
// process is spawned and the main thread never waits.
void moveToOwnScope(pid_t pid, const QString &scopeName, const QString &description,
                    std::function<void(const QString &error)> done);

// Convenience overload: scopeNameFor(pid) with the generic prefix.
inline void moveToOwnScope(pid_t pid, std::function<void(const QString &error)> done)
{
    moveToOwnScope(pid, scopeNameFor(pid), QStringLiteral("Vibranium application"),
                   std::move(done));
}

// Update handoff: the build the launch path points to now, compared
// with the executable this process runs. True only when both resolve
// and differ and the new one is executable.
bool buildReplaced(const QString &launchPath, const QString &runningExe);

} // namespace vb::session
