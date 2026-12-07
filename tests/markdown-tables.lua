-- Run: nvim --headless -u NONE -l ~/.config/nvim/tests/markdown-tables.lua
-- Exercise the real parser, renderer, replacement resolver, and Neovim screen.
local config = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(config)
vim.opt.rtp:prepend(vim.fn.stdpath('data') .. '/lazy/render-markdown.nvim')
vim.opt.rtp:prepend(vim.fn.stdpath('data') .. '/lazy/nvim-treesitter/runtime')
vim.o.lines = 40
vim.o.laststatus = 0
vim.o.number = false
vim.o.signcolumn = 'no'
vim.o.wrap = true
vim.o.ruler = false
require('config.markdown_tables').setup()
require('config.markdown_tables').setup() -- reloading must not duplicate lines
local markdown = require('render-markdown')
markdown.setup({
  anti_conceal = { enabled = false }, debounce = 0,
  pipe_table = { border_virtual = true, cell = 'trimmed' },
  win_options = { concealcursor = { rendered = 'nvic' } },
})
require('render-markdown.core.manager').init()
local ui = require('render-markdown.core.ui')

local function render()
  ui.update(vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win(), 'test', true)
  vim.wait(150)
  vim.cmd('redraw!')
end

local function check(lines, expected)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
  vim.bo.filetype = 'markdown'
  vim.treesitter.start()
  for _ = 1, 2 do
    render()
    local count = 0
    for row = 1, vim.o.lines - 1 do
      local text = ''
      for col = 1, vim.o.columns do text = text .. vim.fn.screenstring(row, col) end
      if text:find('├', 1, true) then
        count = count + 1
        assert(text:find('┼', 1, true), 'divider must join column borders')
        assert(text:find('┤', 1, true), 'divider must join the right border')
      end
    end
    assert(count == expected, 'expected ' .. expected .. ' visible dividers, got ' .. count)
  end
end

-- Short rows, consecutive replacement rows, inline code, CJK width, and a
-- code fence that must never be treated as a rendered table.
check({ '', '| A | B |', '| --- | --- |', '| 1 | 2 |', '| 3 | 4 |', '| 5 | 6 |', '' }, 3)
check({
  '', '| 写法 | 是什么 | 可以用来做什么 |', '| --- | --- | --- |',
  '| `Student` | 我们定义的类型 | 声明变量、编写这个类的代码 |',
  '| `student` | 一个具体的学生对象 | 保存“小明”这个学生的数据，调用实例方法 |',
  '| `Student.class` | 描述 `Student` 类型的 `Class` 对象 | 查看类名、构造器、方法、字段等信息 |',
  '| `clazz` | 指向这个 `Class` 对象的变量 | 作为反射操作的入口 |', '',
}, 4)
check({ '', '```text', '| A | B |', '| --- | --- |', '| 1 | 2 |', '| 3 | 4 |', '```', '' }, 0)
check({ '', '| A | B |', '| --- | --- |', '| 1 | 2 |', '' }, 1)

-- Scroll-up & screen-redraw regression: scrolling up past a tall wrapped table
-- must never snap back, get stuck, or leave duplicate line numbers on screen.
do
  vim.o.lines = 32
  vim.o.number = true
  vim.o.scrolloff = 4
  vim.o.smoothscroll = true
  local doc = { '# Top', '' }
  for i = 1, 10 do doc[#doc + 1] = 'intro line ' .. i end
  doc[#doc + 1] = ''
  doc[#doc + 1] = '| 对比维度 | 内置函数（如 `strlen`, `system`, `file_get_contents`） | 语言结构（如 `echo`, `include`, `eval`, `isset`） |'
  doc[#doc + 1] = '| --- | --- | --- |'
  for i = 1, 8 do
    doc[#doc + 1] = string.format(
      '| 规则 %d | 运行时通过符号表查找并调用，长文本触发单元格内折行与隐藏行替换 | 编译阶段由引擎直接解析，包含大量说明文字确保超过窗口宽度 |',
      i
    )
  end
  doc[#doc + 1] = ''
  for i = 1, 25 do doc[#doc + 1] = 'trailing paragraph line ' .. i end
  vim.api.nvim_buf_set_lines(0, 0, -1, false, doc)
  vim.bo.filetype = 'markdown'
  vim.treesitter.start()
  vim.fn.cursor(#doc - 5, 1)
  vim.cmd('normal! zz')
  render()

  local prev = vim.fn.winsaveview()
  for _ = 1, 45 do
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('3<C-y>', true, false, true), 'mx', false)
    vim.wait(40)
    local vw = vim.fn.winsaveview()
    assert(vw.topline <= prev.topline, string.format('scroll-up snapped back: %d -> %d', prev.topline, vw.topline))
    local seen = {}
    for row = 1, vim.o.lines - 1 do
      local gutter = ''
      for col = 1, 6 do gutter = gutter .. vim.fn.screenstring(row, col) end
      local ln = gutter:match('(%d+)')
      if ln then
        assert(not seen[ln], 'duplicate screen line number ' .. ln .. ' at rows ' .. tostring(seen[ln]) .. ' & ' .. row)
        seen[ln] = row
      end
    end
    prev = vw
    if vw.topline <= 1 and vw.topfill == 0 then break end
  end
  assert(prev.topline == 1, 'scroll-up failed to reach line 1, stopped at ' .. prev.topline)

  -- Exercise the mouse mapping directly as well as the equivalent <C-y> path.
  vim.fn.cursor(#doc - 5, 1)
  vim.cmd('normal! zz')
  render()
  prev = vim.fn.winsaveview()
  for _ = 1, 45 do
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<ScrollWheelUp>', true, false, true), 'mx', false)
    vim.wait(40)
    local vw = vim.fn.winsaveview()
    assert(vw.topline <= prev.topline, string.format('wheel scroll-up snapped back: %d -> %d', prev.topline, vw.topline))
    prev = vw
    if vw.topline <= 1 and vw.topfill == 0 then break end
  end
  assert(prev.topline == 1, 'wheel scroll-up failed to reach line 1, stopped at ' .. prev.topline)
end

-- Tall-table column-stability regression: a 50+ row table with a wider row above
-- the initial viewport must keep stable widths and never snap back mid-scroll.
do
  vim.cmd('vsplit')
  local right_win = vim.api.nvim_get_current_win()
  vim.cmd('wincmd h')
  local left_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_width(left_win, 68)
  local doc = { '# Top', '' }
  for i = 1, 15 do doc[#doc + 1] = 'intro ' .. i end
  doc[#doc + 1] = ''
  doc[#doc + 1] = '| 单词 | 分类 | 含义或用途 |'
  doc[#doc + 1] = '| --- | --- | --- |'
  for i = 1, 52 do
    if i == 18 then
      doc[#doc + 1] = '| `final` | 关键字 | 声明不可重新赋值的变量、不可继承的类或不可重写的方法 |'
    elseif i == 52 then
      doc[#doc + 1] = '| `while` | 关键字 | 开始 `while` 循环 |'
    else
      doc[#doc + 1] = string.format('| `kw%02d` | 关键字 | 简短说明 %02d |', i, i)
    end
  end
  doc[#doc + 1] = ''
  for i = 1, 15 do doc[#doc + 1] = 'after ' .. i end
  vim.api.nvim_buf_set_lines(0, 0, -1, false, doc)
  vim.bo.filetype = 'markdown'
  vim.treesitter.start()
  vim.fn.cursor(#doc - 8, 1)
  vim.cmd('normal! zz')
  render()

  local prev = vim.fn.winsaveview()
  for _ = 1, 55 do
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('3<C-y>', true, false, true), 'mx', false)
    vim.wait(35)
    vim.api.nvim_exec_autocmds('WinScrolled', { buffer = 0 })
    vim.wait(25)
    local vw = vim.fn.winsaveview()
    assert(vw.topline <= prev.topline, string.format('tall-table scroll-up snapped back: %d -> %d', prev.topline, vw.topline))
    prev = vw
    if vw.topline <= 1 and vw.topfill == 0 then break end
  end
  assert(prev.topline == 1, 'tall-table scroll-up failed to reach line 1, stopped at ' .. prev.topline)
  vim.api.nvim_win_close(right_win, true)
end

markdown.disable()
vim.wait(150)
assert(#vim.api.nvim_buf_get_extmarks(0, ui.ns, 0, -1, {}) == 0, 'disable leaves marks')

-- Verify compact unpadded tables render aligned without mutating buffer text
do
  local raw = {
    '',
    '| 名称 | 说明 |',
    '| - | - |',
    '| a | 很长的一段中文说明文字 |',
    '| bb | 短 |',
    '',
  }
  markdown.enable()
  check(raw, 2)
  -- Raw buffer lines must remain completely untouched (no injected spaces)
  local after = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  assert(vim.deep_equal(after, raw), 'raw table lines must not be padded with spaces')

  -- Visual right borders (│ / ┤ / ┐ / ┘) must all align at the exact same screen column
  local right_col = nil
  for row = 1, vim.o.lines - 1 do
    local line = ''
    for col = 1, vim.o.columns do line = line .. vim.fn.screenstring(row, col) end
    local trimmed = line:gsub('%s+$', '')
    if trimmed:match('[┐┤┘│]$') then
      local w = vim.fn.strdisplaywidth(trimmed)
      if right_col == nil then
        right_col = w
      else
        assert(w == right_col, ('unaligned rendered table row %d: col %d vs %d -> %s'):format(row, w, right_col, trimmed))
      end
    end
  end
  assert(right_col ~= nil, 'expected rendered table borders on screen')
  markdown.disable()
  vim.wait(150)
  assert(#vim.api.nvim_buf_get_extmarks(0, ui.ns, 0, -1, {}) == 0, 'disable leaves marks')
end

-- Verify escaped pipes (`\|`) inside table inline code, autolinks, and wrapped
-- cells conceal the backslash with aligned borders, while non-table inline code
-- keeps its literal `\|` untouched.
do
  vim.o.lines = 40
  vim.o.columns = 84
  vim.o.number = false
  local raw = {
    '',
    '| `标题 \\| 头` | 说明 |',
    '| --- | --- |',
    '| a \\| b | 普通文本 |',
    '| `a \\| b` | 行内代码 |',
    '| `\\|\\|` | 逻辑或 |',
    '| `` `x \\| y` `` | 双反引号 |',
    '| `a \\\\\\| b` | 三反斜杠 |',
    '| <https://a.com/p\\|q> | 自动链接 |',
    '| `cmd1 \\| cmd2` 很长很长很长很长很长很长很长很长很长 | 折行 `u \\| v` 普通 p \\| q |',
    '',
    '表格外代码：`outside \\| pipe`',
    '',
  }
  markdown.enable()
  check(raw, 7)

  local screen = {}
  local right_col = nil
  for row = 1, vim.o.lines - 1 do
    local line = ''
    for col = 1, vim.o.columns do line = line .. vim.fn.screenstring(row, col) end
    local trimmed = line:gsub('%s+$', '')
    if trimmed ~= '' and trimmed ~= '~' then
      screen[#screen + 1] = trimmed
      if trimmed:match('[┐┤┘│]$') then
        local w = vim.fn.strdisplaywidth(trimmed)
        if right_col == nil then
          right_col = w
        else
          assert(w == right_col, ('escaped-pipe table misaligned row %d: %d vs %d -> %s'):format(row, w, right_col, trimmed))
        end
      end
    end
  end
  local joined = table.concat(screen, '\n')
  assert(joined:find('标题 | 头', 1, true), 'header inline code should render | without \\')
  assert(joined:find('a | b', 1, true), 'inline code should render a | b')
  assert(joined:find('│ || ', 1, true), 'inline code should render || without \\')
  assert(joined:find('`x | y`', 1, true), 'double-backtick code span should render | without \\')
  assert(joined:find('a \\\\| b', 1, true), 'triple backslash before pipe in code span should keep \\\\|')
  assert(joined:find('https://a.com/p|q', 1, true), 'autolink in table should render | without \\')
  assert(joined:find('cmd1 | cmd2', 1, true), 'wrapped row inline code should render | without \\')
  assert(joined:find('折行 u | v 普通 p | q', 1, true), 'wrapped row mixed escapes should render | without \\')
  assert(joined:find('表格外代码：outside \\| pipe', 1, true), 'non-table inline code must keep literal \\|')
  -- None of the table lines (except the intentional \\| triple-backslash row) should show \|
  for _, s in ipairs(screen) do
    if s:find('│', 1, true) and not s:find('三反斜杠', 1, true) then
      assert(not s:find('\\|', 1, true), 'unexpected visible \\| in rendered table row: ' .. s)
    end
  end

  markdown.disable()
  vim.wait(150)
  assert(#vim.api.nvim_buf_get_extmarks(0, ui.ns, 0, -1, {}) == 0, 'disable leaves marks')
end

print('Table screen checks passed: regular/wrapped/CJK/unpadded rows, escaped pipes, fences, scroll-up, redraw, render-time alignment, disable cleanup')
vim.cmd('qa!')
