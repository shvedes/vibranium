ATTENTION = "rgb(d20f39)"
RESIZE = "rgb(0a4ed6)"

hl.config({
  general = {
    col = {
      active_border = "rgba(1e66f5b3)",
      inactive_border = "rgb(b4b9c8)",
    },
  },

  decoration = {
    glow = {
      color = "rgba(1e66f5b3)",
      color_inactive = "rgb(b4b9c8)",
    },
    shadow = {
      color = "rgba(1e66f5b3)",
      color_inactive = "rgb(b4b9c8)",
    }
  },

  misc = {
    col = {
      splash = "rgb(d7dae2)",
    },
    background_color = "rgb(d7dae2)",
  },

  group = {
    col = {
      border_active = "rgba(1e66f5b3)",
      border_inactive = "rgb(a2a9bb)",
      border_locked_active = {
        colors = {
          "rgba(df8e1db3)",
          "rgba(fe640bb3)",
          "rgba(d20f39b3)",
        },
        angle = 45
      },
      border_locked_inactive = "rgba(a2a9bbb3)",
    },

    groupbar = {
      col = {
        active = "rgb(1e66f5)",
        inactive = "rgb(a2a9bb)",
        locked_active = "rgb(1e66f5)",
        locked_inactive = "rgb(a2a9bb)",
      }
    }
  }
})

-- vim:ft=lua
