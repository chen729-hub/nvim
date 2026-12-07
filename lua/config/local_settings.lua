local cfg = {}
local config_dir = vim.fn.stdpath("config")

-- 优先从持久化配置文件 livesync.json 读取 vault_path 与 resolve_ip
local livesync_path = vim.fs.joinpath(config_dir, "livesync.json")
local stat = vim.uv.fs_stat(livesync_path)
if stat then
  local fd = vim.uv.fs_open(livesync_path, "r", 438)
  if fd then
    local content = vim.uv.fs_read(fd, stat.size, 0)
    vim.uv.fs_close(fd)
    local ok, data = pcall(vim.json.decode, content or "")
    if ok and type(data) == "table" then
      if type(data.vault_path) == "string" and vim.trim(data.vault_path) ~= "" then
        cfg.vault_path = vim.fn.expand(vim.trim(data.vault_path))
      end
      if type(data.connection) == "table"
        and type(data.connection.resolve_ip) == "string"
        and vim.trim(data.connection.resolve_ip) ~= ""
      then
        cfg.livesync_resolve_ip = vim.trim(data.connection.resolve_ip)
      end
    end
  end
end

-- 可选兼容：若本机仍存在 local.lua（如额外配置 github_user / github_proxy），则合并覆盖
local local_lua = vim.fs.joinpath(config_dir, "local.lua")
if vim.uv.fs_stat(local_lua) then
  local ok, extra = pcall(dofile, local_lua)
  if ok and type(extra) == "table" then
    cfg = vim.tbl_extend("force", cfg, extra)
  end
end

return cfg
