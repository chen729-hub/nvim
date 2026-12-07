local api = vim.api
local display = require("nvim_livesync.display")
local M = {}
local marks = api.nvim_create_namespace("LiveSyncReview")
local labels = {
  different = { "不同", "DiffChange" }, local_only = { "本地", "DiffAdd" },
  remote_only = { "远端", "DiffAdd" }, remote_unreadable = { "异常", "DiagnosticWarn" },
}
local hint = "j/k 选笔记   / 筛选   Tab 切换   u 上传   d 下载   r 刷新   q 关闭"

local function clean(value)
  return (tostring(value):gsub("[%c]", " "))
end

local function write(pane, lines)
  vim.bo[pane.buf].modifiable = true
  api.nvim_buf_set_lines(pane.buf, 0, -1, false, lines)
  vim.bo[pane.buf].modifiable = false
  api.nvim_buf_clear_namespace(pane.buf, marks, 0, -1)
end

local function status(panel, message)
  write(panel.footer, { clean(message or ""), hint })
end

local function layout()
  local width = math.max(12, vim.o.columns - 4)
  local height = math.max(12, vim.o.lines - vim.o.cmdheight - 4)
  local wide = width >= 104
  local sidebar = wide and math.min(52, math.floor(width * 0.30)) or width
  local top = wide and 0 or math.min(9, math.floor(height * 0.42))
  local preview_col = wide and sidebar or 0
  local half = math.floor((width - preview_col) / 2)
  local function box(row, col, outer_width, outer_height, title)
    return { relative = "editor", row = row + 1, col = col + 2, width = math.max(1, outer_width - 2),
      height = math.max(1, outer_height - 2), title = " " .. title .. " ", title_pos = "left",
      border = "rounded", style = "minimal", zindex = 55 }
  end
  return {
    query = box(0, 0, sidebar, 3, "筛选笔记"),
    list = box(3, 0, sidebar, (wide and height - 4 or top) - 3, "差异笔记"),
    left = box(top, preview_col, half, height - top - 4, "本地版本"),
    right = box(top, preview_col + half, width - preview_col - half, height - top - 4, "远端版本"),
    footer = box(height - 4, 0, width, 4, "LiveSync · 版本比对"),
  }
end

local function open_pane(config, enter)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
  local win = api.nvim_open_win(buf, enter, config)
  vim.wo[win].wrap = false
  vim.wo[win].winhighlight = "Normal:NormalFloat,FloatBorder:FloatBorder,FloatTitle:Title"
  return { buf = buf, win = win }
end

local function lines_of(text)
  if text == "" then return {} end
  local lines = vim.split(text, "\n", { plain = true })
  if lines[#lines] == "" then table.remove(lines) end
  return lines
end

local function render_versions(panel, result)
  local left, right = lines_of(result.local_text), lines_of(result.remote_text)
  local left_rows, right_rows, colors = {}, {}, {}
  local li, ri = 1, 1
  local function append(take_left, take_right, left_hl, right_hl)
    local function numbered(number, value)
      return ("%4d │ %s"):format(number, (value:gsub("\r$", "␍")))
    end
    left_rows[#left_rows + 1] = take_left and numbered(li, left[li]) or ""
    right_rows[#right_rows + 1] = take_right and numbered(ri, right[ri]) or ""
    if left_hl then colors[#colors + 1] = { #left_rows - 1, left_hl, right_hl } end
    if take_left then li = li + 1 end
    if take_right then ri = ri + 1 end
  end
  local hunks = vim.diff(result.local_text, result.remote_text, { result_type = "indices", algorithm = "histogram" })
  for _, hunk in ipairs(hunks) do
    local start = hunk[1] + (hunk[2] == 0 and 1 or 0)
    while li < start do append(true, true) end
    for index = 1, math.max(hunk[2], hunk[4]) do
      local has_left, has_right = index <= hunk[2], index <= hunk[4]
      append(has_left, has_right, has_left and (has_right and "DiffChange" or "DiffDelete") or "Comment",
        has_right and (has_left and "DiffChange" or "DiffAdd") or "Comment")
    end
  end
  while li <= #left do append(true, true) end
  for side, pane in ipairs({ panel.left, panel.right }) do
    write(pane, side == 1 and left_rows or right_rows)
    for _, mark in ipairs(colors) do
      api.nvim_buf_set_extmark(pane.buf, marks, mark[1], 0, { line_hl_group = mark[side + 1] })
    end
    local first = colors[1] and colors[1][1] + 1 or 1
    api.nvim_win_set_cursor(pane.win, { first, 0 })
    api.nvim_win_call(pane.win, function() vim.cmd("normal! zz") end)
  end
end

local function select_entry(panel)
  local row = api.nvim_win_get_cursor(panel.list.win)[1]
  local entry = panel.visible[row]
  if panel.selected == entry then return end
  panel.selected, panel.pending, panel.expected = entry, nil, nil
  panel.preview_id = panel.preview_id + 1
  local id = panel.preview_id
  write(panel.left, {})
  write(panel.right, {})
  if not entry then return end
  status(panel, "正在读取  " .. entry.path)
  vim.defer_fn(function()
    if M.current ~= panel or panel.preview_id ~= id then return end
    panel.request("diff_content", { path = entry.path }, function(err, result)
      if M.current ~= panel or panel.preview_id ~= id then return end
      if err then return status(panel, err .. "   r 重试") end
      panel.expected = result.expected
      if not result.previewable then
        return status(panel, entry.path .. "   " .. display.message(result.reason))
      end
      render_versions(panel, result)
      local summary = ({ local_only = "仅本地存在", remote_only = "仅远端存在" })[entry.status]
      status(panel, entry.path .. (summary and "   " .. summary or ""))
    end)
  end, 65)
end

local function filter(panel, preferred)
  local query = vim.fn.tolower(api.nvim_buf_get_lines(panel.query.buf, 0, 1, false)[1] or "")
  local rows, selected = {}, 1
  panel.visible = {}
  for _, entry in ipairs(panel.entries) do
    if vim.fn.tolower(entry.path):find(query, 1, true) then
      table.insert(panel.visible, entry)
      rows[#rows + 1] = labels[entry.status][1] .. "  " .. clean(entry.path)
      if entry.path == preferred then selected = #rows end
    end
  end
  write(panel.list, #rows > 0 and rows or { #panel.entries == 0 and "两端内容一致" or "无匹配笔记" })
  for index, entry in ipairs(panel.visible) do
    local label = labels[entry.status]
    api.nvim_buf_set_extmark(panel.list.buf, marks, index - 1, 0, { end_col = #label[1], hl_group = label[2] })
  end
  api.nvim_win_set_cursor(panel.list.win, { selected, 0 })
  select_entry(panel)
  if #rows == 0 then status(panel, #panel.entries == 0 and "比较完成 · 没有待处理的差异" or "请调整筛选条件") end
end

local function refresh(panel)
  if panel.loading or panel.busy then return end
  local preferred = panel.selected and panel.selected.path
  panel.loading, panel.selected, panel.pending, panel.expected = true, nil, nil, nil
  panel.preview_id = panel.preview_id + 1
  panel.visible = {}
  write(panel.list, { "正在比较…" })
  write(panel.left, {})
  write(panel.right, {})
  status(panel, "正在连接并比较笔记…")
  panel.request("compare", {}, function(err, entries)
    if M.current ~= panel then return end
    panel.loading = false
    if err then
      panel.entries = {}
      write(panel.list, { "比较失败 · 按 r 重试" })
      return status(panel, err)
    end
    panel.entries = entries
    filter(panel, preferred)
  end)
end

function M.progress(side, count)
  local panel = M.current
  if panel and panel.loading then
    status(panel, ("正在扫描%s · %d 项"):format(side == "local" and "本地" or "远端", count))
  end
end

local function resolve(panel, direction, confirmed)
  local entry = panel.selected
  if panel.busy or panel.loading or not entry then return end
  if not panel.expected then return status(panel, "此版本暂不可传输。请按 r 重新读取。") end
  local source = direction == "push" and "local_hash" or "remote_hash"
  if type(panel.expected[source]) ~= "string" then return status(panel, "所选来源没有这篇笔记") end
  local action = direction == "push" and "上传本地版本" or "下载远端版本"
  if not confirmed then
    panel.pending = direction
    return status(panel, action .. "？  " .. entry.path .. "   Enter 确认 · Esc 取消")
  end
  panel.busy, panel.pending = true, nil
  status(panel, action .. "中…")
  panel.request(direction, { path = entry.path, force = true, expected = panel.expected }, function(err, result)
    if M.current ~= panel then return end
    panel.busy = false
    if err then return status(panel, err) end
    if result.outcome == "pulled" or result.outcome == "pushed" or result.outcome == "unchanged" then
      for index, item in ipairs(panel.entries) do
        if item == entry then table.remove(panel.entries, index) break end
      end
      local row = api.nvim_win_get_cursor(panel.list.win)[1]
      local next_item = panel.visible[row + 1] or panel.visible[row - 1]
      filter(panel, next_item and next_item.path)
      if not panel.selected then status(panel, display.outcome(result.outcome) .. " · " .. entry.path) end
    else
      status(panel, display.outcome(result.outcome) .. " · " .. entry.path)
    end
  end)
end

function M.close()
  local panel = M.current
  if not panel then return end
  M.current = nil
  api.nvim_del_augroup_by_id(panel.group)
  for _, pane in ipairs(panel.panes) do
    if api.nvim_win_is_valid(pane.win) then api.nvim_win_close(pane.win, true) end
  end
  if api.nvim_win_is_valid(panel.origin) then api.nvim_set_current_win(panel.origin) end
end

function M.open(request)
  if M.current then
    api.nvim_set_current_win(M.current.list.win)
    return M.current
  end
  local panel = { request = request, entries = {}, visible = {}, preview_id = 0, panes = {},
    origin = api.nvim_get_current_win(), group = api.nvim_create_augroup("LiveSyncReview", { clear = true }) }
  local configs = layout()
  for _, name in ipairs({ "query", "list", "left", "right", "footer" }) do
    local pane = open_pane(configs[name], name == "list")
    panel[name] = pane
    table.insert(panel.panes, pane)
  end
  M.current = panel
  vim.bo[panel.query.buf].modifiable = true
  vim.wo[panel.list.win].cursorline = true
  for _, pane in ipairs({ panel.left, panel.right }) do vim.wo[pane.win].scrollbind = true end
  local function focus(name) api.nvim_set_current_win(panel[name].win) end
  local function cancel()
    if panel.pending then
      panel.pending = nil
      status(panel, panel.selected.path)
    else
      M.close()
    end
  end
  for index, pane in ipairs(panel.panes) do
    local function key(lhs, callback, mode)
      vim.keymap.set(mode or "n", lhs, callback, { buffer = pane.buf, nowait = true, silent = true })
    end
    key("q", M.close)
    key("<Esc>", cancel)
    key("r", function() refresh(panel) end)
    key("u", function() resolve(panel, "push") end)
    key("d", function() resolve(panel, "pull") end)
    key("<CR>", function()
      if panel.pending then resolve(panel, panel.pending, true) else focus(pane == panel.list and "left" or "list") end
    end)
    key("/", function() focus("query"); vim.cmd("startinsert!") end)
    key("<Tab>", function()
      api.nvim_set_current_win(panel.panes[index % 4 + 1].win)
    end)
    if pane == panel.query then
      key("<CR>", function() vim.cmd.stopinsert(); focus("list") end, "i")
      key("<Esc>", function() vim.cmd.stopinsert(); focus("list") end, "i")
    end
    api.nvim_create_autocmd("WinClosed", { group = panel.group, pattern = tostring(pane.win),
      callback = function() vim.schedule(function() if M.current == panel then M.close() end end) end })
  end
  api.nvim_create_autocmd("CursorMoved", { group = panel.group, buffer = panel.list.buf,
    callback = function() select_entry(panel) end })
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { group = panel.group, buffer = panel.query.buf,
    callback = function() if not panel.loading then filter(panel) end end })
  api.nvim_create_autocmd("VimResized", { group = panel.group, callback = function()
    for name, config in pairs(layout()) do api.nvim_win_set_config(panel[name].win, config) end
  end })
  refresh(panel)
  return panel
end

return M
