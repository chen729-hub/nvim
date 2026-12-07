if vim.g.loaded_nvim_livesync == 1 then
  return
end
vim.g.loaded_nvim_livesync = 1

require("nvim_livesync")._bootstrap()

