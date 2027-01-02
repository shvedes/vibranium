#!/usr/bin/env python3
"""Draft release manifest and version checks for GitHub package releases.

This is the proof-of-concept for docs/design/package-ci-cd.md: it derives
the release/upstream package version, hashes a set of built packages into a
manifest, verifies an existing package set, and checks an installed package
version against a manifest without comparing commit/build metadata.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CHANNELS = ("release", "upstream", "checkout")
PKGVER_RE = re.compile(r"^[0-9A-Za-z._+]+$")
PKGREL_RE = re.compile(r"^[0-9]+$")
RELEASE_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
COMMIT_RE = re.compile(r"^[0-9a-f]{7,40}$")
PACKAGE_SUFFIX = ".pkg.tar.zst"


def release_version(tag: str) -> str:
    value = tag[1:] if tag.startswith("v") else tag
    if not RELEASE_RE.fullmatch(value):
        raise ValueError(f"release tag must look like vX.Y.Z: {tag!r}")
    return value


def upstream_version(base: str, distance: int, commit: str) -> str:
    if not RELEASE_RE.fullmatch(base):
        raise ValueError(f"base version must look like X.Y.Z: {base!r}")
    if distance < 0:
        raise ValueError("commit distance cannot be negative")
    if not COMMIT_RE.fullmatch(commit):
        raise ValueError(f"source commit must be 7-40 lowercase hex characters: {commit!r}")
    return f"{base}.r{distance}.g{commit[:7]}"


def package_version(version: str, pkgrel: str = "1") -> str:
    if not PKGVER_RE.fullmatch(version):
        raise ValueError(f"invalid package version: {version!r}")
    if not PKGREL_RE.fullmatch(pkgrel):
        raise ValueError(f"invalid package release: {pkgrel!r}")
    return f"{version}-{pkgrel}"


def validate_version(channel: str, version: str) -> None:
    if not PKGVER_RE.fullmatch(version):
        raise ValueError(f"invalid package version: {version!r}")
    if channel == "release":
        if not RELEASE_RE.fullmatch(version):
            raise ValueError(f"release version must be X.Y.Z: {version!r}")
    elif not re.search(r"\.g[0-9a-f]{7,40}$", version):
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


def parse_package_filename(filename: str, version: str, pkgrel: str) -> tuple[str, str]:
    marker = f"-{version}-{pkgrel}-"
    if not filename.endswith(PACKAGE_SUFFIX) or marker not in filename:
        raise ValueError(f"package filename does not match {version}-{pkgrel}: {filename}")
    name, rest = filename.split(marker, 1)
    if not name or (name != "vibranium" and not name.startswith("vibranium-")):
        raise ValueError(f"not a Vibranium package filename: {filename}")
    arch = rest[: -len(PACKAGE_SUFFIX)]
    if not arch:
        raise ValueError(f"package filename lacks an architecture: {filename}")
    return name, arch


def build_manifest(
    packages_dir: Path,
    *,
    channel: str,
    version: str,
    pkgrel: str = "1",
    source_commit: str = "",
    themes_commit: str = "",
    compatibility: dict[str, str] | None = None,
) -> dict:
    if channel not in CHANNELS:
        raise ValueError(f"unsupported channel: {channel}")
    validate_version(channel, version)
    full_version = package_version(version, pkgrel)
    packages = []
    for path in sorted(packages_dir.glob(f"*{PACKAGE_SUFFIX}")):
        if not path.is_file() or path.is_symlink():
            continue
        name, arch = parse_package_filename(path.name, version, pkgrel)
        packages.append({
            "name": name,
            "filename": path.name,
            "arch": arch,
            "sha256": sha256_file(path),
        })
    if not packages:
        raise ValueError(f"no package files found in {packages_dir}")
    names = [entry["name"] for entry in packages]
    if len(set(names)) != len(names):
        raise ValueError("duplicate package names in package directory")
    return {
        "schema": 1,
        "channel": channel,
        "version": version,
        "pkgrel": pkgrel,
        "package_version": full_version,
        "source_commit": source_commit,
        "themes_commit": themes_commit,
        "compatibility": dict(sorted((compatibility or {}).items())),
        "packages": sorted(packages, key=lambda entry: entry["name"]),
    }


def verify_manifest(manifest: dict, packages_dir: Path) -> None:
    if manifest.get("schema") != 1:
        raise ValueError("unsupported manifest schema")
    channel = manifest.get("channel")
    version = manifest.get("version")
    pkgrel = manifest.get("pkgrel", "1")
    if not isinstance(channel, str) or not isinstance(version, str):
        raise ValueError("manifest lacks channel or version")
    validate_version(channel, version)
    full_version = package_version(version, str(pkgrel))
    if manifest.get("package_version") != full_version:
        raise ValueError(
            f"manifest package_version {manifest.get('package_version')!r} "
            f"does not match {full_version!r}")
    entries = manifest.get("packages")
    if not isinstance(entries, list) or not entries:
        raise ValueError("manifest has no packages")
    seen: set[str] = set()
    for entry in entries:
        if not isinstance(entry, dict):
            raise ValueError("manifest package entry is not an object")
        filename = entry.get("filename")
        expected = entry.get("sha256")
        name = entry.get("name")
        if not all(isinstance(value, str) and value for value in (filename, expected, name)):
            raise ValueError("manifest package entry lacks filename/name/sha256")
        if Path(filename).name != filename:
            raise ValueError(f"package filename escapes the package directory: {filename}")
        if filename in seen:
            raise ValueError(f"duplicate package filename: {filename}")
        seen.add(filename)
        parsed_name, _ = parse_package_filename(filename, version, str(pkgrel))
        if parsed_name != name:
            raise ValueError(f"manifest package name mismatch for {filename}")
        path = packages_dir / filename
        if not path.is_file() or path.is_symlink():
            raise ValueError(f"missing package file: {filename}")
        actual = sha256_file(path)
        if actual != expected:
            raise ValueError(f"sha256 mismatch for {filename}: {actual} != {expected}")


def update_available(manifest: dict, installed_version: str) -> bool:
    available = manifest.get("package_version")
    if not isinstance(available, str) or not available:
        raise ValueError("manifest lacks package_version")
    return installed_version.strip() != available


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
        print(release_version(args.tag))
        return 0
    if args.distance is None or not args.commit:
        raise ValueError(f"{args.channel} version needs --distance and --commit")
    print(upstream_version(args.base_version, args.distance, args.commit))
    return 0


def cmd_write(args: argparse.Namespace) -> int:
    manifest = build_manifest(
        Path(args.packages_dir),
        channel=args.channel,
        version=args.version,
        pkgrel=args.pkgrel,
        source_commit=args.source_commit or "",
        themes_commit=args.themes_commit or "",
        compatibility=load_compatibility(Path(args.compatibility) if args.compatibility else None),
    )
    write_json(Path(args.out), manifest)
    print(f"wrote {args.out} ({len(manifest['packages'])} packages)")
    return 0


def cmd_verify(args: argparse.Namespace) -> int:
    verify_manifest(read_manifest(Path(args.manifest)), Path(args.packages_dir))
    print("manifest verified")
    return 0


def cmd_check(args: argparse.Namespace) -> int:
    manifest = read_manifest(Path(args.manifest))
    if update_available(manifest, args.installed_version):
        print(manifest["version"])
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    version = sub.add_parser("version", help="derive a release/upstream package version")
    version.add_argument("--channel", choices=CHANNELS, required=True)
    version.add_argument("--tag")
    version.add_argument("--base-version", default="")
    version.add_argument("--distance", type=int)
    version.add_argument("--commit", default="")
    version.set_defaults(func=cmd_version)

    write = sub.add_parser("write", help="write a manifest for built packages")
    write.add_argument("--packages-dir", required=True)
    write.add_argument("--out", required=True)
    write.add_argument("--channel", choices=CHANNELS, required=True)
    write.add_argument("--version", required=True)
    write.add_argument("--pkgrel", default="1")
    write.add_argument("--source-commit", default="")
    write.add_argument("--themes-commit", default="")
    write.add_argument("--compatibility")
    write.set_defaults(func=cmd_write)

    verify = sub.add_parser("verify", help="verify packages against a manifest")
    verify.add_argument("--manifest", required=True)
    verify.add_argument("--packages-dir", required=True)
    verify.set_defaults(func=cmd_verify)

    check = sub.add_parser("check", help="print the manifest version when an update exists")
    check.add_argument("--manifest", required=True)
    check.add_argument("--installed-version", required=True)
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
