"""Declarative test catalog: loading and validation.

The catalog (tests/shell/catalog.toml) is the single authoritative
registry of executable test targets. Discovery of files under suites/
is used only to *validate* that every executable regression test is
registered; it never selects targets by itself. Discovered suite
spellings are ``*-test.sh``, ``*.test.mjs`` and ``*-test.py``.

Execution-policy fields bind only where the runner consumes them:
``needs`` creates scheduler plan dependencies, ``exclusive`` makes the
scheduler run a target alone, and ``env`` is applied (``{REPO}``
substituted) to the target's private environment subject to the
forbidden-key rules in ``load_catalog``. By contrast ``mechanisms``,
``capabilities`` and ``isolation`` are descriptive metadata only: they
are validated against fixed vocabularies, but selection, scheduling
and environment isolation do not consume them (every target receives a
private environment built by ``runner/isolation.py`` regardless of its
declared ``isolation`` value). Declaring a value for those fields
grants no protection and gates nothing.
"""
from __future__ import annotations

import os
import re
import tomllib
from dataclasses import dataclass, field

# isolation.py imports only the standard library (no catalog import),
# so importing its DROP set here is acyclic.
from .isolation import DROP as _ISOLATION_DROP

CATEGORIES = {
    "static-architecture", "static-data", "js-unit", "qml-headless",
    "native-unit", "native-integration", "cli", "compositor",
    "benchmark", "demo", "runner", "migration",
}
MECHANISMS = {
    "bash", "node", "qml-probe", "native-proc", "native-unit",
    "python", "python-fixture", "node-cli", "shell-ipc",
}
CAPABILITIES = {
    "filesystem", "quickshell", "offscreen", "cpp-toolchain", "node",
    "python3", "jq", "qmllint", "ffmpeg", "private-dbus", "compositor",
    "systemd-user", "network", "gpu",
}
SERVICES = {
    "private-home", "private-dbus", "vibranium-shell", "wayland",
    "pipewire", "cups", "portal", "gvfs",
}
ISOLATION = {"target", "probe", "run", "live"}
ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*(?:/[a-z0-9][a-z0-9._-]*)+$")

META_FIELDS = {"description"}

TARGET_FIELDS = {
    "id", "file", "description", "category", "mechanisms", "capabilities",
    "services", "artifacts", "needs", "isolation", "deadline_s",
    "estimate_s", "profiles", "manual", "weight", "exclusive",
    "args", "env",
    # Optional provenance fields for generated/extended catalogs. Legacy
    # catalog.toml omits them; the frozen plan supplies them in CI.
    "module", "level", "plane", "adapter", "owner",
}

# Target ``env`` is applied by the scheduler as extra environment on
# top of isolation.build_env's result, so a catalog key must never
# override what isolation scrubbed (DROP) or pinned afterwards, the
# loader/session variables named below, runner-owned scheduler keys,
# or an artifact's published env vars (checked in load_catalog).
ENV_FORBIDDEN_PREFIXES = ("LD_", "DBUS_", "VB_TEST_ARTIFACT_")
ENV_FORBIDDEN_KEYS = frozenset(_ISOLATION_DROP) | {
    "PATH", "QT_QPA_PLATFORM", "LANG", "LC_ALL", "TZ", "TERM", "NO_COLOR",
    "VIBRANIUM", "VIBRANIUM_STATE", "VIBRANIUM_CACHE", "VIBRANIUM_RUNTIME",
    "SHELL_TEST_RESULTS", "SHELL_TEST_CACHE_DIR", "PYTHONPATH",
    "VB_TEST_RUN_ID", "VB_TARGET_ID", "VB_TEST_TOKEN", "VB_TEST_ROOT",
}
ARTIFACT_FIELDS = {
    "component", "builder", "env_var", "entry_env_var", "produces",
    "make_targets", "make_vars", "cmake_targets", "description", "output_env",
}
PROFILE_FIELDS = {"description"}


# mechanisms/capabilities/isolation below are descriptive metadata
# only (validated vocabulary, never consumed by the runner); see the
# module docstring. There is deliberately no ``self_build`` field: it
# was parsed but never read, so it has been removed rather than kept
# as a dead execution-policy knob.
@dataclass
class Target:
    id: str
    file: str
    description: str = ""
    category: str = ""
    mechanisms: list = field(default_factory=list)
    capabilities: list = field(default_factory=list)
    services: list = field(default_factory=list)
    artifacts: list = field(default_factory=list)
    needs: list = field(default_factory=list)
    isolation: str = "target"
    deadline_s: float = 120
    estimate_s: float = 5
    profiles: list = field(default_factory=list)
    manual: bool = False
    weight: int = 1
    exclusive: bool = False
    args: list = field(default_factory=list)
    env: dict = field(default_factory=dict)
    module: str = ""
    level: str = ""
    plane: str = ""
    adapter: str = ""
    owner: str = ""

    @property
    def short_name(self):
        return self.id.split("/", 1)[1] if "/" in self.id else self.id

    def provenance(self):
        """Structured identity fields available without the frozen plan.

        Structured ids of the form ``module/level/name`` carry module/level
        implicitly; explicit catalog fields take precedence.
        """
        parts = self.id.split("/")
        mod = self.module or (parts[0] if len(parts) >= 3 else "")
        level = self.level or (parts[1] if len(parts) >= 3 else "")
        return {
            "module": mod,
            "level": level,
            "plane": self.plane,
            "adapter": self.adapter,
            "owner": self.owner,
        }


@dataclass
class Artifact:
    name: str
    component: str
    builder: str = "make"
    env_var: str = ""
    entry_env_var: str = ""
    produces: list = field(default_factory=list)
    make_targets: list = field(default_factory=list)
    make_vars: dict = field(default_factory=dict)
    cmake_targets: list = field(default_factory=list)
    description: str = ""
    # output_env: {ENV_VAR: "relative/path/under/entry"} for additional
    # declared outputs of the same build (e.g. a unit-test binary built
    # by the same make invocation as the production executable, sharing
    # its translation-unit objects). Each value must name a declared
    # `produces` output, so one build tree serves both consumers.
    output_env: dict = field(default_factory=dict)


@dataclass
class Catalog:
    path: str
    repo_root: str
    targets: dict = field(default_factory=dict)      # id -> Target
    artifacts: dict = field(default_factory=dict)    # name -> Artifact
    profiles: dict = field(default_factory=dict)     # name -> {description}

    def profile_targets(self, name):
        return [t for t in self.targets.values() if name in t.profiles]


def load_catalog(path, repo_root):
    """Load and validate. Returns (catalog, errors list)."""
    errors = []
    try:
        with open(path, "rb") as fh:
            data = tomllib.load(fh)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return None, [f"catalog cannot be loaded: {exc}"]

    for key in data:
        if key not in ("meta", "profiles", "artifacts", "target"):
            errors.append(f"unknown top-level catalog key: {key!r}")

    cat = Catalog(path=path, repo_root=repo_root)

    meta = data.get("meta", {})
    if not isinstance(meta, dict):
        errors.append("meta is not a table")
    else:
        for key in meta:
            if key not in META_FIELDS:
                errors.append(f"meta: unknown field {key!r}")

    for pname, pdef in (data.get("profiles") or {}).items():
        if not isinstance(pdef, dict):
            errors.append(f"profile {pname!r} is not a table")
            continue
        for key in pdef:
            if key not in PROFILE_FIELDS:
                errors.append(f"profile {pname!r}: unknown field {key!r}")
        cat.profiles[pname] = {"description": pdef.get("description", "")}

    artifact_env_vars = {}
    for aname, adef in (data.get("artifacts") or {}).items():
        if not isinstance(adef, dict):
            errors.append(f"artifact {aname!r} is not a table")
            continue
        for key in adef:
            if key not in ARTIFACT_FIELDS:
                errors.append(f"artifact {aname!r}: unknown field {key!r}")
        art = Artifact(
            name=aname,
            component=adef.get("component", ""),
            builder=adef.get("builder") or "make",
            env_var=adef.get("env_var", ""),
            entry_env_var=adef.get("entry_env_var", ""),
            produces=list(adef.get("produces") or []),
            make_targets=list(adef.get("make_targets") or []),
            make_vars={str(k): str(v) for k, v in (adef.get("make_vars") or {}).items()},
            cmake_targets=list(adef.get("cmake_targets") or []),
            description=adef.get("description", ""),
            output_env={str(k): str(v) for k, v in (adef.get("output_env") or {}).items()},
        )
        cat.artifacts[aname] = art
        for var in [art.env_var, art.entry_env_var, *art.output_env]:
            if not var:
                continue
            # Only output_env vars are catalogue-new names; env_var names
            # are the long-standing published overrides the isolation
            # layer drops from the host environment.
            if var in art.output_env and (
                    var in ENV_FORBIDDEN_KEYS or var.startswith(ENV_FORBIDDEN_PREFIXES)):
                errors.append(f"artifact {aname!r}: env var {var!r} is runner-owned")
            if var in artifact_env_vars:
                errors.append(
                    f"duplicate artifact env_var {var!r}: "
                    f"artifacts {artifact_env_vars[var]!r} and {aname!r}")
            else:
                artifact_env_vars[var] = aname
        for var, rel in art.output_env.items():
            if rel not in art.produces:
                errors.append(
                    f"artifact {aname!r}: output_env {var!r} names {rel!r}, "
                    "which is not a declared produces output")
        if art.builder not in ("make", "cmake"):
            errors.append(f"artifact {aname!r}: unsupported builder {art.builder!r}")
        elif art.builder == "cmake" and (art.make_targets or art.make_vars):
            errors.append(f"artifact {aname!r}: make fields are invalid with builder cmake")
        elif art.builder == "make" and art.cmake_targets:
            errors.append(f"artifact {aname!r}: cmake_targets is invalid with builder make")
        if not art.component:
            errors.append(f"artifact {aname!r}: missing component")
        elif art.builder == "cmake":
            if not os.path.isfile(os.path.join(repo_root, art.component, "CMakeLists.txt")):
                errors.append(f"artifact {aname!r}: no CMakeLists.txt under {art.component!r}")
        elif not os.path.isfile(os.path.join(repo_root, art.component, "Makefile")):
            errors.append(f"artifact {aname!r}: no Makefile under {art.component!r}")

    for raw in data.get("target") or []:
        if not isinstance(raw, dict):
            errors.append(f"target entry is not a table: {raw!r}")
            continue
        tid = raw.get("id", "")
        for key in raw:
            if key not in TARGET_FIELDS:
                errors.append(f"target {tid!r}: unknown field {key!r}")
        if not ID_RE.match(tid or ""):
            errors.append(f"invalid target id: {tid!r}")
            continue
        if tid in cat.targets:
            errors.append(f"duplicate target id: {tid}")
            continue
        try:
            weight = int(raw.get("weight", 1))
        except (TypeError, ValueError):
            errors.append(f"target {tid!r}: invalid weight {raw.get('weight')!r}")
            weight = 1
        t = Target(
            id=tid,
            file=raw.get("file", ""),
            description=raw.get("description", ""),
            category=raw.get("category", ""),
            mechanisms=list(raw.get("mechanisms") or []),
            capabilities=list(raw.get("capabilities") or []),
            services=list(raw.get("services") or []),
            artifacts=list(raw.get("artifacts") or []),
            needs=list(raw.get("needs") or []),
            isolation=raw.get("isolation", "target"),
            deadline_s=raw.get("deadline_s", 120),
            estimate_s=raw.get("estimate_s", 5),
            profiles=list(raw.get("profiles") or []),
            manual=bool(raw.get("manual", False)),
            weight=weight,
            exclusive=bool(raw.get("exclusive", False)),
            args=[str(a) for a in (raw.get("args") or [])],
            env={str(k): str(v) for k, v in (raw.get("env") or {}).items()},
            module=str(raw.get("module") or ""),
            level=str(raw.get("level") or ""),
            plane=str(raw.get("plane") or ""),
            adapter=str(raw.get("adapter") or ""),
            owner=str(raw.get("owner") or ""),
        )
        cat.targets[tid] = t

    # Per-target validation.
    published_env_vars = {
        var for art in cat.artifacts.values()
        for var in (art.env_var, art.entry_env_var, *art.output_env) if var
    }
    for t in cat.targets.values():
        if not t.file:
            errors.append(f"{t.id}: missing entry point")
        elif not os.path.isfile(os.path.join(repo_root, t.file)):
            errors.append(f"{t.id}: entry point does not exist: {t.file}")
        if t.category not in CATEGORIES:
            errors.append(f"{t.id}: invalid category {t.category!r}")
        for m in t.mechanisms:
            if m not in MECHANISMS:
                errors.append(f"{t.id}: invalid mechanism {m!r}")
        for c in t.capabilities:
            if c not in CAPABILITIES:
                errors.append(f"{t.id}: invalid capability {c!r}")
        for s in t.services:
            if s not in SERVICES:
                errors.append(f"{t.id}: invalid service {s!r}")
        if t.isolation not in ISOLATION:
            errors.append(f"{t.id}: invalid isolation {t.isolation!r}")
        if not (isinstance(t.deadline_s, (int, float)) and t.deadline_s > 0):
            errors.append(f"{t.id}: invalid deadline_s {t.deadline_s!r}")
        if not (isinstance(t.estimate_s, (int, float)) and t.estimate_s >= 0):
            errors.append(f"{t.id}: invalid estimate_s {t.estimate_s!r}")
        if t.weight < 1:
            errors.append(f"{t.id}: weight must be >= 1")
        for p in t.profiles:
            if p not in cat.profiles:
                errors.append(f"{t.id}: unknown profile {p!r}")
        for a in t.artifacts:
            if a not in cat.artifacts:
                errors.append(f"{t.id}: unknown artifact {a!r}")
        for key in t.env:
            if (key in ENV_FORBIDDEN_KEYS
                    or key.startswith(ENV_FORBIDDEN_PREFIXES)
                    or key in published_env_vars):
                errors.append(
                    f"{t.id}: env key {key!r} is forbidden "
                    "(it would override isolation, a runner-pinned "
                    "variable, or an artifact env var)")
        for dep in t.needs:
            if dep not in cat.targets:
                errors.append(f"{t.id}: unknown dependency {dep!r}")
            elif "headless" in t.profiles:
                needed = cat.targets[dep]
                if (needed.manual or "compositor" in needed.profiles
                        or "headless" not in needed.profiles):
                    errors.append(
                        f"{t.id}: impossible profile dependency: needs "
                        f"{dep!r}, which cannot run in the headless profile")
        if t.manual and "headless" in t.profiles:
            errors.append(f"{t.id}: manual target must not be in the headless profile")
        if "compositor" in t.profiles and "headless" in t.profiles:
            errors.append(f"{t.id}: compositor target must not be in the headless profile")

    # Dependency cycles.
    state = {}

    def visit(nid, trail):
        if state.get(nid) == 2:
            return
        if state.get(nid) == 1:
            errors.append("dependency cycle: " + " -> ".join(trail + [nid]))
            return
        state[nid] = 1
        for dep in cat.targets[nid].needs:
            if dep in cat.targets:
                visit(dep, trail + [nid])
        state[nid] = 2

    for tid in cat.targets:
        visit(tid, [])

    # Every discovered executable suite must be registered. Helpers,
    # fixtures, probes and benches do not match the suite spellings
    # (*-test.sh, *.test.mjs, *-test.py).
    suites_root = os.path.join(repo_root, "tests/shell/fixtures")
    discovered = set()
    for root, _dirs, files in os.walk(suites_root):
        for name in files:
            if (name.endswith(".test.mjs") or name.endswith("-test.sh")
                    or name.endswith("-test.py")):
                discovered.add(os.path.normpath(
                    os.path.relpath(os.path.join(root, name), repo_root)))
    registered = {os.path.normpath(t.file) for t in cat.targets.values()
                  if t.file.startswith("tests/shell/fixtures/")}
    for missing in sorted(discovered - registered):
        errors.append(f"unregistered executable test: {missing} "
                      "(add it to catalog.toml or remove it)")
    for extra in sorted(registered - discovered):
        errors.append(f"catalog target file is not a discovered suite: {extra}")

    return cat, errors


def platform_key():
    """Exact environment platform token used by quarantine matching."""
    import platform
    import sys
    return f"{sys.platform}-{platform.machine() or 'unknown'}"


def load_quarantine(path, catalog, today=None):
    """Validate the quarantine registry (proposal-v5 §6).

    Quarantine entries are environment-scoped: target + exact platform +
    adapter + image digest. They are deliberately separate from precise
    expected failures and expire (default <=14 days; up to 30 days with a
    recorded approval/self-review). Expired entries fail closed before any
    target runs.
    """
    import datetime
    entries = []
    errors = []
    allowed = {
        "target", "owner", "issue", "evidence", "created", "expires",
        "platform", "adapter", "image", "approved_by",
    }
    if not os.path.isfile(path):
        return entries, [f"quarantine file missing: {path}"]
    try:
        with open(path, "rb") as fh:
            data = tomllib.load(fh)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return entries, [f"quarantine cannot be loaded: {exc}"]
    unknown_top = set(data) - {"schema", "quarantine"}
    if unknown_top:
        errors.append(f"quarantine: unknown top-level fields {sorted(unknown_top)}")
    if data.get("schema") != 1:
        errors.append("quarantine: schema must be 1")
    raw_entries = data.get("quarantine") or []
    if not isinstance(raw_entries, list):
        return entries, errors + ["quarantine: entries must be an array of tables"]
    today = today or datetime.date.today()
    if isinstance(today, str):
        today = datetime.date.fromisoformat(today)
    seen = set()
    required = ("target", "owner", "issue", "evidence", "platform",
                "adapter", "image")
    for idx, raw in enumerate(raw_entries):
        if not isinstance(raw, dict):
            errors.append(f"quarantine #{idx}: not a table")
            continue
        where = raw.get("target", f"#{idx}")
        for key in sorted(set(raw) - allowed):
            errors.append(f"quarantine {where!r}: unknown field {key!r}")
        for key in required:
            val = raw.get(key)
            if not isinstance(val, str) or not val.strip():
                errors.append(f"quarantine {where!r}: missing {key!r}")
        target = raw.get("target")
        if isinstance(target, str) and target:
            if target not in catalog.targets:
                errors.append(f"quarantine {where!r}: unknown target")
            env_key = (target, raw.get("platform"), raw.get("adapter"), raw.get("image"))
            if env_key in seen:
                errors.append(
                    f"quarantine {where!r}: duplicate entry for target/environment")
            seen.add(env_key)
            cat_target = catalog.targets.get(target)
            adapter = raw.get("adapter")
            if cat_target is not None and cat_target.adapter and adapter and adapter != cat_target.adapter:
                errors.append(
                    f"quarantine {where!r}: adapter {adapter!r} does not match "
                    f"target adapter {cat_target.adapter!r}")
            image = raw.get("image")
            if (isinstance(image, str) and image
                    and image != "local"
                    and not re.match(r"^sha256:[0-9a-f]{64}$", image)):
                errors.append(
                    f"quarantine {where!r}: image must be 'local' or a sha256 digest")
        issue = raw.get("issue", "")
        if isinstance(issue, str) and issue and not re.match(r"^https?://\S+$", issue):
            errors.append(f"quarantine {where!r}: issue must be an http(s) URL")
        approved = raw.get("approved_by")
        if approved is not None and (not isinstance(approved, str) or not approved.strip()):
            errors.append(f"quarantine {where!r}: approved_by must be a non-empty string")
        created = raw.get("created")
        if isinstance(created, str):
            try:
                created_date = datetime.date.fromisoformat(created)
            except ValueError:
                errors.append(f"quarantine {where!r}: invalid created {created!r}")
                created_date = None
        elif isinstance(created, datetime.datetime):
            errors.append(f"quarantine {where!r}: created must be a date, not a timestamp")
            created_date = None
        elif isinstance(created, datetime.date):
            created_date = created
        else:
            errors.append(f"quarantine {where!r}: missing/invalid created")
            created_date = None
        expires_raw = raw.get("expires")
        if isinstance(expires_raw, str):
            try:
                exp = datetime.date.fromisoformat(expires_raw)
            except ValueError:
                errors.append(f"quarantine {where!r}: invalid expires {expires_raw!r}")
                exp = None
        elif isinstance(expires_raw, datetime.datetime):
            errors.append(f"quarantine {where!r}: expires must be a date, not a timestamp")
            exp = None
        elif isinstance(expires_raw, datetime.date):
            exp = expires_raw
        else:
            errors.append(f"quarantine {where!r}: missing/invalid expires")
            exp = None
        if isinstance(created_date, datetime.date) and created_date > today:
            errors.append(f"quarantine {where!r}: created is in the future")
        if isinstance(exp, datetime.date) and exp < today:
            errors.append(f"quarantine {where!r}: expired {exp} — remove it or fix the target")
        if created_date is not None and exp is not None:
            days = (exp - created_date).days
            if days < 0:
                errors.append(f"quarantine {where!r}: expires before created")
            elif days > 30:
                errors.append(f"quarantine {where!r}: expiry exceeds 30-day maximum from created")
            elif days > 14 and not (isinstance(approved, str) and approved.strip()):
                errors.append(
                    f"quarantine {where!r}: expiry exceeds 14 days without approved_by")
        entry = dict(raw)
        if created_date is not None:
            entry["created"] = created_date.isoformat()
        if exp is not None:
            entry["expires"] = exp.isoformat()
        entries.append(entry)
    return entries, errors


def find_quarantine(entries, target_id, adapter, image, platform):
    """Return the exact environment-scoped quarantine entry for a target."""
    for entry in entries:
        if (entry.get("target") == target_id
                and entry.get("adapter") == adapter
                and entry.get("image") == image
                and entry.get("platform") == platform):
            return entry
    return None


def load_expected_failures(path, catalog):
    """Validate the precise expected-failure registry.

    Hardened contract: each entry waives exactly one assertion of one target
    and must carry a target, assertion/case id, failure-signature regex,
    reason, owner, issue URL, created date, expiry date and environment
    scope. Unknown fields, duplicates, expired entries and expiries beyond
    the 90-day maximum (from created) are rejected.
    """
    import datetime
    entries = []
    errors = []
    allowed = {
        "target", "assertion", "signature", "reason", "owner",
        "issue", "created", "expires", "environment",
    }
    if not os.path.isfile(path):
        return entries, [f"expected-failures file missing: {path}"]
    try:
        with open(path, "rb") as fh:
            data = tomllib.load(fh)
    except tomllib.TOMLDecodeError as exc:
        return entries, [f"expected-failures cannot be loaded: {exc}"]
    unknown_top = set(data) - {"xfail"}
    if unknown_top:
        errors.append(f"expected-failures: unknown top-level fields {sorted(unknown_top)}")
    today = datetime.date.today()
    seen = set()
    for idx, raw in enumerate(data.get("xfail") or []):
        if not isinstance(raw, dict):
            errors.append(f"xfail #{idx}: not a table")
            continue
        where = raw.get("target", f"#{idx}")
        for key in sorted(set(raw) - allowed):
            errors.append(f"xfail {where!r}: unknown field {key!r}")
        for key in ("target", "assertion", "signature", "reason", "owner",
                    "issue", "created", "expires", "environment"):
            if not raw.get(key):
                errors.append(f"xfail {where!r}: missing {key!r}")
        if raw.get("target") and raw.get("target") not in catalog.targets:
            errors.append(f"xfail {where!r}: unknown target")
        key = (raw.get("target"), raw.get("assertion"))
        if all(key):
            if key in seen:
                errors.append(f"xfail {where!r}: duplicate entry for {key[1]!r}")
            seen.add(key)
        issue = raw.get("issue", "")
        if issue and isinstance(issue, str) and not re.match(r"^https?://\S+$", issue):
            errors.append(f"xfail {where!r}: issue must be an http(s) URL")
        created = raw.get("created")
        if isinstance(created, str):
            try:
                created_date = datetime.date.fromisoformat(created)
            except ValueError:
                errors.append(f"xfail {where!r}: invalid created {created!r}")
                created_date = None
        elif isinstance(created, datetime.date):
            created_date = created
        else:
            errors.append(f"xfail {where!r}: missing/invalid created")
            created_date = None
        exp = raw.get("expires")
        if isinstance(exp, str):
            try:
                exp = datetime.date.fromisoformat(exp)
            except ValueError:
                errors.append(f"xfail {where!r}: invalid expires {raw.get('expires')!r}")
                exp = None
        elif not isinstance(exp, datetime.date):
            exp = None
        if isinstance(exp, datetime.date) and exp < today:
            errors.append(f"xfail {where!r}: expired {exp} — remove it or fix the test")
        if created_date is not None and exp is not None:
            if exp < created_date:
                errors.append(f"xfail {where!r}: expires before created")
            elif (exp - created_date).days > 90:
                errors.append(f"xfail {where!r}: expiry exceeds 90-day maximum from created")
        try:
            re.compile(raw.get("signature", ""))
        except re.error as exc:
            errors.append(f"xfail {where!r}: bad signature regex: {exc}")
        entries.append(dict(raw))
    return entries, errors

GROUPS = {"architecture", "js", "qml", "static", "cli", "native", "compositor"}


def resolve_selection(catalog, patterns):
    """Resolve --only patterns to target ids.

    Rules (in order), per comma-separated pattern:
      * exact target id;
      * exact short name (unique; ambiguous short names are an error —
        use the qualified id);
      * a group name (architecture/js/qml/static/cli/native/compositor)
        or an id prefix ending in '/' selects the whole group;
      * a unique id prefix or unique substring selects that one target.
    Anything else is an error; a bad selection never falls back to the
    whole suite. Returns (selected_ids, errors).
    """
    errors = []
    selected = []
    seen = set()

    def add(tid):
        if tid not in seen:
            seen.add(tid)
            selected.append(tid)

    by_short = {}
    for t in catalog.targets.values():
        by_short.setdefault(t.short_name, []).append(t.id)

    for pat in patterns:
        pat = pat.strip()
        if not pat:
            continue
        if pat in catalog.targets:
            add(pat)
            continue
        if pat in by_short:
            ids = by_short[pat]
            if len(ids) == 1:
                add(ids[0])
            else:
                errors.append(
                    f"selection {pat!r} is ambiguous (short name of "
                    f"{', '.join(sorted(ids))}); use a qualified id")
            continue
        if pat in GROUPS:
            members = [tid for tid in sorted(catalog.targets)
                       if tid.split("/", 1)[0] == pat]
            if members:
                for tid in members:
                    add(tid)
                continue
        if pat.endswith("/"):
            members = [tid for tid in sorted(catalog.targets) if tid.startswith(pat)]
            if members:
                for tid in members:
                    add(tid)
                continue
            errors.append(f"selection {pat!r} matched nothing")
            continue
        prefixed = [tid for tid in sorted(catalog.targets) if tid.startswith(pat)]
        if len(prefixed) == 1:
            add(prefixed[0])
            continue
        if len(prefixed) > 1:
            # A prefix that is a deliberate group was handled above; a
            # multi-match prefix is ambiguous.
            errors.append(
                f"selection {pat!r} is ambiguous: matches "
                f"{', '.join(prefixed[:8])}"
                f"{' …' if len(prefixed) > 8 else ''}; use a qualified id or a group")
            continue
        substr = [tid for tid in sorted(catalog.targets) if pat in tid]
        if len(substr) == 1:
            add(substr[0])
            continue
        if len(substr) > 1:
            errors.append(
                f"selection {pat!r} is ambiguous: matches "
                f"{', '.join(substr[:8])}{'…' if len(substr) > 8 else ''}; "
                "use a qualified id or a group")
            continue
        errors.append(f"selection {pat!r} matched no target")
    return selected, errors
