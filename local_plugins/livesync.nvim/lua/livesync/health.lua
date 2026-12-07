local M = {}

function M.check()
  vim.health.start("livesync.nvim")
  if vim.fn.has("nvim-0.10") == 1 then
    vim.health.ok("Neovim supports vim.system")
  else
    vim.health.error("Neovim 0.10 or newer is required")
  end
  local plugin = require("livesync")
  local opts, err = plugin.validate(false)
  if not opts then vim.health.error(err); return end
  vim.health.ok("Vault and private state/settings paths are separate")
  if vim.fn.executable(opts.cli[1]) == 1 then
    vim.health.ok("CLI executable exists (compatibility must be checked against the pinned upstream version)")
  else
    vim.health.error("CLI executable is missing; install the upstream CLI")
  end
  if vim.fn.executable(opts.node) == 1 and vim.fn.filereadable(opts.probe_script) == 1 then
    vim.health.ok("Read-only CouchDB probe is available")
  else
    vim.health.error("Node or scripts/probe.mjs is missing")
  end
  local stat = vim.uv.fs_stat(opts.settings_file)
  if stat and bit.band(stat.mode, 63) ~= 0 then
    vim.health.warn("Settings contain credentials; restrict the file to mode 0600")
  else
    vim.health.ok("Settings file is private")
  end
  vim.health.info("State: " .. plugin.status().phase)
  vim.health.info("Use :LiveSyncCheck for a read-only remote check; health checks never start replication")
end

return M
