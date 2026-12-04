pragma Singleton
pragma ComponentBehavior: Bound

import Quickshell
import qs.common

Singleton {
  id: root

  // A live-suite override: the live trace suite needs a second pass with every
  // tween collapsed, and writing the user's Hyprland config from a test is
  // not acceptable. The default keeps the setting as the only source.
  property bool debugDisabled: false
  property bool debugForceOn: false
  readonly property bool enabled: debugForceOn || (!debugDisabled
    && HyprlandSettings.value("hypr.animations.enabled") === true)

  // The user's shell motion pace: a multiplier over every requested duration,
  // independent of the on/off switch above. Fast shortens, Slow lengthens,
  // anything else keeps the designed rhythm. The setting lives on General >
  // Menus; it is read here because every duration token in Ui goes through
  // this policy.
  readonly property real speedScale: {
    const v = Settings.value("shell.menu.animationSpeed")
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
  // through scaled(), so multiplying again would square the user's choice.
  // A site carrying a raw literal asks scaled() for its base duration.
  function duration(ms) {
    return root.enabled ? ms : 0
  }
}
