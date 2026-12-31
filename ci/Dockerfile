# Disposable CI dependency image for Vibranium's headless test suite.
#
# This file is the single authoritative definition of:
#   * the pinned upstream base image (full digest, below),
#   * the pinned Arch Linux Archive package snapshot (2026/12/10),
#   * the required package manifest (the pacman install list below),
#   * the test-execution user contract (the unprivileged `tester` user).
#
# The image is built locally by the workflow (and locally by a developer
# reproducing CI) and is never published. Provisioning runs as root while
# building this image; the test container itself is started with an
# unprivileged UID/GID, dropped capabilities and no-new-privileges — see
# .github/workflows/test.yml and tests/shell/README.md ("CI").
#
# To update the pins: replace the digest with the full manifest digest of
# the new docker.io/library/archlinux amd64 image (`podman manifest
# inspect` / Docker Hub API — never a truncated prefix or floating tag),
# replace the snapshot date, rebuild, and run the full cold headless
# profile in the new image before committing.

FROM docker.io/library/archlinux@sha256:0324bd70c1c4b19f8fbaf4e3e288445ca85fda2b511567e8696e6c395e6c6917

# Pinned package snapshot. Signature verification stays enabled (the
# Arch default: SigLevel Required) and there is no rolling-repository
# fallback: if the snapshot is unavailable the build fails closed.
RUN set -eu; \
    printf 'Server = https://archive.archlinux.org/repos/2026/12/10/$repo/os/$arch\n' \
      > /etc/pacman.d/mirrorlist; \
    attempt=0; \
    until pacman -Sy --noconfirm archlinux-keyring \
      && pacman -S --noconfirm --needed \
      binutils \
      ccache \
      clang \
      cmake \
      cups \
      dbus \
      diffutils \
      fakeroot \
      ffmpeg \
      ffmpegthumbnailer \
      file \
      fontconfig \
      gcc \
      git \
      glib2 \
      gpu-screen-recorder \
      gvfs \
      gvfs-mtp \
      gzip \
      jq \
      libarchive \
      libgit2 \
      libmediainfo \
      libpipewire \
      libpulse \
      libvips \
      libwireplumber \
      libzip \
      lua \
      make \
      mediainfo \
      mupdf \
      nodejs \
      noto-fonts \
      pkgconf \
      python \
      python-dbus \
      python-gobject \
      qt6-base \
      qt6-declarative \
      qt6-imageformats \
      qt6-multimedia \
      qt6-multimedia-ffmpeg \
      qt6-networkauth \
      qt6-svg \
      qt6-wayland \
      quickshell \
      sqlite \
      systemd-libs \
      tar \
      udisks2 \
      util-linux \
      wayland \
      wayland-protocols \
      xdg-desktop-portal \
      xdg-desktop-portal-gtk \
      xdg-terminal-exec \
      xz; do \
      attempt=$((attempt + 1)); \
      if [ "$attempt" -ge 4 ]; then \
        echo "package download failed after $attempt attempts" >&2; \
        exit 1; \
      fi; \
      echo "package download failed (attempt $attempt); retrying" >&2; \
      sleep $((attempt * 5)); \
    done; \
    rm -rf /var/cache/pacman/pkg/*

# Unprivileged execution identity for local reproduction. The GitHub
# workflow maps the runner's UID/GID explicitly instead of relying on
# this account; both are non-root and neither is ever used for
# provisioning.
RUN useradd --create-home --uid 1000 --user-group --shell /bin/bash tester \
 && mkdir -p /home/tester/.local/state /home/tester/.cache \
 && chown -R tester:tester /home/tester

ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=UTC \
    PYTHONDONTWRITEBYTECODE=1

USER tester
WORKDIR /home/tester
CMD ["/bin/bash", "--noprofile", "--norc"]
