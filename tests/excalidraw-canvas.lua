-- Run: nvim --headless -u NONE -i NONE -l tests/excalidraw-canvas.lua
local config = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(config)
vim.g.mapleader = " "
vim.o.mouse = "a"
vim.o.columns, vim.o.lines = 104, 34

local api = vim.api
local folder = vim.fn.tempname()
vim.fn.mkdir(folder, "p")
local drawing = folder .. "/Drawing & #1.md"
local target = folder .. "/Target.md"
local label = "画布链接"

local function press(keys)
  api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

local function view()
  return api.nvim_buf_get_lines(0, 0, -1, false)
end

local function label_position()
  for row, text in ipairs(view()) do
    local col = text:find(label, 1, true)
    if col then return row, col end
  end
  error("CJK link label not visible on the canvas")
end

local function click_label()
  local win = api.nvim_get_current_win()
  local row, col = label_position()
  vim.cmd.redraw()
  local pos = vim.fn.screenpos(win, row, col)
  assert(pos.row > 0 and pos.endcol == pos.col + 1, "CJK label must occupy two display columns")
  api.nvim_input_mouse("left", "press", "", 0, pos.row - 1, pos.endcol - 1)
  -- In -l scripts the normal-mode loop is paused. Consume the queued mouse
  -- key with its actual grid position, then dispatch it through the mapping.
  assert(vim.fn.getcharstr(1) ~= "", "no queued mouse event")
  local key = vim.fn.getcharstr(0)
  assert(key == vim.keycode("<LeftMouse>") and vim.fn.getmousepos().screencol == pos.endcol)
  api.nvim_feedkeys(key, "xt", false)
end

local function assert_target()
  assert(api.nvim_buf_get_name(0) == target and vim.fn.line(".") == 3, "link did not open the actual file at its heading")
end

local function check()
  local scene = {
    elements = {
      { id = "box", type = "rectangle", x = 5, y = 10, width = 200, height = 110, strokeColor = "#1971c2" },
      { id = "label", type = "text", x = 40, y = 48, width = 96, height = 26, fontSize = 24, text = label },
      { id = "arrow", type = "arrow", x = 205, y = 63, width = 280, height = 61, points = { { 0, 0 }, { 280, 61 } }, endArrowhead = "arrow" },
      { id = "end", type = "ellipse", x = 490, y = 98, width = 64, height = 60 },
    },
  }
  local lines = {
    "---", "excalidraw-plugin: parsed", "---", "", "# Excalidraw Data", "",
    "## Text Elements", "", "[[Target#Section|" .. label .. "]] ^label", "",
    "%%", "## Drawing", "```json", vim.json.encode(scene), "```", "%%",
  }
  vim.fn.writefile(lines, drawing)
  vim.fn.writefile({ "# Target", "", "## Section", "content" }, target)
  vim.cmd.edit({ args = { drawing }, magic = { file = false } })
  local source = api.nvim_get_current_buf()

  local canvas = require("config.excalidraw_canvas")
  canvas.setup()
  vim.cmd.ExcalidrawCanvas()
  local canvas_buf = api.nvim_get_current_buf()
  assert(canvas_buf ~= source and vim.bo.filetype == "excalidraw_canvas", "drawing did not open in a native canvas buffer")
  assert(not vim.bo.modifiable and not vim.bo.modified, "canvas must be read-only")
  local original = view()
  label_position()
  assert(not table.concat(original, "\n"):find("```json", 1, true), "raw drawing data leaked into canvas")

  click_label()
  assert_target()
  press("<C-o>")
  assert(api.nvim_get_current_buf() == canvas_buf, "Ctrl-O did not return to the canvas")
  assert(vim.deep_equal(view(), original), "canvas viewport changed on return")

  local row, col = label_position()
  api.nvim_win_set_cursor(0, { row, col - 1 })
  press(" ml")
  assert_target()
  press("<C-o>")
  assert(api.nvim_get_current_buf() == canvas_buf, "keyboard link broke the jump list")

  press("+")
  local zoomed = view()
  assert(not vim.deep_equal(zoomed, original), "zoom did not redraw the geometry")
  press("jl")
  assert(not vim.deep_equal(view(), zoomed), "pan did not move the viewport")
  press("0")
  assert(vim.deep_equal(view(), original), "fit did not restore the original viewport")

  local win = api.nvim_get_current_win()
  local width = api.nvim_win_get_width(win)
  vim.cmd("belowright 18vnew")
  api.nvim_set_current_win(win)
  assert(api.nvim_win_get_width(win) ~= width, "test window width did not change")
  api.nvim_exec_autocmds("WinResized", {})
  assert(vim.wait(500, function() return not vim.deep_equal(view(), original) end), "resize did not redraw canvas")
  click_label()
  assert_target()
  press("<C-o>")
  assert(api.nvim_get_current_buf() == canvas_buf, "resized canvas was lost after following its link")

  press("e")
  assert(api.nvim_get_current_buf() == source and not vim.bo.modified, "raw drawing did not reopen intact")
  assert(vim.deep_equal(view(), lines) and vim.deep_equal(vim.fn.readfile(drawing), lines), "canvas changed the source Markdown")
end

local ok, err = xpcall(check, debug.traceback)
vim.fn.delete(folder, "rf")
assert(ok, err)
print("Excalidraw canvas passed: terminal mouse, CJK links, keyboard, jumps, viewport, resize, source intact")
