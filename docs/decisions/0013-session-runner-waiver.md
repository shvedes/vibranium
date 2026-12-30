# 0013 — Session runner proof and VM gate waiver

**Status:** Accepted (Phase 1, 2026-12-30)

## Context

The VM session provider (`tools/providers/session/`) needs a pinned Arch
qcow2 image, KVM and a disposable runner. GitHub-hosted runners do not
provide usable nested KVM; self-hosted runners must never execute untrusted
PR code. The package provider currently runs read-only without systemd and
cannot prove install/upgrade/migration/login. The accepted policy in #35 is
Podman standard, VM session tests, no merge blocking until a runner is proven,
and a recorded waiver if GitHub runners cannot provide it.

## Decision

1. **Record the VM gate waiver now.** Session tests remain an explicit
   provider with BLOCK gate debt and do not block merges until a disposable
   runner is proven. The waiver is revisited before the packaging/switch-over
   proof (Step 6/8); no PR-controlled code may run on a self-hosted runner to
   get around it.
2. **Prove a runner before claiming session coverage.** A future proof must
   pin the VM image/Archive snapshot, use `-snapshot`/ephemeral overlays,
   run only trusted events, keep the image and credentials off PR code, and
   verify the provider's recorded result rather than a SKIP. If no runner is
   available at Step 8, record the accepted waiver explicitly rather than
   weakening the proof.
3. **Fix provider harness before proof.** Writable systemd/nspawn container,
   real `makepkg`/`pacman -U` scenarios, Hyprland launch in the VM hook and
   all-app busy checks are M11 prerequisites; until then BLOCK stays explicit
   gate debt (`ci/summary.py` renders it) and never counts as a pass.
4. **Container runtime.** Podman remains the documented standard for local and
   provider execution. GitHub-hosted CI may retain Docker as its disposable
   runtime fallback while the runner image provides it; the OCI archive and
   pinned-image handoff stay identical. Revisit Podman-first CI when the
   runner supports it without weakening the trust boundary.

## Consequences

- The refactor does not block on unavailable KVM, but it also cannot claim
  session/compositor proof until the runner and provider are actually ready.
- Provider BLOCK remains visible gate debt instead of being mistaken for a
  passing session run.
