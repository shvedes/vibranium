-- A touchpad swipe between workspaces reads as stutter without the workspace
-- animation; a desktop has no gesture for it to smooth. CHASSIS_TYPE comes
-- from hostnamectl via the session environment: "laptop" or "convertible"
-- have a touchpad, everything else (including a VM) does not.
local chassis = (os.getenv("CHASSIS_TYPE") or ""):lower()
local workspaceAnim = chassis == "laptop" or chassis == "convertible"

hl.curve("easeOutQuint", { type = "bezier", points = { { 0.23, 1 }, { 0.32, 1 } } })
hl.curve("easeInOutCubic", { type = "bezier", points = { { 0.65, 0.05 }, { 0.36, 1 } } })
hl.curve("linear", { type = "bezier", points = { { 0, 0 }, { 1, 1 } } })
hl.curve("almostLinear", { type = "bezier", points = { { 0.5, 0.5 }, { 0.75, 1 } } })
hl.curve("quick", { type = "bezier", points = { { 0.1, 0 }, { 0.0, 1 } } })
hl.curve("easy", { type = "spring", mass = 1, stiffness = 71.2633, dampening = 15.8273644 })
hl.curve("hobbyist", { type = "spring", mass = 1, stiffness = 150, dampening = 20 })
hl.curve("cat", { type = "spring", mass = 1, stiffness = 200, dampening = 20 })

hl.animation({ leaf = "global", enabled = true, speed = 1, bezier = "default" })
local borderAnim = { leaf = "border", enabled = true, speed = 2, bezier = "almostLinear" }
hl.animation(borderAnim)
hl.animation({ leaf = "windows", enabled = true, speed = 5, spring = "cat", style = "slide" })
hl.animation({ leaf = "windowsIn", enabled = true, speed = 5, spring = "cat", style = "slide" })
hl.animation({ leaf = "windowsOut", enabled = true, speed = 5, bezier = "easeOutQuint", style = "slide bottom" })
hl.animation({ leaf = "windowsMove", enabled = true, speed = 5, spring = "hobbyist" })
hl.animation({ leaf = "fadeIn", enabled = true, speed = 0.865, bezier = "almostLinear" })
hl.animation({ leaf = "fadeOut", enabled = true, speed = 0.73, bezier = "almostLinear" })
hl.animation({ leaf = "fade", enabled = true, speed = 1.515, bezier = "quick" })
hl.animation({ leaf = "fadeLayersIn", enabled = true, speed = 0.695, bezier = "almostLinear" })
hl.animation({ leaf = "fadeLayersOut", enabled = true, speed = 0.695, bezier = "almostLinear" })
hl.animation({ leaf = "workspaces", enabled = workspaceAnim, speed = 3, spring = "hobbyist", style = "slidevert" })
if not workspaceAnim then
  Hypr.Helpers.SkipBorderFade(borderAnim)
end
hl.animation({ leaf = "zoomFactor", enabled = true, speed = 4, bezier = "quick" })
