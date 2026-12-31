#!/bin/bash
# Suite: migration-kinds - migrations split by reversibility.
#
# State that a generation carries (D-Bus activation files, desktop entries,
# units and portal backend files) is linked by vb-native, never installed by a
# migration. This suite statically checks every migration for file writes into
# those activation directories, allowing only systemd enablement `.wants`
# links and the audited legacy bootstrap migrations that still copy user entries
# not shipped in a component share. It also self-tests the checker with
# synthetic migrations.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"

t_init "migration-kinds" "migrations change user data only; activation files ship with the generation"

require_tools bash grep python3

MIGRATIONS_DIR="$VIBRANIUM_DIR/migrations"
t_dir_ok() { [[ -d "$1" ]] && t_ok "$2" "" || t_no "$2" "missing directory $1"; }
t_dir_ok "$MIGRATIONS_DIR" "the migrations directory exists"

# Run the static checker on a migrations directory. Output is one line per
# violation: "<file>:<line>: <forbidden-dir>: <command>".
check_migrations() {
  python3 - "$1" <<'PY'
import glob, os, re, shlex, sys

LEGACY_WRITES = {
    # Old bootstrap/user-entry migrations: their files are not in a component
    # share and are not staged.
    "1787348652.sh": {"applications", "systemd/user"},
    "1792847366.sh": {"applications"},
    "1796849601.sh": {"applications"},
    # The consolidated standalone migration still installs the equalizer's
    # legacy user unit; the other activation files ship with the generation.
    "1798900000.sh": {"systemd/user"},
}
WRITE_CMDS = {"cp", "install", "mv", "ln", "mkdir", "touch", "tee", "rm", "sed", "update-desktop-database", "update-mime-database"}
PREFIX_WORDS = {"if", "then", "else", "elif", "do", "while", "until", "!", "command", "builtin", "sudo", "exec"}

def expand(value, env, seen=frozenset()):
    def repl_default(m):
        name = m.group(1)
        if name in env and name not in seen:
            return expand(env[name], env, seen | {name})
        return expand(m.group(2), env, seen)
    value = re.sub(r'\$\{([A-Za-z_][A-Za-z0-9_]*):-([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}', repl_default, value)
    def repl_brace(m):
        name = m.group(1)
        if name in env and name not in seen:
            return expand(env[name], env, seen | {name})
        return m.group(0)
    value = re.sub(r'\$\{([A-Za-z_][A-Za-z0-9_]*)\}', repl_brace, value)
    def repl_plain(m):
        name = m.group(1)
        if name in env and name not in seen:
            return expand(env[name], env, seen | {name})
        return m.group(0)
    return re.sub(r'\$([A-Za-z_][A-Za-z0-9_]*)', repl_plain, value)

def collect_env(lines):
    env = {}
    assign = re.compile(r'^\s*(?:local\s+|export\s+|readonly\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$')
    for raw in lines:
        s = raw.strip()
        if not s or s.startswith('#'):
            continue
        m = assign.match(s)
        if not m:
            continue
        name, value = m.group(1), m.group(2).strip()
        # Trim matching quotes and keep the expansion source.
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        env[name] = value
    return env

def kind_of(path):
    p = path.replace('\\', '/')
    if '.wants/' in p or p.endswith('.wants'):
        return None
    for marker, kind in (
        ('dbus-1/services', 'dbus-1/services'),
        ('/applications', 'applications'),
        ('data/skel/applications/', 'applications'),
        ('systemd/user', 'systemd/user'),
        ('xdg-desktop-portal', 'xdg-desktop-portal'),
    ):
        if marker in p:
            return kind
    return None

def tokens(text):
    lex = shlex.shlex(text, posix=True, punctuation_chars=';&|<>()')
    lex.whitespace_split = True
    lex.commenters = '#'
    try:
        return list(lex)
    except ValueError:
        return text.split()

def logical_lines(lines):
    out = []
    buf = ''
    start = 1
    for i, raw in enumerate(lines, 1):
        if not buf:
            start = i
        stripped = raw.rstrip('\n')
        if stripped.lstrip().startswith('#'):
            if not buf:
                continue
        if stripped.endswith('\\'):
            buf += stripped[:-1] + ' '
        else:
            buf += stripped
            out.append((start, buf))
            buf = ''
    if buf:
        out.append((start, buf))
    return out

def destinations(cmd, args):
    nonopt = []
    skip_next = False
    for a in args:
        if skip_next:
            skip_next = False
            continue
        if a in ('--',):
            continue
        if a.startswith('-'):
            continue
        nonopt.append(a)
    if cmd in ('cp', 'install', 'mv', 'ln'):
        return nonopt[-1:] if nonopt else []
    if cmd in ('mkdir', 'touch', 'tee', 'rm', 'update-desktop-database', 'update-mime-database'):
        return nonopt
    if cmd == 'sed':
        if any(a == '-i' or a.startswith('-i') or a == '--in-place' for a in args):
            return nonopt[-1:]
        return []
    return []

for path in sorted(glob.glob(os.path.join(sys.argv[1], '*.sh'))):
    base = os.path.basename(path)
    with open(path, encoding='utf-8') as fh:
        lines = fh.readlines()
    env = collect_env(lines)
    allowed = LEGACY_WRITES.get(base, set())
    for lineno, line in logical_lines(lines):
        toks = tokens(line)
        if not toks:
            continue
        # Split into simple commands.
        simple = []
        cur = []
        redirects = []
        i = 0
        while i < len(toks):
            tok = toks[i]
            if tok in (';', '&&', '||', '|', '&', '(', ')', ';;'):
                if cur:
                    simple.append(cur)
                    cur = []
                i += 1
                continue
            if tok in ('>', '>>', '<', '<<') or tok.endswith('>') and tok[:-1] in ('', '1', '2', '&'):
                if tok in ('>', '>>'):
                    if i + 1 < len(toks):
                        redirects.append(toks[i + 1])
                    i += 2
                    continue
                i += 1
                continue
            if tok.startswith('2>') or tok.startswith('1>'):
                if tok.endswith('>') and i + 1 < len(toks):
                    redirects.append(toks[i + 1])
                i += 1
                continue
            cur.append(tok)
            i += 1
        if cur:
            simple.append(cur)

        def check_path(target, cmd):
            exp = expand(target, env)
            kind = kind_of(exp)
            if not kind or kind in allowed:
                return
            print(f"{base}:{lineno}: {kind}: {cmd} {exp}")

        for target in redirects:
            check_path(target, '>')

        for words in simple:
            idx = 0
            while idx < len(words) and (words[idx] in PREFIX_WORDS or '=' in words[idx] and words[idx].split('=', 1)[0].isidentifier()):
                idx += 1
            if idx >= len(words):
                continue
            cmd = words[idx]
            args = words[idx + 1:]
            if cmd in WRITE_CMDS:
                for target in destinations(cmd, args):
                    check_path(target, cmd)
PY
}

violations="$(check_migrations "$MIGRATIONS_DIR")"
t_eq "no migration writes generation activation files" "" "$violations"

# Self-test: the checker flags fresh writes to each forbidden directory and
# allows systemd enablement links in `.wants`.
FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/vb-migration-kinds.XXXXXX")"
trap_add 'rm -rf "$FIXTURE"'

cat > "$FIXTURE/900-bad-app.sh" <<'EOF'
#!/bin/bash
data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
apps_dir="$data_home/applications"
mkdir -p "$apps_dir"
cp source.desktop "$apps_dir/bad.desktop"
EOF
cat > "$FIXTURE/901-bad-portal.sh" <<'EOF'
#!/bin/bash
data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
cp source.service "$data_home/dbus-1/services/org.example.Bad.service"
EOF
cat > "$FIXTURE/902-bad-unit.sh" <<'EOF'
#!/bin/bash
config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
install -m 644 source.service "$config_home/systemd/user/foo.service"
EOF
cat > "$FIXTURE/903-good-wants.sh" <<'EOF'
#!/bin/bash
config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
unit_dir="$config_home/systemd/user"
wants_dir="$unit_dir/graphical-session.target.wants"
mkdir -p "$wants_dir"
ln -sf "$unit_dir/foo.service" "$wants_dir/foo.service"
EOF
fixture_violations="$(check_migrations "$FIXTURE")"
t_contains "checker flags a fresh applications install" "900-bad-app.sh:5: applications" "$fixture_violations"
t_contains "checker flags a fresh dbus-1/services install" "901-bad-portal.sh:3: dbus-1/services" "$fixture_violations"
t_contains "checker flags a fresh systemd/user unit install" "902-bad-unit.sh:3: systemd/user" "$fixture_violations"
t_eq "checker allows systemd enablement .wants links" "" \
  "$(printf '%s\n' "$fixture_violations" | grep '903-good-wants' || true)"

# Migration files are named by a Unix timestamp only.
invalid_names=""
for migration in "$MIGRATIONS_DIR"/*.sh; do
  base="${migration##*/}"
  [[ "$base" =~ ^[0-9]+\.sh$ ]] || invalid_names+=" $base"
done
t_eq "migration filenames are Unix timestamps only" "" "$invalid_names"

# Data migrations that remain must be executable and harmless to parse.
for migration in 1798900000.sh; do
  t_status "bash parses $migration" 0 bash -n "$MIGRATIONS_DIR/$migration"
done

t_summary
