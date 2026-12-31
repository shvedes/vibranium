# Shell guidance

## Scope

The repository-wide guide is `AGENTS.md` at the repository root. These rules apply to `shell/` and its descendants. Follow more specific instructions in nested directories. This is a Quickshell/QML desktop shell: preserve reactive behavior, correct ownership, responsive interaction and compositor contracts. Inspect the existing implementation and shared primitives before introducing new ones. Paths below are relative to the repository root.

## Core rules

- Give every fact one authoritative owner. Route inputs through named actions that validate and change that owner's state. Bind presentation to current state and live geometry.
- Prefer shared mechanisms for identical behavior; do not duplicate rules across input paths, surfaces or operation types. Preserve genuinely different responsibilities rather than forcing them into a generic abstraction.
- **Never synchronize dependent UI animations with timers, guessed delays or matching durations.** Use one shared animated progress value, live geometry bindings or actual completion edges.
- Advance asynchronous sequences on actual readiness or completion edges, not guessed delays. Retire superseded requests before they can affect the UI.
- Treat intermediate animation frames, interrupted transitions, disabled motion and object destruction as normal execution paths, not exceptions.
- Keep changes focused. Reuse existing contracts and primitives; do not introduce parallel state stores, animation frameworks or focus managers without a demonstrated need.

## State and actions

Choose the owner according to the kind of state:

| State | Owner |
| --- | --- |
| Persisted intent | Settings or feature state store |
| External facts (playback, workspaces, outputs) | Observing service |
| Interaction (open request, selection, drag, pending focus) | Surface or interaction controller |
| Presentation (opacity, offset, clip, highlight) | Rendering component |
| Cross-surface geometry | Small shared contract with one publisher per fact |

- Keep dependency chains readable from bindings. Do not copy derived state into independently writable properties unless a documented lifecycle requires it.
- Publish observable properties or replacement values. Do not rely on mutating nested fields of object-valued QML properties to notify consumers.
- Route keyboard, pointer, menu and IPC inputs expressing the same intent through the same action. Entry points may adapt arguments and reply formats; they must not implement separate business rules.
- Read-only queries must not construct UI, change focus or trigger interaction side effects.
- Use `shell/common/state/DesktopLayoutState.qml` for existing cross-surface layout contracts. Consumers should depend on published geometry, not another feature's implementation.

## Motion and geometry

**Mandatory: do not use timers to synchronize UI animations.** This includes delaying a second animation until the first is expected to finish, coordinating parent and child tweens by matching durations, and using elapsed time to guess when geometry or presentation has settled. These approaches break under interruption, reversal, frame delays, easing differences and disabled motion.

- If visuals must agree on every frame, animate one authoritative progress property and bind every dependent visual to it.
- If a host must follow animated content, bind to the content's actual live geometry; do not start a second tween to chase it.
- If a discrete action must follow an animation, advance on its actual completion or phase edge, including the no-animation path.
- Fix existing timer-based synchronization at its source when working on affected behavior; do not add another delay to compensate for drift.

**Exclusions:** Independent animations are legitimate when they have no shared frame contract. Imperative actions are legitimate for discrete state changes, lifecycle transitions and side effects. Timers are legitimate for real delays such as debounce and grace periods, or documented fallbacks when a producer lacks a completion signal. None of these exclusions permits using timers as a substitute for reactive animation synchronization.

Choose the mechanism based on the synchronization requirement:

| Requirement | Mechanism |
| --- | --- |
| Visuals must agree on every frame | One animated progress value; derive all visuals from it |
| Parent or neighbor follows moving content | Bind to the content's live geometry |
| Work depends on another operation | Readiness or completion edge |
| Effects are genuinely independent | Local clocks using shared motion policy |

- Equal durations do not guarantee synchronized frames. Do not use parallel tweens to approximate a shared progress contract.
- Use `src/ui-kit/Vibranium/Common/Ui/MotionPolicy.qml`, shared `Ui` duration tokens and existing primitives such as `src/ui-kit/Vibranium/Common/Ui/Glide.qml` and `src/ui-kit/Vibranium/Common/Ui/ColorAnim.qml`. Verify that snapping to the final value also completes actions and releases waiters.
- Keep discrete state changes on explicit phase boundaries; derive continuous presentation from progress.
- A host must follow self-animating content rather than animate its already animated dimensions again. Derive frames and clipping viewports from the same measured region.
- Distinguish content-space, local and screen-space coordinates. Use typed QML properties for structured values (e.g. `color` when interpolating channels).
- Break binding feedback loops by separating source measurements from derived layout. If a latch is necessary, document its owner, the dependency it breaks, its set edge and its clear condition.

## Windows and compositor contracts

- Distinguish the layer-shell window from its rendered content. Anchors, exclusive zones, input regions and keyboard mode must reflect the actual surface contract.
- Animate inside a stable window when compositor geometry need not change. Avoid compositor updates on every frame when a settled public footprint is sufficient.
- Publish only the geometry consumers need. Distinguish live content geometry from settled cross-surface clearance.
- Use the current screen set for per-output windows. Handle output removal and replacement explicitly.

## Readiness, requests and focus

- Wait for the observable prerequisite: Loader readiness, model count or extent change, transition completion, or actual focus grant. Check current state when arming a wait so an already-fired edge is not missed.
- Timers are for real delays (debounce, grace periods) or documented fallbacks when a producer can finish without a signal. Do not use arbitrary timers to guess readiness. `Qt.callLater` may coalesce work or move it outside a binding turn; it is not proof of readiness.
- Give deferred work an identity. Before committing a result, verify request generation, owner and live prerequisites. Invalidate on close, replacement, unload or output loss. Reuse `src/ui-kit/Vibranium/Common/Core/request/RequestGate.qml` where appropriate.
- Distinguish requesting focus from receiving the compositor's keyboard grant. Use existing `src/ui-kit/Vibranium/Common/Ui/PanelFocus.qml` and `shell/common/bus/SurfaceClaim.qml` contracts. A stale close must release only its own claim.
- Preserve selection and scroll intent by stable item ID (and offset where needed), not stale indices. Resolve against the adopted model and wait for live row geometry when necessary. Prefer a temporary empty selection to highlighting the wrong item.

## Object and model lifetimes

- Decide visibility and lifetime independently. Keep a warm popup alive when reopening must preserve state; unload heavy feature UI when appropriate. Keep settings and command ownership available to enable an unloaded feature.
- Gate cold component graphs through URL loading. Use ordinary instances for unloadable trees; statically named inline components can load dependencies even without instantiation.
- Supply required properties during construction so bindings and completion handlers receive consistent inputs.
- On close, unload or output removal, retire requests and release owned subscriptions, timers, claims and published geometry. Use owner identity when replacement can precede destruction. Stable services may outlive views if they serve other consumers.
- Preserve delegate identity across reorder, resize and unrelated settings changes. Prefer incremental model changes where supported. Separate stable membership from changing geometry when appropriate.
- Keep hot-path bindings cheap. Avoid per-frame allocations, process launches and redundant publications.

## Existing patterns to inspect

Use these as implementation references, not as instructions to copy code blindly. Confirm current APIs before editing.

| Pattern | Reference |
| --- | --- |
| Shared transition progress | `shell/features/wallpaper/WallpaperView.qml` (`transProgress`) |
| Independent slide and shared glyph fade | `shell/features/bar/CollapsibleSlot.qml` |
| Discrete handoff on a phase edge | `shell/features/menu/MenuPanel.qml` (`handoff`) |
| Host follows live child geometry | `shell/common/ui/IslandHost.qml`, `src/ui-kit/Vibranium/Common/Ui/SlotGrowth.js`, `src/ui-kit/Vibranium/Common/Ui/DropdownSlot.qml` |
| Stable window with animated content | `shell/features/privacy/PrivacyOverlay.qml` |
| Cross-surface clearance | `shell/common/state/DesktopLayoutState.qml`, `shell/features/notifications/NotificationsView.qml` |
| Stale asynchronous result protection | `src/ui-kit/Vibranium/Common/Core/request/RequestGate.qml`, `shell/features/bar/modules/ColorPicker/ColorPicker.qml` |
| Model adoption and scroll restoration | `shell/features/menu/MenuPanel.qml` (`whenSettled`), `src/ui-kit/Vibranium/Common/Ui/List.qml` (`keepRow`, `pursue`) |
| Stable delegates with separate geometry | `shell/features/bar/Zone.qml` |

## Working and verification procedure

Before editing, trace the input to the authoritative state write and every visible result. Identify duplicate writers, timing assumptions, shared primitives and the lifetime of pending work. For a bug during motion, identify the invariant that must hold on every frame, not just at endpoints.

When implementing, fix the owning mechanism rather than patching each consumer. Keep existing public contracts intact unless changing them is necessary for the task; inspect affected consumers when a contract changes.

Select verification according to the behavior:

- Pure tests: arithmetic, projections and state logic.
- Offscreen Quickshell: construction, bindings, model changes and intermediate frame values. Inspect `shell/boot/tests/component/construction-test.sh` and `shell/features/bar/tests/component/bar-pill-frames-test.sh` for existing patterns.
- Real compositor: layer mapping, keyboard grants, exclusive space, input regions and screen hotplug. Offscreen tests alone cannot establish these behaviors.
- Performance traces: distinguish type loading, delegate construction and service startup from frame binding churn or repeated compositor updates. Measure before adding speculative optimizations.

Exercise relevant interruption cases: reversed motion, replacement requests or models, disabled animations, closing during loading, output removal and overlapping old/new instances. Verify stale callbacks cannot change current state or release another owner's resources.

In the final report, identify the changed ownership or contract, the tests actually run and any unverified behavior. Do not claim compositor behavior or performance improvements based solely on static inspection.
