# `tests/shell/KNOWN_ISSUES.md`

Defects and doc/code drift the test suite found. Every entry here was
**independently reproduced** before being written down, not taken on an agent's
word — several plausible claims did not survive that and were dropped.

Entries marked (fixed) are resolved; the rest are the actionable list. The suites themselves pin each behavior as
it currently is, with a comment saying why it is wrong, so a fix turns a suite
red and forces the record to be updated rather than passing silently.

**2 open findings, both low and both recorded rather than fixed:** the unused
icon set (17) and the constructible-type census (38). Everything else below is
fixed and kept for the record - the code and its suite now pin the corrected
behavior - including the high-severity paths, the calendar month roll, the
password busy gate and glyph warnings, and the island's margin re-park,
shared-component freeze and first-size snap. Most came from the
behavioral QML component suites (module `tests/component/` and `tests/shell/fixtures/qml/probes/`), which is the argument for
having them: the component layer is where the shell's user-visible contracts
live, and reading the source does not find a `fail()` that forgets to re-mask.

Severity is about *consequence*, not effort:

- **High** - loses user data, silently breaks a security boundary, or takes
  the shell down on ordinary input.
- **Medium** - a documented contract does not hold; the shell misbehaves in a
  way a user would notice and report as "weird".
- **Low** - dead code, a stale comment, or a gap that is self-consistent.

---

## High

### 1. (fixed) `Paths.cacheHome` uses the application-scoped fallback

`shell/common/Paths.qml:23` falls back to `StandardPaths.CacheLocation`, which Qt
defines as *application*-scoped (`GenericCacheLocation + "/" + applicationName`).
`ConfigLocation` on line 22 is **not** app-scoped, so the config side is right
and only the cache side is wrong.

The same file documents the cache path as `$XDG_CACHE_HOME/vibranium/
druncache.json` at line 110. Observed with `XDG_CACHE_HOME` empty:

```
cacheHome      = /home/<user>/.cache/quickshell      (not /home/<user>/.cache)
drunCacheFile  = /home/<user>/.cache/quickshell/vibranium/druncache.json
```

**Consequence:** a session started without `XDG_CACHE_HOME` writes the drun
cache somewhere the next session — which has the variable set — will not read
it. The cache silently resets, and where it lands depends on the binary name.
`StandardPaths.GenericCacheLocation` is what line 23 wants.

*Reproduced by `shell/common/tests/component/paths-presence-test.sh`; pinned there with a note.*

### 2. (fixed) `PrintersLib` drops every `1setOf` attribute from real IPP output

`shell/services/system/PrintersLib.js:22` parses attribute lines with

```js
/^\s+([a-zA-Z0-9-]+)(?: \(([A-Za-z-]+)\) )?= (.*)$/
```

`ipptool` prints a `1setOf` as `printer-state-reasons (1setOf keyword) = none`.
The type-token class `[A-Za-z-]+` excludes both the digit in `1setOf` and the
space in `1setOf keyword`, so the whole line fails to match and is skipped.

**Consequence:** on real output `printer-state-reasons`, `job-state-reasons`,
`marker-names` and `marker-levels` are always absent, so `markers()` always
returns `[]` and `printerLine()` can never append a reason. "Stopped - paused"
is unreachable from a live printer. No rows are lost, so this degrades rather
than breaks.

*Reproduced by `shell/services/weather/tests/unit/services-calendar-weather.test.mjs`.*

### 3. (fixed) `MenuLib.guardLine` emits a bash syntax error for a trailing `;`

`shell/features/menu/MenuLib.js:687` appends `;` unconditionally and does not
strip an existing one:

```
guardLine(u, t, "true")   =>  if { true; } >/dev/null 2>&1; then echo 'u:t:1'; ...
guardLine(u, t, "true;")  =>  if { true;; } >/dev/null 2>&1; then echo 'u:t:1'; ...
```

`if { true;; }` is rejected by bash. Because `buildGuardScript` batches **all**
guards into one run, a single such row breaks the guard answer for **every** row
in the menu.

**Consequence:** no shipped bundle has this, but `docs/user/menus.md` invites
users to author `when:` conditions by hand, and a trailing `;` is the obvious
thing to write.

*Reproduced by `src/ui-kit/Vibranium/Common/Menu/tests/unit/menu.test.mjs`.*

### 4. (fixed) `HyprlandEditorCli` does not honour its own one-line stdout contract

`shell/common/settings/HyprlandEditorCli.js` states that every run writes
exactly one line to stdout — the resolved path, or `err: <message>` — and that
empty output means the command never ran. The usage path wrote **15 lines to
stderr and nothing to stdout**, so a caller in Hyprland's config VM (which
cannot observe a child exit status) read a usage error as a launch that never
happened — the exact ambiguity the line was written to remove.

A usage error now writes `err: usage` as its one stdout line, with the block
still on stderr for the human. `-h`/`--help` is documented as the one run that
is not a result: the caller asked for the text, so the block stays on stderr and
stdout stays empty.

*Reproduced and now verified by `src/services/vibranium/tests/contract/vibranium-hypr-edit-test.sh`.*

### 5. (fixed) A failed unlock leaves the password in plain text on the lock screen

`shell/common/ui/PasswordBox.qml:44-51`. `fail()` calls `shake()` and restarts
the failure timer, and `clearFailure()` only stops the timer. Neither of them
drops `revealed`.

```
pw.text = "s3cret"; pw.revealed = true; pw.fail()
// on the next event-loop turn:
//   revealed  === true
//   echoMode  === 0  (TextInput.Normal)
//   the display row paints "s3cret" verbatim
```

**Consequence:** live. `features/lock/LockscreenSurfaceView.qml:99-101` is the
whole failure path (`onFailedAttemptsChanged: authBox.fail()`) and it does not
call `clear()`, so a password the user chose to reveal stays painted in the
clear after a wrong attempt, until they type or cancel. The polkit surface is
unaffected - `PolkitView.qml:117` calls `clear()`, and `clear()` does drop
`revealed`.

The one-line fix is for `fail()` to re-mask; the same finding says something
about the design, which is that `revealed` and `hidden` are two independent
flags for one piece of state, so any path that resets one and not the other
leaks.

*Reproduced by `src/ui-kit/Vibranium/Common/Ui/tests/component/textinput-test.sh`.*

### 6. (fixed) `FunctionGraph` draws one gridline per integer of domain, uncapped

`shell/common/ui/FunctionGraph.qml:211`:

```qml
for (xi = Math.ceil(x0); xi <= Math.floor(x1); xi++) { ... stroke() }
```

One `beginPath`/`moveTo`/`lineTo`/`stroke` per **integer** in the x-range, with
no cap. Measured, scaling linearly:

| domain | strokes | startup |
| --- | --- | --- |
| 20 | 241 | 241 ms |
| 20,000 | 40,001 | 541 ms |
| 200,000 | 400,001 | 3,050 ms |
| 800,000 | 1,600,001 | 11,300 ms |
| 2,000,000 | 4,000,001 | never returns (killed at 15 s) |

With `renderStrategy: Canvas.Immediate` (`:179`) the repaint is synchronous with
`requestPaint()`, which fires on every `funcBody` keystroke, every `xMin`/`xMax`
change, every theme change and every DPR change. **In the running shell that is
a multi-second UI freeze per keystroke.**

The loop is also **non-terminating** for an infinite endpoint, which is worse
than slow: `Math.ceil(-Infinity) + 1 === -Infinity` in IEEE 754, so `xi` never
advances while `xi <= Infinity` stays true.

**Reachability:** latent. Both in-tree hosts (`LauncherEntry.qml:376-380` and
`ClipboardPreview.qml:315-319`) leave the domain at `[-10, 10]`, which is 21
strokes and free. It goes live the moment a host widens the domain.**Fixed.** The vertical grid walks nice steps ({1,2,5}x10^k) bounded by the plot's width, so the gridline count is a function of the plot instead of the domain, and a non-finite or reversed domain returns before the loop.

*Verified by `src/ui-kit/Vibranium/Common/Graph/tests/component/calendar-graph-test.sh`, which now asserts the bounded result: a 1e100-wide domain paints 21 lines, the infinite domain completes, and its step helper stays finite.*

---

## Medium

### 6. (fixed) `ClipboardLib` mints unrecognisable `.svg+xml` snapshot files

`shell/features/clipboard/ClipboardLib.js:891-894` inverts a mime type into a
file extension by taking the subtype verbatim:

```
image/png      -> t123-1.png
image/jpeg     -> t123-1.jpeg
image/svg+xml  -> t123-1.svg+xml     <-- no such extension anywhere
```

`isImageExt("svg+xml")` is `false`, `mimeForExt("svg+xml")` falls back to
`image/png`, and `extIconName` returns `""`. The row still gets the right icon
because `buildTitleSub` reads the mime, but a re-copy routed through the
extension would be typed PNG.

**Fixed.** `MIME_EXT` maps `svg+xml` to `svg` and `jpg` to `jpeg` before the generic subtype strip, and a plus-sign subtype falls back to its base, so `snapshotPath` mints `t1-2.svg` and `mimeForExt` reads it back as `image/svg+xml`.

*Verified by `shell/features/clipboard/tests/unit/clipboard.test.mjs`.*

### 7. (fixed) `UnitLib` cannot parse an inch source using the `in` keyword

**Resolved.** `splitExplicit` now treats one leading `in` keyword as part of
the source as well as a trailing one, so `"5 in cm"` converts exactly like
`"5in in cm"`. The math suite pins that spelling.

`splitExplicit` (`shell/features/launcher/UnitLib.js:283-286`) receives only the
text *after* the number, so `"5 in cm"` arrives as `" in cm"` — the only keyword
is the leading `in`, leaving an empty head, and `tryConvert` returns `null`.

```
tryConvert("5 in cm")        => null
tryConvert("5in in cm")      => { ok: true, value: 5, ... }
tryConvert("5 in to cm")     => { ok: true, value: 5, ... }
tryConvert("5 inches in cm") => { ok: true, value: 5, ... }
tryConvert("1in")            => { ok: true, value: 1, ... }
```

**Consequence:** `"5 in cm"` is the most natural spelling of the unit the
header explicitly discusses, and it is the one that does not work.

*Reproduced by `src/ui-kit/Vibranium/Common/Core/tests/unit/math-calc-color.test.mjs`.*

### 8. (fixed) `CalcLib` treats a signed number as a calc query, hiding the app list

`shell/features/launcher/CalcLib.js` — the quick-reject charset
`^[0-9+\-*/%^().\s]+$` admits `-`, and the "must look like an expression" test
was satisfied by a leading sign, so `isPotentialCalc("-42")` answered `true`
while `isPotentialCalc("42")` answered `false`. Typing a negative number hid
every application match, which is the case the gate exists to prevent.

The operator test now runs on the query with one leading unary sign stripped,
so `-42`, `+42` and `- 42` are refused like `42`, while `-42+1` and `-(1)` keep
passing and `--5` - a negation of a negation, which is an expression - is still
accepted.

*Reproduced and now verified by `src/ui-kit/Vibranium/Common/Core/tests/unit/math-calc-color.test.mjs`.*

### 9. (fixed) `isBrowserPlayer` checks the wrong variable on its identity branch

**Resolved.** It tokenises the dbus name and the identity into one word list
and matches the browser tokens against that union, so a browser whose name
rides in either variable is filtered - the split no longer decides the answer.

`shell/common/NowPlaying.js`:

```js
if (n.indexOf("chrome") >= 0 && d.indexOf("instance") >= 0)
```

`n` is the identity, `d` the dbus name. The first half tests `n` for `chrome`
but the second half tests `d` for `instance` — almost certainly meant to be `n`.

```
isBrowserPlayer("org.mpris.MediaPlayer2.instance5", "Chrome")  => true   (wrong)
isBrowserPlayer("org.mpris.MediaPlayer2.foo", "Google Chrome") => false (wrong)
isBrowserPlayer("...chrome.instance1", "Google Chrome")        => true   (right, via the preceding line)
```

**Consequence:** latent today, because real Chromium dbus names match the
preceding line first. A browser whose identity is a display name and whose
dbus name is not `chrome` is not filtered out of the MPRIS player list.

*Reproduced by `shell/features/bar/tests/unit/bar-models.test.mjs`.*

This defect used to be recorded against two files: `common/NowPlaying.js` and
an unimported partial copy at `features/bar/modules/NowPlaying/Model.js`, which
is since deleted. One fix in one place is now enough.

### 10. (fixed) `BarLib.rebuildZoneOrder` silently duplicates a slot

**Resolved.** The sequence is reconciled against the movable set first: ids
that are unknown, fixed, pinned or repeated are dropped, and movable ids the
caller omitted are appended in display order. The walk cannot emit a slot
twice, whatever the caller hands over.

`shell/features/bar/BarLib.js:271-298` — the leftover branch appends a raw
`ordered` entry even when that id was already emitted, so an `ordered` set
shorter than the movable set produces a repeat:

```
rebuildZoneOrder([a,b,c], ordered=[a,b,c], ...) => ["a","b","c"]   correct
rebuildZoneOrder([a,b,c], ordered=[c,a],   ...) => ["c","a","c"]   duplicated
```

`renderLayout` has no dedupe pass, so a duplicated id renders twice. Nothing
enforces that `ordered` is exactly the movable set.

*Reproduced by `shell/features/bar/tests/unit/bar-models.test.mjs`.*

### 11. (fixed) `filterPackages` throws on a null collection

**Resolved.** The collection goes through `StoreGuards.asList`, the query is
lowercased once, and any non-object entry is skipped, so a null collection is
empty input and a missing query is the empty string.

It reads `.name` on its argument with no guard, while its siblings in the
same files tolerate a missing argument:

```js
filterPackages([null], "x")   // TypeError: Cannot read properties of null (reading 'name')
filterPackages(pkgs, undefined) // silently filters for the string "undefined"
```

`SystemUpdates/Model.js` has no nullish guard on `query` at all, so
`filterPackages(pkgs, undefined)` returns `[]` as if the user had typed
`"undefined"`.

**Consequence:** the header for these modules explicitly justifies the guards
elsewhere — "a delegate mid-teardown, a model swap" — so an unguarded read
here takes the bar module down with it.

*Reproduced by `shell/features/bar/tests/unit/bar-models.test.mjs`.*

### 12. (fixed) `PathPolicy` echoes `LEXICAL` instead of the requested verb

**Resolved.** All three result constructors read `options.mode` and fall back
to `LEXICAL` only when the caller names no verb, so the echo is the request.

`shell/common/path/PathPolicy.js:45-46` and its README both state that `mode`
"names the requested verb and is echoed". In code, `allowed()` (line 187) and
`denied()` (line 299) both set `mode: LEXICAL`, and no other field carries
`options.mode`. `PathPolicy.qml:_project` does not forward it either.

**Consequence:** a caller cannot read back which verb it asked for, and two
different verbs produce byte-identical results.

*Reported by `src/ui-kit/Vibranium/Common/Core/tests/unit/path-process-runtime.test.mjs`, recorded as a skip
there with the exact discrepancy.*

### 13. (fixed) `Registry` treats a prototype key as a registered service

`shell/common/bus/Registry.qml:50, 62` — the `!target` guard cannot fire for a
name that resolves on the prototype chain:

```js
Registry.call("constructor", "toString")  // returns a string, not null
Registry.register("__proto__", obj)       // reparents the map instead of keying it
```

`register("__proto__", obj)` also makes `Object.keys` — the same accessor
`offers()` reads — blind to the name, so every miss then resolves against the
registered object until the next `register()` rebuilds the map.

**Consequence:** every caller in the tree checks for a `null`/`true` sentinel,
so that sentinel is unreachable for such a name. Latent only because no service
is named after a prototype key.

**Fixed.** `_registry` and `_offers` are prototype-less maps rebuilt on every
write, so `constructor`/`__proto__` are ordinary own keys: `get("constructor")`
answers `undefined`, `register("__proto__")` keys instead of reparenting, and
`unregister` removes it.

*Verified by `shell/common/tests/component/registry-bus-test.sh`, which also records that
`Bus.publish` has no id guard where `Registry.register` does, so `publish(7, …)`
and `publish("7", …)` are the same topic.*

---

## Low

### 14. (fixed) `Ui.tint` / `Ui.solid` had an unreachable fallback

**Resolved.** The dead `=== undefined` arm is gone from both functions; they
now call `Theme.color` directly, which answers every key from its fallback map.
Unknown keys paint that fallback at the requested alpha, and the ui suite pins
both the unknown-key color and its zero-alpha form.

`shell/common/ui/Ui.qml:133` branches on `Theme.color(key) === undefined`, but
`Theme.color` ends in a fallback map and returns a string for every input — an
unknown key comes back as `#000000`, not `undefined`. The `"transparent"` arm is
therefore dead in the running shell.

*Reproduced by `src/ui-kit/Vibranium/Common/Ui/tests/component/ui-test.sh`.*

### 15. (fixed) `FuncLib` documents `pix` as supported implicit multiplication

**Resolved.** The stale example is gone from the header; the implicit
multiplication list now names only forms the tokenizer accepts.

`shell/common/math/FuncLib.js:26` lists `pix` in the implicit-multiplication
examples. It fails at two layers: the standalone-`x` regex rejects the trailing
`x`, and `tokenize` reads the letter run as one word and throws
`unknown function: pix`. The same rule correctly rejects `xterm`, so the gate is
right and the documented example is stale.

*Reproduced by `src/ui-kit/Vibranium/Common/Core/tests/unit/math-calc-color.test.mjs`.*

### 16. (fixed) Stale counts and lists in the shell's own documentation

**Resolved.** Re-measured and corrected: the lint counts and unresolved-type
list are no longer in `shell/README.md`, `ImageExts` documents its 22-entry
table, the ipptool README names `$subid`, and the assets README points at
paths that exist. The static suites pin the values that remain.

Measured, not assumed — each of these is asserted against the real value by a
suite, so the drift is visible in the test output:

| Claim | Says | Is | Asserted by |
| --- | --- | --- | --- |
| `shell/README.md:183` | 173 lint warnings | **167** | `tools/checks/policy/static/qmllint.sh` |
| `shell/README.md:185` | 4 unresolved types | **5** (`AuthFlow` missing from the list) | `tools/checks/policy/static/qmllint.sh` |
| `shell/services/weather/Model.js:429` | 15 weather icons | **16** (`weather-rain` missing) | `shell/services/weather/tests/unit/services-calendar-weather.test.mjs` |
| `shell/assets/icons/README.md:143` | 15 weather icons | **16** | `shell/common/tests/contract/assets-test.py` |
| `common/text/ImageExts.js:8` | a 21-entry table | **22** | `src/ui-kit/Vibranium/Common/Core/tests/unit/text.test.mjs` |
| `shell/README.md` (activation table) | 5 modes | **6** (`settings` accepted by the gate) | `shell/boot/tests/component/unitgate-test.sh` |
| `services/system/ipptool/README.md:25` | 3 variables | **4** (`$subid` undocumented) | `shell/services/tools/tests/contract/ipptool-test.sh` |
| `shell/assets/README.md` | cites `tests/run-all.sh`, `tests/shell.d/*` | none of those existed | `shell/common/tests/contract/assets-test.py` |

### 17. Eleven shipped icons are referenced by nothing

`hypr-animations`, `hypr-decoration`, `hypr-dim`, `hypr-gaps`, `hypr-glow`,
`hypr-layout-dwindle`, `hypr-layout-master`, `hypr-layout-scrolling`,
`hypr-shadow`, `hypr-touchpad`, `power-balanced`.

Ten are the themed-`hypr/` settings set, of which only `hypr-blur` is selected
(by `common/image/AnnotationCatalog.js:25`). The eleventh,
`power-balanced`, is not selected by
`features/bar/modules/PowerProfile/PowerProfile.qml:56-57`. None has a
provenance row, so the icons README's own "every new icon needs a provenance
row" rule was never applied to that directory.

Separately, ten provenance rows name icons that are not on disk
(`apps`, `battery-4`, `battery-5`, `color-picker`, `droplett`, `inhibitor`,
`network-storage`, `nightlight`, `notifications-off`, `power-saver`), and the
battery row says `0,1,3,4,5` while disk has `0,1,2,3`.

**Recorded rather than failed:** wiring the `hypr/` set up and deleting it, or
fixing the battery row and renaming the files, are decisions about the product
rather than facts for a test to assert.

*Measured by `shell/common/tests/contract/assets-test.py`.*

### 18. (fixed) Undeclared, redundant and untested helpers

**Resolved.** The Volume prefix regex is `/^built[-\s]?in audio\s+/i`, so both
`Built-in Audio` and `built in audio` are stripped; `UnitIpc` is covered by
the wallpaper suite. A tiny negative volume still reads `Silenced` because
the rounded percent is compared to zero - that is the documented reading,
not an accident.

- `shell/features/bar/modules/Volume/Model.js:33-37` — the prefix regex is
  `/^built-?in audio\s+/i`, where the optional character is the **hyphen**, not
  the space, so `"built in audio x"` is not stripped. The source comment is
  accurate; only a reader would assume otherwise.
- `shell/features/bar/modules/Volume/Model.js:105` — `Math.round(volume * 100)`
  with a bare `=== 0`, so a tiny negative volume rounds to `-0` and reports
  "Silenced" while `-0.5` reports "Quiet".
- `shell/common/settings/UnitIpc.js` was the one `.pragma library` in the tree
  no suite read; it is now covered by `shell/common/tests/unit/modules-wallpaper.test.mjs`.

*All recorded by the JS suites that own the files.*

---

# QML component findings

These came from the behavioral QML suites, which construct real components in
a live Quickshell and drive them across event-loop turns. They are numbered
from 19 so the numbering the earlier sections established stays stable.

## Medium

### 19. (fixed) `List.qml` ignored `wrap: false` and wrapped anyway

**Resolved.** `move()` clamps in a `wrap: false` branch before stepping and
returns false at either end, so the modulo lap no longer runs. The list suite's
"wrap:false clamps at either end while skipping holes" section pins an up-step
from row 0 and a down-step from the last row as no-moves, and still pins the
wrap direction for `wrap: true`.

`shell/common/ui/List.qml:657` computes `i = (i + dir + count) % count`
unconditionally, so the clamp at `:689` can only fire after the scan has
visited every index - which, given the scan skips non-selectable rows, happens
only when nothing in the list is selectable.

```
wrap: false, 8 rows, currentIndex = 0, move(-1)
// expected: no move, cursor stays 0
// actual:   returns true, cursor = 7
```

The header at `:35-36` and `:647` both promise a clamp.

The second half of this finding is fixed: `move()` from an unseated cursor
(`currentIndex = -1`) computed `(-1 - 1 + 8) % 8 = 6`, landing a row short of
the top end, while `GridList.moveCell` and `moveRow` both special-cased that
state (`GridList.qml:154`, `:174`). `move()` now enters from the end the key
travels toward - row 0 going down, the last row going up - which is what any
consumer that starts its cursor unset (an island table painting the selection
bar) needs on its first keypress.

**Latent:** no consumer sets `wrap: false` today - `grep 'wrap:'` finds only
the declaration.

*Reproduced by `src/ui-kit/Vibranium/Common/Ui/tests/component/list-test.sh`.*

### 20. (fixed) `List.restoreAt()` wrote the cursor onto a non-selectable row

**Resolved.** The scan now writes the selectable index it found back to `i`
and returns before seating anything when the whole list refuses, which is what
`settle()` does. The list suite pins an all-refused list left unseated and a
refused request that writes nothing.

`shell/common/ui/List.qml:789-799`. The request is clamped, the scan loop at
`:790-796` only reassigns `i` when it finds a selectable row, and `:799` then
writes the clamped request unconditionally - discarding the scan.

```
isSelectable: () => false, 6 rows, restoreAt(4, 0)
// expected: cursor untouched, which is what settle() does in the same situation
// actual:   currentIndex = 4
```

The highlight bar paints a row that cannot be selected, and `move()` returns
`false` from there, so the cursor is stuck for the rest of the session.

*Reproduced by `src/ui-kit/Vibranium/Common/Ui/tests/component/list-test.sh`.*

### 21. (fixed) `Calendar.stepMonth` discards input while the slide is in flight

**Resolved.** A step that arrives mid-slide accumulates into
`_pendingMonthDelta`, and the slide's `onFinished` replays the total, so a
fast wheel or key repeat advances the calendar by every step it asked for.
The calendar suite pins the coalesced result.

`shell/common/ui/Calendar.qml:82` returns early while `root._sliding` is set,
and `_sliding` is only cleared by `monthSlide.onFinished` after `Ui.fastMs`
(120 ms).

```
from 2024/8: stepMonth(1) x3, stepMonth(-12), stepMonth(0)  in one turn
// expected: the view moves by -9 months
// actual:   exactly one step lands. viewMonth 8 -> 9 and stays 9
```

**Consequence:** two chevron clicks inside 120 ms, a fast wheel scroll, or key
repeat advance the calendar by one month with no feedback at all. The guard
drops the pending delta rather than coalescing it - a one-line fix.

*Reproduced by `src/ui-kit/Vibranium/Common/Graph/tests/component/calendar-graph-test.sh`.*

### 22. (fixed) `InputField.revealed` does not consult `revealable`

`shell/common/ui/InputField.qml` computed

```qml
echoMode: root.revealed ? TextInput.Normal : (root.sensitive ? TextInput.Password : root.echoMode)
```

with no `root.revealable` term, so `sensitive: true, revealable: false,
revealed: true` unmasked the field. `revealable` gated the affordance (the eye
item and the Ctrl+H branch) but not the reveal state itself, so a consumer
setting `revealed` from a binding could unmask a field it had declared
un-revealable.

The echo now reads `root.revealed && root.revealable`, which makes the two
flags describe one piece of state. The property stays writable; it just cannot
unmask a field whose consumer refused the reveal.

*Reproduced and now verified by `src/ui-kit/Vibranium/Common/Ui/tests/component/textinput-test.sh`.*

### 23. (fixed) `Calendar.viewMonth` is a writable int with no normalisation

`shell/common/ui/Calendar.qml:31-32` declares `viewYear`/`viewMonth` as plain
ints. `monthGrid` compares `cellMonth === month` against the raw value, so an
out-of-range month makes **every one of the 42 cells report `inMonth: false`** -
the whole grid renders in the dimmed neighbouring-month color and the selected
day has no highlight, while the title (which goes through
`Qt.formatDate(new Date(2024, 12, 1), ...)`) reads "January 2025" beside a
`viewYear` of 2024.

```
viewMonth: 12   -> reads 12, viewYear 2024, grid is 2024-12-30..2025-02-09, 0 cells in month
viewMonth: -1   -> reads -1, grid is 2023-11-27..2024-01-07, 0 cells in month
```

**Latent:** only `stepMonth`/`selectDay` write the view and both go through
`CalendarLib.stepMonth`, which rolls the year correctly (verified in both
directions). This is one host assignment away.

**Fixed.** The declared ints stay the writable input, and the grid, title and
step read a derived pair: `viewMonthIndex` folds into 0..11 and
`viewYearRolled` carries the year the fold crossed. A raw `viewMonth: 12` now
renders January 2025 with all 31 January cells in month; `-1` renders December
2023. The suite pins both, plus the declared values staying as written.

*Reproduced and now verified by `src/ui-kit/Vibranium/Common/Graph/tests/component/calendar-graph-test.sh`.*

### 24. (fixed) The password glyph model logs one warning per character of every secret

`shell/common/ui/PasswordBox.qml:286` binds a delegate to
`passwordInput.text[index]` while the ListModel row count is trimmed separately
by `syncModel()` (`:243-247`, driven by a `Connections` at `:255-261`). Every
departing glyph produces an `Unable to assign [undefined] to QString` warning.
The probe counts 11 for a `set / shorten / clear` sequence, one per character.

**Consequence:** nothing stale is painted - the delegates die in the same frame
- but the shell wipes passwords routinely (`LockscreenSurfaceView.qml:112`,
`PolkitView.qml:117`), so a session journal records **the length of every secret
that was ever on screen**. Fix: carry the character in the model
(`append({ ch: ... })`, then `text: model.ch`) or guard the index.

**Fixed.** The delegate guards the index (`index < passwordInput.text.length`),
so the departing rebind reads an empty string instead of `undefined`. The
character stays read from the live input rather than mirrored into the model,
which is what keeps a mid-string edit correct.

*Reproduced by `src/ui-kit/Vibranium/Common/Ui/tests/component/textinput-test.sh`.*

## Low

### 25. (fixed) `InputField.clear()` does not emit `edited`

`shell/common/ui/InputField.qml` assigned `input.text = ""` and emitted
nothing, while the clear affordance assigned the same string *and* emitted
`root.edited("")`. `edited()` is the documented consumption path ("Panels
simply listen to edited()"), so a consumer mirroring the field through that
signal went stale on every `clear()`.

`clear()` now emits `edited("")` after emptying the field, so the method and
the affordance have one signal contract.

*Reproduced and now verified by `src/ui-kit/Vibranium/Common/Ui/tests/component/textinput-test.sh`.*

### 26. (fixed) `PasswordBox.busy` paints a border and does nothing else

`shell/common/ui/PasswordBox.qml` fed `busy` only to `border.color`, so a field
that named the authentication-in-flight state kept taking keystrokes and Enter.
Both in-tree call sites also bind `enabled` to the same state, so there was no
live exposure - but the property named after the security-relevant state was
the one that did nothing.

**Fixed.** The control's enabled state is `root.enabled && !root.busy`, so
busy gates input while an explicitly disabled box stays disabled. Both
consumers see the same behavior they already had; a consumer that sets busy
alone now gets the gate its name promises.

*Reproduced and now verified by `src/ui-kit/Vibranium/Common/Ui/tests/component/textinput-test.sh`.*

### 27. (fixed) A no-op `List.seatTo()` left a stale pursuit claim armed

**Resolved.** `seatTo()` releases the `_followIdx`/`_pursuitIdx` claims before
the already-reached return, so a seat that starts no tween owns nothing. The
swap-hold bookkeeping (`_seatWrites`/`_lastWriteTag`) still records moving
seats only. The list suite now pins a no-op seat as releasing both claims.

`shell/common/ui/List.qml:507` returns early for an already-reached target
*before* the `_followIdx`/`_pursuitIdx` reset at `:515-516`. `pursue()` reads
exactly those claims (`:913`, `:937`) to decide whether a running tween is its
own, so a claim surviving a no-op seat can let a pursuit re-aim a tween it does
not own. `_seatEpoch` is still bumped, which is the part the deferred-retry
guard relies on.

*Reproduced by `src/ui-kit/Vibranium/Common/Ui/tests/component/list-test.sh`.*

### 28. (fixed) `FunctionGraph._niceStep` let `Infinity` through

**Resolved.** The guard is `!(span > 0) || !isFinite(span)`, so `Infinity`
takes the documented degenerate-span answer of 1 instead of producing `NaN`.
The graph probe pins an infinite step and the degenerate spans as finite and
positive.

`shell/common/ui/FunctionGraph.qml:88`: `raw = Infinity / 6`, the guard
`!(raw > 0)` does not fire on `Infinity`, `mag` becomes `Infinity`, `norm`
becomes `NaN`, and the result is `Infinity` rather than the documented
degenerate-span fallback of 1. The caller then computes
`Math.ceil(y0 / Infinity) = 0`, so the effect is one gridline and no crash.
Unreachable today because `yMin`/`yMax` come from FuncLib's percentile range
over samples already clipped to |y| <= 1e6. Every other degenerate span is
correct: 0 -> 1, -1000 -> 1, NaN -> 1.

*Reproduced by `src/ui-kit/Vibranium/Common/Graph/tests/component/calendar-graph-test.sh`.*

### 29. (fixed) `Ui.tint`'s and `Icons.url`'s "pending binding" guards were unreachable

**Resolved.** `Ui.tint`/`Ui.solid` no longer guard an impossible state (see 14),
and `Icons.url` documents the real contract instead of promising a pending one:
the palette always answers, so an unknown key paints the fallback and only a
missing asset returns `""`. Both ui suites pin those outcomes.

Both the same shape, one layer apart: each guards on a lookup returning
`undefined`, and each lookup answers every key - including `""` and unknown
names - from a fallback map.

- `shell/common/ui/Ui.qml:133` - `tint`/`solid` branch on
  `Theme.color(key) === undefined`; `Theme.color:47-67` returns `#000000` for
  an unknown key. (Finding 14.)
- `shell/common/theme/Icons.qml:101` and `:111` - the two "keeps the binding
  pending" guards cannot fire, so `colorKey: ""` and an unknown `accentKey`
  both yield a fully-formed data URL with the glyph painted in the `#000000`
  fallback.

Neither is a visible bug today, but both are comments promising a state the code
cannot reach, which is how a future reader wastes an afternoon.

*Reproduced by `src/ui-kit/Vibranium/Common/Ui/tests/component/ui-test.sh` and `src/ui-kit/Vibranium/Common/Ui/tests/component/ui-rest-test.sh`.*

---

# IslandHost and IconButton findings

### 30. (fixed) `IslandHost`'s first size evaluation grows instead of snapping

**Resolved.** The height Behavior is gated on a per-open `_sizedForOpen`
latch instead of on `card.opacity === 1`. The first height of each open is
applied with the Behavior disabled, so it snaps and the surface maps at its
final footprint; the card's own `onHeightChanged` arms the tween, and every
later change - including a content switch on an open host - glides. A reopen
re-arms the latch. The host suite pins the snap on the turns the grow was
measured on, plus the resize tween that follows it.

`shell/common/ui/IslandHost.qml:262-266`. The comment promises "a snap instead
of a grow: the window then maps at its final size", but the first open does not
do that.

```
show() a content declaring islandContentWidth 300 / islandContentHeight 140
  first event-loop turn:  card.height 37.9, card.opacity between 0.4 and 1
  nine turns later:       card.height 140
```

The width (which has no `Behavior`) is 300 immediately, so the card **grows
tall and narrow** while fading in - the window maps at the wrong size for the
duration of the tween. The control that proves it is the tween rather than a
bad expression: the same first open with `animationsEnabled = false` reports
height 140 and opacity 1 on the *same* turn. The `islandSelfAnimating` term of
the gate is equally ineffective on that first change; only the
`animationsEnabled` term is honoured.

A four-`Item` model with no shell code reproduces it, so this is a
`Behavior.enabled` first-change ordering effect. The comment's claim is simply
not what the code does.

*Reproduced by `shell/common/tests/component/host-button-test.sh`.*

### 31. (fixed) A runtime `margin` change does not re-park the card

`shell/common/ui/IslandHost.qml` read `margin` in both axes of `positionCard`
but had no `onMarginChanged` beside the open, anchor and barPosition triggers,
so a runtime margin change kept the previous park's offset.

```
open the island, then margin = 20 (from the Ui.s default of 8)
// expected: the card re-parks 12px further from the bar
// actual (before): card.y stayed 48 and card.x stayed 8
```

**Fixed.** `onMarginChanged: root.requestPark()` joins the other geometry
triggers, so the one-per-turn park path applies the new margin. The suite pins
the new y (60) and x (20) offsets and the re-park when the margin is restored.

*Reproduced and now verified by `shell/common/tests/component/host-button-test.sh`.*

### 32. (fixed) A slot served by a shared `Component` is never frozen

`shell/common/ui/IslandHost.qml:157-163` with `:294-309`, against the frozen
footprint contract in the header at `:89-92`.

```
show(anchorShared, compTall) then show(anchorSharedTwin, compTall)
// expected per the header: a 220x90 entry for "shared-twin"
// actual: _frozenW("shared-twin") == 0 while the open card is 220x90,
//         and once the host closes, that card settles to 0x0
```

`show()` only assigned `contentComponent` when it differed, and the `Loader`
keeps its item, so neither a content change nor a content size change fired
and `_saveFrozen` had nothing to hang off. The live card hid it; the closed
card showed it.

**Fixed.** When the component is unchanged, `show()` freezes the live size
under the new key: it is that component's own size, and it is the measurement
the two change handlers would have taken. The suite pins the twin's 220x90
footprint, the fifth store entry, and the closed card settling to 90.

*Reproduced and now verified by `shell/common/tests/component/host-button-test.sh`.*

---

# Findings from the bar-module, pass and wallpaper suites, and from the catalog and theme suites

### 33. The legacy settings monolith lacked an option four consumers read - RESOLVED

`default/vibranium/menus/settings.jsonc` was a second copy of the settings
catalog, and it did not declare `shell.osd.blockBrowsers`, which four
components read:

- `features/bar/modules/NowPlaying/NowPlaying.qml:17`
- `features/bar/modules/NowPlaying/NowPlayingIsland.qml:28`
- `features/lock/NowPlaying.qml:29`
- `services/media/MediaState.qml:48`

It was the documented fallback for a missing `_index.jsonc`
(`Settings.qml:578`), so on that path all four read `undefined`. It also
declared three options the split catalog had dropped -
`shell.statusbar.weatherMiddleClick`, `shell.volume.audioFeedback`,
`shell.volume.audioFeedbackVariant` - which nothing reads.

**Resolved.** The second copy is gone: the catalog lives in
`default/vibranium/settings/` and the stores read that directory or
nothing. A catalog that cannot be read now leaves the store with no
options and says why in the log, rather than quietly swapping in a
different option set. `Paths.settingsBundlePath` - the path the menu
opens to mean "the settings pages" - is the catalog's own
`_index.jsonc`.

*Reproduced by `shell/common/tests/contract/settings-catalog-test.sh`.*

### 34. (fixed) Ten icon names the settings catalog declares resolve to nothing

`animation`, `apps`, `blur`, `glow`, `layout`, `mouse`, `scroll`, `shadow`,
`tools`, `view-grid`.

`Icons.url()` returns `""` for an unrecognised name, so each of these rendered
as a correctly sized blank with no warning - the same silent-failure shape as
finding 3. `main.jsonc` and `utilities.jsonc` were clean, so the drift was
specific to the settings catalog: the names were plausible spellings of icons
that ship under other names.

Each now names a shipped asset: `hypr-animations`, `grid`, `hypr-blur`,
`hypr-glow`, `hypr-layout-master`, `mice`, `mice`, `hypr-shadow`, `tool`,
`grid`. The suite's missing-icon note is empty.

*Reproduced and now verified by `shell/common/tests/contract/settings-catalog-test.sh`.*

### 35. (fixed) A signal-strength tier that no input can reach

**Resolved.** The README that documented tier 0 is gone. The surviving
module comment states the reachable range - a strength below 25% still draws
the dot, so the lowest tier is 1 - and the JS suite pins tiers 1..4.

`shell/features/bar/modules/Network/Model.js:16-23` and its `README.md:26-29`
both document tier `0 = whole glyph`, but the lowest branch is `s < 0.25 -> 1`.
**No input ever returns 0**; the reachable range is 1..4. So a zero-width signal
renders as a one-tier icon rather than the documented full glyph.

*Reproduced by `shell/common/tests/unit/modules-wallpaper.test.mjs`.*

### 36. (fixed) Bluetooth section headers interleave on a mixed device list

`shell/features/bar/modules/Bluetooth/Model.js` (`sectionTitleFor`) and
(`listEntries`) both assumed a paired-then-available ordering, but
`sortDeviceRows` tiers **connected first**. Given four rows spanning both
states, the headers interleaved - one header per row rather than two.

Latent only: no caller passes one combined list (`BluetoothIsland.qml` splits
into two) and `listEntries` has no caller at all. The functions were internally
inconsistent, which is a trap for the first caller that tries.

The titles now use the sort's own tiers - `CONNECTED DEVICES`, then `PAIRED
DEVICES`, then `AVAILABLE DEVICES` - so every section is one contiguous run of
the sorted order and a header opens exactly at each tier boundary. The island's
per-section lists keep their two titles unchanged, because a split list never
contains a connected row beside an unconnected one.

*Reproduced and now verified by `shell/common/tests/unit/modules-wallpaper.test.mjs`.*

### 37. (fixed) The pass browser surfaces an empty `.git` folder

**Resolved.** One segment-anchored test - `/(^|\/)\.git(\/|$)/` - filters
the folder itself, its children and a nested repository's directory, so no
`.git` bookkeeping reaches either side of the browser.

`shell/features/pass/Model.js:72` filters a directory as
`f === ".git" || f.indexOf(".git/") === 0 || f.indexOf("/.git/") !== -1`. All
three shapes require a slash, so a `find` line reading `d a/.git` matches none
and the folder appears in the browser. Its *children* are filtered, so it reads
as an empty directory rather than being hidden.

*Reproduced by `shell/common/tests/unit/modules-wallpaper.test.mjs`.*

### 38. 125 of the 238 constructed types have never been built by any test

Under `QT_QPA_PLATFORM=offscreen` Quickshell loads **no `PanelWindow` backend at
all**, so any type that reaches a window cannot be constructed. The widest door
is `services/screenshots/Screenshots.qml:185`, which builds a `PanelWindow`
during singleton construction - and everything that touches it goes with it,
which is all of `qs.services` (18 entries) plus every feature that reads a
service.

That is one environmental fact with a very long reach, not 125 separate
problems. `shell/boot/tests/component/construction-test.sh` now attempts all 239 declared
entries and buckets the 238 constructible ones: **113 clean, 103
needs-environment, 22 declared-but-uncreatable, 0 broken**.
The `broken` bucket being empty is the load-bearing result: there is no genuine
construction failure in the tree.

The 22 uncreatable types root at 15 x `PanelWindow`, 6 x `Variants` and
1 x `WlSessionLockSurface` - the last two are C++-registered too, they are simply
never used in a position `qmllint` flags, so `shell/README.md`'s list of four is
incomplete.

*Reproduced by `shell/boot/tests/component/construction-test.sh`.*
