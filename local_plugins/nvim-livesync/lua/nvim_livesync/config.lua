local M = {}

local defaults = {
  auto_start = false,
  node = "node",
  config_file = nil,
  vault_path = nil,
  state_dir = nil,
  connection = {
    source = "obsidian_data",
    url = nil,
    database = nil,
    username = nil,
    password = nil,
    passphrase = nil,
    obfuscate_passphrase = nil,
    resolve_ip = nil,
    data_path = nil,
    database_override = nil,
    allow_initialize_empty = false,
    config_passphrase_env = "NVIM_LIVESYNC_CONFIG_PASSPHRASE",
  },
  sync = {
    initial = "safe",
    remote_delete = "trash",
    debounce_ms = 350,
    include = { "**" },
    exclude = {
      ".git/**",
      ".obsidian/**",
      ".trash/**",
      ".nvim-livesync/**",
    },
  },
  log_level = "info",
}

local function trim(value)
  if type(value) ~= "string" then
    return nil
  end
  local cleaned = vim.trim(value)
  if cleaned == "" then
    return nil
  end
  return cleaned
end

local function normalise(path)
  local cleaned = trim(path)
  if not cleaned then
    return nil
  end
  return vim.fs.normalize(vim.fn.fnamemodify(vim.fn.expand(cleaned), ":p"))
end

function M.default_config_file()
  return vim.fs.joinpath(vim.fn.stdpath("config"), "livesync.json")
end

function M.read_file(path)
  local file_path = normalise(path)
  if not file_path then
    return nil, nil
  end
  local stat = vim.uv.fs_stat(file_path)
  if not stat then
    return nil, nil
  end
  local fd, open_err = vim.uv.fs_open(file_path, "r", 438)
  if not fd then
    return nil, "无法读取配置文件 " .. file_path .. ": " .. tostring(open_err)
  end
  local content, read_err = vim.uv.fs_read(fd, stat.size, 0)
  vim.uv.fs_close(fd)
  if not content then
    return nil, "无法读取配置文件 " .. file_path .. ": " .. tostring(read_err)
  end
  if vim.trim(content) == "" then
    return {}, nil
  end
  local ok, decoded = pcall(vim.json.decode, content)
  if not ok or type(decoded) ~= "table" then
    return nil, "配置文件 JSON 格式无效 (" .. file_path .. "): " .. tostring(decoded)
  end
  return decoded, nil
end

local function json_escape(str)
  return (vim.json.encode(str))
end

local function format_json(value, indent, key_order)
  indent = indent or 0
  local pad = string.rep("  ", indent)
  local child_pad = string.rep("  ", indent + 1)
  local t = type(value)
  if value == nil or value == vim.NIL then
    return "null"
  elseif t == "boolean" or t == "number" then
    return tostring(value)
  elseif t == "string" then
    return json_escape(value)
  elseif t == "table" then
    if vim.islist(value) and (#value > 0 or not key_order) then
      if #value == 0 then
        return "[]"
      end
      local items = {}
      for _, item in ipairs(value) do
        items[#items + 1] = child_pad .. format_json(item, indent + 1)
      end
      return "[\n" .. table.concat(items, ",\n") .. "\n" .. pad .. "]"
    end
    local keys = {}
    local seen = {}
    if key_order then
      for _, k in ipairs(key_order) do
        if value[k] ~= nil then
          keys[#keys + 1] = k
          seen[k] = true
        end
      end
    end
    local rest = {}
    for k in pairs(value) do
      if type(k) == "string" and not seen[k] then
        rest[#rest + 1] = k
      end
    end
    table.sort(rest)
    for _, k in ipairs(rest) do
      keys[#keys + 1] = k
    end
    if #keys == 0 then
      return "{}"
    end
    local nested_orders = {
      connection = {
        "source",
        "url",
        "database",
        "username",
        "password",
        "passphrase",
        "obfuscate_passphrase",
        "resolve_ip",
        "data_path",
        "database_override",
        "allow_initialize_empty",
        "config_passphrase_env",
      },
      sync = {
        "remote_delete",
      },
    }
    local entries = {}
    for _, k in ipairs(keys) do
      local rendered = format_json(value[k], indent + 1, nested_orders[k])
      entries[#entries + 1] = child_pad .. json_escape(k) .. ": " .. rendered
    end
    return "{\n" .. table.concat(entries, ",\n") .. "\n" .. pad .. "}"
  end
  return "null"
end

function M.extract_editable(cfg)
  local c = (cfg and cfg.connection) or {}
  local s = (cfg and cfg.sync) or {}
  return {
    vault_path = (cfg and cfg.vault_path) or "",
    auto_start = (cfg and cfg.auto_start == true) or false,
    sync = {
      remote_delete = s.remote_delete == "delete" and "delete" or "trash",
    },
    connection = {
      source = c.source == "explicit" and "explicit" or "obsidian_data",
      url = c.url or "",
      database = c.database or "",
      username = c.username or "",
      password = c.password or "",
      passphrase = c.passphrase or "",
      obfuscate_passphrase = c.obfuscate_passphrase or "",
      resolve_ip = c.resolve_ip or "",
      data_path = c.data_path or "",
      database_override = c.database_override or "",
      allow_initialize_empty = c.allow_initialize_empty == true,
      config_passphrase_env = c.config_passphrase_env or "NVIM_LIVESYNC_CONFIG_PASSPHRASE",
    },
  }
end

function M.write_file(path, data)
  local file_path = normalise(path)
  if not file_path then
    return false, "config_file path is required"
  end
  local dir = vim.fs.dirname(file_path)
  if dir and dir ~= "" then
    vim.fn.mkdir(dir, "p")
  end
  local payload = format_json(data, 0, { "vault_path", "auto_start", "sync", "connection" }) .. "\n"
  local tmp_path = file_path .. ".tmp." .. tostring(vim.fn.getpid())
  local fd, open_err = vim.uv.fs_open(tmp_path, "w", tonumber("600", 8))
  if not fd then
    return false, "无法写入配置文件 " .. file_path .. ": " .. tostring(open_err)
  end
  local _, write_err = vim.uv.fs_write(fd, payload, 0)
  vim.uv.fs_close(fd)
  if write_err then
    pcall(vim.uv.fs_unlink, tmp_path)
    return false, "写入配置文件失败: " .. tostring(write_err)
  end
  pcall(vim.uv.fs_chmod, tmp_path, tonumber("600", 8))
  local ok, rename_err = vim.uv.fs_rename(tmp_path, file_path)
  if not ok then
    pcall(vim.uv.fs_unlink, tmp_path)
    return false, "保存配置文件失败: " .. tostring(rename_err)
  end
  pcall(vim.uv.fs_chmod, file_path, tonumber("600", 8))
  return true, nil
end

function M.resolve(user)
  local user_copy = vim.deepcopy(user or {})
  local config_file = normalise(user_copy.config_file)
  local file_data, file_err = nil, nil
  if config_file then
    file_data, file_err = M.read_file(config_file)
  end

  local cfg = vim.tbl_deep_extend("force", vim.deepcopy(defaults), user_copy, file_data or {})
  cfg.config_file = config_file
  cfg._config_file_error = file_err
  cfg.vault_path = normalise(cfg.vault_path)

  local conn = cfg.connection
  conn.url = trim(conn.url)
  conn.database = trim(conn.database)
  conn.username = trim(conn.username)
  conn.password = trim(conn.password)
  conn.passphrase = trim(conn.passphrase)
  conn.obfuscate_passphrase = trim(conn.obfuscate_passphrase)
  conn.resolve_ip = trim(conn.resolve_ip)
  conn.database_override = trim(conn.database_override)
  conn.config_passphrase_env = trim(conn.config_passphrase_env) or "NVIM_LIVESYNC_CONFIG_PASSPHRASE"
  conn.data_path = normalise(conn.data_path)
  if not conn.data_path and cfg.vault_path then
    conn.data_path = vim.fs.joinpath(cfg.vault_path, ".obsidian", "plugins", "obsidian-livesync", "data.json")
  end

  if not trim(cfg.state_dir) and cfg.vault_path then
    local key = vim.fn.sha256(cfg.vault_path):sub(1, 16)
    cfg.state_dir = vim.fs.joinpath(vim.fn.stdpath("state"), "nvim-livesync", key)
  else
    cfg.state_dir = normalise(cfg.state_dir)
  end
  return cfg
end

local function has_value_or_env(conn, field, env_field)
  if trim(conn[field]) then
    return true
  end
  local env_name = trim(conn[env_field])
  if env_name and trim(vim.env[env_name]) then
    return true
  end
  return false
end

function M.validate(cfg)
  if cfg._config_file_error then
    return false, cfg._config_file_error
  end
  if not cfg.vault_path or cfg.vault_path == "" then
    return false, "vault_path is required (可用 :LiveSyncSettings / <leader>nc 配置)"
  end
  if vim.fn.isdirectory(cfg.vault_path) ~= 1 then
    return false, "vault_path is not a directory: " .. cfg.vault_path
  end
  if cfg.connection.source == "obsidian_data" then
    local path = cfg.connection.data_path
    if not path or path == "" then
      return false, "connection.data_path is required for obsidian_data"
    end
    if vim.fn.filereadable(path) ~= 1 then
      return false, "Obsidian LiveSync data.json is not readable: " .. path
    end
  elseif cfg.connection.source == "explicit" then
    if not has_value_or_env(cfg.connection, "url", "url_env") then
      return false, "connection.url is required for explicit mode"
    end
    if cfg.connection.url and not cfg.connection.url:match("^https?://") then
      return false, "connection.url must start with http:// or https://"
    end
    if not has_value_or_env(cfg.connection, "database", "database_env") then
      return false, "connection.database is required for explicit mode"
    end
    if not has_value_or_env(cfg.connection, "username", "username_env") then
      return false, "connection.username is required for explicit mode"
    end
    if not has_value_or_env(cfg.connection, "password", "password_env") then
      return false, "connection.password is required for explicit mode"
    end
  else
    return false, "connection.source must be obsidian_data or explicit"
  end
  if cfg.sync.initial ~= "safe" then
    return false, "sync.initial currently supports only 'safe'"
  end
  if cfg.sync.remote_delete ~= "trash" and cfg.sync.remote_delete ~= "delete" then
    return false, "sync.remote_delete must be 'trash' or 'delete'"
  end
  return true
end

return M
