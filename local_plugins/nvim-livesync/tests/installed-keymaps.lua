-- Run with the real user configuration. Inspect mappings without starting sync.
local ok, err = pcall(function()
  assert(vim.g.mapleader == " ", "leader must remain Space")
  local config_root = vim.fn.stdpath("config")
  local spec = dofile(vim.fs.joinpath(config_root, "lua/plugins/livesync.lua"))
  assert(spec.opts.auto_start == false, "test must not automatically start production sync")
  local expected = {
    ns = "LiveSyncStart", nx = "LiveSyncStop", nn = "LiveSyncNow", ni = "LiveSyncStatus",
    np = "LiveSyncDiff", nh = "LiveSyncDoctor", nc = "LiveSyncSettings",
  }
  for keys, command in pairs(expected) do
    local mapping = vim.fn.maparg(" " .. keys, "n", false, true)
    assert(mapping.rhs and mapping.rhs:lower() == ("<cmd>" .. command .. "<cr>"):lower(),
      "incorrect mapping for Space " .. keys .. ": " .. vim.inspect(mapping))
    assert(mapping.desc and mapping.desc ~= "", "which-key label is missing")
    assert(vim.fn.exists(":" .. command) == 2, "command not registered: " .. command)
    assert(not mapping.rhs:find("!", 1, true), "keymaps must not force-overwrite notes")
  end
  assert(vim.fn.maparg(" l", "n"):find("TempFileType", 1, true),
    "the existing Space l mapping must be preserved")
  local plugin = require("nvim_livesync")
  assert(not plugin.bridge or not plugin.bridge.proc, "mapping tests must not connect to CouchDB")
  local registered = {}
  local original_wk = package.loaded["which-key"]
  package.loaded["which-key"] = {
    setup = function() end,
    add = function(groups) registered = groups end,
  }
  local group_ok, group_err = pcall(function()
    for _, ui_spec in ipairs(dofile(vim.fs.joinpath(config_root, "lua/plugins/ui.lua"))) do
      if ui_spec[1] == "folke/which-key.nvim" then ui_spec.config() end
    end
    local found = false
    for _, group in ipairs(registered) do
      if group[1] == "<leader>n" and group.group == "笔记同步" then found = true end
    end
    assert(found, "which-key sync group is missing")
  end)
  package.loaded["which-key"] = original_wk
  assert(group_ok, group_err)
  print("LiveSync keymaps and which-key group passed")
end)
if not ok then
  vim.api.nvim_err_writeln(tostring(err))
  vim.cmd("cquit 1")
end
