ATTENTION = "rgb(ff5555)"
RESIZE = "rgb(dbc3fc)"

hl.config({
  general = {
    col = {
      active_border = "rgba(bd93f9b3)",
      inactive_border = "rgb(424559)",
    },
  },

  decoration = {
    glow = {
      color = "rgba(bd93f9b3)",
      color_inactive = "rgb(424559)",
    },
    shadow = {
      color = "rgba(bd93f9b3)",
      color_inactive = "rgb(424559)",
    }
  },

  misc = {
    col = {
      splash = "rgb(282a36)",
    },
    background_color = "rgb(282a36)",
  },

  group = {
    col = {
      border_active = "rgba(bd93f9b3)",
      border_inactive = "rgb(4f536b)",
      border_locked_active = {
        colors = {
          "rgba(f1fa8cb3)",
          "rgba(ffb86cb3)",
          "rgba(ff5555b3)",
        },
        angle = 45
      },
      border_locked_inactive = "rgba(4f536bb3)",
    },

    groupbar = {
      col = {
        active = "rgb(bd93f9)",
        inactive = "rgb(4f536b)",
        locked_active = "rgb(bd93f9)",
        locked_inactive = "rgb(4f536b)",
      }
    }
  }
})

-- vim:ft=lua
