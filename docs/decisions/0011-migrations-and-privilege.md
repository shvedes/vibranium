# 0011 — Migration runner, ordering and privilege model

**Status:** Accepted (Phase 1, 2026-12-30)

## Context

`src/commands/vb-update-migrate` currently identifies migrations by basename only,
has no lock, timeout, backup or non-interactive failure path, and prompts
`Skip and continue?` on failure. `vb-update-add-migration` pre-creates markers
and derives names from git HEAD time. Migrations run from
`data/system/install/post-install/40-migrations.sh` and `src/commands/vb-update`; no migrate unit
exists. `vb-setup` has no root rights. `data/system/extras/usr/local/bin/su-bridge`
exports the whole session environment to root and selects a user heuristically;
checkout editor hooks call it, and the removed Spotify `/opt` chmod hook
previously changed `/opt`.

## Decision

1. **Migration identity and runner.** Migrations are identified by a stable
   migration id (their basename); an existing marker means applied regardless
   of later script edits, so a migration that must run again needs a new file
   name. The content hash is kept only for the `--list` report. The runner takes a
   lock, runs each migration in a process group with a timeout and kills the
   group on timeout, writes an atomic multi-file backup with symlink-safe,
   quota-bounded paths, and records explicit declared non-file side effects
   (unit enablement, mime/portal state, package operations). A failure
   restores the files and leaves a non-blocking notification with Retry and
   Show log; it never prompts interactively and never blocks login. Marks are
   written only after success, and fresh installs pre-seed completed markers.
   Crash recovery is idempotent through the same markers.
2. **Migration ordering.** Migrations run from `vb-update`/post-install with
   the daemon stopped or under the daemon's `adoptLocked` contract, and the
   shell does not depend on a migrate unit. If a future migrate unit is
   introduced, it must declare `After=`/`Requires=` with its readers and have
   a degraded-mode failure surface; it must not join `graphical-session.target`
   in parallel with shell/daemon. A sacrificial migration exercises
   mimeapps/portal/wants side effects before switch-over.
3. **Privilege model.** User-home work stays in `vb-setup`. System changes go
   through a packaged sudo-invoked helper (`/usr/libexec/vibranium/vb-sys`)
   with fixed, validated subcommands and caller-derived target user; it must
   not export arbitrary session environment or accept root requests from an
   untrusted user. `su-bridge` and `/usr/local/bin` are retired; polkit
   actions and udev/ALPM files ship from `/usr/share` and `/usr/lib`, never
   `/etc`. Per-user hooks that mutate foreign packages are removed or
   redesigned as system-only integration.
4. **Unsafe hooks and downloads.** Remove the Spotify `/opt` chmod hook and
   unpinned remote-code-as-root installers (`vb-setup-ufw`,
   `vb-setup-docker`, mpv config clone, Discord/Vencord `releases/latest`,
   unpinned `yay`); replace with pinned inputs or documented optional manual
   steps.

## Consequences

- Failed migrations cannot strand a login or require an interactive answer;
  backups and declared side effects make rollback and audit tractable.
- Package installs have a single privilege path with fixed operations, and
  foreign-package mutation is out of scope for Vibranium hooks. The Spotify and
  Discord hooks and their patch commands are removed completely in M16; only
  the editor theme hooks remain (packaged through `vb-libalpm-hook`).
