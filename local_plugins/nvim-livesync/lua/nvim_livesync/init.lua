local config_module = require("nvim_livesync.config")
local Process = require("nvim_livesync.process")
local display = require("nvim_livesync.display")
local diff_panel = require("nvim_livesync.diff_panel")
local settings_panel = require("nvim_livesync.settings_panel")

local M = {
  config = nil,
  _user_opts = nil,
  bridge = nil,
  status = { phase = "stopped" },
  conflicts = {},
}

local levels = {
  debug = vim.log.levels.DEBUG,
  info = vim.log.levels.INFO,
  warn = vim.log.levels.WARN,
  error = vim.log.levels.ERROR,
}

local function notify(message, level)
  vim.notify("笔记同步：" .. display.message(message), levels[level or "info"] or vim.log.levels.INFO)
end

local function plugin_root()
  local matches = vim.api.nvim_get_runtime_file("bridge/cli.mjs", false)
  if #matches == 0 then
    return nil
  end
  return vim.fs.dirname(vim.fs.dirname(matches[1])), matches[1]
end

local function relative_current_file()
  if not M.config then
    return nil
  end
  local current = vim.fs.normalize(vim.api.nvim_buf_get_name(0))
  if current == "" then
    return nil
  end
  local rel = vim.fs.relpath(M.config.vault_path, current)
  if not rel or rel:sub(1, 2) == ".." then
    return nil
  end
  return rel:gsub("\\", "/")
end

local function buffer_relative(buffer)
  if not M.config then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(buffer)
  if name == "" then
    return nil
  end
  local relative = vim.fs.relpath(M.config.vault_path, vim.fs.normalize(name))
  if not relative or relative:sub(1, 2) == ".." then
    return nil
  end
  return relative:gsub("\\", "/")
end

local function send_buffer_state(buffer)
  if not M.bridge or not M.bridge.proc or not M.config then
    return
  end
  local relative = buffer_relative(buffer)
  if not relative then
    return
  end
  M.bridge:request("buffer_state", {
    path = relative,
    modified = vim.bo[buffer].modified,
  }, function() end)
end

local function handle_event(message)
  if message.event == "compare_progress" then
    diff_panel.progress(message.side, message.count)
  elseif message.event == "status" then
    M.status = vim.tbl_extend("force", M.status, message.status or {})
  elseif message.event == "ready" then
    M.status = vim.tbl_extend("force", M.status, { phase = "watching" }, message.status or {})
    if not M.bridge.review_only then notify("已连接数据库 " .. (message.database or "CouchDB")) end
    for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buffer) then
        send_buffer_state(buffer)
      end
    end
  elseif message.event == "conflict" then
    table.insert(M.conflicts, message)
    if not M.bridge.review_only then notify("发现冲突：" .. (message.path or "未知文件"), "warn") end
  elseif message.event == "applied" and message.full_path then
    local target = vim.fs.normalize(message.full_path)
    for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buffer)
        and vim.fs.normalize(vim.api.nvim_buf_get_name(buffer)) == target
        and not vim.bo[buffer].modified
      then
        vim.api.nvim_buf_call(buffer, function()
          vim.cmd("silent! checktime")
        end)
      end
    end
  elseif message.event == "warning" then
    M.status.last_warning = message.message
    notify(message.message or "a document was skipped", "warn")
  elseif message.event == "error" or message.event == "protocol_error" then
    M.status.phase = "error"
    M.status.last_error = message.message
    if not M.bridge.review_only then notify(message.message or "bridge error", "error") end
  elseif message.event == "log" and M.config and M.config.log_level == "debug" then
    notify(message.message or "", message.level or "debug")
  end
end

local function request(method, params, callback)
  if not M.bridge or not M.bridge.proc then
    notify("bridge is not running", "warn")
    return
  end
  M.bridge:request(method, params, function(err, result)
    if err then
      notify(tostring(err), "error")
    elseif callback then
      callback(result)
    end
  end)
end

function M.setup(opts)
  M._user_opts = vim.deepcopy(opts or {})
  M.config = config_module.resolve(M._user_opts)
  if M.config._config_file_error then
    notify(M.config._config_file_error, "warn")
  end
  if M.config.auto_start then
    vim.schedule(M.start)
  end
  return M
end

function M.reload_config(config_file)
  local base = vim.deepcopy(M._user_opts or {})
  if config_file and config_file ~= "" then
    base.config_file = config_file
    M._user_opts = base
  end
  M.config = config_module.resolve(base)
  local ok, err = config_module.validate(M.config)
  local running = M.bridge ~= nil and M.bridge.proc ~= nil
  return ok, err, running
end

function M.open_settings()
  local config_file = (M.config and M.config.config_file)
    or (M._user_opts and M._user_opts.config_file)
    or config_module.default_config_file()
  return settings_panel.open({
    config_file = config_file,
    current_config = M.config,
    running = M.bridge ~= nil and M.bridge.proc ~= nil,
    on_save = function(saved_path)
      return M.reload_config(saved_path)
    end,
  })
end

local function connect(review_only)
  if not M.config then
    return nil, "call require('nvim_livesync').setup({...}) first"
  end
  local ok, err = config_module.validate(M.config)
  if not ok then
    return nil, err
  end

  local root, script = plugin_root()
  if not root then
    return nil, "bridge/cli.mjs was not found on runtimepath"
  end

  M.status = { phase = "starting" }
  M.bridge = Process.new({ node = M.config.node, script = script, cwd = root })
  M.bridge.review_only = review_only
  local bridge_config = vim.deepcopy(M.config)
  bridge_config.review_only = review_only
  bridge_config.initial_dirty_buffers = {}
  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buffer) and vim.bo[buffer].modified then
      local relative = buffer_relative(buffer)
      if relative then
        table.insert(bridge_config.initial_dirty_buffers, relative)
      end
    end
  end
  local started, start_err = M.bridge:start(bridge_config, handle_event, function(result)
    if M.status.phase ~= "error" then
      M.status.phase = "stopped"
    end
    if result.code ~= 0 and not review_only then
      notify("bridge exited with code " .. tostring(result.code), "error")
    end
  end)
  if not started then
    M.status.phase = "error"
    M.status.last_error = start_err
    return nil, start_err
  end
  return M.bridge
end

function M.start()
  if M.bridge and M.bridge.proc then
    if not M.bridge.review_only then return notify("already running") end
    local bridge = M.bridge
    if bridge.starting_watch then return end
    bridge.starting_watch = true
    bridge:request("start_watch", {}, function(err)
      bridge.starting_watch = false
      if err then return notify(err, "error") end
      bridge.review_only = false
      M.status.phase = "watching"
      notify("实时同步已启动")
    end)
    return
  end
  local _, err = connect(false)
  if err then notify(err, "error") end
end

function M.stop()
  if M.bridge and M.bridge.proc then
    local was_watching = M.status.phase == "watching" or M.status.phase == "reviewing"
    M.status.phase = "stopping"
    if was_watching then
      M.bridge:stop()
    else
      M.bridge:kill()
    end
  else
    M.status.phase = "stopped"
    notify("bridge is not running", "warn")
  end
end

function M.sync_now()
  request("sync_now", {}, function(result)
    notify(string.format(
      "本轮对账完成：推送 %d，拉取 %d，冲突 %d，跳过 %d",
      result.pushed or 0,
      result.pulled or 0,
      result.conflicts or 0,
      result.skipped or 0
    ))
  end)
end

function M.show_differences()
  diff_panel.open(function(method, params, reply)
    local bridge, err = M.bridge
    if not bridge or not bridge.proc then bridge, err = connect(true) end
    if not bridge then return reply(display.message(err)) end
    if method == "push" or method == "pull" then
      for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[buffer].modified and buffer_relative(buffer) == params.path then
          return reply("这篇笔记有未保存的修改。请先保存，再刷新比较。")
        end
      end
    end
    bridge:request(method, params, function(failure, result)
      if failure then
        local reason = failure == "bridge exited before replying" and M.status.last_error or failure
        return reply(display.message(reason))
      end
      reply(nil, result)
    end)
  end)
end

function M.push_current(opts)
  local path = relative_current_file()
  if not path then
    notify("current buffer is outside the configured vault", "warn")
    return
  end
  request("push", { path = path, force = opts and opts.bang or false }, function(result)
    notify("推送结果：" .. display.outcome(result.outcome) .. "；" .. path)
  end)
end

function M.pull_current(opts)
  local path = relative_current_file()
  if not path then
    notify("current buffer is outside the configured vault", "warn")
    return
  end
  request("pull", { path = path, force = opts and opts.bang or false }, function(result)
    notify("拉取结果：" .. display.outcome(result.outcome) .. "；" .. path)
  end)
end

function M.doctor()
  request("doctor", {}, function(result)
    notify(display.doctor(result))
  end)
end

function M.show_status()
  if M.bridge and M.bridge.proc and M.status.phase == "watching" then
    request("status", {}, function(result)
      M.status = vim.tbl_extend("force", M.status, result or {})
      notify(display.status(M.status))
    end)
  else
    notify(display.status(M.status))
  end
end

function M.show_conflicts()
  if #M.conflicts == 0 then
    notify("no conflicts")
    return
  end
  local items = {}
  for _, conflict in ipairs(M.conflicts) do
    table.insert(items, {
      filename = conflict.local_path or conflict.conflict_path,
      text = string.format("%s：%s", conflict.path or "未知文件", display.message(conflict.reason or "同步冲突")),
    })
  end
  vim.fn.setqflist({}, " ", { title = "笔记同步冲突", items = items })
  vim.cmd.copen()
end

function M._bootstrap()
  vim.api.nvim_create_user_command("LiveSyncStart", M.start, {})
  vim.api.nvim_create_user_command("LiveSyncStop", M.stop, {})
  vim.api.nvim_create_user_command("LiveSyncNow", M.sync_now, {})
  vim.api.nvim_create_user_command("LiveSyncDiff", M.show_differences, {})
  vim.api.nvim_create_user_command("LiveSyncStatus", M.show_status, {})
  vim.api.nvim_create_user_command("LiveSyncDoctor", M.doctor, {})
  vim.api.nvim_create_user_command("LiveSyncPush", M.push_current, { bang = true })
  vim.api.nvim_create_user_command("LiveSyncPull", M.pull_current, { bang = true })
  vim.api.nvim_create_user_command("LiveSyncConflicts", M.show_conflicts, {})
  vim.api.nvim_create_user_command("LiveSyncSettings", M.open_settings, {})
  vim.api.nvim_create_user_command("LiveSyncConfig", M.open_settings, {})

  local group = vim.api.nvim_create_augroup("NvimLiveSync", { clear = true })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function()
      if M.bridge and M.bridge.proc and not M.bridge.review_only then
        local path = relative_current_file()
        if path then
          send_buffer_state(0)
          request("push", { path = path })
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufModifiedSet", "BufEnter" }, {
    group = group,
    callback = function(args)
      send_buffer_state(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      if M.bridge then
        M.bridge:kill()
      end
    end,
  })
end

return M
