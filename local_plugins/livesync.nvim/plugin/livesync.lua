if vim.g.loaded_livesync_nvim then return end
vim.g.loaded_livesync_nvim = true
require("livesync").commands()
