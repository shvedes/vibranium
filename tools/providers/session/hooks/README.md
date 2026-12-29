# Session script hooks

The VM session provider boots a pinned Arch qcow2 image with `-snapshot`,
`virtio-vga-gl` + `egl-headless` and an SSH port-forward. Session scripts in
this directory are staged into the guest over SSH and executed with a scoped
environment; they never run on the CI host.

Hooks (proposal-v5 §8 decision 3):

1. `boot` — wait for SSH readiness, verify compositor/display prerequisites.
2. `install-packages` — install same-run packages from the build job only.
3. `run-compositor` — start Hyprland/Quickshell and execute session targets.
4. `collect-evidence` — capture screenshots and journals to the guest output dir.
5. `shutdown` — tear down the ephemeral snapshot overlay.

No hook may mutate the pinned base image or the host. Until a KVM-capable
runner with the pinned image is provisioned, every hook reports `BLOCK`
(gate debt), never `SKIP` or pass.
