# 0006 — Test seams, selectors, accessibility and i18n

**Status:** Accepted (Phase 0, 2026-12-30)

## Context

`src/ui-kit/Vibranium/Common/Context/TestHost.qml` is a singleton component-test
injection surface read only through `VbContext.testHost`; every field defaults
to empty/null. Twelve `*UnitHooks.qml` files exist across `shell/common`,
`shell/boot`, `shell/features` and `shell/services`; they are loaded by the
generated `shell/boot/generated/**` handlers through `Qt.createComponent` and
supply readiness/teardown hooks for production boot. Tracked product source
currently has 1,102 `objectName` and 231 `Accessible.*` occurrences, and zero
`qsTr(`/`tr(` calls. `data/system/install/post-install/20-systemd.sh` masks the
`at-spi-dbus-bus` user service for every user, which conflicts with any test
selector strategy that depends on the AT-SPI daemon.

## Decision

1. **`TestHost.qml` stays shipped in production QML for now.** It remains an
   inert injection surface in `Vibranium.Common.Context`: empty/null defaults,
   `reset()` for tests, no side effects, and production behavior identical
   when unset. Production code must not require `testHost` for correctness.
   It is the seam for the Text Editor pilot and component tests; if it later
   needs production behavior, mutable global state, or a second injection
   surface, it must be build-gated out of the production module by a new
   decision rather than growing in place.
2. **`*UnitHooks.qml` stay shipped.** They are production boot contracts
   despite the name: generated floor/services/features/bar/demand handlers
   load them lazily for `resolve`/`ready`/`teardown`. They must stay inert
   (singleton references inside functions only, no bindings or side effects),
   stay source-owned by their containing module manifest, and keep the
   existing hook-inertness contract tests. They are not test-only files to
   remove in a packaging pass.
3. **Selectors are stable public API.** Component/behavior tests find
   elements only by documented `objectName` and/or accessible role/name
   (`Accessible.role`, `Accessible.name`), not by private indexes, sibling
   chains, screen coordinates or undocumented internal IDs. Changing or
   removing a documented selector is a selector-API change: search consumers,
   update tests/docs, and record the reverse-dependency review in the change.
   New interactive UI gets a stable `objectName` and accessible role/name
   where Qt provides them; selectors are identifiers, not localized prose.
4. **Tests do not use AT-SPI.** Assertions read the in-process QML object tree
   and properties in offscreen component tests; no test requires an AT-SPI
   bus or screen reader. The `at-spi-dbus-bus` mask in
   `data/system/install/post-install/20-systemd.sh` (`masked_user_services`) remains in
   place through Phase 0 and the pilot; removing it is a separate accessibility
   decision, not a test-enablement change. Test enablement must work with the
   mask regardless.
5. **English-only, no i18n wrappers.** The UI stays English-only for this
   phase: no `qsTr`/`tr` calls or translation catalogs are added
   opportunistically, and tests assert stable identifiers/English labels where
   a string must be checked. Full accessibility support (screen-reader
   semantics, translated strings, AT-SPI) is a separate project requiring its
   own decision and test strategy.
6. **Screenshot policy stays:** UI-kit reference screenshots only; no
   full-window app screenshots.

## Consequences

- M8's pilot can use `TestHost` and component seams immediately without a
  build-gating refactor; unit hooks remain production boot code and their
  inertness is test-enforced.
- Selector changes become reviewable API changes; tests stay independent of
  the masked AT-SPI service.
