local M = {}

local function executable(command)
  return command and vim.fn.executable(command) == 1
end

function M.check()
  vim.health.start("nvim-livesync")

  local plugin = require("nvim_livesync")
  local config = plugin.config
  local node = config and config.node or "node"
  if executable(node) then
    local version = vim.system({ node, "--version" }, { text = true }):wait(5000)
    local version_text = vim.trim(version.stdout or node)
    local major, minor, patch = version_text:match("v?(%d+)%.(%d+)%.(%d+)")
    major, minor, patch = tonumber(major), tonumber(minor), tonumber(patch)
    local supported = major and (major > 20 or (major == 20
      and (minor > 18 or (minor == 18 and patch >= 1))))
    if version.code == 0 and supported then
      vim.health.ok("Node.js 可用：" .. version_text)
    else
      vim.health.error("需要 Node.js 20.18.1 或更高版本，当前为：" .. version_text)
    end
  else
    vim.health.error("未找到 Node.js 程序：" .. tostring(node))
  end

  local scripts = vim.api.nvim_get_runtime_file("bridge/cli.mjs", false)
  if #scripts == 0 then
    vim.health.error("插件目录中未找到同步后台 bridge/cli.mjs")
  else
    vim.health.ok("已找到同步后台")
    local root = vim.fs.dirname(vim.fs.dirname(scripts[1]))
    local dependency = vim.fs.joinpath(root, "node_modules", "@vrtmrz", "livesync-commonlib", "package.json")
    if vim.fn.filereadable(dependency) == 1 then
      vim.health.ok("LiveSync 兼容库已安装")
    else
      vim.health.error("缺少 Node 依赖", { "请在此目录执行 npm ci --omit=dev：" .. root })
    end
  end

  if not config then
    vim.health.warn("尚未调用 setup() 配置插件")
    return
  end

  local valid, error_message = require("nvim_livesync.config").validate(config)
  if valid then
    vim.health.ok("插件配置有效")
  else
    vim.health.error(require("nvim_livesync.display").message(error_message))
  end
  if config.connection.resolve_ip then
    vim.health.warn("正在使用临时 DNS 指定地址：" .. config.connection.resolve_ip)
  end
  if config.connection.source == "obsidian_data" and config.connection.data_path then
    local manifest_path = vim.fs.joinpath(vim.fs.dirname(config.connection.data_path), "manifest.json")
    local ok, manifest = pcall(function()
      return vim.json.decode(table.concat(vim.fn.readfile(manifest_path), "\n"))
    end)
    if ok and manifest.version == "1.0.38" then
      vim.health.ok("Obsidian LiveSync 与已测试版本一致：1.0.38")
    elseif ok then
      vim.health.warn("Obsidian LiveSync 当前版本 " .. tostring(manifest.version)
        .. " 与已测试版本 1.0.38 不同")
    else
      vim.health.warn("无法读取 Obsidian LiveSync 版本信息：" .. manifest_path)
    end
  end
end

return M
