-- Extend render-markdown's table renderer and work around Neovim's
-- conceal_lines + virt_lines_above scroll-up snap-back and incremental
-- redraw corruption.
--
-- Root causes in Neovim 0.12 with wrapped tables (pipe_table.wrap = true):
--   1. render-markdown conceals wrapped rows (conceal_lines = "") and attaches
--      their virtual lines with virt_lines_above = true on the next visible row.
--      Scrolling up (<ScrollWheelUp> / <C-y>) can land w_topline on a concealed
--      row; update_topline then ignores w_topfill, counts all virt_lines_above
--      at once, and snaps w_topline back down in an infinite loop.
--   2. Incremental window scrolling / anti-conceal changes around conceal_lines
--      + virt_lines_above leave stale duplicate rows on screen until a window
--      redraw invalidates w_lines.
local M = {}

local pending_redraw = false

local function redraw_screen(immediate)
  local function do_redraw()
    local m = vim.api.nvim_get_mode()
    if m.blocking then return end
    if m.mode == "n" then
      pcall(vim.cmd, "redraw!")
    elseif immediate then
      pcall(vim.cmd, "redraw")
    end
  end
  if immediate then
    do_redraw()
    return
  end
  if pending_redraw then return end
  pending_redraw = true
  vim.schedule(function()
    pending_redraw = false
    do_redraw()
  end)
end

local function has_replacements(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return false end
  local ui = require("render-markdown.core.ui")
  local dec = ui.cache[buf]
  if dec and type(dec.generated) == "table" then
    return #dec.generated > 0
  end
  local marks = vim.api.nvim_buf_get_extmarks(buf, ui.ns, 0, -1, { details = true })
  for _, m in ipairs(marks) do
    if m[4] and m[4].conceal_lines ~= nil then
      return true
    end
  end
  return false
end

local function wheel_lines()
  local v = tonumber((vim.o.mousescroll or ""):match("ver:(%d+)"))
  return (v and v > 0) and v or 3
end

local function collect_marks(buf, top_lnum, bottom_lnum)
  local ui = require("render-markdown.core.ui")
  local start_row = math.max(0, top_lnum - 120)
  local end_row = math.min(vim.api.nvim_buf_line_count(buf) - 1, math.max(top_lnum + 20, bottom_lnum + 10))
  local marks = vim.api.nvim_buf_get_extmarks(buf, ui.ns, { start_row, 0 }, { end_row, -1 }, {
    details = true,
    overlap = true,
  })
  local hidden, above, below = {}, {}, {}
  for _, m in ipairs(marks) do
    local r, d = m[2], m[4]
    if d.conceal_lines ~= nil then
      local er = d.end_row or r
      if er > r and d.end_col == 0 then er = er - 1 end
      for row = r, er do
        hidden[row + 1] = true
      end
    end
    if d.virt_lines and #d.virt_lines > 0 then
      if d.virt_lines_above then
        above[r + 1] = (above[r + 1] or 0) + #d.virt_lines
      else
        below[r + 1] = (below[r + 1] or 0) + #d.virt_lines
      end
    end
  end
  return hidden, above, below
end

local function prev_visible_line(lnum, hidden)
  local r = lnum - 1
  while r >= 1 do
    local fc = vim.fn.foldclosed(r)
    if fc ~= -1 then
      r = fc
      if not hidden[r] then return r end
      r = r - 1
    elseif not hidden[r] then
      return r
    else
      r = r - 1
    end
  end
  return 0
end

local function apply_view(view)
  vim.fn.winrestview(view)
  pcall(vim.cmd, "redraw")
  return vim.fn.winsaveview()
end

-- Step upward by `count` screen lines without letting Neovim's native scroll_up
-- land w_topline on a conceal_lines row above a virt_lines_above block.
function M.scroll_up(win, count)
  win = (win and win > 0 and vim.api.nvim_win_is_valid(win)) and win or vim.api.nvim_get_current_win()
  count = math.max(1, count or 1)
  local buf = vim.api.nvim_win_get_buf(win)
  if not has_replacements(buf) then
    vim.api.nvim_win_call(win, function()
      vim.cmd("normal! " .. count .. "\25")
    end)
    return
  end

  vim.api.nvim_win_call(win, function()
    local init_view = vim.fn.winsaveview()
    local h = vim.api.nvim_win_get_height(win)
    local hidden, above, below = collect_marks(buf, init_view.topline, math.max(init_view.topline + h, init_view.lnum))

    for _ = 1, count do
      local v = vim.fn.winsaveview()
      if v.skipcol > 0 then
        -- Still partway through a soft-wrapped line: native 1<C-y> only reduces skipcol.
        vim.cmd("normal! 1\25")
      else
        local pv = prev_visible_line(v.topline, hidden)
        local fill_max = (above[v.topline] or 0) + (pv >= 1 and (below[pv] or 0) or 0)
        if v.topfill < fill_max then
          local target_fill = v.topfill + 1
          local target_lnum = v.lnum
          local after = apply_view({ topline = v.topline, topfill = target_fill, lnum = target_lnum })
          -- Keeping the old cursor visible can move topline DOWN when adding
          -- a separator above it. Treat that as a failed upward step too.
          while (after.topline > v.topline
            or (after.topline == v.topline and after.topfill <= v.topfill))
            and target_lnum > v.topline do
            local nl = prev_visible_line(target_lnum, hidden)
            target_lnum = nl >= v.topline and nl or v.topline
            after = apply_view({ topline = v.topline, topfill = target_fill, lnum = target_lnum })
          end
          -- If virt_lines_above is taller than the window and topfill reached its ceiling,
          -- step cleanly over the concealed block onto the previous visible line.
          if after.topline > v.topline
            or (after.topline == v.topline and after.topfill <= v.topfill) then
            if pv >= 1 then
              apply_view({ topline = pv, topfill = 0, skipcol = 0, lnum = pv })
            else
              break
            end
          end
        elseif pv < 1 then
          break
        elseif pv == v.topline - 1
          and (above[pv] or 0) == 0
          and (below[pv] or 0) == 0
          and prev_visible_line(pv, hidden) == pv - 1 then
          -- Plain neighboring line with no concealed/virtual lines: native 1<C-y> preserves smoothscroll skipcol.
          vim.cmd("normal! 1\25")
        else
          local target_lnum = v.lnum
          local after = apply_view({ topline = pv, topfill = 0, skipcol = 0, lnum = target_lnum })
          while after.topline > pv and target_lnum > pv do
            local nl = prev_visible_line(target_lnum, hidden)
            target_lnum = nl >= pv and nl or pv
            after = apply_view({ topline = pv, topfill = 0, skipcol = 0, lnum = target_lnum })
          end
        end
      end
    end
  end)

  redraw_screen(true)
end

local function is_in_ranges(ranges, col)
  if not ranges then return false end
  for _, range in ipairs(ranges) do
    if col >= range[1] and col < range[2] then
      return true
    end
  end
  return false
end

local function collect_latex_ranges(context)
  local by_row = {}
  for _, node in ipairs(context.latex:get()) do
    for r = node.start_row, node.end_row do
      local sc = (r == node.start_row) and node.start_col or 0
      local ec = (r == node.end_row) and node.end_col or math.huge
      by_row[r] = by_row[r] or {}
      by_row[r][#by_row[r] + 1] = { sc, ec }
    end
  end
  return by_row
end

-- In GFM pipe tables, `\|` escapes a literal pipe even inside inline code
-- spans and autolinks where tree-sitter's markdown_inline does not emit a
-- `backslash_escape` node. Register conceal ranges for those backslashes before
-- table width measurement & wrapping so both plain and wrapped rows render `|`
-- cleanly with aligned borders.
local function conceal_table_escaped_pipes(context, config, root, include_offscreen)
  if not context.conceal:enabled() or config.cell == "overlay" then
    return {}
  end

  -- Trigger highlights computation under the real viewport before any override.
  context.highlights:line(root.start_row)

  local latex_by_row = nil
  local escaped_by_row = {}

  root:for_each_child(function(row_node)
    if row_node.type ~= "pipe_table_header" and row_node.type ~= "pipe_table_row" then
      return
    end
    if not include_offscreen and not context.view:overlaps(row_node:get()) then
      return
    end
    row_node:for_each_child(function(cell)
      if cell.type ~= "pipe_table_cell" or cell.start_row ~= cell.end_row then
        return
      end
      local text = cell.text
      if not text:find("\\|", 1, true) then
        return
      end

      local row = cell.start_row
      local base_col = cell.start_col
      local conceals = context.highlights:line(row).conceals
      if latex_by_row == nil then
        latex_by_row = collect_latex_ranges(context)
      end
      local latex_ranges = latex_by_row[row]

      local pos = 1
      while true do
        local pipe_idx = text:find("|", pos, true)
        if not pipe_idx then break end
        local bs = 0
        local j = pipe_idx - 1
        while j >= 1 and text:byte(j) == 92 do
          bs = bs + 1
          j = j - 1
        end
        if bs % 2 == 1 then
          local bs_col = base_col + pipe_idx - 2
          if not is_in_ranges(conceals, bs_col) and not is_in_ranges(latex_ranges, bs_col) then
            context.highlights:add(row, {
              conceal = {
                bs_col,
                bs_col + 1,
                replacement = "",
                blocks = 1,
              },
            })
            conceals = context.highlights:line(row).conceals
            escaped_by_row[row] = escaped_by_row[row] or {}
            escaped_by_row[row][#escaped_by_row[row] + 1] = bs_col
          end
        end
        pos = pipe_idx + 1
      end
    end)
  end)

  return escaped_by_row
end

-- Keep the complete table visible while reading. Wrapped rows need this
-- adapter because upstream always reveals the cursor's replacement row,
-- even when anti_conceal is disabled.
local function setup_table_reading()
  local Updater = require("render-markdown.core.ui").updater
  if Updater._user_table_reading then return end
  Updater._user_table_reading = true
  local hidden, hide = Updater.hidden, Updater.hide
  local env = require("render-markdown.lib.env")

  function Updater:hidden()
    self._user_reading_table = false
    local row = env.row.get(self.buf, self.win)
    if row and vim.tbl_contains({ "n", "c", "t" }, self.mode) then
      local node = vim.treesitter.get_node({ bufnr = self.buf, pos = { row, 0 }, ignore_injections = true })
      while node do
        if node:type() == "pipe_table" then
          self._user_reading_table = true
          -- Conceal inline syntax and alignment spaces on the cursor row too.
          vim.wo[self.win].concealcursor = "nc"
          return nil
        end
        node = node:parent()
      end
    end
    return hidden(self)
  end

  function Updater:hide(extmark, range)
    local mark = extmark:get()
    if self._user_reading_table and mark.replace then
      return not env.mode.is(self.mode, env.mode.join(self.config.render_modes, mark.modes))
    end
    return hide(self, extmark, range)
  end
end

function M.setup()
  setup_table_reading()
  local renderer = require("render-markdown.render.markdown.table")
  if renderer._user_row_separators then return end
  renderer._user_row_separators = true
  local border = renderer.border

  -- This adapter uses render-markdown's internal table API. Keep it here,
  -- outside the managed plugin directory, so Lazy updates preserve the change.
  function renderer:border(wrapped)
    border(self, wrapped)
    if not vim.tbl_contains({ "padded", "trimmed" }, self.config.cell) then return end

    local chars, parts = self.config.border, {}
    for _, col in ipairs(self.data.cols) do
      parts[#parts + 1] = chars[11]:rep(col.width)
    end
    local text = chars[4] .. table.concat(parts, chars[5]) .. chars[6]
    local line = self:line():pad(self.data.layout.col):text(text, self.config.row)
    local separator = self:indent():line(true):extend(line):get()

    for i = 1, #self.data.rows - 1 do
      local row, following = self.data.rows[i], self.data.rows[i + 1]
      -- The header already has a Markdown delimiter. Only join adjacent
      -- data rows; the parser may return a subset of a very large table.
      if row.node.type == "pipe_table_row"
        and following.node.start_row == row.node.start_row + 1 then
        if wrapped[i] then
          wrapped[i][#wrapped[i] + 1] = separator
        else
          self.marks:add(self.config, "virtual_lines", row.node.start_row, 0, {
            virt_lines = { separator },
            virt_lines_above = false,
          })
        end
      end
    end
  end

  -- Stabilize column widths across all rows of tall tables (up to 200 rows) so
  -- scrolling a wider row into the +/-10 viewport margin does not abruptly shrink
  -- columns, conceal topline mid-scroll, and bounce the viewport back down.
  -- Also conceal `\` in GFM table pipe escapes (`\|`) inside inline code / autolinks.
  local Parser = require("render-markdown.parser.table")
  if not Parser._user_stable_columns then
    Parser._user_stable_columns = true
    local orig_parse = Parser.parse
    function Parser:parse(root, marks)
      local span = root.end_row - root.start_row
      local full_table = span > 0 and span <= 200
      local escaped_by_row = conceal_table_escaped_pipes(self.context, self.config, root, full_table)

      local res
      if full_table then
        local view = self.context.view
        local orig_overlaps = view.overlaps
        view.overlaps = function() return true end
        local ok, parsed = pcall(orig_parse, self, root, marks)
        view.overlaps = orig_overlaps
        if not ok then error(parsed) end
        if parsed then
          local visible_rows = {}
          for _, row in ipairs(parsed.rows) do
            if orig_overlaps(view, row.node:get()) then
              visible_rows[#visible_rows + 1] = row
            end
          end
          if #visible_rows == 0 then return nil end
          parsed.rows = visible_rows
        end
        res = parsed
      else
        res = orig_parse(self, root, marks)
      end

      if res and next(escaped_by_row) ~= nil then
        for _, row in ipairs(res.rows) do
          local cols = escaped_by_row[row.node.start_row]
          if cols then
            for _, bs_col in ipairs(cols) do
              marks:add(self.config, true, row.node.start_row, bs_col, {
                end_col = bs_col + 1,
                conceal = "",
              })
            end
          end
        end
      end

      return res
    end
  end

  -- Invalidate the window grid whenever replacement marks (conceal_lines + virt_lines)
  -- are updated or scrolled, preventing stale duplicate lines on screen.
  local Decorator = require("render-markdown.lib.decorator")
  if not Decorator._user_table_redraw then
    Decorator._user_table_redraw = true
    local orig_display = Decorator.display
    function Decorator:display(ns, hide)
      local had = type(self.generated) == "table" and #self.generated > 0
      orig_display(self, ns, hide)
      local has = type(self.generated) == "table" and #self.generated > 0
      if had or has then
        redraw_screen(false)
      end
    end
  end

  vim.api.nvim_create_autocmd("WinScrolled", {
    group = vim.api.nvim_create_augroup("UserMarkdownTableRedraw", { clear = true }),
    callback = function(args)
      if has_replacements(args.buf) then
        redraw_screen(false)
      end
    end,
  })

  -- Intercept upward mouse wheel and <C-y> in normal mode only when the target
  -- window has concealed replacement blocks; pass everything else through.
  vim.keymap.set("n", "<ScrollWheelUp>", function()
    local pos = vim.fn.getmousepos()
    local win = (pos and pos.winid and pos.winid > 0 and vim.api.nvim_win_is_valid(pos.winid))
      and pos.winid
      or vim.api.nvim_get_current_win()
    if not has_replacements(vim.api.nvim_win_get_buf(win)) then
      return "<ScrollWheelUp>"
    end
    local count = wheel_lines()
    vim.schedule(function()
      M.scroll_up(win, count)
    end)
    return "<Ignore>"
  end, { expr = true, silent = true, desc = "Markdown：避开隐藏行向上滚动" })

  -- Also handle hovering and scrolling up over a rendered Markdown window when
  -- focus is in another split (e.g. a side terminal in 't' mode or insert mode).
  vim.keymap.set({ "i", "t" }, "<ScrollWheelUp>", function()
    local pos = vim.fn.getmousepos()
    local cur = vim.api.nvim_get_current_win()
    local win = (pos and pos.winid and pos.winid > 0 and vim.api.nvim_win_is_valid(pos.winid))
      and pos.winid
      or cur
    if win == cur or not has_replacements(vim.api.nvim_win_get_buf(win)) then
      return "<ScrollWheelUp>"
    end
    local count = wheel_lines()
    vim.schedule(function()
      M.scroll_up(win, count)
    end)
    return ""
  end, { expr = true, silent = true, desc = "Markdown：跨窗口悬停向上滚动" })

  vim.keymap.set("n", "<C-y>", function()
    local win = vim.api.nvim_get_current_win()
    if not has_replacements(vim.api.nvim_win_get_buf(win)) then
      return "<C-y>"
    end
    local count = vim.v.count1
    vim.schedule(function()
      M.scroll_up(win, count)
    end)
    return "<Ignore>"
  end, { expr = true, silent = true, desc = "Markdown：避开隐藏行向上滚动" })

  -- Remove marks from the previous source-line callback during live reload.
  local old_ns = vim.api.nvim_create_namespace("user_markdown_table_separators")
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    vim.api.nvim_buf_clear_namespace(buf, old_ns, 0, -1)
  end
end

return M
