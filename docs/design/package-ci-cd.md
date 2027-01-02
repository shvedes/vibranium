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
- `vibranium`: exact-version meta package pulling the other 11 packages.

The package build script remains `tools/package/build.py`, using the runner
artifact cache. CI must pass a single version through both PKGBUILD metadata
and `stage.py` (`/usr/share/vibranium/version`, build identity, QML cache
keys); the current `packaging/VERSION` value is the fallback for local
builds.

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
- Keep every `pull_request` run artifact-only.

Changes to `.github/workflows/test.yml` remain inside the repository's CI
trust boundary and require the recorded workflow audit. The publish job must
not accept cross-run artifacts or run PR-controlled code with write
permissions.

## Version and manifest contract

Builds provide one `manifest.json` alongside the packages. The minimum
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
      "filename": "vibranium-core-0.9.0-1-x86_64.pkg.tar.zst",
      "sha256": "..."
    }
  ]
}
```

Version rules:

- A release tag is `vX.Y.Z` and must match `packaging/VERSION`; package
  `pkgrel` starts at 1. Published tags are immutable. `package_version` is
  `X.Y.Z-1`.
- `master`/upstream and checkout builds use
  `X.Y.Z.r<commits>.g<commit>` (for example `0.9.0.r12.gabc1234`) as `pkgver`;
  `package_version` is `0.9.0.r12.gabc1234-1`.
- Update checks compare the installed `vibranium-core` package version from
  `pacman -Q` with the manifest's `package_version`. No separate
  `source_commit` or `build_id` comparison is needed: the commit suffix is
  part of the package version, and the content build identity remains an
  internal rollback-trial detail. `source_commit`, `themes_commit` and
  compatibility values are provenance/metadata, not update-selection inputs.
- A manifest is still needed to learn the remote package version, package
  filenames and SHA-256 hashes; it stays small enough for a bounded update
  check.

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
  include the unique version/commit. Upload new packages first, replace
  `manifest.json` last, then prune old generations after retaining enough
  previous builds for clients that fetched an older manifest (start with
  three generations; about 36 package assets plus manifests).
- **`release`:** immutable tag release with one package set and manifest.
  Stable releases are published only for actual version tags, not for every
  commit.
- If the theme package is unchanged across releases, a later optimization
  can give it a content-derived version/URL shared by manifests instead of
  uploading the large archive again per release.

Release URLs:

- Stable manifest:
  `https://github.com/<org>/vibranium/releases/latest/download/manifest.json`
- Stable package URLs: tag-pinned URLs stored in the manifest, e.g.
  `https://github.com/<org>/vibranium/releases/download/v0.9.0/<filename>`
- Upstream manifest:
  `https://github.com/<org>/vibranium/releases/download/upstream/manifest.json`

Tag-pinned package URLs prevent a new release from invalidating an update
that already fetched the previous manifest. The rolling `upstream` release
keeps previous package generations until their manifests are safely stale.

## User installation and update path

`install.sh`:

1. Fetch the selected channel manifest (`release` by default, `upstream`
   optional).
2. Check compatibility and download the manifest's packages.
3. Verify every SHA-256 hash.
4. Run one `sudo pacman -U --noconfirm` over the Vibranium packages.
5. Run `/usr/bin/vb-setup install` and first-run setup.

`vb-update-fetch` (hourly via `vibranium-update.timer`):

1. Read the installed `vibranium-core` package version with
   `pacman -Q vibranium-core`.
2. Fetch only the channel `manifest.json` with a bounded timeout.
3. Compare `package_version` strings; write
   `$VIBRANIUM_STATE/update.available` when they differ and clear it when
   they match.

No Git fetch or source cache is needed for normal package users. The shell's
`Update.qml` continues to watch `update.available`, publish the bar topic,
and show the update indicator.

`vb-update-packages`:

1. Fetch the selected channel manifest.
2. Run the compatibility check and reject a transaction touching non-
   Vibranium packages.
3. Download packages to a temporary directory and verify hashes.
4. Ask for sudo once, run one `pacman -U` transaction.
5. Run migrations, reload the user systemd manager/D-Bus, prune old QML
   caches, and clear the update marker.

Local `VB_PACKAGE_SOURCE` builds and `vb-dev install --checkout` remain the
developer path. A follow-up may add `vb-dev install --ci` to download the
current commit's PR artifact using `gh`, but it is not required for the first
publishing step.

## Draft proof-of-concept files

The draft implementation lives alongside this record for review:

- `tools/package/release_manifest.py`: derives release/upstream package
  versions, writes a manifest with SHA-256 hashes, verifies a package
  directory and implements the package-version-only update check.
- `tools/package/selftests/test_release_manifest.py`: covers conventional
  release versions, commit-suffixed upstream versions, manifest hashing,
  tamper/missing detection and the update comparison.
- `.github/workflows/packages-poc.yml`: manual-only workflow that builds the
  package set in the pinned CI image, generates and verifies the manifest,
  uploads a package artifact and can optionally create a draft Release. It is
  intentionally not wired into the required Tests gate until reviewed.

Run the PoC tests with:

```sh
python3 -m unittest discover -s tools/package/selftests -v
```

## Implementation sequence

1. Apply the reviewed version/manifest PoC; fix version propagation
   through `build.py` and `stage.py` so `/usr/share/vibranium/version` and
   package metadata agree.
2. Add the tag trigger and gated `publish` job to the Tests workflow, first
   publishing to an `upstream` prerelease for verification.
3. Switch `install.sh`, `vb-update-fetch`, and `vb-update-packages` to the
   manifest/asset flow; retire the source cache from the normal user path.
4. Add release asset retention/pruning and, if needed, shared theme asset
   handling.
5. Resolve the public-release gates: package signing/keyring/`SigLevel`
   (decision 0012) and the complete 50-theme license/notice index
   (decision 0008).

## Open decisions

- Exact repository/org URL used in `install.sh` and installed update URLs.
- Package and manifest signing format and key distribution.
- Whether unchanged `vibranium-themes` assets should be shared across
  releases from the first implementation.
- Whether `upstream` keeps a fixed prerelease tag `upstream` or uses
  per-commit prerelease tags behind a small stable manifest pointer.
