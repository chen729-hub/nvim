local M = {}

local function required_env(name)
  local value = vim.env[name]
  assert(value and value ~= "", name .. " is required")
  return value
end

function M.run()
  local plugin = require("nvim_livesync")
  local database = required_env("NVIM_LIVESYNC_SMOKE_DATABASE")
  local vault = required_env("NVIM_LIVESYNC_SMOKE_VAULT")
  assert(database:match("_nvim_dev$"), "live smoke test refuses a non-development database")

  plugin.setup({
    vault_path = vault,
    state_dir = vim.fs.joinpath(vault, ".nvim-livesync"),
    connection = {
      source = "obsidian_data",
      data_path = required_env("NVIM_LIVESYNC_SMOKE_DATA"),
      database_override = database,
      resolve_ip = vim.env.NVIM_LIVESYNC_SMOKE_RESOLVE_IP,
      allow_initialize_empty = true,
    },
  })
  plugin.start()

  local ready = vim.wait(60000, function()
    return plugin.status.phase == "watching"
      or plugin.status.phase == "error"
      or plugin.bridge.last_exit ~= nil
  end, 50)
  assert(ready, "timed out waiting for the bridge; protocol: "
    .. table.concat(plugin.bridge.protocol_events or {}, ",")
    .. "; requests: " .. table.concat(plugin.bridge.requests or {}, ",")
    .. "; exit: " .. vim.inspect(plugin.bridge.last_exit)
    .. "; stderr: " .. table.concat(plugin.bridge.log_lines or {}, " | "))
  assert(plugin.status.phase == "watching", plugin.status.last_error or "bridge did not become ready")

  local doctor_result = nil
  local doctor_error = nil
  plugin.bridge:request("doctor", {}, function(err, result)
    doctor_error = err
    doctor_result = result
  end)
  assert(vim.wait(30000, function()
    return doctor_result ~= nil or doctor_error ~= nil
  end, 50), "timed out waiting for doctor")
  assert(not doctor_error, doctor_error)
  assert(doctor_result.connected == true, "doctor did not report a connection")
  assert(doctor_result.database == database, "doctor connected to an unexpected database")

  print(vim.json.encode({
    phase = plugin.status.phase,
    database = doctor_result.database,
    connected = doctor_result.connected,
    encrypted = doctor_result.encrypted,
    path_obfuscation = doctor_result.path_obfuscation,
    doc_count = doctor_result.doc_count,
  }))

  plugin.stop()
  assert(vim.wait(15000, function()
    return not plugin.bridge.proc
  end, 50), "bridge did not stop cleanly; stderr: "
    .. table.concat(plugin.bridge.log_lines or {}, " | "))
end

return M
