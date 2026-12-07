local M = {}

local function tests()
  assert(vim.fn.exists(":LiveSyncStart") == 2, "LiveSyncStart was not registered")
  assert(vim.fn.exists(":LiveSyncDoctor") == 2, "LiveSyncDoctor was not registered")
  assert(vim.fn.exists(":LiveSyncDiff") == 2, "LiveSyncDiff was not registered")
  assert(vim.fn.exists(":LiveSyncSettings") == 2, "LiveSyncSettings was not registered")
  assert(vim.fn.exists(":LiveSyncConfig") == 2, "LiveSyncConfig was not registered")

  local root = vim.fs.normalize(vim.fn.getcwd())
  local config = require("nvim_livesync.config")
  local resolved = config.resolve({
    vault_path = root,
    connection = {
      source = "obsidian_data",
      data_path = vim.fs.joinpath(root, "package.json"),
    },
  })
  assert(vim.fs.normalize(resolved.vault_path) == root, "vault path should resolve absolutely")
  assert(resolved.state_dir:find("nvim%-livesync"), "default state directory is missing")
  local valid, error_message = config.validate(resolved)
  assert(valid, error_message)

  local relative = vim.fs.relpath(root, vim.fs.joinpath(root, "notes", "today.md"))
  assert(relative == "notes/today.md" or relative == "notes\\today.md", "vim.fs.relpath is unavailable")

  local plugin = require("nvim_livesync")
  local killed = false
  local stopped = false
  plugin.bridge = {
    proc = {},
    kill = function() killed = true end,
    stop = function() stopped = true end,
  }
  plugin.status = { phase = "scanning_remote" }
  plugin.stop()
  assert(killed and not stopped, "initial scan should be immediately cancellable")

  killed = false
  stopped = false
  plugin.bridge.proc = {}
  plugin.status = { phase = "watching" }
  plugin.stop()
  assert(stopped and not killed, "watching bridge should stop gracefully")

  local notification
  local original_notify = vim.notify
  vim.notify = function(message) notification = message end
  plugin.bridge = {
    proc = {},
    request = function(_, _, _, callback)
      callback(nil, { pushed = 0, pulled = 1, conflicts = 0, skipped = 2 })
    end,
  }
  plugin.sync_now()
  vim.notify = original_notify
  assert(notification:find("跳过 2", 1, true), "partial sync must report skipped files")

  local compare_reply, pushes, pulls = nil, 0, 0
  local api = vim.api
  local diff = require("nvim_livesync.diff_panel")
  local function first(pane) return api.nvim_buf_get_lines(pane.buf, 0, 1, false)[1] end
  local function press(keys)
    api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
  end
  plugin.bridge = nil
  vim.cmd.LiveSyncDiff()
  assert(diff.current and first(diff.current.list):find("重试"), "a disconnected command must still open")
  diff.close()
  plugin.bridge = {
    proc = {},
    request = function(_, method, params, callback)
      if method == "compare" then
        compare_reply = callback
      elseif method == "diff_content" then
        callback(nil, { previewable = true, local_text = "same\nlocal\n", remote_text = "same\nremote\nextra\n",
          expected = { local_hash = "left", remote_hash = "right" } })
      else
        assert(params.force and params.expected.local_hash == "left")
        if method == "push" then pushes = pushes + 1 else assert(method == "pull"); pulls = pulls + 1 end
        callback(nil, { outcome = method == "push" and "pushed" or "pulled" })
      end
    end,
  }
  local origin = api.nvim_get_current_win()
  vim.cmd.LiveSyncDiff()
  local panel = diff.current
  assert(compare_reply and panel and #panel.panes == 5, "window must open before scan returns")
  vim.cmd.LiveSyncDiff()
  assert(diff.current == panel)
  diff.progress("remote", 100)
  assert(first(panel.footer):find("100"))
  compare_reply(nil, { { path = "One.md", status = "different" }, { path = "Two.md", status = "different" } })
  assert(vim.wait(500, function() return panel.expected ~= nil end))
  assert(api.nvim_buf_get_lines(panel.left.buf, 1, 2, false)[1]:find("local"))
  assert(api.nvim_buf_get_lines(panel.right.buf, 1, 2, false)[1]:find("remote"))
  assert(#api.nvim_buf_get_extmarks(panel.left.buf, -1, 0, -1, {}) >= 2)
  assert(api.nvim_buf_line_count(panel.left.buf) == api.nvim_buf_line_count(panel.right.buf))
  api.nvim_buf_set_lines(panel.query.buf, 0, -1, false, { "two" })
  api.nvim_exec_autocmds("TextChanged", { buffer = panel.query.buf })
  assert(panel.selected.path == "Two.md" and #panel.visible == 1)
  assert(vim.wait(500, function() return panel.expected ~= nil end))
  press("d<Esc>")
  assert(pulls == 0 and panel.pending == nil)
  press("d<CR>")
  assert(pulls == 1 and diff.current == panel and #panel.entries == 1)
  api.nvim_buf_set_lines(panel.query.buf, 0, -1, false, { "" })
  api.nvim_exec_autocmds("TextChanged", { buffer = panel.query.buf })
  assert(vim.wait(500, function() return panel.expected ~= nil end))
  press("u<CR>")
  assert(pushes == 1 and #panel.entries == 0)
  press("q")
  assert(not diff.current and api.nvim_get_current_win() == origin)

  local display = require("nvim_livesync.display")
  local status = { phase = "scanning_remote", scanned_local = 3454, scanned_remote = 3400 }
  local rendered = display.status(status)
  assert(rendered:find("正在扫描远端记录", 1, true))
  assert(rendered:find("3400 条记录", 1, true))
  assert(rendered:find("扫描数不代表已完成同步数", 1, true))
  assert(status.phase == "scanning_remote", "translation must not change protocol state")
  assert(display.status({ phase = "syncing", current = 25, total = 100 }):find("25%%"))
  assert(display.status({ phase = "watching", pushed = 2, pulled = 3 }):find("本次已推送：2", 1, true))
  assert(display.message("unknown upstream error") == "unknown upstream error")
  assert(display.message("Corrupted document: notes/English.md") == "无法读取远端笔记：notes/English.md")
  assert(display.doctor({ connected = true, database = "living", doc_count = 42 }):find("数据库连接：正常", 1, true))

  -- Test persistent config_file read/write, explicit validation, and settings panel
  local tmp_cfg = vim.fn.tempname() .. "-livesync.json"
  plugin.setup({
    auto_start = false,
    config_file = tmp_cfg,
    vault_path = root,
    connection = { source = "obsidian_data", data_path = vim.fs.joinpath(root, "package.json") },
  })
  local settings = require("nvim_livesync.settings_panel")
  local sp_origin = api.nvim_get_current_win()
  vim.cmd.LiveSyncSettings()
  local sp = settings.current
  assert(sp and api.nvim_win_is_valid(sp.win), "settings panel should open")
  -- Navigate to connection.source and toggle to explicit
  local found_source = false
  for _ = 1, 20 do
    local f = settings._get_field_at_cursor(sp)
    if f and f.path[1] == "connection" and f.path[2] == "source" then
      found_source = true
      break
    end
    press("j")
  end
  assert(found_source, "should locate connection.source field in settings panel")
  press("<CR>")
  assert(sp.draft.connection.source == "explicit", "toggling source should switch to explicit")
  assert(sp.dirty == true, "editing should mark panel dirty")
  settings._set_field_value(sp, { path = { "connection", "url" }, label = "服务器地址" }, "https://couch.example.invalid/")
  settings._set_field_value(sp, { path = { "connection", "database" }, label = "数据库名" }, "notes")
  settings._set_field_value(sp, { path = { "connection", "username" }, label = "用户名" }, "alice")
  settings._set_field_value(sp, { path = { "connection", "password" }, label = "密码" }, "secret-pass")
  press("s")
  assert(sp.dirty == false, "saving should clear dirty flag")
  assert(vim.uv.fs_stat(tmp_cfg) ~= nil, "config_file must be written and persisted")
  assert(plugin.config.connection.source == "explicit", "reload_config should apply explicit source")
  assert(plugin.config.connection.url == "https://couch.example.invalid/", "reload_config should load saved url")
  assert(plugin.config.connection.database == "notes", "reload_config should load saved database")
  assert(config.validate(plugin.config) == true, "explicit config saved via panel should validate")
  press("q")
  assert(not settings.current and api.nvim_get_current_win() == sp_origin, "closing settings panel restores origin window")
  pcall(vim.uv.fs_unlink, tmp_cfg)

  plugin.bridge = nil
  plugin.status = { phase = "stopped" }
end

function M.run()
  local ok, error_message = pcall(tests)
  if not ok then
    vim.api.nvim_err_writeln(error_message)
    vim.cmd("cquit 1")
    return
  end
  print("Lua tests passed")
end

return M
