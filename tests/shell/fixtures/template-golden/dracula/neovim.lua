return {
  {
    "shvedes/prism.nvim",
    priority = 1000,
    opts = {
      palette = {
        bg = "#282a36", -- main editor b
        bg_dim = "#353848", -- dimmed areas (statusline bg, lualine c)
        bg_float = "#353848", -- floating windows (pmenu, telescope, etc.)
        bg_highlight = "#424559", -- hover/selection highlights
        bg_visual = "#424559", -- visual selection
        bg_search = "#bd93f9", -- search match background

        fg = "#f8f8f2", -- main foregorund
        fg_dim = "#cdcda2", -- muted text (line numbers, comments)
        fg_gutter = "#b2b271", -- signcolumn/gutter foreground

        border = "#696e8e", -- borders

        black = "#2f313d",
        red = "#ff5555",
        green = "#50fa7b",
        yellow = "#f1fa8c",
        blue = "#6ba7ff",
        magenta = "#bd93f9",
        cyan = "#8be9fd",
        white = "#ffffff",
        orange = "#ffb86c",

        bright_black = "#cdcda2",
        bright_red = "#ff8888",
        bright_green = "#82fba0",
        bright_yellow = "#f7fcbd",
        bright_blue = "#9ec5ff",
        bright_magenta = "#dbc3fc",
        bright_cyan = "#bdf3fe",
        bright_white = "#ffffff",
      },
      transparent = true,
    },
    config = function(_, opts)
      require("prism").setup(opts)
      vim.cmd.colorscheme("prism")
    end,
  },
  {
    "LazyVim/LazyVim",
    opts = {
      colorscheme = "prism",
    },
  },
}

-- vim:ft=lua
