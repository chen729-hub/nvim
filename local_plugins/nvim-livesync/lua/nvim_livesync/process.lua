local M = {}
M.__index = M

local function decode_lines(buffer, chunk, callback)
  buffer = buffer .. (chunk or "")
  while true do
    local idx = buffer:find("\n", 1, true)
    if not idx then
      break
    end
    local line = buffer:sub(1, idx - 1)
    buffer = buffer:sub(idx + 1)
    if line ~= "" then
      callback(line)
    end
  end
  return buffer
end

function M.new(opts)
  return setmetatable({
    opts = opts,
    proc = nil,
    stdout_buffer = "",
    stderr_buffer = "",
    log_lines = {},
    protocol_events = {},
    requests = {},
    next_id = 0,
    pending = {},
  }, M)
end

function M:start(config, on_event, on_exit)
  if self.proc then
    return false, "bridge is already running"
  end

  self.on_event = on_event
  local cmd = { self.opts.node, self.opts.script, "serve" }
  local options = {
    cwd = self.opts.cwd,
    stdin = true,
    text = true,
    stdout = function(err, data)
      if err then
        vim.schedule(function()
          on_event({ event = "protocol_error", message = err })
        end)
        return
      end
      self.stdout_buffer = decode_lines(self.stdout_buffer, data, function(line)
        vim.schedule(function()
          local ok, message = pcall(vim.json.decode, line)
          if not ok then
            on_event({ event = "protocol_error", message = "invalid bridge JSON: " .. line })
            return
          end
          table.insert(self.protocol_events, message.event or ("response:" .. tostring(message.id)))
          if #self.protocol_events > 100 then
            table.remove(self.protocol_events, 1)
          end
          if message.id and self.pending[message.id] then
            local cb = self.pending[message.id]
            self.pending[message.id] = nil
            cb(message.error, message.result)
          else
            on_event(message)
          end
        end)
      end)
    end,
    stderr = function(_, data)
      self.stderr_buffer = decode_lines(self.stderr_buffer, data, function(line)
        vim.schedule(function()
          table.insert(self.log_lines, line)
          if #self.log_lines > 100 then
            table.remove(self.log_lines, 1)
          end
          on_event({ event = "log", level = "debug", message = line })
        end)
      end)
    end,
  }
  local on_process_exit = function(result)
    vim.schedule(function()
      self.last_exit = result
      self.proc = nil
      for id, cb in pairs(self.pending) do
        self.pending[id] = nil
        cb("bridge exited before replying", nil)
      end
      on_exit(result)
    end)
  end

  local ok, process_or_error = pcall(vim.system, cmd, options, on_process_exit)
  if not ok then
    return false, tostring(process_or_error)
  end
  self.proc = process_or_error

  table.insert(self.requests, "configure")
  local wrote, write_error = pcall(
    self.proc.write,
    self.proc,
    vim.json.encode({ type = "configure", config = config }) .. "\n"
  )
  if not wrote then
    self.proc:kill(15)
    self.proc = nil
    return false, tostring(write_error)
  end
  return true
end

function M:request(method, params, callback)
  if not self.proc then
    callback("bridge is not running", nil)
    return
  end
  self.next_id = self.next_id + 1
  local id = self.next_id
  self.pending[id] = callback
  table.insert(self.requests, method)
  self.proc:write(vim.json.encode({ id = id, method = method, params = params or {} }) .. "\n")
end

function M:stop()
  if self.proc then
    self:request("stop", {}, function() end)
  end
end

function M:kill()
  if self.proc then
    self.proc:kill(15)
  end
end

return M
