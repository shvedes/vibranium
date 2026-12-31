# 0007 — Transport and API contracts

**Status:** Accepted (Phase 0, 2026-12-30)

## Context

The transport/API inventory at baseline is recorded in
[`docs/design/transport-inventory.md`](../design/transport-inventory.md). It
covers the shell JSON-lines Unix socket, the settings daemon and clipboard
D-Bus services, internal app/control interfaces, external standard D-Bus
interfaces (MPRIS, `org.freedesktop.FileManager1`, FileChooser portal,
notifications), native backend stdio JSON-lines protocols, QML module URIs and
systemd/D-Bus activation files. The refactor must not silently change these
contracts while moving or splitting modules.

## Decision

1. **The inventory is the single owner document** for transports and API
   surfaces. Adding, removing or versioning a cross-module/cross-process
   transport or interface updates `docs/design/transport-inventory.md` in the
   same change, together with its tests and callers. Module `ARCHITECTURE.md`
   files remain the detailed module contracts where legacy suites read them.
2. **External standards stay exact.** MPRIS `org.mpris.MediaPlayer2`/`.Player`,
   `org.freedesktop.FileManager1`, `org.freedesktop.impl.portal.FileChooser`
   / `Request`, `org.freedesktop.Notifications` and other external standard
   interfaces keep their standard names and shapes; never introduce `.v2`
   variants of standard interfaces. Changes are restricted to optional,
   backward-compatible extensions (for example adding an MPRIS property) or
   are not made.
3. **Internal D-Bus interfaces are versioned by name.** `org.vibranium.Daemon1`,
   `org.vibranium.Clipboard1`, `org.vibranium.AppControl1`,
   `org.vibranium.Audio1` and `org.vibranium.Annotation1` keep their current
   version suffix. Incompatible method/signature/property changes create a
   new versioned interface and keep the old one until callers migrate; adding
   optional properties/methods within a version is allowed. The same rule
   applies to the bus names and object paths in the inventory.
4. **Shell socket protocol stays `v1:` JSON-lines.** The hello exchange
   (`{"hello":1,...}`), `v1:` request envelopes with ids, progress lines and
   the limits in `shell/common/ARCHITECTURE.md` are the contract implemented
   by `shell/common/bus/**`, `src/commands/vb-shell` and
   `src/lib/cli/include/vb/cli/shellclient.h`. The socket transport is kept
   (not replaced by D-Bus in Phase 0). An incompatible frame change bumps the
   protocol version in both server/client and keeps the old protocol until
   callers migrate; client/server/contract tests change in the same commit.
5. **Native backend stdio protocols keep their integer handshake.**
   `src/ui-kit/Vibranium/Common/Io/NativeBackend.qml` accepts a backend `ready`
   event with `protocol`; `requiredProtocol` rejects mismatches. Current
   backends are protocol 1 except Text Editor protocol 2; incompatible
   backend messages bump the protocol number in the backend, its QML bridge
   and inventory. The Text Editor pilot's typed API transition (M8) keeps the
   current protocol contract until it explicitly bumps it.
6. **QML module URIs stay stable.** `Vibranium.Common.{Context,Core,Graph,Io,Menu,Music,Ui}`
   1.0 and `Vibranium.Host` 1.0 keep their URIs and module boundaries;
   `Vibranium.Common.*` moves (if any) preserve those URIs and their seven
   submodules. Shell `qs.*` URIs remain path-derived and stable under
   [0002](0002-shell-common-home.md).
7. **Activation files remain deliberate.** Systemd user units and D-Bus
   activation `.service` files listed in the inventory are package/template
   artifacts; duplicate hardcoded `data/system/systemd/user/app-org.vibranium.*.service`
   vs staged `src/apps/*/share/*.service[.in]` entries are recorded debt for
   packaging milestones, not silently regenerated or deleted in Phase 0.
   New internal activation files follow the same inventory and version rules.

## Consequences

- Callers and consumers can rely on the documented transport names, versions
  and handshakes through the migration; refactors that touch them must
  update the inventory and tests.
- M8's typed API work has an explicit compatibility boundary instead of
  changing the `request(command,args)` bridge or stdio protocols implicitly.
