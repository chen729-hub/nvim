-- 插件源码统一位于 ~/.config/nvim/local_plugins/nvim-livesync。
-- 服务器与连接信息持久化保存在 ~/.config/nvim/livesync.json（由 Git 忽略，按 <leader>nc 打开设置面板）。
local config_dir = vim.fn.stdpath("config")
local settings = require("config.local_settings")
local vault = settings.vault_path

return {
  dir = vim.fs.joinpath(config_dir, "local_plugins", "nvim-livesync"),
  name = "nvim-livesync",
  main = "nvim_livesync",
  lazy = false,
  build = "npm ci --omit=dev",
  keys = {
    { "<leader>ns", "<cmd>LiveSyncStart<cr>", desc = "启动同步" },
    { "<leader>nx", "<cmd>LiveSyncStop<cr>", desc = "停止同步" },
    { "<leader>nn", "<cmd>LiveSyncNow<cr>", desc = "立即同步整个笔记库" },
    { "<leader>ni", "<cmd>LiveSyncStatus<cr>", desc = "查看同步状态" },
    { "<leader>np", "<cmd>LiveSyncDiff<cr>", desc = "本地与远端差异面板" },
    { "<leader>nh", "<cmd>LiveSyncDoctor<cr>", desc = "连接诊断" },
    { "<leader>nc", "<cmd>LiveSyncSettings<cr>", desc = "连接与服务器设置面板" },
  },
  opts = {
    auto_start = false,
    config_file = vim.fs.joinpath(config_dir, "livesync.json"),
    vault_path = vault,
    state_dir = vault and (vim.fn.stdpath("state") .. "/nvim-livesync/main-vault") or nil,
    connection = {
      source = "obsidian_data",
      data_path = vault and vim.fs.joinpath(vault, ".obsidian", "plugins", "obsidian-livesync", "data.json") or nil,
      resolve_ip = settings.livesync_resolve_ip,
    },
    sync = {
      initial = "safe",
      remote_delete = "trash",
      exclude = {
        ".git/**", ".obsidian/**", ".trash/**", ".nvim-livesync/**",
        "Session.vim", "Session.vim.*", "main.shada", "main.shada.*",
      },
    },
  },
}
