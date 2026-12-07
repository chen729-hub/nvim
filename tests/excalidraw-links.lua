-- Run: nvim --headless -u NONE -i NONE -l tests/excalidraw-links.lua
local config = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(config)
vim.g.mapleader = " "

local api = vim.api
local folder = vim.fn.tempname()
vim.fn.mkdir(folder, "p")
local target = folder .. "/Target.md"
local drawing = folder .. "/Drawing & #1.md"

local function edit(path)
  vim.cmd.edit({ args = { path }, magic = { file = false } })
  require("config.markdown").keys(api.nvim_get_current_buf())
end

local function press(keys)
  api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

local function check()
  local scene = {
    elements = {
      { id = "shape", type = "rectangle", link = "[[Target]]" },
      { id = "arrow", type = "arrow", link = "./Target.md#Section" },
      { id = "deleted", type = "ellipse", link = "[[Missing]]", isDeleted = true },
    },
  }
  local lines = {
    "---", "excalidraw-plugin: parsed", "---", "", "# Excalidraw Data", "",
    "## Text Elements", "", "Label [[Target#Section|Shown]] ^text", "",
    "Shape label ^shape", "", "## Element Links", "", "shape: [[Target]]", "",
    "%%", "## Drawing", "```json", vim.json.encode(scene), "```", "%%",
  }
  vim.fn.writefile(lines, drawing)
  vim.fn.writefile({ "# Target", "", "## Section", "content" }, target)
  edit(drawing)
  local source = api.nvim_get_current_buf()
  assert(vim.fn.maparg("<leader>md", "n") ~= "", "missing canvas mapping")
  api.nvim_win_set_cursor(0, { 9, 0 })
  press(" ml")
  assert(api.nvim_buf_get_name(0) == target and vim.fn.line(".") == 3, "text element did not jump to heading")
  press("<C-o>")
  assert(api.nvim_get_current_buf() == source and vim.deep_equal(api.nvim_win_get_cursor(0), { 9, 0 }))

  api.nvim_win_set_cursor(0, { 11, 0 })
  press(" ml")
  assert(api.nvim_buf_get_name(0) == target and vim.fn.line(".") == 1, "element link did not jump from label")
  press("<C-o>")

  local seen
  vim.ui.select = function(items, opts, on_choice)
    assert(opts.prompt == "Excalidraw 画布链接")
    assert(opts.format_item(items[1]):find("Label Shown", 1, true), "canvas alias missing from picker")
    seen = items
    on_choice(items[3])
  end
  api.nvim_win_set_cursor(0, { 1, 0 })
  press(" ml")
  assert(seen and #seen == 3 and seen[3].target == "./Target.md#Section", "missing hidden arrow link")
  assert(api.nvim_buf_get_name(0) == target and vim.fn.line(".") == 3, "picker did not follow arrow link")
  press("<C-o>")

  seen = nil
  press(" mo")
  assert(seen and #seen == 3, "outgoing key did not list canvas links")
  press("<C-o>")
  assert(not vim.bo.modified and vim.deep_equal(vim.fn.readfile(drawing), lines), "canvas source changed")

  edit(target)
  assert(vim.fn.maparg("<leader>md", "n") == "", "canvas mapping leaked into a regular note")
end

local ok, err = xpcall(check, debug.traceback)
vim.fn.delete(folder, "rf")
assert(ok, err)
print("Excalidraw link navigation passed: labels, element links, picker, return, no writes")
