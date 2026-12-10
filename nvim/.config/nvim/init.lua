-- -------------------------------------------------------------
-- Packages.
-- -------------------------------------------------------------

vim.pack.add({
  { src = "https://github.com/catppuccin/nvim", name = "catppuccin" },
  { src = "https://github.com/nvim-mini/mini.surround", version = 'stable' }
})

require("mini.surround").setup()

-- -------------------------------------------------------------
-- Neovim configuration.
-- -------------------------------------------------------------

-- Show line numbers:
vim.wo.number = true

-- Use catppuccin colorscheme:
vim.cmd.colorscheme "catppuccin-frappe"

-- Set the background color to transparent:
vim.cmd.highlight "Normal guibg=NONE"

-- Command-line autocompletion "like" Helix:
vim.o.wildmode = "noselect:lastused,full"
vim.api.nvim_create_autocmd("CmdlineChanged", {
  pattern = ":",
  callback = function() vim.fn.wildtrigger() end,
})
