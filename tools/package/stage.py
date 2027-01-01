#!/usr/bin/env python3
"""Stage package roots (static /usr layout) from the source tree and artifacts.

Modes:
  --prefix DIR                 stage the full M10 package layout (manual/test use)
  --package NAME               stage one package's files into DIR (PKGBUILD pkgdir)
  --artifact-root DIR          prepared component artifacts named by module id
                               with "/" replaced by "--" (app--text-editor, ...)
  --text-editor-artifact DIR   compatibility alias for a prepared Text Editor artifact
  --themes-dir DIR             external vibranium-themes checkout (or VB_THEMES_DIR;
                               default: themes/) for --package vibranium-themes and
                               --with-themes
"""
from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))
import path_constants  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))
import themes_pin  # noqa: E402

PATHS = path_constants.load(ROOT)

FALLBACK_EXECUTABLES = {
    "app/audio-settings": ("vb-app-audio-settings", "vb-audio-coordinator"),
    "app/canvas": ("vb-app-canvas",),
    "app/document-viewer": ("vb-app-document-viewer",),
    "app/file-manager": ("vb-app-file-manager",),
    "app/media-player": ("vb-app-media-player",),
    "app/mpd-player": ("vb-app-mpd-player",),
    "app/paint": ("vb-app-paint",),
    "app/text-editor": ("vb-app-text-editor",),
    "app/yt-music": ("vb-app-yt-music",),
    "service/vibranium": ("vibranium",),
    "service/clipboard": ("vb-core-clipboard",),
    "tool/file-picker-portal": ("vb-core-file-picker-portal", "vb-portal-choose"),
    "tool/screenshot": ("vb-core-screenshot",),
}

APP_PACKAGES = {
    "audio-settings": "vibranium-audio-settings",
    "canvas": "vibranium-canvas",
    "document-viewer": "vibranium-document-viewer",
    "file-manager": "vibranium-file-manager",
    "media-player": "vibranium-media-player",
    "mpd-player": "vibranium-mpd-player",
    "paint": "vibranium-paint",
    "text-editor": "vibranium-text-editor",
    "yt-music": "vibranium-yt-music",
}
PACKAGES = (
    "vibranium-core",
    "vibranium-daemon",
    "vibranium-shell",
    *APP_PACKAGES.values(),
    "vibranium-themes",
    "vibranium",
)

CORE_SYSTEMD = (
    "alacritty.service",
    "fetch-arch-updates.service", "fetch-arch-updates.timer",
    "vibranium-update.service", "vibranium-update.timer",
)
DAEMON_SYSTEMD = ("vibranium.service", "vibranium-clipboard.service")
SHELL_SYSTEMD = ("vibranium-shell.service",)
APP_SYSTEMD = {
    "audio-settings": (
        "app-org.vibranium.AudioSettings.service",
        "vibranium-audio.path", "vibranium-audio.service", "vibranium-equalizer.service",
    ),
    "canvas": ("app-org.vibranium.Canvas.service",),
    "document-viewer": ("app-org.vibranium.DocumentViewer.service",),
    "file-manager": ("app-org.vibranium.FileManager.service",),
    "media-player": ("app-org.vibranium.MediaPlayer.service",),
    "mpd-player": ("app-org.vibranium.MpdPlayer.service",),
    "paint": ("app-org.vibranium.Paint.service",),
    "text-editor": ("app-org.vibranium.TextEditor.service",),
    "yt-music": ("app-org.vibranium.YtMusic.service",),
}


def executable_for(module_dir: Path) -> str:
    mod_id = f"{module_dir.parent.name}/{module_dir.name}"
    try:
        data = tomllib.loads((module_dir / "module.toml").read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError):
        data = {}
    for rel in (data.get("build") or {}).get("produces", []):
        if str(rel).startswith("bin/"):
            return Path(rel).name
    return (FALLBACK_EXECUTABLES.get(mod_id) or ("",))[0]


def copy_tree(src: Path, dst: Path, *, include: tuple[str, ...] | None = None,
              ignore=()) -> None:
    if not src.is_dir():
        return
    dst.mkdir(parents=True, exist_ok=True)
    if include is not None:
        for name in include:
            path = src / name
            if path.is_dir():
                shutil.copytree(path, dst / name, dirs_exist_ok=True,
                                symlinks=True, ignore=shutil.ignore_patterns(*ignore))
            elif path.exists():
                shutil.copy2(path, dst / name)
        return
    shutil.copytree(src, dst, dirs_exist_ok=True, symlinks=True,
                    ignore=shutil.ignore_patterns(*ignore))


def expand_placeholders(text: str, executable: str) -> str:
    bindir = "/usr/bin"
    wrapped = f"{bindir}/vb-session-launch --exec {executable}"
    # A few activation files name a fixed helper through @BINDIR@/name.
    text = re.sub(r"@BINDIR@/(vb-[A-Za-z0-9._-]+)",
                  lambda m: f"{bindir}/vb-session-launch --exec {m.group(1)}", text)
    return text.replace("@EXECUTABLE@", wrapped).replace("@BINDIR@", bindir)


def tree_digest(root: Path) -> str:
    digest = hashlib.sha256()
    if root.is_dir():
        for path in sorted(root.rglob("*")):
            if path.is_symlink() or not path.is_file():
                continue
            digest.update(path.relative_to(root).as_posix().encode("utf-8"))
            digest.update(b"\0")
            digest.update(path.read_bytes())
    return digest.hexdigest()


def build_commit() -> str:
    explicit = os.environ.get("VB_BUILD_COMMIT", "").strip()
    if explicit:
        return explicit
    try:
        proc = subprocess.run(
            ["git", "-C", str(ROOT), "rev-parse", "HEAD"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, check=False, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    value = proc.stdout.strip()
    return value if proc.returncode == 0 and value else "unknown"


def build_identity() -> str:
    explicit = os.environ.get("VB_BUILD_ID", "").strip()
    if explicit:
        return explicit
    version = (ROOT / "packaging/VERSION").read_text(encoding="utf-8").strip()
    commit = build_commit()
    digest = hashlib.sha256(version.encode("utf-8") + b"\0" + commit.encode("utf-8"))
    try:
        diff = subprocess.run(
            ["git", "-C", str(ROOT), "diff", "HEAD", "--binary"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            check=False, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        diff = b""
    digest.update(hashlib.sha256(diff).digest())
    return digest.hexdigest()[:32]


def artifact_dir(artifact_root: Path | None, module_id: str) -> Path | None:
    if artifact_root is None:
        return None
    candidate = artifact_root / module_id.replace("/", "--")
    return candidate if candidate.is_dir() else None


def stage_artifact_bins(root: Path, artifact: Path | None, bin_dir: Path) -> None:
    if artifact is None or not (artifact / "bin").is_dir():
        return
    for path in sorted((artifact / "bin").iterdir()):
        if path.is_file():
            shutil.copy2(path, bin_dir / path.name)
            (bin_dir / path.name).chmod(path.stat().st_mode | 0o755)


def stage_artifact_qml(root: Path, artifact: Path | None, qml_dir: Path) -> None:
    if artifact is None or not (artifact / "qml").is_dir():
        return
    for child in sorted((artifact / "qml").iterdir()):
        if child.name == "Vibranium" or not child.is_dir():
            continue
        copy_tree(child, qml_dir / child.name)


def write_module_templates(module: Path, applications_dir: Path,
                           dbus_dir: Path, portal_dir: Path) -> None:
    share = module / "share"
    if not share.is_dir():
        return
    exe = executable_for(module)
    if not exe:
        mod_id = f"{module.parent.name}/{module.name}"
        raise SystemExit(
            f"module {mod_id} ships activation files under {share} "
            "but declares no bin/ executable in build.produces")
    for path in sorted(share.iterdir()):
        if not path.is_file():
            continue
        text = path.read_text(encoding="utf-8")
        if path.suffix == ".desktop":
            (applications_dir / path.name).write_text(
                expand_placeholders(text, exe), encoding="utf-8")
        elif path.name.endswith(".service"):
            if text.lstrip().startswith("[D-BUS Service]"):
                (dbus_dir / path.name).write_text(
                    expand_placeholders(text, exe), encoding="utf-8")
        elif path.name.endswith(".service.in"):
            (dbus_dir / path.name[:-3]).write_text(
                expand_placeholders(text, exe), encoding="utf-8")
        elif path.suffix == ".portal":
            shutil.copy2(path, portal_dir / path.name)


def stage_tool_module(module_id: str, artifact_root: Path | None,
                      bin_dir: Path, qml_dir: Path, applications: Path,
                      dbus: Path, portal: Path) -> tuple[Path, Path | None]:
    """Stage one tool's binaries, QML and activation files into a package."""
    _, name = module_id.split("/", 1)
    module = ROOT / "src" / "tools" / name
    art = artifact_dir(artifact_root, module_id)
    stage_artifact_bins(ROOT, art, bin_dir)
    copy_tree(module / "qml", qml_dir)
    stage_artifact_qml(ROOT, art, qml_dir)
    write_module_templates(module, applications, dbus, portal)
    return module / "qml", (art / "qml" if art is not None else None)


def stage_common_data(share_dir: Path) -> None:
    default_dir = share_dir / "default"
    copy_tree(ROOT / PATHS["DATA_HYPR"], default_dir / "hypr")
    copy_tree(ROOT / PATHS["DATA_SYSTEM"] / "uwsm", default_dir / "uwsm")
    copy_tree(ROOT / PATHS["DATA_SYSTEM"] / "hooks", default_dir / "hooks")
    copy_tree(ROOT / PATHS["DATA_TEMPLATES"], default_dir / "themed")
    shutil.copy2(ROOT / PATHS["DEFAULT_UWSM"] / "env.package",
                 default_dir / "uwsm/env")
    copy_tree(ROOT / PATHS["DATA_SKEL"] / "config", share_dir / "config",
              ignore=("systemd", "__pycache__"))
    copy_tree(ROOT / PATHS["DATA_SKEL"] / "applications", share_dir / "applications")
    copy_tree(ROOT / PATHS["SHELL_ASSETS"] / "icons", share_dir / "icons")
    copy_tree(ROOT / "migrations", share_dir / "migrations")
    copy_tree(ROOT / PATHS["DATA_SYSTEM"] / "install/helpers", share_dir / "install/helpers")
    for pkg_file in sorted((ROOT / PATHS["DATA_SYSTEM"] / "install").glob("vb-*.pkgs")):
        if pkg_file.is_file():
            shutil.copy2(pkg_file, share_dir / "install" / pkg_file.name)
    copy_tree(ROOT / PATHS["DATA_SYSTEM"] / "awk", share_dir / "awk")
    copy_tree(ROOT / PATHS["DATA_SYSTEM"] / "extras/vscode", share_dir / "extras/vscode")
    shutil.copy2(ROOT / PATHS["DATA_SYSTEM"] / "banner.txt", share_dir / "banner.txt")
    shutil.copy2(ROOT / "packaging/VERSION", share_dir / "version")
    shutil.copy2(ROOT / "packaging/compatibility.toml", share_dir / "compatibility.toml")
    (share_dir / "build-id").write_text(build_identity() + "\n", encoding="utf-8")
    (share_dir / "build-commit").write_text(build_commit() + "\n", encoding="utf-8")


def stage_core(prefix: Path) -> None:
    usr = prefix / "usr"
    bin_dir = usr / "bin"
    libexec = usr / "libexec/vibranium"
    share = usr / "share/vibranium"
    systemd = usr / "lib/systemd/user"
    preset = usr / "lib/systemd/user-preset"
    alpm = usr / "share/libalpm/hooks"
    for d in (bin_dir, libexec, share, systemd, preset, alpm):
        d.mkdir(parents=True, exist_ok=True)
    copy_tree(ROOT / PATHS["COMMANDS_LEGACY"], bin_dir,
              ignore=("__pycache__", "*.pyc", ".shellcheckrc"))
    copy_tree(ROOT / "packaging/scripts", libexec,
              include=tuple(p.name for p in (ROOT / "packaging/scripts").glob("*")
                            if p.is_file() and not p.name.startswith(".")))
    copy_tree(ROOT / "packaging/alpm", alpm,
              include=tuple(p.name for p in (ROOT / "packaging/alpm").glob("*.hook")))
    udev = usr / "lib/udev/rules.d"
    udev.mkdir(parents=True, exist_ok=True)
    for rule in sorted((ROOT / PATHS["DATA_SYSTEM"] / "extras/usr/lib/udev/rules.d").glob("*")):
        if rule.is_file():
            shutil.copy2(rule, udev / rule.name)
    copy_tree(ROOT / "packaging/systemd/user", systemd,
              include=tuple(name for name in CORE_SYSTEMD
                            if (ROOT / "packaging/systemd/user" / name).is_file()))
    copy_tree(ROOT / "packaging/systemd/user-preset", preset,
              include=tuple(p.name for p in (ROOT / "packaging/systemd/user-preset").glob("*")))
    stage_common_data(share)
    copy_tree(ROOT / PATHS["DATA_SYSTEM"] / "install/first-run", share / "install/first-run")
    lic = usr / "share/licenses/vibranium"
    lic.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ROOT / "LICENSE", lic / "LICENSE")
    for d in (bin_dir, libexec):
        for path in d.iterdir():
            if path.is_file() and not path.name.startswith("."):
                path.chmod(path.stat().st_mode | 0o751)


def stage_daemon(prefix: Path, artifact_root: Path | None) -> None:
    usr = prefix / "usr"
    bin_dir = usr / "bin"
    qml = usr / "lib/vibranium/qml"
    systemd = usr / "lib/systemd/user"
    applications = usr / "share/applications"
    dbus = usr / "share/dbus-1/services"
    portal = usr / "share/xdg-desktop-portal/portals"
    for d in (bin_dir, qml, systemd, applications, dbus, portal):
        d.mkdir(parents=True, exist_ok=True)
    stage_artifact_bins(ROOT, artifact_dir(artifact_root, "service/vibranium"), bin_dir)
    stage_artifact_bins(ROOT, artifact_dir(artifact_root, "service/clipboard"), bin_dir)
    copy_tree(ROOT / "packaging/systemd/user", systemd,
              include=tuple(name for name in DAEMON_SYSTEMD
                            if (ROOT / "packaging/systemd/user" / name).is_file()))
    for name in ("clipboard", "vibranium"):
        write_module_templates(ROOT / "src/services" / name, applications, dbus, portal)
    portal_src, portal_qml = stage_tool_module(
        "tool/file-picker-portal", artifact_root, bin_dir, qml,
        applications, dbus, portal)
    write_qml_cache_key(prefix, "vibranium-daemon", (portal_src,), (portal_qml,))
    for path in bin_dir.iterdir():
        if path.is_file() and not path.name.startswith("."):
            path.chmod(path.stat().st_mode | 0o755)


def stage_shell(prefix: Path, artifact_root: Path | None) -> None:
    usr = prefix / "usr"
    bin_dir = usr / "bin"
    share = usr / "share/vibranium"
    qml = usr / "lib/vibranium/qml"
    qml_host = usr / "lib/vibranium/qml-host/Vibranium/Host"
    systemd = usr / "lib/systemd/user"
    applications = usr / "share/applications"
    dbus = usr / "share/dbus-1/services"
    portal = usr / "share/xdg-desktop-portal/portals"
    for d in (bin_dir, share / "shell", qml, qml_host, systemd,
              applications, dbus, portal):
        d.mkdir(parents=True, exist_ok=True)
    copy_tree(ROOT / "shell", share / "shell")
    copy_tree(ROOT / PATHS["COMMON_QML"], qml / "Vibranium/Common")
    host = artifact_dir(artifact_root, "lib/host")
    if host is not None:
        plugin_dir = host / "obj/Vibranium/Host"
        if plugin_dir.is_dir():
            copy_tree(plugin_dir, qml_host)
    copy_tree(ROOT / "packaging/systemd/user", systemd,
              include=tuple(name for name in SHELL_SYSTEMD
                            if (ROOT / "packaging/systemd/user" / name).is_file()))
    stage_tool_module(
        "tool/screenshot", artifact_root, bin_dir, qml,
        applications, dbus, portal)
    for path in bin_dir.iterdir():
        if path.is_file() and not path.name.startswith("."):
            path.chmod(path.stat().st_mode | 0o755)
    version = (ROOT / "packaging/VERSION").read_text(encoding="utf-8").strip()
    key = hashlib.sha256(
        (version + "\0" + tree_digest(share / "shell") + "\0"
         + tree_digest(qml / "Vibranium/Common")).encode("utf-8")
    ).hexdigest()[:32]
    (share / "qml-cache-key").write_text(key + "\n", encoding="utf-8")


def package_qml_cache_key(package: str, sources: tuple[Path, ...],
                          artifacts: tuple[Path | None, ...]) -> str:
    """Content key for one package's QML, consumed by vb-session-launch.

    Each package owns a distinct ``qml-cache-key.<pkgname>`` file, so the
    dispatcher's combined digest changes whenever any package's QML changes
    and no two packages share a file.
    """
    digest = hashlib.sha256()
    digest.update((ROOT / "packaging/VERSION").read_text(encoding="utf-8").strip().encode("utf-8"))
    digest.update(b"\0")
    digest.update(package.encode("utf-8"))
    for path in (*sources, *(art for art in artifacts if art is not None)):
        digest.update(tree_digest(path).encode("utf-8"))
        digest.update(b"\0")
    return digest.hexdigest()[:32]


def write_qml_cache_key(prefix: Path, package: str, sources: tuple[Path, ...],
                        artifacts: tuple[Path | None, ...]) -> None:
    share = prefix / "usr/share/vibranium"
    share.mkdir(parents=True, exist_ok=True)
    (share / f"qml-cache-key.{package}").write_text(
        package_qml_cache_key(package, sources, artifacts) + "\n", encoding="utf-8")


def stage_app(prefix: Path, artifact_root: Path | None, app: str) -> None:
    usr = prefix / "usr"
    bin_dir = usr / "bin"
    qml = usr / "lib/vibranium/qml"
    systemd = usr / "lib/systemd/user"
    applications = usr / "share/applications"
    dbus = usr / "share/dbus-1/services"
    portal = usr / "share/xdg-desktop-portal/portals"
    for d in (bin_dir, qml, systemd, applications, dbus, portal):
        d.mkdir(parents=True, exist_ok=True)
    art = artifact_dir(artifact_root, f"app/{app}")
    stage_artifact_bins(ROOT, art, bin_dir)
    stage_artifact_qml(ROOT, art, qml)
    if app == "document-viewer" and art is not None:
        plugin_src = art / "libexec"
        if plugin_src.is_dir():
            copy_tree(plugin_src, usr / "libexec/document-viewer")
    copy_tree(ROOT / "packaging/systemd/user", systemd,
              include=tuple(name for name in APP_SYSTEMD[app]
                            if (ROOT / "packaging/systemd/user" / name).is_file()))
    write_module_templates(ROOT / "src/apps" / app, applications, dbus, portal)
    package = APP_PACKAGES[app]
    art_qml = art / "qml" if art is not None else None
    write_qml_cache_key(prefix, package, (ROOT / "src/apps" / app / "qml",), (art_qml,))
    for d in (bin_dir, usr / "libexec/document-viewer"):
        if d.is_dir():
            for path in d.iterdir():
                if path.is_file() and not path.name.startswith("."):
                    path.chmod(path.stat().st_mode | 0o755)


THEME_FORMAT_VERSION = "1"


def themes_source(explicit: str | None, *, auto_pin: bool = False) -> Path:
    """Resolve the external vibranium-themes source directory."""
    if explicit:
        path = Path(explicit)
    elif os.environ.get("VB_THEMES_DIR", "").strip():
        path = Path(os.environ["VB_THEMES_DIR"].strip())
    else:
        path = ROOT / "themes"
    path = path.resolve()
    if auto_pin and not path.is_dir():
        path = themes_pin.materialize(path)
    return path


def require_themes_source(source: Path) -> None:
    if not source.is_dir():
        raise SystemExit(
            f"themes source not found: {source}. The 50 shipped themes now live "
            "in https://github.com/shvedes/vibranium-themes; clone it into "
            "themes/ (used as a local checkout with a warning), set VB_THEMES_DIR, "
            "or run tools/package/themes_pin.py --dest themes for --package "
            "vibranium-themes or --with-themes"
        )


def stage_themes(prefix: Path, source: Path) -> None:
    share = prefix / "usr/share/vibranium"
    share.mkdir(parents=True, exist_ok=True)
    dest = share / "themes"
    dest.mkdir(parents=True, exist_ok=True)
    theme_dirs = sorted(
        (p for p in source.iterdir()
         if p.is_dir() and not p.is_symlink()
         and not p.name.startswith(".")
         and (p / "theme.info").is_file()),
        key=lambda p: p.name,
    )
    if not theme_dirs:
        raise SystemExit(f"no theme directories (with theme.info) found in {source}")
    for theme in theme_dirs:
        shutil.copytree(
            theme, dest / theme.name, dirs_exist_ok=True, symlinks=True,
            ignore=shutil.ignore_patterns(".git", ".github"),
        )
    (dest / "THEME_FORMAT").write_text(
        f"theme_format={THEME_FORMAT_VERSION}\n", encoding="utf-8")


def stage_meta(prefix: Path) -> None:
    marker = prefix / "usr/share/vibranium/meta-package"
    marker.parent.mkdir(parents=True, exist_ok=True)
    marker.write_text("vibranium meta package\n", encoding="utf-8")


def stage_package(prefix: Path, package: str, artifact_root: Path | None,
                  themes: Path) -> None:
    prefix.mkdir(parents=True, exist_ok=True)
    if package == "vibranium-core":
        stage_core(prefix)
    elif package == "vibranium-daemon":
        stage_daemon(prefix, artifact_root)
    elif package == "vibranium-shell":
        stage_shell(prefix, artifact_root)
    elif package in APP_PACKAGES.values():
        app = next(name for name, pkg in APP_PACKAGES.items() if pkg == package)
        stage_app(prefix, artifact_root, app)
    elif package == "vibranium-themes":
        require_themes_source(themes)
        stage_themes(prefix, themes)
    elif package == "vibranium":
        stage_meta(prefix)
    else:
        raise SystemExit(f"unknown package {package!r}")


def stage(prefix: Path, artifact: Path | None, *, with_themes: bool = False,
          themes: Path | None = None) -> None:
    if prefix.resolve() == Path("/"):
        raise SystemExit("refusing to stage directly to /usr")
    if (prefix / "usr").exists():
        shutil.rmtree(prefix / "usr")
    artifact_root = None
    if artifact is not None:
        # Existing callers pass one artifact; map it to the standard key.
        if artifact.name.startswith("text-editor-") or artifact.name == "text-editor":
            mapped = artifact.parent / "app--text-editor"
            if not mapped.exists():
                try:
                    mapped.symlink_to(artifact)
                except OSError:
                    # The compatibility alias is best effort; never fail staging.
                    pass
        artifact_root = artifact.parent
    stage_core(prefix)
    stage_daemon(prefix, artifact_root)
    stage_shell(prefix, artifact_root)
    for app in APP_PACKAGES:
        stage_app(prefix, artifact_root, app)
    if with_themes:
        require_themes_source(themes or ROOT / PATHS["THEMES"])
        stage_themes(prefix, themes or ROOT / PATHS["THEMES"])
    if artifact is not None:
        icons = artifact / "share/vibranium/icons"
        if icons.is_dir():
            copy_tree(icons, prefix / "usr/share/vibranium/icons")
    print(f"staged package layout under {prefix}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--prefix", required=True, help="package root (e.g. /tmp/vb-stage)")
    ap.add_argument("--package", choices=PACKAGES, default=None,
                    help="stage only one package's files into prefix")
    ap.add_argument("--artifact-root", default=None,
                    help="prepared artifacts named by module id with -- separator")
    ap.add_argument("--text-editor-artifact", default=None,
                    help="compatibility alias for one prepared Text Editor artifact")
    ap.add_argument("--with-themes", action="store_true",
                    help="include themes in full-layout mode")
    ap.add_argument("--themes-dir", default=None,
                    help="external vibranium-themes checkout (or VB_THEMES_DIR; default: themes/)")
    ap.add_argument("--fetch-themes-pin", action="store_true",
                    help="materialize the pinned themes commit when no source exists")
    args = ap.parse_args(argv)
    prefix = Path(args.prefix).resolve()
    prefix.mkdir(parents=True, exist_ok=True)
    artifact_root = Path(args.artifact_root).resolve() if args.artifact_root else None
    artifact = None
    if args.text_editor_artifact:
        artifact = Path(args.text_editor_artifact).resolve()
        if artifact_root is None:
            artifact_root = artifact.parent
    wants_themes = args.with_themes or args.package == "vibranium-themes"
    themes = themes_source(args.themes_dir, auto_pin=args.fetch_themes_pin and wants_themes)
    if args.package:
        stage_package(prefix, args.package, artifact_root, themes)
        print(f"staged {args.package} under {prefix}")
    else:
        stage(prefix, artifact, with_themes=args.with_themes, themes=themes)
    return 0


if __name__ == "__main__":
    sys.exit(main())
