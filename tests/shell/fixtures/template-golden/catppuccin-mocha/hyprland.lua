ATTENTION = "rgb(f38ba8)"
RESIZE = "rgb(e6d5fb)"

hl.config({
  general = {
    col = {
      active_border = "rgba(cba6f7b3)",
      inactive_border = "rgb(363653)",
    },
  },

  decoration = {
    glow = {
      color = "rgba(cba6f7b3)",
      color_inactive = "rgb(363653)",
    },
    shadow = {
      color = "rgba(cba6f7b3)",
      color_inactive = "rgb(363653)",
    }
  },

  misc = {
    col = {
      splash = "rgb(1e1e2e)",
    },
    background_color = "rgb(1e1e2e)",
  },

  group = {
    col = {
      border_active = "rgba(cba6f7b3)",
      border_inactive = "rgb(424266)",
      border_locked_active = {
        colors = {
          "rgba(f9e2afb3)",
          "rgba(eba0acb3)",
          "rgba(f38ba8b3)",
        },
        angle = 45
      },
      border_locked_inactive = "rgba(424266b3)",
    },

    groupbar = {
      col = {
        active = "rgb(cba6f7)",
        inactive = "rgb(424266)",
        locked_active = "rgb(cba6f7)",
        locked_inactive = "rgb(424266)",
      }
    }
  }
})

-- vim:ft=lua
