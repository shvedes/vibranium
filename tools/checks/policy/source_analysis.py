"""Immutable source-analysis snapshot of the shell/ tree.

Built once per suite run: the sorted regular-file inventory, the texts of
every .qml/.js/qmldir file, the parsed qmldir module table, and the resolved
import graph. Suites read everything through the snapshot instead of
re-scanning the tree per assertion.

Edge semantics are unified across consumers. An alias use is a dependency
edge regardless of how the alias was declared: a ``.import "x.js" as Y``
alias records member reads through ``Y``, exactly like a versioned or
relative-QML alias. The pin table admits provider-private directories for
relative imports of either kind (reljs or relqml). On the tree as written
this changes no verdict: the extra JS-alias member edges are 588 resolved
relfile edges and nothing is removed, the five pinned directories are
imported only from their pinned .qml owners, and every pin source is a
.qml file, so the reljs admission never fires. The two architecture suites
state that they resolve the same four edge kinds so they cannot disagree
about what an edge is; one shared resolution makes that literally true.
"""
from __future__ import annotations

import hashlib
import os
import re
from dataclasses import dataclass, field

PIN = {
    ("shell/boot/Boot.qml", "generated/floor"): "FloorHandlers.qml",
    ("shell/boot/Boot.qml", "generated/bar"): "BarHandlers.qml",
    ("shell/boot/Boot.qml", "generated/demand"): "DemandHandlers.qml",
    ("shell/boot/BootServices.qml", "generated/services"): "ServicesHandlers.qml",
    ("shell/boot/BootLate.qml", "generated/features"): "FeaturesHandlers.qml",
}

EXT_RE = re.compile(r"^(Qt[.A-Z]|Quickshell([.]|$)|Vibranium\.Common([.]|$)|Vibranium\.Host([.]|$))")
RELJS_RE = re.compile(r'^[ \t]*\.import[ \t]+"([^"]*)"')
RELQML_RE = re.compile(r'^[ \t]*import[ \t]+"([^"]*)"')
MOD_RE = re.compile(r"^[ \t]*import[ \t]+([A-Za-z_][A-Za-z0-9_.]*)")
MOD_AS_RE = re.compile(r"[ \t]+as[ \t]+([A-Za-z_][A-Za-z0-9_]*)$")
REL_AS_RE = re.compile(r'^[^"]*"[ \t]+as[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]*$')
IMPORT_LINE_RE = re.compile(r"^[ \t]*(import|\.import)")
BOOT_LAYER_RE = re.compile(r"^shell/boot(/|$)")
COMMON_LAYER_RE = re.compile(r"^shell/common(/|$)")
SERVICES_LAYER_RE = re.compile(r"^shell/services(/|$)")
FEATURES_LAYER_RE = re.compile(r"^shell/features(/|$)")
COMPOSITION_RE = re.compile(r"^shell/[^/]+$")
BAR_SUB_RE = re.compile(r"^shell/features/bar(/|$)")
WALLPAPER_SUB_RE = re.compile(r"^shell/features/wallpaper(/|$)")
GENERATED_RE = re.compile(r"^shell/boot/generated/(floor|services|features|bar|demand)/")


def norm(path):
    """Resolve ``.``/``..`` segments textually, clamping at the root."""
    stack = []
    for part in path.split("/"):
        if part in ("", "."):
            continue
        if part == "..":
            if stack:
                stack.pop()
            continue
        stack.append(part)
    return "/".join(stack)


def layer_of(path):
    if BOOT_LAYER_RE.match(path):
        return "boot"
    if COMMON_LAYER_RE.match(path):
        return "common"
    if SERVICES_LAYER_RE.match(path):
        return "services"
    if FEATURES_LAYER_RE.match(path):
        return "features"
    if COMPOSITION_RE.match(path):
        return "composition"
    return "stray"


def sublayer_of(path):
    if BAR_SUB_RE.match(path):
        return "bar"
    if WALLPAPER_SUB_RE.match(path):
        return "wallpaper"
    return "-"


@dataclass(frozen=True)
class Edge:
    src: str
    line: int
    kind: str
    detail: str
    target: str
    how: str
    tlayer: str = "-"
    tsub: str = "-"
    slayer: str = "-"
    ssub: str = "-"

    def tsv(self):
        return (f"{self.src}\t{self.line}\t{self.kind}\t{self.detail}"
                f"\t{self.target}\t{self.how}\t{self.tlayer}\t{self.tsub}"
                f"\t{self.slayer}\t{self.ssub}")


@dataclass
class Snapshot:
    shell_dir: str
    files: list = field(default_factory=list)
    qml_files: list = field(default_factory=list)
    js_files: list = field(default_factory=list)
    qmldir_files: list = field(default_factory=list)
    texts: dict = field(default_factory=dict)
    fingerprint: str = ""
    qmldir_mods: list = field(default_factory=list)
    qmldir_entries: list = field(default_factory=list)
    module_first: dict = field(default_factory=dict)
    exists: set = field(default_factory=set)

    @classmethod
    def build(cls, shell_dir):
        snap = cls(shell_dir=os.path.abspath(shell_dir))
        found = []
        for root, dirs, names in os.walk(snap.shell_dir):
            dirs.sort()
            for name in sorted(names):
                full = os.path.join(root, name)
                if os.path.islink(full) or not os.path.isfile(full):
                    continue
                found.append((f"shell/{snap._rel(full)}", full))
        found.sort(key=lambda item: item[0])
        snap.files = [rel for rel, _full in found]
        snap.exists = set(snap.files)
        for _rel, full in found:
            if full.endswith(".qml"):
                snap.qml_files.append(full)
            elif full.endswith(".js"):
                snap.js_files.append(full)
            if full.endswith("qmldir"):
                snap.qmldir_files.append(full)
        snap.qml_files.sort()
        snap.js_files.sort()
        snap.qmldir_files.sort()
        digest = hashlib.sha256()
        for full in sorted(snap.qml_files + snap.js_files + snap.qmldir_files):
            text = snap.read_text(full)
            digest.update(snap.rel(full).encode())
            digest.update(b"\0")
            digest.update(text.encode("utf-8", "replace"))
            digest.update(b"\0")
        snap.fingerprint = digest.hexdigest()
        snap._parse_qmldirs()
        return snap

    def _rel(self, full):
        return os.path.relpath(full, self.shell_dir).replace(os.sep, "/")

    def rel(self, full):
        return "shell/" + self._rel(full)

    def read_text(self, full):
        if full in self.texts:
            return self.texts[full]
        try:
            with open(full, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError:
            return ""
        if full.endswith((".qml", ".js", "qmldir")):
            self.texts[full] = text
        return text

    def texts_for_suffixes(self, suffixes):
        """(abs path, text) for every file under shell/ with a given suffix."""
        out = []
        for root, dirs, names in os.walk(self.shell_dir):
            dirs.sort()
            for name in sorted(names):
                if any(name.endswith(suffix) for suffix in suffixes):
                    full = os.path.join(root, name)
                    out.append((full, self.read_text(full)))
        out.sort(key=lambda item: item[0])
        return out

    def _parse_qmldirs(self):
        for full in self.qmldir_files:
            directory = os.path.dirname(self._rel(full))
            d = "shell/" + directory if directory != "." else "shell"
            mod = ""
            seen = 0
            first_mod = None
            for ln, raw in enumerate(self.texts[full].splitlines(), 1):
                line = raw.strip(" \t")
                if not line or line.startswith("#"):
                    continue
                fields = re.split(r"[ \t]+", line)
                if fields[0] == "module":
                    mod = fields[1] if len(fields) > 1 else ""
                    seen = 1
                    self.qmldir_mods.append((d, mod, ln))
                    if first_mod is None:
                        first_mod = mod
                    continue
                if seen != 1:
                    continue
                if len(fields) == 4 and fields[0] in ("singleton", "internal", "optional"):
                    self.qmldir_entries.append((d, fields[1], fields[2], fields[3], ln, mod))
                elif len(fields) == 3:
                    self.qmldir_entries.append((d, fields[0], fields[1], fields[2], ln, mod))
            self.module_first[full] = (d, first_mod)

    def modules_table(self):
        """Module name -> shell/<dir>, from each qmldir's first module line."""
        pairs = sorted({(mod, d) for d, mod in self.module_first.values()
                        if mod is not None})
        table = {}
        for mod, d in pairs:
            table[mod] = d
        return table

    def scan_edges(self):
        """Raw edges plus the alias table, before resolution.

        Raw rows are (src, line, kind, detail, member-or-None). Member reads
        are gathered after the whole file is scanned, because an alias may
        be declared above its uses.
        """
        raw = []
        aliasmod = {}
        for full in sorted(self.qml_files + self.js_files):
            src = self.rel(full)
            body = self.texts[full].splitlines()
            alias = {}
            for i, line in enumerate(body, 1):
                match = RELJS_RE.match(line)
                if match:
                    raw.append((src, i, "reljs", match.group(1), None))
                    member = REL_AS_RE.match(line[line.index('"') + 1:])
                    if member and member.group(1) not in alias:
                        alias[member.group(1)] = "@rel:" + match.group(1)
                match = RELQML_RE.match(line)
                if match:
                    raw.append((src, i, "relqml", match.group(1), None))
                    member = REL_AS_RE.match(line[line.index('"') + 1:])
                    if member and member.group(1) not in alias:
                        alias[member.group(1)] = "@rel:" + match.group(1)
                match = MOD_RE.match(line)
                if match:
                    al_match = MOD_AS_RE.search(line)
                    al = al_match.group(1) if al_match else ""
                    raw.append((src, i, "module", match.group(1), None))
                    if al and al not in alias:
                        alias[al] = match.group(1)
            for name, target in alias.items():
                aliasmod[(src, name)] = target
                pattern = re.compile(
                    r'(^|[^A-Za-z0-9_."])' + re.escape(name)
                    + r"\.([A-Za-z_][A-Za-z0-9_]*)")
                for i, ln in enumerate(body, 1):
                    if name not in ln or IMPORT_LINE_RE.match(ln):
                        continue
                    for found in pattern.finditer(ln):
                        raw.append((src, i, "member", name, found.group(2)))
        return raw, aliasmod

    def resolve(self):
        """Every edge with its target, resolution kind and both layers."""
        moddir = self.modules_table()
        raw, aliasmod = self.scan_edges()
        exists = self.exists
        edges = []
        for src, ln, kind, d4, d5 in raw:
            target, how = "-", "?"
            if kind == "module":
                if d4 in moddir:
                    target, how = moddir[d4], "module"
                elif EXT_RE.match(d4):
                    how = "external"
                else:
                    how = "unknown-module"
            elif kind in ("reljs", "relqml"):
                base = src.rsplit("/", 1)[0]
                target = norm(base + "/" + d4)
                if target in exists:
                    how = "file"
                elif target + "/qmldir" in exists:
                    how = "dir"
                elif (src, d4) in PIN and (target + "/" + PIN[(src, d4)]) in exists:
                    how = "dir"
                else:
                    how = "missing"
            elif kind == "member":
                am = aliasmod.get((src, d4))
                if am is None:
                    how = "noalias"
                elif am.startswith("@rel:"):
                    relpath = am[5:]
                    base = src.rsplit("/", 1)[0]
                    reldir = norm(base + "/" + relpath)
                    if reldir in exists:
                        target, how = reldir, "relfile"
                    elif (src, relpath) in PIN and (d5 + ".qml") == PIN[(src, relpath)] \
                            and (reldir + "/" + d5 + ".qml") in exists:
                        target, how = reldir + "/" + d5 + ".qml", "reldir"
                    else:
                        how = "missing"
                elif am in moddir:
                    target, how = moddir[am], "module"
                elif EXT_RE.match(am):
                    how = "external"
                else:
                    how = "unknown-module"
            detail = f"{d4}.{d5}" if kind == "member" else d4
            edges.append(Edge(src, ln, kind, detail, target, how,
                              layer_of(target), sublayer_of(target),
                              layer_of(src), sublayer_of(src)))
        return edges

    def closure(self, edges, sources):
        """Relative reach from each source: sorted (start, reached) pairs.

        Only reljs/relqml edges and member edges resolved to a relative
        file or pinned directory contribute. A directory edge expands to
        every file under it. Walks report only generated handler files,
        matching the privacy check the layer rules perform.
        """
        children = {}
        for path in self.files:
            parts = path.split("/")
            directory = ""
            for i in range(len(parts) - 1):
                directory = parts[i] if i == 0 else directory + "/" + parts[i]
                children.setdefault(directory, []).append(path)
        adjacency = {}
        for edge in edges:
            reached = []
            if edge.kind in ("relqml", "reljs"):
                reached = children.get(edge.target, []) if edge.how == "dir" else [edge.target]
            elif edge.kind == "member" and edge.how in ("relfile", "reldir"):
                reached = children.get(edge.target, []) if edge.how == "reldir" else [edge.target]
            if reached:
                adjacency.setdefault(edge.src, []).extend(reached)
        out = []
        for start in sources:
            seen = {start}
            queue = [start]
            head = 0
            while head < len(queue):
                cur = queue[head]
                head += 1
                if cur != start and GENERATED_RE.match(cur):
                    out.append((start, cur))
                for nxt in adjacency.get(cur, []):
                    if nxt not in seen:
                        seen.add(nxt)
                        queue.append(nxt)
        return sorted(set(out))
