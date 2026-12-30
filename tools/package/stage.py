#!/usr/bin/env python3
"""Stage the package-owned session/desktop layout under a package prefix.

The source tree is not modified. This is the M10 staging proof used by tests
and the future PKGBUILDs: it maps checkout data to the static /usr roots from
decision 0009 and expands the component-owned desktop/D-Bus templates from
their module manifests.
"""
from __future__ import annotations

import argparse
import shutil
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

FALLBACK_EXECUTABLES = {
    "app/text-editor": "vb-app-text-editor",
    "service/vibranium": "vibranium",
    "service/clipboard": "vb-core-clipboard",
    "tool/file-picker-portal": "vb-core-file-picker-portal",
    "tool/screenshot": "vb-core-screenshot",
}


def executable_for(module_toml: Path, fallback: str) -> str:
    try:
        data = tomllib.loads(module_toml.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError):
        data = {}
    build = data.get("build") or {}
    for rel in build.get("produces", []):
        if str(rel).startswith("bin/"):
            return Path(rel).name
    return fallback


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
    return (text.replace("@EXECUTABLE@", f"{bindir}/{executable}")
                .replace("@BINDIR@", bindir))


def stage(prefix: Path, artifact: Path | None, *, with_themes: bool = False) -> None:
    usr = prefix / "usr"
    if usr.exists():
        if prefix.resolve() == Path("/"):
            raise SystemExit("refusing to stage directly to /usr")
        shutil.rmtree(usr)
    bin_dir = usr / "bin"
    lib_dir = usr / "lib/vibranium"
    libexec_dir = usr / "libexec/vibranium"
    share_dir = usr / "share/vibranium"
    applications_dir = usr / "share/applications"
    dbus_dir = usr / "share/dbus-1/services"
    portal_dir = usr / "share/xdg-desktop-portal/portals"
    systemd_user = usr / "lib/systemd/user"
    preset_dir = usr / "lib/systemd/user-preset"
    alpm_dir = usr / "share/libalpm/hooks"

    for directory in (bin_dir, lib_dir / "qml", libexec_dir, share_dir,
                      applications_dir, dbus_dir, portal_dir, systemd_user,
                      preset_dir, alpm_dir):
        directory.mkdir(parents=True, exist_ok=True)

    # Commands and package-owned systemd/hook payloads.
    copy_tree(ROOT / "bin", bin_dir, ignore=("__pycache__", "*.pyc", ".shellcheckrc"))
    copy_tree(ROOT / "packaging/systemd/user", systemd_user,
              include=tuple(p.name for p in (ROOT / "packaging/systemd/user").glob("*")))
    copy_tree(ROOT / "packaging/systemd/user-preset", preset_dir,
              include=tuple(p.name for p in (ROOT / "packaging/systemd/user-preset").glob("*")))
    copy_tree(ROOT / "packaging/alpm", alpm_dir,
              include=tuple(p.name for p in (ROOT / "packaging/alpm").glob("*.hook")))
    copy_tree(ROOT / "packaging/scripts", libexec_dir,
              include=tuple(p.name for p in (ROOT / "packaging/scripts").glob("*")))

    # Package defaults/data: env.package becomes the pristine uwsm env template.
    copy_tree(ROOT / "default", share_dir / "default")
    shutil.copy2(ROOT / "default/uwsm/env.package", share_dir / "default/uwsm/env")
    copy_tree(ROOT / "config", share_dir / "config", ignore=("systemd", "__pycache__"))
    copy_tree(ROOT / "applications", share_dir / "applications")
    copy_tree(ROOT / "shell", share_dir / "shell")
    copy_tree(ROOT / "qml/Vibranium/Common", lib_dir / "qml/Vibranium/Common")
    if with_themes:
        copy_tree(ROOT / "themes", share_dir / "themes")

    # Expand component-owned desktop/D-Bus/portal templates to static /usr paths.
    for group, fallback_prefix in (("apps", "app"), ("services", "service"),
                                   ("tools", "tool")):
        for module in sorted((ROOT / "src" / group).iterdir()):
            share = module / "share"
            if not share.is_dir():
                continue
            mod_id = f"{fallback_prefix}/{module.name}"
            exe = executable_for(module / "module.toml",
                                 FALLBACK_EXECUTABLES.get(mod_id, ""))
            if not exe:
                raise SystemExit(
                    f"module {mod_id} ships activation files under {share} "
                    "but declares no bin/ executable in build.produces")
            for path in sorted(share.iterdir()):
                if not path.is_file():
                    continue
                if path.suffix == ".desktop":
                    text = expand_placeholders(path.read_text(encoding="utf-8"), exe)
                    (applications_dir / path.name).write_text(text, encoding="utf-8")
                elif path.name.endswith(".service"):
                    text = path.read_text(encoding="utf-8")
                    if not text.lstrip().startswith("[D-BUS Service]"):
                        continue
                    text = expand_placeholders(text, exe)
                    (dbus_dir / path.name).write_text(text, encoding="utf-8")
                elif path.name.endswith(".service.in"):
                    out = dbus_dir / path.name[:-3]
                    text = expand_placeholders(path.read_text(encoding="utf-8"), exe)
                    out.write_text(text, encoding="utf-8")
                elif path.suffix == ".portal":
                    shutil.copy2(path, portal_dir / path.name)

    if artifact is not None:
        bin_src = artifact / "bin" / "vb-app-text-editor"
        if not bin_src.is_file():
            raise SystemExit(f"missing app binary in artifact: {bin_src}")
        shutil.copy2(bin_src, bin_dir / "vb-app-text-editor")
        for rel, dst in (("qml/TextEditor", lib_dir / "qml/TextEditor"),
                         ("qml/Vibranium/Common", lib_dir / "qml/Vibranium/Common")):
            src = artifact / rel
            if src.is_dir():
                copy_tree(src, dst)
        icons = artifact / "share/vibranium/icons"
        if icons.is_dir():
            copy_tree(icons, share_dir / "icons")

    # Make staged commands/helpers executable (copy2 preserves source mode, this
    # also covers artifacts copied from foreign build outputs).
    for directory in (bin_dir, libexec_dir):
        for path in directory.iterdir():
            if path.is_file() and not path.name.startswith("."):
                path.chmod(path.stat().st_mode | 0o111)
    print(f"staged package layout under {prefix}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--prefix", required=True, help="package root (e.g. /tmp/vb-stage)")
    ap.add_argument("--text-editor-artifact", default=None,
                    help="optional prepared Text Editor artifact directory")
    ap.add_argument("--with-themes", action="store_true",
                    help="also stage themes (large; off for smoke tests)")
    args = ap.parse_args(argv)
    prefix = Path(args.prefix).resolve()
    prefix.mkdir(parents=True, exist_ok=True)
    artifact = Path(args.text_editor_artifact).resolve() if args.text_editor_artifact else None
    stage(prefix, artifact, with_themes=args.with_themes)
    return 0


if __name__ == "__main__":
    sys.exit(main())
