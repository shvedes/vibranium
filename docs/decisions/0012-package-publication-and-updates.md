# 0012 — Package publication, update flow and dependencies

**Status:** Accepted (Phase 1, 2026-12-30)

## Context

Package publication for `.pkg.tar.zst` files is on hold pending a repository
or other hosting decision. Accepted while on hold: local `makepkg` with one
password prompt per update via `sudo pacman -U`; `Update Vibranium` and
`Update system` stay separate; full `-Syu` belongs to `Update system`; the
meta package always pulls the same themes and `Update Vibranium` updates them.
Current scripts use git/`8.8.8.8` fetches, `vb-pkg-update`/`install` use
`-Sy`/targeted installs, and several bootstrap scripts pipe unpinned remote
code to `sudo bash`.

## Decision

1. **Publication stays on hold.** The local build path is the contract until a
   repository/hosting exists. Revisit when hosting is available; adoption
   requires a decision covering signing/keyring, `SigLevel`, revocation,
   verification in `Update Vibranium`, and whether the password prompt
   remains. Do not silently switch package sources.
2. **Local `Update Vibranium` flow.** Check installed Qt/Quickshell/Hyprland
   compatibility against package metadata before changing anything. Build
   Vibranium packages from the selected release/upstream source as the user
   with `makepkg`, then run `sudo pacman -U` over only Vibranium packages
   with one password prompt. Refuse if the transaction would touch another
   package or the system versions do not match; offer `Update system`
   instead. Never refresh system repos or perform a partial upgrade.
3. **`Update system` stays full `-Syu`.** `vb-pkg-update` remains the Update
   system flow; in package mode it and `vb-pkg-install` use full
   `pacman -Syu --needed` (or `yay -Syu`) transactions instead of partial
   refreshes/targeted installs, so the menu features survive without partial
   upgrades. `vb-update-system` is a compatibility alias for `vb-pkg-update`.
   `release`/`upstream` map to package channels; branch/stashed developer
   state uses the developer overlay or local build.
4. **Fetch/timer contract.** Replace the git-based `vb-update-fetch` timer
   contract and the `8.8.8.8` ping loop with bounded metadata/version checks
   that do not block boot; `vibranium-update.service` must not retry
   unboundedly offline. Package paths replace `%h/.local/share/vibranium/src/commands/`
   in timers/units; `shell/services/system/Update.qml` and `vb-version` consume the same status
   file.
5. **Dependencies and rollback details.** Pin or remove remote-code-as-root
   bootstraps and AUR-only candidates (`app2unit`, `ly`, `bluetui`, `compsize`,
   `wshift`): packages use distribution packages or pinned commits only;
   `wshift` is optional until pinned. Keep `--allow-downgrade` explicit,
   set paccache/cache retention in `vb-update` policy, and define backup scope
   separately from migration backups. `--previous` states that it cannot undo
   pacman/systemctl side effects.
6. **Provider harness readiness.** Package and VM provider harness capability
   (writable systemd/nspawn container, real package build/install/remove/upgrade
   scenarios, Hyprland launch and pinned image) is required before Step 8
   proof; until then `BLOCK` is explicit gate debt (informational through
   Step 5 per #35 §5, blocking or waived before Step 8).

## Amendment — GitHub Releases without signing (2027-01-02)

The project owner decided not to introduce package or manifest signing for the
initial GitHub Releases channel. The trust boundary is GitHub's HTTPS release
delivery, the protected publish workflow (write permissions limited to the
publish job after required gates) and SHA-256 verification of the release
manifest's package set. The signing/keyring/`SigLevel`/revocation clause in
Decision 1 is explicitly waived for this channel; revisit a signed manifest
only if packages are distributed through mirrors or third-party channels.
Theme licensing/provenance is excluded from the initial package-publication
plan (decision 0008 amendment); the documented theme notice gap is not a gate
for this channel.

The project owner selected GitHub Releases in
[`shvedes/vibranium`](https://github.com/shvedes/vibranium) as the package
hosting; there is no separate hosting service. This satisfies the hosting
prerequisite in Decision 1 for the `release`/`upstream` GitHub Releases
channels. Publication still goes only through the gated release workflow
specified in `docs/design/package-ci-cd.md` (not through local builds), and
the `release`/`upstream` manifest and client switch remain implementation
steps before it is enabled.

## Finalized channel and developer-overlay contract (M16)

`src/commands/vb-lib-channel` is the single policy owner:

- `release` and `upstream` are the only package channels; all channel status
  reads, writes and package-mode detection go through it.
- In package mode `vb-dev-switch-channel release|upstream` only saves
  `$VIBRANIUM_STATE/package-channel`; `vb-update` / `vb-update-packages`
  build and install it. Named branches and stashed/uncommitted local edits
  are refused as channel state and require `vb-dev overlay on` or
  `vb-dev install` (local build).
- `vb-pkg-update` and `vb-pkg-install` stay available in package mode and use
  full `pacman -Syu --needed` (or `yay -Syu`) transactions; `Update system`
  stays full `-Syu` through `vb-pkg-update` (`vb-update-system` alias).
- `vb-dev` (thin wrapper over `tools/ci/run`) owns `run <app>`, `session`,
  `overlay on/off/status/strike`, `test` and `install`, with copied settings
  by default, a `--live-data` guard against unreleased migrations, and a
  durable three-strike removal of crash-looping drop-ins. An active overlay
  blocks package updates. See [Developer workflow](../understanding/developer-workflow.md)
  for modes, caveats and the headless verification boundary.

## Consequences

- The local update story is explicit and keeps updates to Vibranium packages
  atomic; publication can be adopted later behind a defined decision.
- Unpinned remote-code-as-root paths and partial-upgrade commands have a
  concrete retirement target before switch-over.
