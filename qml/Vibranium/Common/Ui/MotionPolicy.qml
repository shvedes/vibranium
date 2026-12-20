pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Context 1.0

QtObject {
  id: root

  // Singleton-split delegation. QML singletons are per-module, so this file
  // exists twice at runtime: qs.common MotionPolicy (the shell's, via the
  // shell/common/motion symlink) and Vibranium.Common.Ui MotionPolicy (the
  // moved components'). Probes and Menu.debugAnims write the qs.common one;
  // moved components read this one. ContextBinding stores the qs.common
  // instance in VbContext.motion, so when a DIFFERENT motion object carrying
  // the debug props is bound there, mirror its props; when unbound (the
  // VbContext stub has no debugDisabled), or when this instance IS the bound
  // one, fall back to local storage. The bound delegate's props are real
  // booleans, unlike the hyprland lookup below which may answer undefined.
  readonly property var _boundMotion: {
    const m = VbContext.motion
    return m && m !== root && "debugDisabled" in m ? m : null
  }
  property bool _localDebugDisabled: false
  property bool _localDebugForceOn: false

  // A live-suite override: the live trace suite needs a second pass with every
  // tween collapsed, and writing the user's Hyprland config from a test is
  // not acceptable. The default keeps the setting as the only source.
  // Caveat: an imperative write to a delegated (Common.Ui) instance breaks
  // this binding and diverges from the bound instance - write the bound
  // qs.common MotionPolicy (VbContext.motion), as probes and Menu do.
  property bool debugDisabled: root._boundMotion
    ? root._boundMotion.debugDisabled : root._localDebugDisabled
  property bool debugForceOn: root._boundMotion
    ? root._boundMotion.debugForceOn : root._localDebugForceOn
  // The animations flag, bound vs unbound. A bound hyprland store (the
  // shell's HyprlandSettings, which carries a `ready` property the
  // VbContext stub does not) answers real booleans in a live shell, and
  // only an explicit true is on: an absent flag in an isolated config
  // reads off, as this policy behaved before the Ui move. An unbound
  // context (plain-host stub) answers undefined, which reads as on -
  // the plain-host default - while an explicit false still turns every
  // tween off.
  readonly property bool enabled: {
    if (root.debugForceOn) return true
    if (root.debugDisabled) return false
    const hyprland = VbContext.hyprland
    const v = hyprland.value("hypr.animations.enabled")
    return "ready" in hyprland ? v === true : v !== false
  }

  // The user's shell motion pace: a multiplier over every requested duration,
  // independent of the on/off switch above. Fast shortens, Slow lengthens,
  // anything else keeps the designed rhythm. The setting lives on General >
  // Menus; it is read here because every duration token in Ui goes through
  // this policy.
  readonly property real speedScale: {
    const v = VbContext.settings.value("shell.menu.animationSpeed")
    return v === "fast" ? 0.6 : v === "slow" ? 1.6 : 1
  }

  // A base duration on that pace, before the on/off gate. Ui's duration
  // tokens are declared through this, so one setting reaches menus,
  // dropdowns, islands, pickers, notifications, apps and the lockscreen.
  // Zero stays zero.
  function scaled(ms) {
    const v = Number(ms)
    if (!(v > 0)) return 0
    return Math.round(v * root.speedScale)
  }

  // The one place that turns an already-paced duration into a runnable one. A
  // NumberAnimation has no `enabled` member to switch off, so a primitive
  // that wants to honor the policy from the inside has to carry the gate in
  // its duration, and 0 is the only value that ends the tween in the tick it
  // starts - the same landing the Behavior applies when it is disabled, so
  // the value still arrives and only the motion is gone.
  //
  // A consumer that assigns `duration:` on an instance replaces the binding
  // this call produced, so such a site has to gate its Behavior with
  // `enabled: MotionPolicy.enabled` instead.
  //
  // Every duration in the shell passes through here, so this is the cheapest
  // place to answer "are animations on at all": one line per tween carrying
  // both what was asked for and what was granted, and a granted 0 is the
  // policy doing its job rather than a missing line. The site is gated
  // because a duration binding re-evaluates on every construction of every
  // animation, which is per frame for anything a tween is re-aiming.
  //
  // Pacing is deliberately NOT applied here: Ui tokens arrive already paced
  // through scaled, so multiplying again would square the user's choice.
  // A site carrying a raw literal asks scaled for its base duration.
  function duration(ms) {
    return root.enabled ? ms : 0
  }
}
