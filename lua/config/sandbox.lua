local M = {}

local network_enabled = true

function M.network_enabled()
  return network_enabled
end

function M.toggle_network()
  network_enabled = not network_enabled
  return network_enabled
end

return M
