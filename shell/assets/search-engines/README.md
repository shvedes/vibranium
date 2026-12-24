# Search engine logos

Colored logos shown in the App Launcher search field and web-search result rows
for the configured web search engine. They live outside `../icons/` because that
directory is the shell's monochrome themed icon set, which `Icons.qml` recolors
to the active palette.

Files were retrieved on 2026-12-24.

| File | Engine | Source | Author / origin | License |
| --- | --- | --- | --- | --- |
| `google.svg` | Google | [Wikimedia Commons: Google "G" logo.svg](https://commons.wikimedia.org/wiki/File:Google_%22G%22_logo.svg) | Google LLC | Public domain (PD-textlogo); trademarked |
| `duckduckgo.svg` | DuckDuckGo | [Dashboard Icons: duckduckgo](https://github.com/homarr-labs/dashboard-icons/blob/main/svg/duckduckgo.svg) | Dashboard Icons contributors (Homarr Labs) | Apache 2.0; trademarked; modified for Qt SVG |
| `bing.svg` | Bing | [Wikimedia Commons: Bing Fluent Logo.svg](https://commons.wikimedia.org/wiki/File:Bing_Fluent_Logo.svg) | Microsoft (credit: bing.com) | Public domain; trademarked |
| `brave.svg` | Brave | [Dashboard Icons: brave](https://github.com/homarr-labs/dashboard-icons/blob/main/svg/brave.svg) | Dashboard Icons contributors (Homarr Labs) | Apache 2.0; trademarked |

## Sources and licenses

### `google.svg`

- Source: <https://upload.wikimedia.org/wikipedia/commons/c/c1/Google_%22G%22_logo.svg>
- Wikimedia Commons page: <https://commons.wikimedia.org/wiki/File:Google_%22G%22_logo.svg>
- Author / origin: Google LLC
- License: Public domain (PD-textlogo), per Wikimedia Commons. The file page
  marks it as `Copyrighted: False`, `Restrictions: trademarked`.
- Trademark: Google and the Google "G" logo are trademarks of Google LLC.
  Public-domain copyright status does not grant trademark rights.

### `duckduckgo.svg`

- Source: <https://raw.githubusercontent.com/homarr-labs/dashboard-icons/main/svg/duckduckgo.svg>
- Upstream: <https://github.com/homarr-labs/dashboard-icons/blob/main/svg/duckduckgo.svg>
- Snapshot: Dashboard Icons `main` at commit
  `a3b1928ca23eb004d33577c7473474aeb0d58bef` (2026-12-02).
- Author / origin: Dashboard Icons contributors (Homarr Labs).
- License: Apache License 2.0, per the
  [Dashboard Icons license](https://github.com/homarr-labs/dashboard-icons/blob/main/LICENSE).
  A copy ships in `LICENSE-Apache-2.0.txt`.
- Modification: the SVG was adapted for Qt SVG rendering. The clip path now
  contains its path directly, and the gradients were moved into `<defs>`.
  Geometry and colors are unchanged.
- Trademark: DuckDuckGo is a trademark of DuckDuckGo, Inc. Apache 2.0 does not
  grant trademark rights.

### `bing.svg`

- Source: <https://upload.wikimedia.org/wikipedia/commons/9/9c/Bing_Fluent_Logo.svg>
- Wikimedia Commons page: <https://commons.wikimedia.org/wiki/File:Bing_Fluent_Logo.svg>
- Author / origin: Microsoft (credit: bing.com)
- License: Public domain, per Wikimedia Commons. The file page marks it as
  `Copyrighted: False`, `Restrictions: trademarked`.
- Trademark: Bing and the Bing logo are trademarks of Microsoft Corporation.
  Public-domain copyright status does not grant trademark rights.

### `brave.svg`

- Source: <https://raw.githubusercontent.com/homarr-labs/dashboard-icons/main/svg/brave.svg>
- Upstream: <https://github.com/homarr-labs/dashboard-icons/blob/main/svg/brave.svg>
- Snapshot: Dashboard Icons `main` at commit
  `a3b1928ca23eb004d33577c7473474aeb0d58bef` (2026-12-02).
- Author / origin: Dashboard Icons contributors (Homarr Labs).
- License: Apache License 2.0, per the
  [Dashboard Icons license](https://github.com/homarr-labs/dashboard-icons/blob/main/LICENSE).
  A copy ships in `LICENSE-Apache-2.0.txt`.
- Trademark: Brave and the Brave logo are trademarks of Brave Software, Inc.
  Apache 2.0 does not grant trademark rights.

These marks are used only to identify the search engine the user selected.
Their use does not imply affiliation with or endorsement by the trademark
owners.
