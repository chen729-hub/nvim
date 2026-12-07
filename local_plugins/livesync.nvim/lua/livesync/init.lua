-- A Neovim host for the upstream Self-hosted LiveSync CLI. The CLI owns the
-- database protocol, encryption, replication, and conflict handling.
local M = {}
local uv = vim.uv or vim.loop
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h:h")
local defaults = {
  cli = { "livesync-cli" },
  node = "node",
  probe_script = root .. "/scripts/probe.mjs",
  autostart = false,
  log_limit = 500,
  refresh_ms = 2000,
  stop_timeout_ms = 5000,
}
local state = { phase = "unconfigured", logs = {}, secrets = {}, generation = 0, baselines = {} }
local try_resume

local function notify(message, level)
  vim.notify(message, level or vim.log.levels.INFO, { title = "LiveSync" })
end

local function contains(parent, child)
  return parent == child or child:sub(1, #parent + 1) == parent .. "/"
end

local function canonical(value)
  if type(value) ~= "string" or value == "" then
    return nil
  end
  local path = vim.fs.normalize(vim.fn.fnamemodify(vim.fn.expand(value), ":p")):gsub("/+$", "")
  if path == "" then
    return "/"
  end
  local actual = uv.fs_realpath(path)
  if actual then
    return actual
  end
  local parent = vim.fs.dirname(path)
  if parent and parent ~= path then
    local resolved = canonical(parent)
    if resolved then
      return vim.fs.joinpath(resolved, vim.fs.basename(path))
    end
  end
  return path
end

local function in_vault(buf)
  if not state.options or not state.options.vault or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local name = vim.api.nvim_buf_get_name(buf)
  return name ~= "" and contains(state.options.vault, canonical(name))
end

local function dirty_buffers()
  local found = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if in_vault(buf) and vim.bo[buf].modified then
      found[#found + 1] = buf
    end
  end
  return found
end

local function fingerprint(path)
  local stat, err, code = uv.fs_stat(path)
  if not stat then
    if code == "ENOENT" then return "missing" end
    return nil, err or "Cannot inspect file"
  end
  if stat.type ~= "file" then return nil, "Not a regular file" end
  local fd, open_error = uv.fs_open(path, "r", 0)
  if not fd then return nil, open_error end
  local data, read_error = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  if not data then return nil, read_error end
  return "sha256:" .. vim.fn.sha256(data)
end

local function baseline(buf)
  if not in_vault(buf) then return end
  local path = canonical(vim.api.nvim_buf_get_name(buf))
  local hash = fingerprint(path)
  state.baselines[buf] = hash and { path = path, hash = hash } or nil
end

local function guard_write(buf)
  if not state.track_edits or not in_vault(buf) then return end
  local path = canonical(vim.api.nvim_buf_get_name(buf))
  local known = state.baselines[buf]
  local current = fingerprint(path)
  -- :saveas to a new name preserves both the old note and incoming data.
  if (not known or known.path ~= path) and current == "missing" then
    state.baselines[buf] = { path = path, hash = current }
    return
  end
  if not known or known.path ~= path or not current then
    error("LiveSync: no reliable disk baseline for this buffer; save a separate copy before reconciling it.")
  end
  if known.hash ~= current then
    error("LiveSync: the file changed on disk while this buffer was open. Save a separate copy and reconcile before overwriting.")
  end
end

local function add_secret(value)
  if type(value) == "string" and value ~= "" then
    state.secrets[value] = true
    for part in value:gmatch("[^\r\n]+") do state.secrets[part] = true end
    -- JSON and URI spellings can occur in upstream error messages.
    local encoded = vim.json.encode(value):sub(2, -2)
    state.secrets[encoded] = true
    state.secrets[(value:gsub("[^%w%-._~]", function(c)
      return string.format("%%%02X", c:byte())
    end))] = true
  end
end

local function collect_secrets(settings)
  -- Keep old values until setup changes the profile. A check may reload settings
  -- while a daemon still emits a message containing the previous credential.
  local function visit(value, key)
    if type(value) == "table" then
      for k, item in pairs(value) do
        visit(item, tostring(k))
      end
    elseif key:lower():find("password") or key:lower():find("passphrase")
      or key:lower():find("secret") or key:lower():find("token")
      or key:lower():find("authorization") or key:lower():find("accesskey")
      or key == "couchDB_CustomHeaders"
      or key == "idDerivationKey" or key == "jwtKey"
      or key == "encryptedCouchDBConnection" then
      add_secret(value)
    end
  end
  visit(settings, "")
  if type(settings.couchDB_USER) == "string" and type(settings.couchDB_PASSWORD) == "string" and vim.base64 then
    add_secret(vim.base64.encode(settings.couchDB_USER .. ":" .. settings.couchDB_PASSWORD))
  end
end

local function redact(line)
  local secrets = vim.tbl_keys(state.secrets)
  table.sort(secrets, function(a, b) return #a > #b end)
  for _, value in ipairs(secrets) do
    line = line:gsub(vim.pesc(value), "[REDACTED]")
  end
  line = line:gsub("(https?://)[^/%s@]+@", "%1[REDACTED]@")
  line = line:gsub("([Bb]asic%s+)[%w+/=]+", "%1[REDACTED]")
  line = line:gsub("([Bb]earer%s+)[%w%p]+", "%1[REDACTED]")
  -- Remove terminal control sequences before opening an editor buffer.
  return line:gsub("\27%[[%d;]*[A-Za-z]", ""):gsub("[%z\1-\8\11\12\14-\31]", "")
end

local function log(line)
  line = redact(line)
  state.logs[#state.logs + 1] = line
  local limit = state.options and state.options.log_limit or defaults.log_limit
  while #state.logs > limit do
    table.remove(state.logs, 1)
  end
  if state.log_buf and vim.api.nvim_buf_is_valid(state.log_buf) then
    vim.bo[state.log_buf].modifiable = true
    vim.api.nvim_buf_set_lines(state.log_buf, 0, -1, false, state.logs)
    vim.bo[state.log_buf].modifiable = false
  end
end

-- Buffer each stream until a complete line. Never publish a chunk containing
-- half a password before its remaining bytes arrive. Drop oversized lines.
local function stream_reader()
  local pending, dropped = "", false
  return function(err, data)
    if err then
      vim.schedule(function() log("CLI output could not be read.") end)
      return
    end
    if not data then
      if pending ~= "" and not dropped then
        local line = pending
        vim.schedule(function() log(line) end)
      end
      pending = ""
      return
    end
    local pos = 1
    while pos <= #data do
      local ending = data:find("\n", pos, true)
      local piece = data:sub(pos, ending and ending - 1 or #data)
      if not dropped then
        if #pending + #piece > 65536 then
          pending, dropped = "", true
        else
          pending = pending .. piece
        end
      end
      if not ending then break end
      local line = dropped and "[Oversized CLI log line omitted]" or pending:gsub("\r$", "")
      vim.schedule(function() log(line) end)
      pending, dropped = "", false
      pos = ending + 1
    end
  end
end

function M.validate(require_cli)
  if not state.options then return nil, "Call require('livesync').setup() first." end
  local opts = state.options
  for _, field in ipairs({ "vault", "database_dir", "settings_file" }) do
    if type(opts[field]) ~= "string" or opts[field] == "" then
      return nil, field .. " must be an explicit path."
    end
  end
  local vault, db, settings = canonical(opts.vault), canonical(opts.database_dir), canonical(opts.settings_file)
  local stat = uv.fs_stat(vault)
  if not stat or stat.type ~= "directory" then return nil, "Vault directory does not exist." end
  if vault == "/" or contains(vault, db) or contains(db, vault) or contains(vault, settings) then
    return nil, "Keep the vault, database state, and credentials outside one another's sync scope."
  end
  local settings_stat = uv.fs_stat(settings)
  if not settings_stat or settings_stat.type ~= "file" then return nil, "Settings file does not exist." end
  if jit.os ~= "Windows" and bit.band(settings_stat.mode, 63) ~= 0 then
    return nil, "Settings file must be private (chmod 600); it contains credentials."
  end
  local ok, decoded = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(settings), "\n"))
  end)
  if not ok or type(decoded) ~= "table" then return nil, "Settings file is not valid JSON." end
  collect_secrets(decoded)
  for _, field in ipairs({ "couchDB_URI", "couchDB_USER", "couchDB_PASSWORD", "couchDB_DBNAME" }) do
    if type(decoded[field]) ~= "string" or decoded[field] == "" then
      return nil, "Settings require " .. field .. "; import/decrypt the Obsidian settings first."
    end
  end
  local uri = decoded.couchDB_URI
  local scheme, authority = uri:match("^(%a+)://([^/]+)")
  scheme = scheme and scheme:lower()
  if not authority or uri:find("[%s%z\1-\31]") or uri:find("[?#]") or authority:find("@", 1, true) then
    return nil, "Use a CouchDB base URL without embedded credentials, query parameters, or fragments."
  end
  local host = authority:lower()
  local loopback = host == "localhost" or host == "127.0.0.1" or host == "[::1]"
    or host:match("^localhost:%d+$") or host:match("^127%.0%.0%.1:%d+$") or host:match("^%[::1%]:%d+$")
  if scheme ~= "https" and not (scheme == "http" and loopback) then
    return nil, "CouchDB requires HTTPS; HTTP is allowed only for a loopback test server."
  end
  if decoded.encrypt and (type(decoded.passphrase) ~= "string" or decoded.passphrase == "") then
    return nil, "Encrypted vault requires its LiveSync passphrase."
  end
  if decoded.isConfigured ~= true then return nil, "Settings must have isConfigured=true." end
  if not vim.islist(opts.cli) or #opts.cli == 0 then return nil, "cli must be a nonempty argv list." end
  for _, arg in ipairs(opts.cli) do
    if type(arg) ~= "string" or arg == "" then return nil, "cli arguments must be nonempty strings." end
  end
  if require_cli and vim.fn.executable(opts.cli[1]) ~= 1 then return nil, "LiveSync CLI executable was not found." end
  opts.vault, opts.database_dir, opts.settings_file = vault, db, settings
  return opts
end

local function release_lock()
  if not state.lock then return end
  local lock = state.lock
  state.lock = nil
  local ok, lines = pcall(vim.fn.readfile, lock.path)
  if ok and lines[1] == lock.owner then uv.fs_unlink(lock.path) end
end

local function acquire_lock()
  vim.fn.mkdir(state.options.database_dir, "p", "0700")
  local path = state.options.database_dir .. "/.nvim-livesync.lock"
  local fd = uv.fs_open(path, "wx", 384)
  if not fd then
    return false, "Database is locked by another Neovim session (or a stale .nvim-livesync.lock)."
  end
  local owner = tostring(vim.fn.getpid()) .. ":" .. tostring(uv.hrtime())
  local written = uv.fs_write(fd, owner .. "\n", 0)
  uv.fs_close(fd)
  if not written then
    uv.fs_unlink(path)
    return false, "Cannot write the database ownership lock."
  end
  state.lock = { path = path, owner = owner }
  return true
end

local function command_argv(command, args)
  local opts = state.options
  local argv = vim.deepcopy(opts.cli)
  vim.list_extend(argv, { opts.database_dir, "--settings", opts.settings_file, "--vault", opts.vault, command })
  vim.list_extend(argv, args or {})
  return argv
end

local function fail(message)
  notify(message, vim.log.levels.ERROR)
  return false, message
end

local function spawn(command, args, on_done)
  local locked, err = acquire_lock()
  if not locked then return fail(err) end
  state.generation = state.generation + 1
  local generation = state.generation
  local ok, process = pcall(vim.system, command_argv(command, args), {
    cwd = state.options.database_dir,
    text = true,
    stdin = false,
    stdout = stream_reader(),
    stderr = stream_reader(),
  }, function(result)
    vim.schedule(function()
      if state.generation ~= generation then return end
      state.process = nil
      release_lock()
      local paused = state.pause_reason
      local stopping = state.phase == "stopping"
      state.phase = paused and "paused" or ((result.code == 0 or stopping) and "stopped" or "failed")
      state.last_exit = { code = result.code, signal = result.signal }
      log(string.format("CLI %s exited (code=%s, signal=%s).", command, result.code, result.signal))
      if not stopping and result.code ~= 0 then
        state.want_running, state.auto_paused = false, false
        notify("LiveSync exited with an error. See :LiveSyncLog.", vim.log.levels.ERROR)
      end
      if on_done then on_done(result) end
      if try_resume then try_resume() end
    end)
  end)
  if not ok then
    release_lock()
    state.phase = "failed"
    log("Could not start the LiveSync CLI process.")
    return fail("Could not start the LiveSync CLI process. Check the configured executable.")
  end
  state.process = process
  state.phase = command == "daemon" and "running" or "busy"
  log("Started CLI " .. command .. ".")
  return true
end

function M.start()
  if state.process then return fail("LiveSync is already running or stopping.") end
  local opts, err = M.validate(true)
  if not opts then return fail(err) end
  if #dirty_buffers() > 0 then return fail("Save or discard modified vault buffers before starting LiveSync.") end
  if vim.fn.mode():sub(1, 1) == "i" and in_vault(vim.api.nvim_get_current_buf()) then
    return fail("Leave insert mode before starting LiveSync.")
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if in_vault(buf) and vim.api.nvim_buf_is_loaded(buf) and not state.baselines[buf] then
      vim.bo[buf].autoread = true
      pcall(vim.api.nvim_buf_call, buf, function() vim.cmd("silent checktime") end)
      baseline(buf)
    end
  end
  state.pause_reason = nil
  local started, message = spawn("daemon")
  if started then state.want_running, state.auto_paused, state.track_edits = true, false, true end
  return started, message
end

function M.stop(reason)
  if not reason then
    state.want_running, state.auto_paused, state.pause_reason = false, false, nil
  else
    state.auto_paused = true
  end
  if not state.process then
    if reason then state.pause_reason, state.phase = reason, "paused" else state.phase = "stopped" end
    return true
  end
  if state.phase == "stopping" then return true end
  state.pause_reason = reason
  state.phase = "stopping"
  local process = state.process
  pcall(process.kill, process, "sigint")
  local timeout = state.options.stop_timeout_ms
  vim.defer_fn(function()
    if state.process == process then
      log("CLI shutdown timed out; sending SIGTERM.")
      pcall(process.kill, process, "sigterm")
    end
  end, timeout)
  return true
end

try_resume = function()
  if not state.want_running or not state.auto_paused or state.process or #dirty_buffers() > 0 then return end
  if vim.fn.mode():sub(1, 1) == "i" and in_vault(vim.api.nvim_get_current_buf()) then return end
  M.start()
end

local function refresh_clean_buffers()
  if not state.options then return end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if in_vault(buf) and vim.api.nvim_buf_is_loaded(buf) and not vim.bo[buf].modified then
      -- checktime honours autoread and never forces modified buffers to reload.
      pcall(vim.api.nvim_buf_call, buf, function() vim.cmd("silent checktime") end)
    end
  end
end

function M.status()
  return {
    phase = state.phase,
    pid = state.process and state.process.pid or nil,
    pause_reason = state.pause_reason,
    last_exit = vim.deepcopy(state.last_exit),
    modified_buffers = dirty_buffers(),
    -- Paths/credentials are deliberately excluded from this public status.
  }
end

function M.logs()
  return vim.deepcopy(state.logs)
end

function M.show_log()
  if not state.log_buf or not vim.api.nvim_buf_is_valid(state.log_buf) then
    state.log_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[state.log_buf].buftype = "nofile"
    vim.bo[state.log_buf].bufhidden = "hide"
    vim.bo[state.log_buf].swapfile = false
    vim.bo[state.log_buf].filetype = "log"
  end
  vim.cmd("botright split")
  vim.api.nvim_win_set_buf(0, state.log_buf)
  vim.bo[state.log_buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.log_buf, 0, -1, false, state.logs)
  vim.bo[state.log_buf].modifiable = false
end

function M.check()
  local opts, err = M.validate(false)
  if not opts then return fail(err) end
  if state.probe then return fail("A connection check is already running.") end
  if vim.fn.executable(opts.node) ~= 1 or vim.fn.filereadable(opts.probe_script) ~= 1 then
    return fail("Node or scripts/probe.mjs is unavailable.")
  end
  local ok, process = pcall(vim.system, { opts.node, opts.probe_script, "--settings", opts.settings_file }, {
    text = true,
    stdout = stream_reader(),
    stderr = stream_reader(),
  }, function(result)
    vim.schedule(function()
      state.probe = nil
      log("Read-only connection check exited with code " .. result.code .. ".")
      notify(result.code == 0 and "CouchDB connection check passed." or "Connection check failed. See :LiveSyncLog.",
        result.code == 0 and vim.log.levels.INFO or vim.log.levels.ERROR)
    end)
  end)
  if not ok then return fail("Could not start the connection check.") end
  state.probe = process
  return true
end

function M.info()
  if state.process then return fail("Stop LiveSync first; the CLI database has an exclusive process lock.") end
  local opts, err = M.validate(true)
  if not opts then return fail(err) end
  local buf = vim.api.nvim_get_current_buf()
  if not in_vault(buf) then return fail("Current buffer is outside the configured vault.") end
  local path = canonical(vim.api.nvim_buf_get_name(buf)):sub(#opts.vault + 2)
  if path == "" or path:sub(1, 1) == "-" then return fail("Unsupported vault-relative file path.") end
  state.pause_reason = nil
  return spawn("info", { path }, function() M.show_log() end)
end

function M.setup(opts)
  assert(not state.process and not state.probe, "Stop LiveSync before changing its configuration")
  state.options = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
  if type(state.options.cli) == "string" then state.options.cli = { state.options.cli } end
  for _, field in ipairs({ "vault", "database_dir", "settings_file" }) do
    if state.options[field] then state.options[field] = canonical(state.options[field]) end
  end
  for _, field in ipairs({ "log_limit", "refresh_ms", "stop_timeout_ms" }) do
    assert(type(state.options[field]) == "number" and state.options[field] > 0, field .. " must be positive")
  end
  state.phase, state.pause_reason = "stopped", nil
  state.want_running, state.auto_paused, state.track_edits = false, false, false
  state.baselines = {}
  state.secrets = {}
  if state.timer then state.timer:stop(); state.timer:close() end
  local group = vim.api.nvim_create_augroup("LiveSyncNvim", { clear = true })
  local function pause_for_edit(ev)
    if state.process and state.phase == "running" and in_vault(ev.buf) then
      M.stop("Local editing; will resume after saving and leaving insert mode.")
      notify("LiveSync paused while editing; it resumes after saving and leaving insert mode.")
    end
  end
  vim.api.nvim_create_autocmd("InsertEnter", { group = group, callback = pause_for_edit })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufModifiedSet" }, {
    group = group,
    callback = function(ev)
      if vim.bo[ev.buf].modified then pause_for_edit(ev) else vim.schedule(try_resume) end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, { group = group, callback = function(ev) baseline(ev.buf) end })
  vim.api.nvim_create_autocmd("BufWritePre", { group = group, callback = function(ev) guard_write(ev.buf) end })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(ev) baseline(ev.buf); vim.schedule(try_resume) end,
  })
  vim.api.nvim_create_autocmd("InsertLeave", { group = group, callback = function() vim.schedule(try_resume) end })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    callback = function(ev)
      if in_vault(ev.buf) and not vim.bo[ev.buf].modified and not state.baselines[ev.buf] then
        vim.bo[ev.buf].autoread = true
        baseline(ev.buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", { group = group, callback = function(ev) state.baselines[ev.buf] = nil end })
  vim.api.nvim_create_autocmd({ "BufEnter", "FocusGained" }, { group = group, callback = refresh_clean_buffers })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      if state.timer then state.timer:stop(); state.timer:close(); state.timer = nil end
      if state.probe then pcall(state.probe.kill, state.probe, "sigterm") end
      if state.process then
        local process = state.process
        pcall(process.kill, process, "sigint")
        local ok, result = pcall(process.wait, process, 2000)
        if ok and result and result.code ~= 124 then release_lock() end
      end
    end,
  })
  state.timer = assert(uv.new_timer())
  state.timer:start(state.options.refresh_ms, state.options.refresh_ms, vim.schedule_wrap(refresh_clean_buffers))
  M.commands()
  if state.options.autostart then vim.schedule(M.start) end
  return M
end

function M.commands()
  local commands = {
    LiveSyncStart = M.start,
    LiveSyncStop = M.stop,
    LiveSyncStatus = function() notify(vim.inspect(M.status())) end,
    LiveSyncLog = M.show_log,
    LiveSyncCheck = M.check,
    LiveSyncInfo = M.info,
  }
  for name, callback in pairs(commands) do
    vim.api.nvim_create_user_command(name, function() callback() end, { force = true })
  end
end

return M
