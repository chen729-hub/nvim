-- 使用本机已验证的客户端；优先加载 ~/tools/nvim-livesync，不存在时自动回退到仓库内 local_plugins/nvim-livesync。
-- 服务器与连接信息持久化保存在 ~/.config/nvim/livesync.json（由 Git 忽略，可通过 <leader>nc 设置面板编辑）。
local settings = require("config.local_settings")
local vault = settings.vault_path
local config_file = vim.fs.joinpath(vim.fn.stdpath("config"), "livesync.json")

local function plugin_dir(name)
  local external = vim.fn.expand("~/tools/" .. name)
  if vim.fn.isdirectory(external) == 1 then return external end
  return vim.fs.joinpath(vim.fn.stdpath("config"), "local_plugins", name)
end

return {
  dir = plugin_dir("nvim-livesync"),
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
    config_file = config_file,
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
