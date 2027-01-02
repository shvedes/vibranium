#!/usr/bin/env python3
"""Per-app package staging, dependency and cache-key contract tests."""
from __future__ import annotations

import importlib.machinery
import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/package"))

import build as pkg_build  # noqa: E402
import stage as pkg_stage  # noqa: E402

APPS = (
    "audio-settings", "canvas", "document-viewer", "file-manager",
    "media-player", "mpd-player", "paint", "text-editor", "yt-music",
)
APP_PACKAGES = tuple(f"vibranium-{app}" for app in APPS)
ALL_PACKAGES = (
    "vibranium-core", *APP_PACKAGES, "vibranium-themes", "vibranium",
)


def load_launcher():
    path = ROOT / "src/commands/vb-session-launch"
    spec = importlib.util.spec_from_loader(
        "vb_session_launch", importlib.machinery.SourceFileLoader("vb_session_launch", str(path)))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class PackageLayoutCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vb-per-app-")
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.themes = self.base / "themes"
        (self.themes / "sample").mkdir(parents=True)
        (self.themes / "sample/theme.info").write_text("name=sample\n", encoding="utf-8")
        self.artifacts = self.base / "artifacts"
        self.artifacts.mkdir()
        for module in pkg_build.MODULES:
            art = self.artifacts / module.replace("/", "--")
            (art / "bin").mkdir(parents=True)
            for exe in pkg_stage.FALLBACK_EXECUTABLES.get(module, ()):
                (art / "bin" / exe).write_text("binary", encoding="utf-8")
                (art / "bin" / exe).chmod(0o755)
            qml = art / "qml"
            qml.mkdir()
            name = module.split("/")[1]
            if module.startswith("app/"):
                (qml / name).mkdir()
                (qml / name / f"{name}-Artifact.qml").write_text("// artifact\n", encoding="utf-8")
        (self.artifacts / "app--document-viewer/libexec").mkdir()
        (self.artifacts / "app--document-viewer/libexec/libvb-document-viewer-engine.so").write_text(
            "plugin", encoding="utf-8")
        host_plugin = self.artifacts / "lib--host/obj/Vibranium/Host"
        host_plugin.mkdir(parents=True)
        (host_plugin / "libvb-host-qml.so").write_text("plugin", encoding="utf-8")
        (host_plugin / "qmldir").write_text("module Vibranium.Host\n", encoding="utf-8")

    def stage(self, package: str) -> set[str]:
        prefix = self.base / package
        pkg_stage.stage_package(prefix, package, self.artifacts, self.themes)
        return {str(path.relative_to(prefix)) for path in prefix.rglob("*") if path.is_file()}

    def test_package_lists_match(self):
        self.assertEqual(tuple(pkg_stage.PACKAGES), ALL_PACKAGES)
        self.assertEqual(tuple(pkg_build.PACKAGES), ALL_PACKAGES)
        self.assertNotIn("vibranium-apps", ALL_PACKAGES)
        self.assertEqual(set(pkg_stage.APP_PACKAGES.values()), set(APP_PACKAGES))

    def test_meta_depends_on_every_package(self):
        text = (ROOT / "packaging/vibranium/PKGBUILD").read_text(encoding="utf-8")
        deps = text.split("depends=(", 1)[1].split(")", 1)[0]
        names = [line.strip().strip('"').split("=", 1)[0]
                 for line in deps.splitlines() if line.strip()]
        self.assertEqual(set(names), set(ALL_PACKAGES) - {"vibranium"})
        self.assertTrue(all("=${pkgver}-${pkgrel}" in line for line in deps.splitlines() if line.strip()))
        # build.py generates exact pins from the resolved per-package versions.
        versions = {"vibranium-core": "0.9.1-1",
                    "vibranium-canvas": "0.8.0-1",
                    "vibranium-themes": "1.20270102.gabc1234-1"}
        exact = pkg_stage.meta_depends(versions)
        self.assertEqual(len(exact), len(ALL_PACKAGES) - 1)
        self.assertIn("vibranium-core=0.9.1-1", exact)
        self.assertIn("vibranium-canvas=0.8.0-1", exact)
        self.assertIn("vibranium-themes=1.20270102.gabc1234-1", exact)
        work = self.base / "meta-work"
        work.mkdir()
        pkg_build.prepare_package_work("vibranium", ROOT, work, "0.9.1", depends=exact)
        self.assertEqual((work / "VERSION").read_text(encoding="utf-8").strip(), "0.9.1")
        self.assertEqual((work / "DEPENDS").read_text(encoding="utf-8").splitlines(), exact)
        self.assertIn('mapfile -t depends < "$startdir/DEPENDS"',
                      (work / "PKGBUILD").read_text(encoding="utf-8"))

    def test_each_package_owns_distinct_files(self):
        seen: dict[str, str] = {}
        for package in ALL_PACKAGES:
            for rel in self.stage(package):
                self.assertNotIn(rel, seen, f"{rel} owned by both {seen.get(rel)} and {package}")
                seen[rel] = package
        self.assertIn("usr/share/vibranium/meta-package", seen)

    def test_app_staging_is_scoped_to_its_module(self):
        for app, package in pkg_stage.APP_PACKAGES.items():
            files = self.stage(package)
            self.assertIn(f"usr/bin/vb-app-{app}", files)
            self.assertIn(f"usr/lib/vibranium/qml/{app}/{app}-Artifact.qml", files)
            self.assertIn(f"usr/share/vibranium/qml-cache-key.{package}", files)
            self.assertIn("usr/share/applications/org.vibranium."
                          f"{''.join(w.capitalize() for w in app.split('-'))}.desktop", files)
            for other in APPS:
                if other != app:
                    self.assertFalse(any(f"/qml/{other}/" in f for f in files))
                    self.assertFalse(any(f"org.vibranium.{''.join(w.capitalize() for w in other.split('-'))}.desktop"
                                         in f for f in files))
            for unit in pkg_stage.APP_SYSTEMD[app]:
                self.assertIn(f"usr/lib/systemd/user/{unit}", files)
            for other_app, units in pkg_stage.APP_SYSTEMD.items():
                if other_app != app:
                    for unit in units:
                        self.assertNotIn(f"usr/lib/systemd/user/{unit}", files)
            self.assertIn(f"usr/share/dbus-1/services/org.vibranium."
                          f"{''.join(w.capitalize() for w in app.split('-'))}.service", files)

    def test_document_viewer_plugin_is_only_in_its_package(self):
        self.assertIn("usr/libexec/document-viewer/libvb-document-viewer-engine.so",
                      self.stage("vibranium-document-viewer"))
        for package in APP_PACKAGES:
            if package != "vibranium-document-viewer":
                self.assertFalse(any("libvb-document-viewer-engine.so" in f
                                     for f in self.stage(package)))

    def test_audio_units_belong_to_audio_settings(self):
        files = self.stage("vibranium-audio-settings")
        for unit in ("vibranium-audio.service", "vibranium-audio.path", "vibranium-equalizer.service"):
            self.assertIn(f"usr/lib/systemd/user/{unit}", files)
            self.assertNotIn(f"usr/lib/systemd/user/{unit}", self.stage("vibranium-canvas"))

    def test_core_owns_shell_daemons_and_screenshot(self):
        files = self.stage("vibranium-core")
        for name in ("vibranium", "vb-core-clipboard", "vb-core-screenshot"):
            self.assertIn(f"usr/bin/{name}", files)
        for unit in ("vibranium-shell.service", "vibranium.service",
                     "vibranium-clipboard.service"):
            self.assertIn(f"usr/lib/systemd/user/{unit}", files)
        self.assertIn("usr/share/vibranium/shell/shell.qml", files)
        self.assertIn("usr/lib/vibranium/qml/Vibranium/Common/Context/qmldir", files)
        self.assertIn("usr/lib/vibranium/qml-host/Vibranium/Host/qmldir", files)
        self.assertIn("usr/share/applications/org.vibranium.Screenshot.desktop", files)
        self.assertIn("usr/share/vibranium/qml-cache-key.vibranium-core", files)
        for app_package in APP_PACKAGES:
            app_files = self.stage(app_package)
            self.assertNotIn("usr/bin/vb-core-screenshot", app_files)
            self.assertNotIn("usr/bin/vb-core-clipboard", app_files)
            self.assertNotIn("usr/lib/systemd/user/vibranium-shell.service", app_files)

    def test_file_manager_owns_file_picker_portal(self):
        files = self.stage("vibranium-file-manager")
        for name in ("vb-core-file-picker-portal", "vb-portal-choose"):
            self.assertIn(f"usr/bin/{name}", files)
        self.assertIn("usr/lib/vibranium/qml/PickerHost.qml", files)
        self.assertIn("usr/lib/vibranium/qml/PickerService.qml", files)
        self.assertIn("usr/share/dbus-1/services/"
                      "org.freedesktop.impl.portal.desktop.vibranium.service", files)
        self.assertIn("usr/share/xdg-desktop-portal/portals/vibranium.portal", files)
        self.assertIn("usr/share/vibranium/qml-cache-key.vibranium-file-manager", files)
        for package in ("vibranium-core", *APP_PACKAGES):
            if package == "vibranium-file-manager":
                continue
            self.assertNotIn("usr/bin/vb-core-file-picker-portal",
                             self.stage(package))

    def test_cache_keys_cover_all_qml_packages_and_invalidate(self):
        launcher = load_launcher()
        root = self.base / "full"
        pkg_stage.stage(root, self.artifacts / "app--text-editor",
                        with_themes=True, themes=self.themes)
        keys = sorted((root / "usr/share/vibranium").glob("qml-cache-key*"))
        self.assertEqual([p.name for p in keys],
                         sorted([f"qml-cache-key.{p}" for p in ALL_PACKAGES
                                 if p not in ("vibranium-themes", "vibranium")]))
        key_before = launcher.cache_key(root)
        art_qml = (self.artifacts / "app--text-editor/qml/text-editor/text-editor-Artifact.qml")
        art_qml.write_text(art_qml.read_text(encoding="utf-8") + "\n// changed\n", encoding="utf-8")
        root2 = self.base / "full-updated"
        pkg_stage.stage(root2, self.artifacts / "app--text-editor",
                        with_themes=True, themes=self.themes)
        self.assertNotEqual(key_before, launcher.cache_key(root2))

    def test_theme_package_license_metadata_and_notice(self):
        text = (ROOT / "packaging/vibranium-themes/PKGBUILD").read_text(encoding="utf-8")
        block = text.split("license=(", 1)[1].split(")", 1)[0]
        licenses = {line.strip().strip("'\"")
                    for line in block.splitlines() if line.strip()}
        self.assertEqual(licenses, {
            "CC-BY-2.0", "CC-BY-4.0", "CC-BY-SA-2.5", "CC-BY-SA-3.0-DE",
            "CC-BY-SA-4.0", "CC0-1.0", "LicenseRef-CC-BY-SA-3.0-FR",
            "LicenseRef-Public-Domain", "LicenseRef-Undocumented",
        })
        self.assertNotIn("GPL-3.0-or-later", licenses)
        files = self.stage("vibranium-themes")
        self.assertIn("usr/share/licenses/vibranium-themes/NOTICE", files)
        notice = (ROOT / "packaging/vibranium-themes/NOTICE").read_text(encoding="utf-8")
        self.assertIn("LicenseRef-Undocumented", notice)
        self.assertIn("CC-BY-SA-4.0", notice)
        for theme in ("impasto", "kintsugi", "lapis", "lollipop", "mosaic", "verdigris"):
            self.assertIn(theme, notice)

    def test_cache_keys_ignore_package_version_but_version_file_tracks_bundle(self):
        launcher = load_launcher()
        alt_root = self.base / "alt-root"
        alt_root.mkdir()
        for name in ("data", "shell", "src", "migrations", "LICENSE"):
            (alt_root / name).symlink_to(ROOT / name, target_is_directory=True)
        (alt_root / "packaging").mkdir()
        for path in (ROOT / "packaging").iterdir():
            if path.name != "VERSION":
                (alt_root / "packaging" / path.name).symlink_to(path)
        original_root = pkg_stage.ROOT
        env_keys = ("VB_BUNDLE_VERSION", "VB_BUILD_ID", "VB_BUILD_COMMIT")
        saved_env = {key: os.environ.get(key) for key in env_keys}
        try:
            pkg_stage.ROOT = alt_root
            os.environ.pop("VB_BUNDLE_VERSION", None)
            os.environ.pop("VB_BUILD_ID", None)
            os.environ["VB_BUILD_COMMIT"] = "abc1234"
            (alt_root / "packaging/VERSION").write_text("0.9.0\n", encoding="utf-8")
            first = self.base / "version-0.9.0"
            pkg_stage.stage(first, self.artifacts / "app--text-editor",
                            with_themes=True, themes=self.themes)
            key_first = launcher.cache_key(first)
            (alt_root / "packaging/VERSION").write_text("0.9.1\n", encoding="utf-8")
            second = self.base / "version-0.9.1"
            pkg_stage.stage(second, self.artifacts / "app--text-editor",
                            with_themes=True, themes=self.themes)
            self.assertEqual(key_first, launcher.cache_key(second))
            self.assertEqual((first / "usr/share/vibranium/version").read_text().strip(), "0.9.0")
            self.assertEqual((second / "usr/share/vibranium/version").read_text().strip(), "0.9.1")
            self.assertNotEqual(
                (first / "usr/share/vibranium/build-id").read_text().strip(),
                (second / "usr/share/vibranium/build-id").read_text().strip())
            # An explicit bundle version also keeps QML cache keys stable.
            os.environ["VB_BUNDLE_VERSION"] = "0.9.2.r12.gabc1234"
            third = self.base / "version-explicit"
            pkg_stage.stage(third, self.artifacts / "app--text-editor",
                            with_themes=True, themes=self.themes)
            self.assertEqual(key_first, launcher.cache_key(third))
            self.assertEqual(
                (third / "usr/share/vibranium/version").read_text().strip(),
                "0.9.2.r12.gabc1234")
        finally:
            pkg_stage.ROOT = original_root
            for key, value in saved_env.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value

    def test_build_needs_artifacts_for_all_code_packages(self):
        for package in ("vibranium-core", *APP_PACKAGES):
            self.assertNotIn(package, pkg_build.NO_ARTIFACTS)
        for package in ("vibranium-themes", "vibranium"):
            self.assertIn(package, pkg_build.NO_ARTIFACTS)

    def test_runtime_depends_cover_linked_libraries(self):
        # Derived from ELF DT_NEEDED of the produced binaries/plugins:
        # libQt6* -> qt6-base/qt6-svg, libgio/libglib/libgobject -> glib2,
        # libsystemd -> systemd-libs, libpulse -> libpulse,
        # libdbus-1 -> dbus, libfontconfig -> fontconfig,
        # libsqlite3 -> sqlite, libwayland-client -> wayland,
        # libmediainfo/libzen -> libmediainfo, libgit2 -> libgit2,
        # libpipewire-0.3 -> libpipewire, libmupdf -> mupdf,
        # libssl/libcrypto -> openssl, libav* -> ffmpeg, libvips -> libvips,
        # libarchive/liblzma/libzip/cups/libffmpegthumbnailer -> own packages.
        expected = {
            "vibranium-core": ("vibranium-themes", "quickshell", "qt6-base",
                               "qt6-declarative", "qt6-svg", "glib2",
                               "systemd-libs", "libpulse", "wayland", "dbus",
                               "fontconfig", "libgit2", "libmediainfo",
                               "sqlite", "gpu-screen-recorder"),
            "vibranium-audio-settings": ("libpipewire", "libpulse", "glib2",
                                         "systemd-libs"),
            "vibranium-document-viewer": ("mupdf", "openssl"),
            "vibranium-file-manager": ("libarchive", "xz", "libzip", "cups",
                                       "libgit2", "libmediainfo", "libvips",
                                       "ffmpeg", "ffmpegthumbnailer", "dbus",
                                       "fontconfig", "sqlite", "wayland"),
            "vibranium-media-player": ("libmediainfo", "libvips", "ffmpeg",
                                       "qt6-multimedia"),
            "vibranium-mpd-player": ("libmediainfo", "libvips"),
            "vibranium-yt-music": ("qt6-svg", "ffmpeg", "sqlite", "libvips",
                                   "libpipewire"),
        }
        for package, needed in expected.items():
            text = (ROOT / "packaging" / package / "PKGBUILD").read_text(encoding="utf-8")
            deps = set(text.split("depends=(", 1)[1].split(")", 1)[0].split())
            for dep in needed:
                self.assertIn(f"'{dep}'", deps, f"{package} is missing runtime dep {dep}")
        # wayland-protocols supplies build-time XML only; it is makedepends,
        # not a runtime dependency of any package.
        for pkg in ("vibranium-core", "vibranium-yt-music"):
            text = (ROOT / "packaging" / pkg / "PKGBUILD").read_text(encoding="utf-8")
            self.assertNotIn("wayland-protocols", text.split("depends=(", 1)[1].split(")", 1)[0])


if __name__ == "__main__":
    unittest.main()
