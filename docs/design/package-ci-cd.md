# Package CI/CD proposal (draft)

**Status:** Draft for discussion. This proposal does not enable package
publication by itself; it records the intended GitHub Actions and release
layout so implementation can proceed in small reviewed changes.

## Goals

- Build the package set once per revision in CI and test those exact files.
- Publish users only reviewed `release` tags and the rolling `upstream`
  branch; feature checkouts remain developer state.
- Make user installation and updates download verified packages without a
  source checkout, `makepkg`, or a growing source cache.
- Bound release-asset growth: CI commits must not accumulate as permanent
  release downloads.
- Keep developer local builds and PR package artifacts available without
  creating a public package channel for every branch.

## Package set

The consolidated package set is 12 packages:

- `vibranium-core`: commands, defaults, shell, settings daemon, clipboard,
  screenshot tool, shared QML, `Vibranium.Host`, and desktop units.
- `vibranium-themes`: pinned external theme/wallpaper content.
- nine `vibranium-<app>` packages for the apps; `vibranium-file-manager`
  also owns the native FileChooser portal and its backend binary.
- `vibranium`: meta package pulling the other 11 packages with exact
  dependencies on their tested versions.

The package build script remains `tools/package/build.py`, using the runner
artifact cache. CI passes the bundle version and per-package fingerprints
through the packaging metadata; the current `packaging/VERSION` value remains
the fallback for local builds.

## Source refs and channels

| Ref/event | Package build output | Consumer |
| --- | --- | --- |
| Pull request, feature branch, manual dispatch | Same-run GitHub Actions artifact | Developers with repository access; no public channel |
| Push to `master` | Rolling `upstream` prerelease | `upstream` package channel |
| Push of tag `vX.Y.Z` | Immutable release `vX.Y.Z` | `release` package channel |

`release` and `upstream` remain the only package channels. A named branch is
never published as a release or saved as a package channel.

## One build, publish after the gate

The existing `Tests` workflow already builds the packages in its `build`
job and runs the package scenarios against them. Add a `publish` job there
rather than building a second package set in another workflow:

- Trigger `push` tags matching `v*` in addition to the current refs.
- The `publish` job needs the `build`, `package` and `aggregate` jobs and runs
  only on `push` to `master` or a `v*` tag after the aggregate succeeds.
- Give only this job `permissions: contents: write`.
- Download the same-run `build-outputs` artifact, verify its recorded
  digest, exclude `packages/previous`, and upload only the current package
  set and manifest.
- Require the package scenarios to report actual `OK`; a green job with
  provider `BLOCK` gate debt is not permission to publish.
- Resolve the reuse manifest before testing: download reused assets so the
  package scenarios run on the exact published set, and verify that the
  built meta package's embedded dependencies match the manifest versions.
- Use a dedicated non-cancelling publish concurrency group. A re-run of an
  older workflow must never replace a newer manifest; clients treat a
  transient manifest 404 during asset replacement as retry-later.
- Keep every `pull_request` run artifact-only.

Changes to `.github/workflows/test.yml` remain inside the repository's CI
trust boundary and require the recorded workflow audit. The publish job must
not accept cross-run artifacts or run PR-controlled code with write
permissions.

## Version and manifest contract

Builds provide one `release-manifest.json` alongside the packages. The minimum
fields are:

```json
{
  "schema": 1,
  "channel": "release",
  "version": "0.9.0",
  "pkgrel": "1",
  "package_version": "0.9.0-1",
  "source_commit": "40-character git sha",
  "themes_commit": "40-character theme pin",
  "compatibility": {
    "qt6-base": "6.12",
    "quickshell": "0.3",
    "hyprland": "0.50"
  },
  "packages": [
    {
      "name": "vibranium-core",
      "version": "0.9.0",
      "pkgrel": "1",
      "package_version": "0.9.0-1",
      "fingerprint": "build fingerprint including shared sources and toolchain",
      "arch": "x86_64",
      "filename": "vibranium-core-0.9.0-1-x86_64.pkg.tar.zst",
      "url": "https://github.com/shvedes/vibranium/releases/download/v0.9.0/vibranium-core-0.9.0-1-x86_64.pkg.tar.zst",
      "sha256": "..."
    }
  ]
}
```

`release-manifest.json` is separate from the package-job `manifest.json`
written by `tools/package/build.py`; the build job's manifest remains the
package-name list consumed by the provider scenarios.

Version rules:

- A release tag is `vX.Y.Z` and must match `packaging/VERSION`; package
  `pkgrel` starts at 1. Published tags are immutable. The bundle/meta
  `package_version` is `X.Y.Z-1`.
- `master`/upstream and checkout bundle builds use
  `X.Y.Z.r<commits>.g<commit>` as `pkgver`; the bundle `package_version` is
  `0.9.0.r12.gabc1234-1`. `release-manifest.json` is not published if a
  release tag disagrees with `packaging/VERSION`.
- `vibranium-core` and the `vibranium` meta package always carry the current
  bundle version and are never reused from a previous manifest (core carries
  the rollback-trial build identity). The meta keeps exact dependencies on
  the complete tested package set; other packages have their own versions.
- Apps derive versions from their existing build fingerprint (`make
  fingerprint` / `_cmake_fingerprint` in the runner artifacts), including
  shared-source and toolchain inputs plus packaging inputs (`PKGBUILD`,
  `stage.py`, units and desktop files). Compare that fingerprint with the
  channel's previous manifest: an unchanged fingerprint copies the previous
  entry's version, filename, URL and hash and does not upload a new asset; a
  changed or unseen fingerprint gets the current bundle version. An app then
  reports the bundle version in which it last changed. Previous-manifest
  entries for packages that no longer exist are ignored, and expected
  packages absent from the previous manifest are treated as new. Local
  builds may keep one version for everything.
- `vibranium-themes` is versioned from the pinned theme commit and its commit
  date: `1.YYYYMMDD.g<short-sha>` so versions sort with time and work with the
  shallow pinned fetch. The pin is stored in `packaging/themes.commit`; the
  meta package depends on that exact themes version.
- When a non-bundle package's resolved version equals its previous manifest
  entry but its fingerprint changed (for example a themes package rebuilt
  after `stage.py`, `PKGBUILD` or notice changes without moving the theme
  pin), increment that package's `pkgrel` past the previous value so the
  rebuilt filename sorts above the old package. The meta package's exact
  dependency uses the bumped `version-pkgrel`; `release_manifest.py write`
  rejects a changed fingerprint that reuses the previous version and
  `pkgrel`.
- Update checks compare the installed meta/bundle package version with the
  manifest bundle `package_version` using `vercmp` within a channel. A plain
  difference is only used when switching channels, because
  `0.9.0.r12.gabc1234` sorts above `0.9.0`. `source_commit`,
  `themes_commit` and compatibility values remain provenance/metadata, not
  update-selection inputs.
- A manifest is still needed to learn the remote bundle version, package
  versions, filenames, URLs and SHA-256 hashes; it stays small enough for a
  bounded update check. Package URLs must be `https`.
- Manifest verification checks the hash of every entry whose file is
  present, including reused entries. Missing reused files are allowed only
  through an explicit CI-only option; normal client verification requires
  the complete package set.

Two existing implementation details changed for this model:

- `package_qml_cache_key` in `stage.py` no longer mixes in
  `packaging/VERSION`, so unchanged QML keeps its cache key across core
  releases. `stage.py` takes the bundle version via `VB_BUNDLE_VERSION` or
  `--bundle-version` for `/usr/share/vibranium/version` and `build-id`.
- `tools/package/fingerprints.py` derives each package's identity from the
  runner artifact identity plus packaging inputs; `build.py` resolves
  per-package versions and previous-manifest reuse, skips building reused
  packages, writes generated exact `DEPENDS` for the `vibranium` meta
  `PKGBUILD`, and can write `release-manifest.json` with `--release-manifest`.
  Local builds without a previous manifest keep one version for every package.

## GitHub Releases layout and storage bounds

Releases live in the same public repository as the source; this avoids a
second repository and cross-repository tokens. The empty GitHub organization
can own the source repository, but organization membership does not change
release limits.

Required GitHub limits are compatible with the package set: up to 1000
assets per release and under 2 GiB per asset (GitHub documents no total
release-size or bandwidth cap, subject to normal acceptable use). The theme
package is the largest asset and remains well below the per-file limit.

To avoid accumulating archives from every development commit:

- **Pull requests/feature branches:** Actions artifacts only; they expire
  after 7 days (the current `build-outputs` retention). They never appear in
  GitHub Releases.
- **`upstream`:** one rolling prerelease tagged `upstream`. Package filenames
  include the unique version/commit. Reuse previous entries whose
  fingerprint did not change; upload new packages first, replace
  `release-manifest.json` last. Keep the last three manifests and retain the
  union of filenames they reference; delete only package assets not
  referenced by any retained manifest (an old generation can still contain a
  reused app or themes asset).
- **`release`:** immutable tag release with one tested package set and
  manifest. Stable releases are published only for actual version tags, not
  for every commit. Unchanged app/theme entries reuse their existing asset
  URLs from earlier releases.
- `vibranium-themes` only gets a new asset when `packaging/themes.commit`
  changes, so the ~519 MB archive is not re-uploaded every upstream commit
  or release.
- Only eligible package scenarios may fail closed: publication requires
  actual `OK` results, not provider `BLOCK` gate debt.

Release URLs:

- Stable manifest:
  `https://github.com/shvedes/vibranium/releases/latest/download/release-manifest.json`
- Stable package URLs: tag-pinned URLs stored in the manifest, e.g.
  `https://github.com/shvedes/vibranium/releases/download/v0.9.0/<filename>`
- Upstream manifest:
  `https://github.com/shvedes/vibranium/releases/download/upstream/release-manifest.json`

Tag-pinned package URLs prevent a new release from invalidating an update
that already fetched the previous manifest. The rolling `upstream` release
keeps previous package generations until their manifests are safely stale.

There is no package or manifest signing in the initial channel (decision
0012 amendment). Integrity and trust come from HTTPS GitHub Releases, the
protected publish workflow and SHA-256 verification of the manifest's package
set. Revisit a signed manifest only if distribution expands to mirrors or
third-party redistribution.

## User installation and update path

`install.sh`:

1. Fetch the selected channel manifest (`release` by default, `upstream`
   optional).
2. Check compatibility and download the manifest's packages.
3. Verify every SHA-256 hash.
4. Run one `sudo pacman -U --noconfirm` over the Vibranium packages.
5. Run `/usr/bin/vb-setup install` and first-run setup.

`vb-update-fetch` (hourly via `vibranium-update.timer`):

1. Read the installed `vibranium-core` package version with `pacman -Q`
   (the bundle version; core always carries it even if the meta package or an
   app was removed, and `vb-version` uses the same source).
2. Fetch only the channel `release-manifest.json` with a bounded timeout.
3. Use `vercmp` within the channel (or explicit inequality when switching
   channels) to decide whether an update exists; write
   `$VIBRANIUM_STATE/update.available` or clear it. `vercmp` is required at
   runtime; the pure-Python comparison in the PoC is test-only.

No Git fetch or source cache is needed for normal package users. The shell's
`Update.qml` continues to watch `update.available`, publish the bar topic,
and show the update indicator.

`vb-update-packages`:

1. Fetch the selected channel manifest.
2. Run the compatibility check and reject a transaction touching non-
   Vibranium packages.
3. Download only packages whose installed version differs from the
   manifest, plus the meta package, and verify hashes for the packages in
   that transaction.
4. For every manifest package not being installed, verify that the installed
   package already has the manifest's exact version. Client verification is
   scoped to the transaction set; it must not use the CI-only
   `--allow-missing-reused` option.
5. Ask for sudo once, run one `pacman -U` transaction.
6. Run migrations, reload the user systemd manager/D-Bus, prune old QML
   caches, and clear the update marker.

Local `VB_PACKAGE_SOURCE` builds and `vb-dev install --checkout` remain the
developer path. A follow-up may add `vb-dev install --ci` to download the
current commit's PR artifact using `gh`, but it is not required for the first
publishing step.

## Draft proof-of-concept files

The draft implementation lives alongside this record for review:

- `tools/package/release_manifest.py`: derives release/upstream/themes
  versions, writes `release-manifest.json` with per-package versions,
  fingerprints, URLs and SHA-256 hashes, validates the complete
  `stage.PACKAGES` set, reuses fingerprint-matched entries from a previous
  manifest, verifies packages/tampering, verifies partial update
  transactions against exact installed versions, and performs `vercmp`-based
  bundle update checks.
- `tools/package/selftests/test_release_manifest.py`: covers tag/VERSION
  agreement, conventional/upstream/theme version ordering, complete-set
  validation, previous-manifest reuse, manifest URLs, tamper/missing
  detection and channel-aware `vercmp` updates.
- `.github/workflows/packages-poc.yml`: manual-only workflow that builds the
  pinned CI image, runs the selftests inside it, builds the package set,
  generates and verifies the manifest, uploads a 7-day artifact and can
  optionally create a draft Release. It passes `github.ref_name`, inputs and
  version through env, checks release tags against `packaging/VERSION`, and
  is intentionally not wired into the required Tests gate until reviewed.

Run the PoC tests with:

```sh
python3 -m unittest discover -s tools/package/selftests -v
```

The selftests are also part of the pinned-container policy-checks step in
`.github/workflows/test.yml`.

## Implementation sequence

1. Apply the reviewed version/manifest PoC: fingerprint-derived per-package
   versions and previous-manifest reuse, version propagation through
   `build.py`/`stage.py`, stable app QML cache keys, and generated meta
   package dependencies.
2. Keep package/manifest signing waived for the initial GitHub Releases
   channel (decision 0012 amendment) and leave theme licensing/provenance out
   of this plan (decision 0008 amendment). The trust boundary is GitHub's
   HTTPS release delivery, the protected publish workflow and SHA-256
   manifest verification. The manual PoC workflow remains artifact/draft-only
   until step 3 adds the gated publish job.
3. Add the tag trigger and gated `publish` job to the Tests workflow,
   requiring all package scenarios to report actual OK, a dedicated
   non-cancelling publish concurrency group, monotonic manifest replacement
   (never overwrite a newer manifest with an older run), and client retry on
   transient manifest 404 during asset replacement.
4. Switch `install.sh`, `vb-update-fetch`, and `vb-update-packages` to the
   manifest/asset flow, downloading only changed packages plus meta and
   verifying the transaction against the manifest plus the already installed
   versions of unchanged packages; retire the source cache from the normal
   user path.
5. Add upstream retention that keeps the union of assets referenced by the
   last three manifests, and verify unchanged app/theme asset reuse across
   releases.

## Open decisions

- Whether `upstream` keeps a fixed prerelease tag `upstream` or uses
  per-commit prerelease tags behind a small stable manifest pointer.
