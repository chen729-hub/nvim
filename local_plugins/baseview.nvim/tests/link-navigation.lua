-- Run: nvim --headless -u NONE -l tests/link-navigation.lua
local plugin = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(plugin)
local baseview = require("baseview")
local vault = vim.fn.tempname()
vim.fn.mkdir(vault .. "/notes", "p")

local function check()
  local path = vault .. "/view.base"
  local source = vault .. "/notes/Source.md"
  local formula_target = vault .. "/Formula.md"
  local manual_target = vault .. "/notes/Manual.md"
  local formula_label = "中文链接的长别名中文链接的长别名中文链接的长别名"
  local property_link = "[[Manual|Related alias which wraps onto a second rendered line]]"
  vim.fn.writefile({
    "filters: file.basename == 'Source'",
    "formulas:",
    "  link: 'link(\"Formula.md#Section\", \"" .. formula_label .. "\")'",
    "views:",
    "  - type: table",
    "    order: [title, formula.link, related]",
    "  - type: cards",
    "    order: [title, formula.link, related]",
  }, path)
  vim.fn.writefile({ "---", "title: Source note", "related: '" .. property_link .. "'", "---" }, source)
  vim.fn.writefile({ "# Formula", "", "## Section" }, formula_target)
  vim.fn.writefile({ "# Manual" }, manual_target)

  local seen = {}
  baseview.setup({
    vault = vault,
    auto_open = false,
    parse_links = function(value)
      local first, last = value:find(property_link, 1, true)
      return first and { { first = first, last = last, target = "Manual", kind = "wiki" } } or {}
    end,
    follow_link = function(link, opts)
      assert(link.source == source)
      seen[#seen + 1] = link.target
      local is_formula = link.target == "Formula.md#Section"
      vim.cmd.edit(vim.fn.fnameescape(is_formula and formula_target or manual_target))
      if is_formula then vim.api.nvim_win_set_cursor(0, { 3, 0 }) end
      opts.on_open(vim.api.nvim_get_current_buf())
    end,
  })
  vim.wo.wrap = true
  vim.wo.conceallevel = 2

  local viewer = baseview.open(path)
  local state = baseview._states[viewer]
  local function rendered(kind)
    assert(vim.wait(5000, function() return state.data and state.data.view.type == kind and not state.proc end),
      table.concat(vim.api.nvim_buf_get_lines(viewer, 0, -1, false), "\n"))
  end
  rendered("table")

  local function follow(target, occurrence)
    local count = 0
    for line = 1, #state.lines do
      for _, span in ipairs(state.links[line] or {}) do
        if span.target == target then
          count = count + 1
          if count == (occurrence or 1) then
            vim.api.nvim_win_set_cursor(0, { line, span.first - 1 })
            local cursor = vim.api.nvim_win_get_cursor(0)
            baseview.follow_link()
            return cursor
          end
        end
      end
    end
    error("target not found in rendered view: " .. target)
  end

  local source_cursor = follow("Formula.md#Section", 2)
  assert(vim.api.nvim_buf_get_name(0) == formula_target and vim.fn.line(".") == 3)
  assert(vim.wo.wrap and vim.wo.conceallevel == 2, "note window options were not restored")
  assert(vim.b.baseview_return_buffer == viewer)
  vim.cmd.normal({ args = { "\15" }, bang = true })
  assert(vim.api.nvim_get_current_buf() == viewer, "jump list failed to return to the Base view")
  assert(vim.deep_equal(vim.api.nvim_win_get_cursor(0), source_cursor), "jump back did not restore the linked cell")
  assert(not vim.wo.wrap and vim.wo.conceallevel == 0, "base window options were not reapplied")

  follow("Manual", 2)
  assert(vim.api.nvim_buf_get_name(0) == manual_target)
  baseview.open()
  assert(vim.api.nvim_get_current_buf() == viewer)

  for line, text in ipairs(state.lines) do
    local col = text:find("Source note", 1, true)
    if col and state.targets[line] then
      vim.api.nvim_win_set_cursor(0, { line, col - 1 })
      baseview.follow_link()
      break
    end
  end
  assert(vim.api.nvim_buf_get_name(0) == source and #seen == 2, "plain cell should open its row's note")

  baseview.open()
  local original_win = vim.api.nvim_get_current_win()
  vim.cmd.vnew()
  vim.wo.wrap = true
  vim.wo.conceallevel = 2
  baseview.open(path)
  follow("Formula.md#Section")
  assert(vim.api.nvim_buf_get_name(0) == formula_target)
  assert(vim.wo.wrap and vim.wo.conceallevel == 2, "note options leaked from a base open in two windows")
  assert(vim.api.nvim_win_get_buf(original_win) == viewer)
  vim.cmd.close()
  assert(vim.api.nvim_get_current_buf() == viewer)
  baseview.cycle_view(1)
  rendered("cards")
  follow("Formula.md#Section")
  assert(vim.api.nvim_buf_get_name(0) == formula_target)
end

local ok, err = xpcall(check, debug.traceback)
vim.fn.delete(vault, "rf")
assert(ok, err)
print("Base link navigation passed: wrapped formula links, property links, row fallback, jump back, cards")
