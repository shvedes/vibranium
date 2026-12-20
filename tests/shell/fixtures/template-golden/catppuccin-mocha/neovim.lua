return {
  {
    "shvedes/prism.nvim",
    priority = 1000,
    opts = {
      palette = {
        bg = "#1e1e2e", -- main editor b
        bg_dim = "#2a2a41", -- dimmed areas (statusline bg, lualine c)
        bg_float = "#2a2a41", -- floating windows (pmenu, telescope, etc.)
        bg_highlight = "#363653", -- hover/selection highlights
        bg_visual = "#363653", -- visual selection
        bg_search = "#cba6f7", -- search match background

        fg = "#cdd6f4", -- main foregorund
        fg_dim = "#6984de", -- muted text (line numbers, comments)
        fg_gutter = "#2d52cd", -- signcolumn/gutter foreground

        border = "#5a5a8b", -- borders

        black = "#252535",
        red = "#f38ba8",
        green = "#a6e3a1",
        yellow = "#f9e2af",
        blue = "#89b4fa",
        magenta = "#cba6f7",
        cyan = "#94e2d5",
        white = "#e6ebfa",
        orange = "#eba0ac",

        bright_black = "#6984de",
        bright_red = "#f8b9cb",
        bright_green = "#cbefc8",
        bright_yellow = "#fdf3de",
        bright_blue = "#bad3fc",
        bright_magenta = "#e6d5fb",
        bright_cyan = "#bcede5",
        bright_white = "#e6ebfa",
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
