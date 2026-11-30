-- A touchpad swipe between workspaces reads as stutter without the workspace
-- animation; a desktop has no gesture for it to smooth. CHASSIS_TYPE comes
-- from hostnamectl via the session environment: "laptop" or "convertible"
-- have a touchpad, everything else (including a VM) does not.
local chassis = (os.getenv("CHASSIS_TYPE") or ""):lower()
local workspaceAnim = chassis == "laptop" or chassis == "convertible"

hl.curve("easeSoft", { type = "bezier", points = { { 0.18, 0.62 }, { 0.32, 1.0 } } })
hl.curve("easeFade", { type = "bezier", points = { { 0.28, 0.0 }, { 0.22, 1.0 } } })

hl.animation({ leaf = "windows", enabled = true, speed = 2.6, bezier = "easeSoft" })
hl.animation({ leaf = "windowsIn", enabled = true, speed = 2.4, bezier = "easeSoft" })
hl.animation({ leaf = "windowsOut", enabled = true, speed = 2.2, bezier = "easeFade" })
hl.animation({ leaf = "windowsMove", enabled = true, speed = 2.8, bezier = "easeSoft" })
hl.animation({ leaf = "fade", enabled = true, speed = 2.2, bezier = "easeFade" })
hl.animation({ leaf = "fadeIn", enabled = true, speed = 2.0, bezier = "easeSoft" })
hl.animation({ leaf = "fadeOut", enabled = true, speed = 1.8, bezier = "easeFade" })
hl.animation({ leaf = "fadeDim", enabled = true, speed = 1.8, bezier = "easeFade" })
hl.animation({ leaf = "layers", enabled = true, speed = 2.2, bezier = "easeSoft" })
hl.animation({ leaf = "layersIn", enabled = true, speed = 2.0, bezier = "easeSoft" })
hl.animation({ leaf = "layersOut", enabled = true, speed = 1.8, bezier = "easeFade" })
hl.animation({ leaf = "workspaces", enabled = workspaceAnim, speed = 2.4, bezier = "easeSoft" })
hl.animation({ leaf = "specialWorkspace", enabled = true, speed = 2.2, bezier = "easeSoft" })
local borderAnim = { leaf = "border", enabled = true, speed = 2.8, bezier = "easeSoft" }
hl.animation(borderAnim)
if not workspaceAnim then
  Hypr.Helpers.SkipBorderFade(borderAnim)
end
hl.animation({ leaf = "borderangle", enabled = true, speed = 3.0, bezier = "easeSoft" })
hl.animation({ leaf = "fadeSwitch", enabled = true, speed = 1.4, bezier = "easeFade" })
