-- -------------------------------------------------------------
-- Packages.
-- -------------------------------------------------------------

-- Install Catppuccin themes.
vim.pack.add({
  { src = "https://github.com/catppuccin/nvim", name = "catppuccin" },
})

-- -------------------------------------------------------------
-- Neovim configuration.
-- -------------------------------------------------------------

-- Show line numbers:
vim.wo.number = true

-- Use catppuccin colorscheme:
vim.cmd.colorscheme "catppuccin-frappe"

-- Set the background color to transparent:
vim.cmd.highlight "Normal guibg=NONE"
