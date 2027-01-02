#!/usr/bin/env python3
"""Draft release manifest and version checks for GitHub package releases.

Proof-of-concept for docs/design/package-ci-cd.md: derive release, upstream,
checkout and themes package versions, write/verify a release manifest,
verify partial update transactions against installed versions and compare
update availability using Arch version comparison on bundle versions.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parents[2]
MANIFEST_NAME = "release-manifest.json"
CHANNELS = ("release", "upstream", "checkout")
VERSION_CHANNELS = (*CHANNELS, "themes")
PKGVER_RE = re.compile(r"^[0-9A-Za-z._+]+$")
PKGREL_RE = re.compile(r"^[0-9]+$")
RELEASE_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
COMMIT_RE = re.compile(r"^[0-9a-f]{7,40}$")
DATE_RE = re.compile(r"^[0-9]{8}$")
PACKAGE_SUFFIX = ".pkg.tar.zst"
BUNDLE_PACKAGES = frozenset(("vibranium", "vibranium-core"))


def _expected_packages() -> set[str]:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import stage  # noqa: PLC0415

    return set(stage.PACKAGES)


def release_version(tag: str, root: Path | None = None) -> str:
    value = tag[1:] if tag.startswith("v") else tag
    if not RELEASE_RE.fullmatch(value):
        raise ValueError(f"release tag must look like vX.Y.Z: {tag!r}")
    if root is not None:
        base = (Path(root) / "packaging/VERSION").read_text(encoding="utf-8").strip()
        if value != base:
            raise ValueError(f"release tag {tag!r} does not match packaging/VERSION {base!r}")
    return value


def upstream_version(base: str, distance: int, commit: str) -> str:
    if not RELEASE_RE.fullmatch(base):
        raise ValueError(f"base version must look like X.Y.Z: {base!r}")
    if distance < 0:
        raise ValueError("commit distance cannot be negative")
    if not COMMIT_RE.fullmatch(commit):
        raise ValueError(f"source commit must be 7-40 lowercase hex characters: {commit!r}")
    return f"{base}.r{distance}.g{commit[:7]}"


def themes_version(themes_date: str, commit: str) -> str:
    if not DATE_RE.fullmatch(themes_date):
        raise ValueError(f"theme pin date must be YYYYMMDD: {themes_date!r}")
    if not COMMIT_RE.fullmatch(commit):
        raise ValueError(f"themes commit must be 7-40 lowercase hex characters: {commit!r}")
    return f"1.{themes_date}.g{commit[:7]}"


def package_version(version: str, pkgrel: str = "1") -> str:
    if not PKGVER_RE.fullmatch(version):
        raise ValueError(f"invalid package version: {version!r}")
    if not PKGREL_RE.fullmatch(pkgrel):
        raise ValueError(f"invalid package release: {pkgrel!r}")
    return f"{version}-{pkgrel}"


def validate_version(channel: str, version: str) -> None:
    if not PKGVER_RE.fullmatch(version):
        raise ValueError(f"invalid package version: {version!r}")
    if channel == "release" and not RELEASE_RE.fullmatch(version):
        raise ValueError(f"release version must be X.Y.Z: {version!r}")
    if channel in ("upstream", "checkout") and not re.search(r"\.g[0-9a-f]{7,40}$", version):
        raise ValueError(f"{channel} version must end with .g<commit>: {version!r}")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def load_compatibility(path: Path | None) -> dict[str, str]:
    if path is None:
        return {}
    with path.open("rb") as handle:
        data = tomllib.load(handle)
    values = data.get("compatibility", {})
    if not isinstance(values, dict):
        raise ValueError(f"{path}: [compatibility] table is missing")
    result: dict[str, str] = {}
    for key, value in values.items():
        if not isinstance(value, str):
            raise ValueError(f"{path}: compatibility value {key!r} must be a string")
        result[str(key)] = value
    return result


def load_fingerprints(path: Path | None) -> dict[str, str]:
    if path is None:
        return {}
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError(f"{path}: fingerprints must be a JSON object")
    result: dict[str, str] = {}
    for name, value in data.items():
        if not isinstance(name, str) or not isinstance(value, str):
            raise ValueError(f"{path}: fingerprints must map package names to strings")
        result[name] = value
    return result


def load_installed_versions(path: Path) -> dict[str, str]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError(f"{path}: installed versions must be a JSON object")
    result: dict[str, str] = {}
    for name, value in data.items():
        if not isinstance(name, str) or not isinstance(value, str):
            raise ValueError(f"{path}: installed versions must map package names to strings")
        result[name] = value
    return result


def parse_package_filename(filename: str, expected: set[str]) -> tuple[str, str, str, str]:
    if not filename.endswith(PACKAGE_SUFFIX):
        raise ValueError(f"not a package archive: {filename}")
    stem = filename[: -len(PACKAGE_SUFFIX)]
    for name in sorted(expected, key=len, reverse=True):
        prefix = f"{name}-"
        if not stem.startswith(prefix):
            continue
        fields = stem[len(prefix):].split("-")
        if len(fields) != 3:
            break
        version, pkgrel, arch = fields
        if not PKGVER_RE.fullmatch(version) or not PKGREL_RE.fullmatch(pkgrel) or not arch:
            break
        return name, version, pkgrel, arch
    raise ValueError(f"cannot parse a Vibranium package filename: {filename}")


def _rpmvercmp(left: str, right: str) -> int:
    if left == right:
        return 0
    i = j = 0
    while i < len(left) and j < len(right):
        while i < len(left) and not left[i].isalnum() and left[i] != "~":
            i += 1
        while j < len(right) and not right[j].isalnum() and right[j] != "~":
            j += 1
        if i >= len(left) or j >= len(right):
            break
        if left[i] == "~" or right[j] == "~":
            if left[i] != "~":
                return 1
            if right[j] != "~":
                return -1
            i += 1
            j += 1
            continue
        if left[i].isdigit() != right[j].isdigit():
            return 1 if left[i].isdigit() else -1
        if left[i].isdigit():
            i0, j0 = i, j
            while i < len(left) and left[i].isdigit():
                i += 1
            while j < len(right) and right[j].isdigit():
                j += 1
            a = left[i0:i].lstrip("0")
            b = right[j0:j].lstrip("0")
            if len(a) != len(b):
                return 1 if len(a) > len(b) else -1
            if a != b:
                return 1 if a > b else -1
        else:
            i0, j0 = i, j
            while i < len(left) and left[i].isalpha():
                i += 1
            while j < len(right) and right[j].isalpha():
                j += 1
            a = left[i0:i]
            b = right[j0:j]
            if a != b:
                return 1 if a > b else -1
    while i < len(left):
        if left[i] == "~":
            return -1
        if left[i].isalnum():
            return 1
        i += 1
    while j < len(right):
        if right[j] == "~":
            return 1
        if right[j].isalnum():
            return -1
        j += 1
    return 0


def _split_full_version(value: str) -> tuple[int, str, str | None]:
    epoch = 0
    rest = value
    if ":" in rest:
        epoch_text, rest = rest.split(":", 1)
        if not epoch_text.isdigit():
            raise ValueError(f"invalid epoch in version: {value!r}")
        epoch = int(epoch_text)
    if "-" in rest:
        ver, rel = rest.rsplit("-", 1)
    else:
        ver, rel = rest, None
    return epoch, ver, rel


def _fallback_vercmp(left: str, right: str) -> int:
    left_epoch, left_ver, left_rel = _split_full_version(left)
    right_epoch, right_ver, right_rel = _split_full_version(right)
    if left_epoch != right_epoch:
        return 1 if left_epoch > right_epoch else -1
    result = _rpmvercmp(left_ver, right_ver)
    if result:
        return result
    return _rpmvercmp(left_rel or "", right_rel or "")


def version_compare(left: str, right: str) -> int:
    """Return -1/0/1 using pacman's vercmp.

    The pure-Python comparison is test-only; Arch package mode always has
    pacman's vercmp and avoids drifting from its semantics.
    """
    binary = shutil.which("vercmp")
    if not binary:
        raise ValueError("vercmp is required (install pacman)")
    proc = subprocess.run(
        [binary, left, right], capture_output=True, text=True, check=False
    )
    if proc.returncode != 0:
        raise ValueError(f"vercmp failed for {left!r} vs {right!r}: {proc.stderr.strip()}")
    try:
        return int(proc.stdout.strip().splitlines()[0])
    except (IndexError, ValueError) as exc:
        raise ValueError(f"unexpected vercmp output: {proc.stdout!r}") from exc


def _basename_url_matches(url: str, filename: str) -> bool:
    parsed = urlparse(url)
    if parsed.scheme != "https" or not parsed.netloc:
        return False
    return parsed.path.rstrip("/").endswith("/" + filename)


def _entry_fields(entry: object) -> dict[str, str]:
    if not isinstance(entry, dict):
        raise ValueError("manifest package entry is not an object")
    required = ("name", "version", "pkgrel", "package_version",
                "fingerprint", "arch", "filename", "url", "sha256")
    values: dict[str, str] = {}
    for key in required:
        value = entry.get(key)
        if not isinstance(value, str) or not value:
            raise ValueError(f"manifest package entry lacks {key}")
        values[key] = value
    if not isinstance(entry.get("reused", False), bool):
        raise ValueError("manifest package reused field must be boolean")
    if entry.get("reused"):
        values["reused"] = True  # type: ignore[assignment]
    return values


def _validate_entry(entry: object, expected: set[str], pkgrel_hint: str | None = None) -> dict:
    values = _entry_fields(entry)
    name = values["name"]
    if name not in expected:
        raise ValueError(f"unknown package in manifest: {name}")
    if not PKGREL_RE.fullmatch(values["pkgrel"]):
        raise ValueError(f"invalid package release for {name}: {values['pkgrel']!r}")
    if pkgrel_hint is not None and values["pkgrel"] != pkgrel_hint:
        raise ValueError(f"package {name} has pkgrel {values['pkgrel']!r}, expected {pkgrel_hint!r}")
    expected_package_version = package_version(values["version"], values["pkgrel"])
    if values["package_version"] != expected_package_version:
        raise ValueError(f"package {name} package_version {values['package_version']!r} "
                         f"does not match {expected_package_version!r}")
    parsed_name, parsed_version, parsed_rel, parsed_arch = parse_package_filename(
        values["filename"], expected)
    if (parsed_name, parsed_version, parsed_rel, parsed_arch) != (
        name, values["version"], values["pkgrel"], values["arch"]
    ):
        raise ValueError(f"package filename metadata mismatch for {name}: {values['filename']}")
    if not _basename_url_matches(values["url"], values["filename"]):
        raise ValueError(f"package URL does not end in its filename for {name}: {values['url']}")
    return {**values, **({"reused": True} if values.get("reused") else {})}


def build_manifest(
    packages_dir: Path,
    *,
    channel: str,
    version: str,
    pkgrel: str = "1",
    source_commit: str = "",
    themes_commit: str = "",
    compatibility: dict[str, str] | None = None,
    asset_base_url: str = "",
    fingerprints: dict[str, str] | None = None,
    previous: dict | None = None,
) -> dict:
    if channel not in CHANNELS:
        raise ValueError(f"unsupported channel: {channel}")
    validate_version(channel, version)
    bundle_version = package_version(version, pkgrel)
    if not asset_base_url:
        raise ValueError("asset_base_url is required")
    parsed_base = urlparse(asset_base_url)
    if parsed_base.scheme != "https" or not parsed_base.netloc:
        raise ValueError("asset_base_url must be an https URL")
    expected = _expected_packages()
    fingerprints = fingerprints or {}
    missing_fingerprints = sorted(name for name in expected
                                  if not isinstance(fingerprints.get(name), str)
                                  or not fingerprints[name])
    if missing_fingerprints:
        raise ValueError("missing fingerprints for: " + ", ".join(missing_fingerprints))
    previous_entries: dict[str, dict] = {}
    if previous is not None:
        if previous.get("schema") != 1 or previous.get("channel") != channel:
            raise ValueError("previous manifest must have the same schema and channel")
        for item in previous.get("packages", []):
            if not isinstance(item, dict) or item.get("name") not in expected:
                # Retired packages from an older manifest are ignored; expected
                # packages absent here are treated as new below.
                continue
            entry = _validate_entry(item, expected)
            previous_entries[entry["name"]] = entry
    current: dict[str, dict] = {}
    for path in sorted(packages_dir.glob(f"*{PACKAGE_SUFFIX}")):
        if not path.is_file() or path.is_symlink():
            continue
        name, pkgver, prel, arch = parse_package_filename(path.name, expected)
        if name in current:
            raise ValueError(f"duplicate package files for {name}")
        current[name] = {
            "name": name,
            "version": pkgver,
            "pkgrel": prel,
            "package_version": package_version(pkgver, prel),
            "fingerprint": fingerprints[name],
            "arch": arch,
            "filename": path.name,
            "url": f"{asset_base_url.rstrip('/')}/{path.name}",
            "sha256": sha256_file(path),
        }
    entries: list[dict] = []
    for name in sorted(expected):
        previous_entry = previous_entries.get(name)
        fingerprint = fingerprints.get(name)
        if not isinstance(fingerprint, str) or not fingerprint:
            raise ValueError(f"missing fingerprint for package: {name}")
        if (name not in BUNDLE_PACKAGES and previous_entry is not None
                and fingerprint is not None
                and previous_entry.get("fingerprint") == fingerprint):
            entries.append({**previous_entry, "reused": True})
            continue
        if name not in current:
            raise ValueError(f"missing current package file for {name}")
        if (name not in BUNDLE_PACKAGES and previous_entry is not None
                and current[name]["version"] == previous_entry["version"]
                and current[name]["pkgrel"] == previous_entry["pkgrel"]):
            raise ValueError(
                f"package {name} changed fingerprint without a new version or pkgrel")
        entries.append(current[name])
        if name in BUNDLE_PACKAGES and current[name]["package_version"] != bundle_version:
            raise ValueError(f"{name} package version must match the manifest bundle version")
    names = {entry["name"] for entry in entries}
    if names != expected:
        missing = ", ".join(sorted(expected - names))
        raise ValueError(f"incomplete package set; missing: {missing}")
    manifest = {
        "schema": 1,
        "channel": channel,
        "version": version,
        "pkgrel": pkgrel,
        "package_version": bundle_version,
        "source_commit": source_commit,
        "themes_commit": themes_commit,
        "compatibility": dict(sorted((compatibility or {}).items())),
        "packages": entries,
    }
    for entry in manifest["packages"]:
        _validate_entry(entry, expected, pkgrel_hint=pkgrel if entry["name"] == "vibranium" else None)
    return manifest


def _validated_manifest(manifest: dict) -> tuple[dict[str, dict], str]:
    if manifest.get("schema") != 1:
        raise ValueError("unsupported manifest schema")
    channel = manifest.get("channel")
    version = manifest.get("version")
    pkgrel = manifest.get("pkgrel", "1")
    if not isinstance(channel, str) or channel not in CHANNELS or not isinstance(version, str):
        raise ValueError("manifest lacks a valid channel or version")
    validate_version(channel, version)
    bundle_version = package_version(version, str(pkgrel))
    if manifest.get("package_version") != bundle_version:
        raise ValueError(
            f"manifest package_version {manifest.get('package_version')!r} "
            f"does not match {bundle_version!r}")
    items = manifest.get("packages")
    if not isinstance(items, list) or not items:
        raise ValueError("manifest has no packages")
    expected = _expected_packages()
    entries: dict[str, dict] = {}
    meta_entry: dict | None = None
    for item in items:
        entry = _validate_entry(item, expected)
        name = entry["name"]
        if name in entries:
            raise ValueError(f"duplicate package entry: {name}")
        entries[name] = entry
        if name == "vibranium":
            meta_entry = entry
    if set(entries) != expected:
        missing = ", ".join(sorted(expected - set(entries)))
        raise ValueError(f"incomplete package set; missing: {missing}")
    if meta_entry is None or meta_entry["package_version"] != bundle_version:
        raise ValueError("meta package version must match the manifest bundle version")
    return entries, bundle_version


def verify_manifest(manifest: dict, packages_dir: Path,
                    *, allow_missing_reused: bool = False) -> None:
    entries, _bundle_version = _validated_manifest(manifest)
    for entry in entries.values():
        path = packages_dir / entry["filename"]
        if not path.is_file() or path.is_symlink():
            if entry.get("reused") and allow_missing_reused:
                continue
            raise ValueError(f"missing package file: {entry['filename']}")
        actual = sha256_file(path)
        if actual != entry["sha256"]:
            raise ValueError(
                f"sha256 mismatch for {entry['filename']}: {actual} != {entry['sha256']}")


def verify_transaction(manifest: dict, packages_dir: Path,
                       transaction_names: list[str],
                       installed_versions: dict[str, str]) -> None:
    """Verify a partial update transaction against its release manifest.

    Every package being installed must be present with the manifest hash; every
    manifest package not in the transaction must already be installed at its
    exact manifest version. Reused entries are required when they are in the
    transaction (for users skipping versions) and their installed version is
    checked when they are omitted.
    """
    entries, _bundle_version = _validated_manifest(manifest)
    if not transaction_names:
        raise ValueError("transaction has no packages")
    names = list(dict.fromkeys(transaction_names))
    unknown = sorted(set(names) - set(entries))
    if unknown:
        raise ValueError(f"unknown transaction packages: {', '.join(unknown)}")
    for name in names:
        entry = entries[name]
        path = packages_dir / entry["filename"]
        if not path.is_file() or path.is_symlink():
            raise ValueError(f"missing transaction package file: {entry['filename']}")
        actual = sha256_file(path)
        if actual != entry["sha256"]:
            raise ValueError(
                f"sha256 mismatch for {entry['filename']}: {actual} != {entry['sha256']}")
    selected = set(names)
    for name, entry in entries.items():
        if name in selected:
            continue
        installed = installed_versions.get(name)
        if installed != entry["package_version"]:
            raise ValueError(
                f"{name} installed version {installed!r} does not match "
                f"manifest {entry['package_version']!r}")

def referenced_filenames(manifests: list[dict]) -> set[str]:
    """All package filenames referenced by a set of retained manifests."""
    result: set[str] = set()
    for manifest in manifests:
        for entry in manifest.get("packages", []):
            if isinstance(entry, dict) and isinstance(entry.get("filename"), str):
                result.add(entry["filename"])
    return result


def update_available(manifest: dict, installed_version: str,
                     installed_channel: str | None = None) -> bool:
    available = manifest.get("package_version")
    if not isinstance(available, str) or not available:
        raise ValueError("manifest lacks package_version")
    installed = installed_version.strip()
    if installed_channel and installed_channel != manifest.get("channel"):
        return installed != available
    return version_compare(available, installed) > 0


def write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f"{path.name}.tmp-{os.getpid()}")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def read_manifest(path: Path) -> dict:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError("manifest root must be an object")
    return data


def cmd_version(args: argparse.Namespace) -> int:
    if args.channel == "release":
        if not args.tag:
            raise ValueError("release version needs --tag")
        root = Path(args.root) if args.root else None
        print(release_version(args.tag, root))
        return 0
    if args.channel == "themes":
        if not args.themes_date or not args.commit:
            raise ValueError("themes version needs --themes-date and --commit")
        print(themes_version(args.themes_date, args.commit))
        return 0
    if args.distance is None or not args.commit:
        raise ValueError(f"{args.channel} version needs --distance and --commit")
    print(upstream_version(args.base_version, args.distance, args.commit))
    return 0


def cmd_write(args: argparse.Namespace) -> int:
    previous = read_manifest(Path(args.previous_manifest)) if args.previous_manifest else None
    manifest = build_manifest(
        Path(args.packages_dir),
        channel=args.channel,
        version=args.version,
        pkgrel=args.pkgrel,
        source_commit=args.source_commit or "",
        themes_commit=args.themes_commit or "",
        compatibility=load_compatibility(Path(args.compatibility) if args.compatibility else None),
        asset_base_url=args.asset_base_url,
        fingerprints=load_fingerprints(Path(args.fingerprints) if args.fingerprints else None),
        previous=previous,
    )
    write_json(Path(args.out), manifest)
    print(f"wrote {args.out} ({len(manifest['packages'])} packages)")
    return 0


def cmd_verify(args: argparse.Namespace) -> int:
    verify_manifest(
        read_manifest(Path(args.manifest)),
        Path(args.packages_dir),
        allow_missing_reused=args.allow_missing_reused,
    )
    print("manifest verified")
    return 0


def cmd_verify_transaction(args: argparse.Namespace) -> int:
    verify_transaction(
        read_manifest(Path(args.manifest)),
        Path(args.packages_dir),
        list(args.package),
        load_installed_versions(Path(args.installed_versions)),
    )
    print("transaction verified")
    return 0


def cmd_check(args: argparse.Namespace) -> int:
    manifest = read_manifest(Path(args.manifest))
    if update_available(manifest, args.installed_version, args.installed_channel):
        print(manifest["version"])
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    version = sub.add_parser("version", help="derive a package version")
    version.add_argument("--channel", choices=VERSION_CHANNELS, required=True)
    version.add_argument("--tag")
    version.add_argument("--root", default=str(ROOT))
    version.add_argument("--themes-date")
    version.add_argument("--base-version", default="")
    version.add_argument("--distance", type=int)
    version.add_argument("--commit", default="")
    version.set_defaults(func=cmd_version)

    write = sub.add_parser("write", help="write a release manifest for built packages")
    write.add_argument("--packages-dir", required=True)
    write.add_argument("--out", required=True)
    write.add_argument("--channel", choices=CHANNELS, required=True)
    write.add_argument("--version", required=True)
    write.add_argument("--pkgrel", default="1")
    write.add_argument("--source-commit", default="")
    write.add_argument("--themes-commit", default="")
    write.add_argument("--compatibility")
    write.add_argument("--asset-base-url", required=True)
    write.add_argument("--fingerprints")
    write.add_argument("--previous-manifest")
    write.set_defaults(func=cmd_write)

    verify = sub.add_parser("verify", help="verify a manifest and local packages")
    verify.add_argument("--manifest", required=True)
    verify.add_argument("--packages-dir", required=True)
    verify.add_argument("--allow-missing-reused", action="store_true",
                        help="allow fingerprint-reused entries absent from the local build")
    verify.set_defaults(func=cmd_verify)

    transaction = sub.add_parser(
        "verify-transaction",
        help="verify a partial transaction against a manifest and installed versions")
    transaction.add_argument("--manifest", required=True)
    transaction.add_argument("--packages-dir", required=True)
    transaction.add_argument("--installed-versions", required=True)
    transaction.add_argument("--package", action="append", required=True)
    transaction.set_defaults(func=cmd_verify_transaction)

    check = sub.add_parser("check", help="print the manifest version when an update exists")
    check.add_argument("--manifest", required=True)
    check.add_argument("--installed-version", required=True)
    check.add_argument("--installed-channel")
    check.set_defaults(func=cmd_check)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return int(args.func(args))
    except (OSError, ValueError, KeyError, json.JSONDecodeError) as exc:
        print(f"release_manifest: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
