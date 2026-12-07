local M = {}
local api = vim.api
local document = require("config.excalidraw_document")
local refs = require("config.excalidraw_links")
local ns = api.nvim_create_namespace("user.excalidraw_canvas")
local viewers, sources, source_mode = {}, {}, {}
local padding, aspect, reading_scale = 2, 2, 12

local function notify(message)
  vim.notify(message, vim.log.levels.INFO, { title = "Excalidraw" })
end

local function window_options(win)
  local opts = vim.wo[win][0]
  opts.wrap, opts.number, opts.relativenumber = false, false, false
  opts.cursorline, opts.cursorcolumn, opts.list, opts.spell = false, false, false, false
  opts.signcolumn, opts.foldcolumn, opts.foldenable = "no", "0", false
  opts.conceallevel, opts.scrolloff, opts.sidescrolloff = 0, 0, 0
end

local function size(win)
  local info = vim.fn.getwininfo(win)[1]
  return math.max(1, info.width - info.textoff), math.max(1, info.height)
end

local function fit_scale(bounds, cols, rows)
  return math.max(2, (bounds.right - bounds.left) / math.max(1, cols - padding * 2),
    (bounds.bottom - bounds.top) / (math.max(1, rows - padding * 2) * aspect))
end

local function limit_axis(start, first, last, step, count)
  local margin = math.min(padding, math.floor((count - 1) / 2)) * step
  return math.max(first - margin, math.min(last + margin - step * count, start))
end

local function redraw(state, win)
  local cols, rows = size(win)
  local bounds = state.bounds
  local fit = fit_scale(bounds, cols, rows)
  local sx = state.fit and fit or state.scale or math.min(fit, reading_scale)
  local sy = sx * aspect
  local x = limit_axis(state.x or bounds.left - padding * sx, bounds.left, bounds.right, sx, cols)
  local y = limit_axis(state.y or bounds.top - padding * sy, bounds.top, bounds.bottom, sy, rows)
  local view = { x = x, y = y, sx = sx, sy = sy, cols = cols, rows = rows }
  local drawing = state.renderer.render(state.scene, view, state.by_id)
  local buf = state.buf
  local cursor = api.nvim_win_get_cursor(win)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, drawing.lines)
  vim.bo[buf].modified, vim.bo[buf].modifiable = false, false
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for name, definition in pairs(drawing.highlights) do api.nvim_set_hl(0, name, definition) end
  for _, mark in ipairs(drawing.marks) do
    api.nvim_buf_set_extmark(buf, ns, mark.row, mark.col, { end_col = mark.end_col, hl_group = mark.hl })
  end
  local row = math.min(cursor[1], #drawing.lines)
  api.nvim_win_set_cursor(win, { row, math.min(cursor[2], #drawing.lines[row]) })
  api.nvim_win_call(win, function() vim.fn.winrestview({ topline = 1, leftcol = 0 }) end)
  state.view, state.drawing, state.win = view, drawing, win
end

local function current_position(win)
  local row = api.nvim_win_get_cursor(win)[1]
  local col = api.nvim_win_call(win, function() return vim.fn.virtcol(".", true)[1] end)
  return row, col
end

local function zoom(state, win, factor)
  local view = state.view
  local row, col = current_position(win)
  local fit = fit_scale(state.bounds, view.cols, view.rows)
  local scale = math.max(2, math.min(math.max(reading_scale, fit * 2), view.sx * factor))
  state.fit, state.scale = false, scale
  state.x = view.x + (col - 0.5) * (view.sx - scale)
  state.y = view.y + (row - 0.5) * (view.sy - scale * aspect)
  redraw(state, win)
end

local function pan(state, win, dx, dy)
  local view = state.view
  state.fit, state.scale = false, view.sx
  state.x = view.x + dx * math.max(4, math.floor(view.cols / 5)) * view.sx
  state.y = view.y + dy * math.max(2, math.floor(view.rows / 5)) * view.sy
  redraw(state, win)
end

local function follow(state, items, win, always_select)
  local function open(item)
    if not item or not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= state.buf then return end
    api.nvim_set_current_win(win)
    require("config.obsidian_links").open_target(item.target, state.path, item.kind)
  end
  if #items == 1 and not always_select then open(items[1]) else refs.choose(items, open) end
end

local function follow_cell(state, win, row, col)
  local id = state.renderer.hit(state.drawing, row, col)
  local items = id and state.by_id[id]
  if not items then return false end
  follow(state, items, win)
  return true
end

function M.click(mouse)
  local win = mouse.winid or 0
  if win == 0 or (mouse.line or 0) < 1 or not api.nvim_win_is_valid(win) then return false end
  local state = viewers[api.nvim_win_get_buf(win)]
  if not state then return false end
  local origin = vim.fn.screenpos(win, 1, 1)
  local info = vim.fn.getwininfo(win)[1]
  local row = origin.row > 0 and (mouse.screenrow or 0) > 0 and mouse.screenrow - origin.row + 1 or mouse.line
  local col = (mouse.wincol or 0) - info.textoff
  local cols, rows = size(win)
  if not row or row < 1 or row > rows or col < 1 or col > cols then return false end
  api.nvim_set_current_win(win)
  if state.win ~= win or state.view.rows ~= rows or state.view.cols ~= cols then redraw(state, win) end
  local byte = vim.fn.virtcol2col(win, row, col)
  if byte > 0 then api.nvim_win_set_cursor(win, { row, byte - 1 }) end
  follow_cell(state, win, row, col)
  return true
end

local function show_source(state, win)
  source_mode[win] = state.source
  if api.nvim_buf_is_valid(state.source) then
    api.nvim_win_set_buf(win, state.source)
  else
    vim.cmd.edit({ args = { state.path }, magic = { file = false } })
    source_mode[win] = api.nvim_win_get_buf(win)
  end
end

local function set_keys(state)
  local function map(lhs, desc, callback)
    for _, key in ipairs(type(lhs) == "table" and lhs or { lhs }) do
      vim.keymap.set("n", key, function() callback(api.nvim_get_current_win()) end,
        { buffer = state.buf, silent = true, desc = desc })
    end
  end

  map("<LeftMouse>", "点击画布元素", function()
    if M.click(vim.fn.getmousepos()) then return end
    local images = package.loaded["config.image_zoom"]
    local mouse_key = images and images.click() or "<LeftMouse>"
    api.nvim_feedkeys(vim.keycode(mouse_key), "in", false)
  end)
  map({ "<CR>", "<leader>ml" }, "打开画布元素链接", function(win)
    local row, col = current_position(win)
    if not follow_cell(state, win, row, col) then notify("光标处没有画布链接") end
  end)
  map("<leader>mo", "查看画布出链", function(win)
    if #state.items > 0 then follow(state, state.items, win, true) else notify("画布中没有链接") end
  end)
  map("e", "查看画布 Markdown 源码", function(win) show_source(state, win) end)
  map("q", "退出 Excalidraw 画布", function(win)
    if state.origin and state.origin ~= state.source and api.nvim_buf_is_valid(state.origin) then
      api.nvim_win_set_buf(win, state.origin)
    else
      show_source(state, win)
    end
  end)
  map({ "+", "=" }, "放大画布", function(win) zoom(state, win, 0.8) end)
  map("-", "缩小画布", function(win) zoom(state, win, 1.25) end)
  map("0", "适应窗口", function(win)
    state.fit, state.x, state.y = true, nil, nil
    redraw(state, win)
  end)
  map("h", "向左平移画布", function(win) pan(state, win, -1, 0) end)
  map("j", "向下平移画布", function(win) pan(state, win, 0, 1) end)
  map("k", "向上平移画布", function(win) pan(state, win, 0, -1) end)
  map("l", "向右平移画布", function(win) pan(state, win, 1, 0) end)
  map("<ScrollWheelDown>", "向下滚动画布", function(win) pan(state, win, 0, 1) end)
  map("<ScrollWheelUp>", "向上滚动画布", function(win) pan(state, win, 0, -1) end)
end

function M.open(source)
  local current = api.nvim_get_current_buf()
  local win = api.nvim_get_current_win()
  source = source and source ~= 0 and source or current
  if viewers[source] then return source end
  local path = api.nvim_buf_get_name(source)
  local tick = api.nvim_buf_get_changedtick(source)
  local state = sources[source]
  if not state or state.tick ~= tick or state.path ~= path then
    local drawing = document.parse(api.nvim_buf_get_lines(source, 0, -1, false))
    if not drawing then return notify("当前文件不是 Excalidraw 画布") end
    if not drawing.scene then return notify("无法读取画布：" .. drawing.scene_error) end
    local renderer = require("config.excalidraw_render")
    local items = refs.items(drawing, require("config.obsidian_links"))
    local by_id = {}
    for _, item in ipairs(items) do
      by_id[item.id] = by_id[item.id] or {}
      table.insert(by_id[item.id], item)
    end
    local buf = state and state.buf or api.nvim_create_buf(false, true)
    state = state or { buf = buf, source = source }
    state.path, state.tick, state.scene = path, tick, drawing.scene
    state.renderer, state.bounds = renderer, renderer.bounds(drawing.scene)
    state.items, state.by_id = items, by_id
    if not viewers[buf] then
      sources[source], viewers[buf] = state, state
      api.nvim_buf_set_name(buf, "excalidraw://" .. buf .. "/" .. vim.fs.basename(path))
      vim.bo[buf].buftype, vim.bo[buf].bufhidden = "nofile", "hide"
      vim.bo[buf].swapfile, vim.bo[buf].undolevels = false, -1
      vim.bo[buf].filetype = "excalidraw_canvas"
      set_keys(state)
    end
  end

  local origin = current ~= source and current or vim.fn.bufnr("#")
  if origin ~= state.buf and origin > 0 then state.origin = origin end
  source_mode[win] = nil
  api.nvim_win_set_buf(win, state.buf)
  window_options(win)
  redraw(state, win)
  return state.buf
end

local function auto_open(buf)
  local win = api.nvim_get_current_win()
  if vim.bo[buf].filetype ~= "markdown" or vim.bo[buf].buftype ~= "" or source_mode[win] == buf
      or api.nvim_win_get_buf(win) ~= buf or not refs.is_drawing(buf) then return end
  vim.schedule(function()
    if not api.nvim_win_is_valid(win) or api.nvim_get_current_win() ~= win or api.nvim_win_get_buf(win) ~= buf
        or source_mode[win] == buf then return end
    M.open(buf)
  end)
end

function M.setup()
  api.nvim_create_user_command("ExcalidrawCanvas", function() M.open() end,
    { desc = "在 Neovim 中打开 Excalidraw 画布" })
  local group = api.nvim_create_augroup("UserExcalidrawCanvas", { clear = true })
  api.nvim_create_autocmd({ "FileType", "BufEnter" }, { group = group, callback = function(args)
    auto_open(args.buf)
  end })
  api.nvim_create_autocmd("BufLeave", { group = group, callback = function(args)
    local win = api.nvim_get_current_win()
    if source_mode[win] == args.buf then source_mode[win] = nil end
  end })
  api.nvim_create_autocmd({ "WinResized", "VimResized", "WinEnter", "BufWinEnter" }, { group = group, callback = function()
    local win = api.nvim_get_current_win()
    local state = viewers[api.nvim_win_get_buf(win)]
    if not state or not state.view then return end
    vim.schedule(function()
      if not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= state.buf then return end
      window_options(win)
      local cols, rows = size(win)
      if state.win ~= win or state.view.cols ~= cols or state.view.rows ~= rows then redraw(state, win) end
    end)
  end })
  api.nvim_create_autocmd("BufWipeout", { group = group, callback = function(args)
    local state = viewers[args.buf]
    if state then viewers[args.buf], sources[state.source] = nil, nil end
  end })
  api.nvim_create_autocmd("WinClosed", { group = group, callback = function(args)
    source_mode[tonumber(args.match)] = nil
  end })
  auto_open(api.nvim_get_current_buf())
end

return M
