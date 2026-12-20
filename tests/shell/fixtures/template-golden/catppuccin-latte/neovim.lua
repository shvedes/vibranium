return {
  {
    "shvedes/prism.nvim",
    priority = 1000,
    opts = {
      palette = {
        bg = "#d7dae2", -- main editor b
        bg_dim = "#c5cad5", -- dimmed areas (statusline bg, lualine c)
        bg_float = "#c5cad5", -- floating windows (pmenu, telescope, etc.)
        bg_highlight = "#b4b9c8", -- hover/selection highlights
        bg_visual = "#b4b9c8", -- visual selection
        bg_search = "#1e66f5", -- search match background

        fg = "#4c4f69", -- main foregorund
        fg_dim = "#878ba8", -- muted text (line numbers, comments)
        fg_gutter = "#5f6384", -- signcolumn/gutter foreground

        border = "#7e88a2", -- borders

        black = "#e6e9ef",
        red = "#d20f39",
        green = "#40a02b",
        yellow = "#df8e1d",
        blue = "#1e66f5",
        magenta = "#8839ef",
        cyan = "#179299",
        white = "#3f4257",
        orange = "#fe640b",

        bright_black = "#878ba8",
        bright_red = "#a20c2c",
        bright_green = "#307820",
        bright_yellow = "#b27117",
        bright_blue = "#0a4ed6",
        bright_magenta = "#6d12e3",
        bright_cyan = "#10686d",
        bright_white = "#3f4257",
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
