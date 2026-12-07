-- Run: nvim --clean --headless -l tests/frontend.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
local plugin = require("livesync")
local uv = vim.uv
local tmp = vim.fn.tempname() .. " space"
local vault, db, settings = tmp .. "/vault notes", tmp .. "/state db", tmp .. "/private.json"
vim.fn.mkdir(vault, "p")
local errors = {}
vim.notify = function(message, level) errors[#errors + 1] = { message, level } end
local config = {
  couchDB_URI = "https://example.invalid",
  couchDB_USER = "fixture-user",
  couchDB_PASSWORD = "fixture-secret-do-not-log",
  couchDB_DBNAME = "fixture-db",
  encrypt = true,
  passphrase = "fixture-encryption-secret",
  isConfigured = true,
}
local function save_settings()
  vim.fn.writefile({ vim.json.encode(config) }, settings)
  uv.fs_chmod(settings, 384)
end
save_settings()
local opts = {
  cli = { "python", root .. "/tests/fake-cli.py" },
  vault = vault, database_dir = db, settings_file = settings,
  refresh_ms = 10000, stop_timeout_ms = 1000,
}
local function wait_for(test, message)
  assert(vim.wait(4000, test, 10), message or vim.inspect(plugin.status()))
end
local function stopped()
  plugin.stop()
  wait_for(function() return plugin.status().pid == nil end, "child did not stop")
  assert(plugin.status().phase == "stopped")
  assert(vim.fn.filereadable(db .. "/.nvim-livesync.lock") == 0, "lock was not released")
end
local function pass(message) print("PASS: " .. message) end

local ok, failure = xpcall(function()
  plugin.setup(opts)
  plugin.commands()
  plugin.commands()
  assert(vim.fn.exists(":LiveSyncStart") == 2)
  uv.fs_chmod(settings, 420)
  local public_opts, public_error = plugin.validate(false)
  assert(not public_opts and public_error:find("chmod 600", 1, true))
  uv.fs_chmod(settings, 384)
  for _, invalid_uri in ipairs({ "https://user:password@example.invalid", "http://example.invalid", "https://example.invalid/?token=x" }) do
    config.couchDB_URI = invalid_uri
    save_settings()
    assert(not plugin.validate(false), "unsafe CouchDB URL accepted")
  end
  config.couchDB_URI = "https://example.invalid"
  save_settings()
  assert(plugin.status().phase == "stopped" and plugin.status().pid == nil)
  assert(vim.fn.exists(":LiveSyncStart") == 2)
  assert(vim.fn.exists(":LiveSyncCheck") == 2)
  assert(plugin.start())
  assert(not plugin.start(), "duplicate daemon accepted")
  wait_for(function() return table.concat(plugin.logs(), "\n"):find("ready", 1, true) end)
  assert(not plugin.info(), "metadata access opened a second LevelDB writer")
  local argv = vim.json.decode(table.concat(vim.fn.readfile(db .. "/test-argv.json")))
  assert(argv[1] == db and argv[3] == settings and argv[5] == vault and argv[6] == "daemon")
  local logs = table.concat(plugin.logs(), "\n")
  assert(not logs:find(config.couchDB_PASSWORD, 1, true))
  assert(not logs:find(config.passphrase, 1, true))
  assert(not logs:find("fixture-token-not-in-settings", 1, true))
  assert(logs:find("[REDACTED]", 1, true))
  stopped()
  pass("argv preserves spaces; secrets split across stdout chunks are redacted; start/stop is exclusive")

  vim.fn.writefile({ "another-process-owner" }, db .. "/.nvim-livesync.lock")
  assert(not plugin.start(), "existing cross-process lock ignored")
  assert(vim.fn.readfile(db .. "/.nvim-livesync.lock")[1] == "another-process-owner")
  uv.fs_unlink(db .. "/.nvim-livesync.lock")
  pass("a different process's lock is preserved")

  config.fixture_fail = true
  save_settings()
  assert(plugin.start())
  wait_for(function() return plugin.status().phase == "failed" end)
  assert(plugin.status().last_exit.code == 7)
  assert(vim.fn.filereadable(db .. "/.nvim-livesync.lock") == 0)
  config.fixture_fail = nil
  save_settings()
  pass("failed engine exits are reported and ownership is released")

  local note = vault .. "/note.md"
  vim.fn.writefile({ "original" }, note)
  vim.cmd.edit(vim.fn.fnameescape(note))
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "edited" })
  assert(not plugin.start(), "modified buffer accepted")
  vim.cmd.write()
  assert(plugin.start())
  wait_for(function() return plugin.status().phase == "running" end)
  local old_pid = plugin.status().pid
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "saved while shutdown is pending" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
  assert(plugin.status().phase == "stopping" or plugin.status().phase == "paused")
  vim.cmd.write()
  wait_for(function() return plugin.status().phase == "running" and plugin.status().pid ~= old_pid end)
  pass("dirty buffers block start; editing pauses the engine and a save resumes after shutdown")

  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved local edit" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
  wait_for(function() return plugin.status().phase == "paused" end)
  vim.fn.writefile({ "external remote edit" }, note)
  local saved, save_error = pcall(vim.cmd.write)
  assert(not saved and tostring(save_error):find("changed on disk", 1, true), tostring(save_error))
  assert(vim.fn.readfile(note)[1] == "external remote edit", "remote disk content was overwritten")
  assert(vim.bo[buf].modified)
  assert(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "unsaved local edit")
  stopped()
  vim.cmd("edit!")
  assert(plugin.status().phase == "stopped", "explicit stop resumed itself")
  pass("disk hash guard preserves remote disk data and unsaved local content; explicit stop stays stopped")

  plugin.setup(vim.tbl_extend("force", opts, { database_dir = vault .. "/state" }))
  assert(not plugin.validate(false), "state inside vault accepted")
  local link = tmp .. "/state-link"
  assert(uv.fs_symlink(vault, link))
  plugin.setup(vim.tbl_extend("force", opts, { database_dir = link .. "/state" }))
  assert(not plugin.validate(false), "symlinked state inside vault accepted")
  plugin.setup(opts)
  pass("state/credential sync-scope boundaries include symlink resolution")

  assert(plugin.info())
  wait_for(function() return plugin.status().pid == nil end)
  assert(table.concat(plugin.logs(), "\n"):find("metadata for note.md", 1, true))
  vim.api.nvim_set_current_buf(buf)
  local probe = tmp .. "/probe.mjs"
  vim.fn.writefile({ 'console.log(JSON.stringify({ok: true, writes: 0}));' }, probe)
  plugin.setup(vim.tbl_extend("force", opts, { probe_script = probe }))
  assert(plugin.check())
  wait_for(function() return table.concat(plugin.logs(), "\n"):find("Read-only connection check exited with code 0", 1, true) end)
  assert(plugin.status().phase == "stopped" and plugin.status().pid == nil)
  pass("metadata and read-only checks use separate commands; checks do not start daemon")
end, debug.traceback)
plugin.stop()
vim.wait(2000, function() return plugin.status().pid == nil end)
if ok then
  vim.fn.delete(tmp, "rf")
  print("Frontend tests passed; these tests use a fake CLI and do not prove CouchDB compatibility.")
  vim.cmd("qa!")
else
  io.stderr:write(failure .. "\n")
  vim.cmd("cquit 1")
end
