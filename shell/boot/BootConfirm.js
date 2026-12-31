.pragma library

// The command the boot endpoint runs to confirm the active build. Package
// mode is recognized by the runtime layout (share + /shell), and must win
// over VIBRANIUM_NATIVE_ROOT, which a checkout environment can leave in the
// session environment when package mode takes over.
function command(nativeRoot, share, configPath, binPath) {
  var root = String(nativeRoot ?? "").replace(/\/+$/, "")
  var sharePath = String(share ?? "").replace(/\/+$/, "")
  var cfg = String(configPath ?? "").replace(/\/+$/, "")
  var bin = String(binPath ?? "/usr/bin").replace(/\/+$/, "") || "/usr/bin"
  if (sharePath !== "" && cfg === sharePath + "/shell")
    return [bin + "/vb-pkg-confirm"]
  if (root !== "")
    return [root + "/current/scripts/vb-native", "confirm"]
  return null
}
