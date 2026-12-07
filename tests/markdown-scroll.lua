-- Run: nvim --headless -u NONE -i NONE -l ~/.config/nvim/tests/markdown-scroll.lua
-- A real UI and queued mouse events exercise cursor validation after redraw.
local config = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
local child = vim.fn.jobstart({ vim.v.progpath, '--embed', '--headless', '-u', 'NONE', '-i', 'NONE' }, { rpc = true })
assert(child > 0, 'could not start Neovim with an attached UI')

local function lua(code, ...)
  return vim.rpcrequest(child, 'nvim_exec_lua', code, { ... })
end

local ok, err = xpcall(function()
  vim.rpcrequest(child, 'nvim_ui_attach', 80, 40, { rgb = true })
  lua([=[
    local config, data = ...
    vim.opt.rtp:prepend(config)
    vim.opt.rtp:prepend(data .. '/lazy/render-markdown.nvim')
    vim.opt.rtp:prepend(data .. '/lazy/nvim-treesitter/runtime')
    vim.opt.rtp:prepend(data .. '/lazy/nvim-web-devicons')
    vim.o.mouse = 'a'
    vim.o.mousescroll = 'ver:3,hor:6'
    vim.o.number = true
    vim.o.signcolumn = 'yes'
    vim.o.foldcolumn = '1'
    vim.o.scrolloff = 4
    vim.o.smoothscroll = true
    vim.o.wrap = true
    vim.o.linebreak = true
    vim.o.breakindent = true
    vim.o.breakindentopt = 'shift:2'
    vim.o.showbreak = '↳ '
    vim.o.laststatus = 2
    require('config.markdown_tables').setup()
    require('render-markdown').setup({
      debounce = 0,
      pipe_table = { border_virtual = true, cell = 'trimmed' },
      code = { border = 'thin' },
    })
    require('render-markdown.core.manager').init()

    local doc = { '# Operations', '', '| Kind | Examples |', '| --- | --- |' }
    for i = 1, 7 do
      doc[#doc + 1] = '| row ' .. i .. ' | `value` and some text |'
    end
    vim.list_extend(doc, {
      '', 'Some explanation.', '',
      '```java',
      'int a = 5 / 2;',
      'double b = (double) 5 / 2;',
      'boolean even = 8 % 2 == 0;',
      '```', '',
      'Long paragraph with inline code `value` and `other` explaining how short circuit evaluation works in an expression.',
      '', '```java',
      'String name = "test";',
      'boolean hasName = name != null;',
      'boolean sameName = name.equals("test");',
      'String greeting = "Hello" + name;',
      '```', '',
      ('A long paragraph with inline code `equals()` and `==`, explaining references and string equality. '):rep(3),
      '### Precedence', '',
      ('The following table lists operators in order of precedence. '):rep(3), '',
      '| Order | Operator | Kind | Direction |', '| --- | --- | --- | --- |',
    })
    for i = 1, 15 do
      doc[#doc + 1] = '| ' .. i .. ' | `foo` and `bar` with a long description | Another long explanation about the operator | Left to right |'
    end
    vim.list_extend(doc, { '', 'End of document.' })
    vim.api.nvim_buf_set_lines(0, 0, -1, false, doc)
    vim.bo.filetype = 'markdown'
    vim.treesitter.start()
    vim.fn.winrestview({ lnum = 30, col = 0, topline = 7 })
    require('render-markdown.core.ui').update(vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win(), 'test', true)
    vim.cmd('redraw!')
  ]=], config, vim.fn.stdpath('data'))
  vim.wait(200)

  local before = lua('return vim.fn.winsaveview()')
  assert(before.lnum == 30 and before.topline == 7, 'fixture must start with the cursor below the table')
  local previous = before
  for _ = 1, 12 do
    vim.rpcrequest(child, 'nvim_input_mouse', 'wheel', 'up', '', 0, 10, 30)
    vim.wait(100)
    local after = lua('return vim.fn.winsaveview()')
    local advanced = after.topline < previous.topline
      or (after.topline == previous.topline and after.topfill > previous.topfill)
      or (after.topline == previous.topline and after.topfill == previous.topfill and after.skipcol < previous.skipcol)
    assert(advanced, 'wheel-up stalled or snapped back while keeping the old cursor visible')
    assert(after.lnum < before.lnum, 'cursor must move into the viewport when it blocks upward scrolling')
    previous = after
    if after.topline == 1 and after.topfill == 0 then break end
  end
  assert(previous.topline == 1 and previous.topfill == 0, 'wheel-up must reach the start without a mouse click')


  -- Keep short, delimiter and wrapped rows rendered under the reading cursor.
  lua([=[
    vim.o.scrolloff = 0
    vim.o.number = false
    vim.o.signcolumn = 'no'
    vim.o.foldcolumn = '0'
    vim.api.nvim_buf_set_lines(0, 0, -1, false, {
      '# Table', '', '| A | B |', '| --- | --- |',
      '| `short` | **bold** |',
      '| `long` | ' .. ('long text words '):rep(12) .. ' |',
      '', 'After',
    })
    vim.fn.winrestview({ lnum = 1, col = 0, topline = 1, topfill = 0, skipcol = 0 })
    require('render-markdown.core.ui').update(vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win(), 'test', true)
  ]=])
  vim.wait(200)
  local function table_screen()
    return lua([=[
      local lines = {}
      for row = 3, 11 do
        local text = ''
        for col = 1, vim.o.columns do text = text .. vim.fn.screenstring(row, col) end
        lines[#lines + 1] = text
      end
      return table.concat(lines, '\n')
    ]=])
  end
  local rendered = table_screen()
  assert(rendered:find('├', 1, true) and rendered:find('long text words', 1, true), 'fixture must render a wrapped table')
  for _, row in ipairs({ 3, 4, 5, 6 }) do
    lua('vim.api.nvim_win_set_cursor(0, { ..., 2 })', row)
    vim.wait(150)
    assert(table_screen() == rendered, 'normal cursor reveals table source at row ' .. row)
  end
  for _, key in ipairs({ 'i', 'R' }) do
    vim.rpcrequest(child, 'nvim_input', key)
    vim.wait(150)
    assert(table_screen():find('| --- | --- |', 1, true), 'editing mode must reveal the source delimiter')
    assert(table_screen():find('`long`', 1, true), 'editing mode must reveal inline source')
    assert(lua('return vim.api.nvim_win_get_cursor(0)[1]') == 6, 'editing must start on the selected source row')
    vim.rpcrequest(child, 'nvim_input', '<Esc>')
    vim.wait(150)
    assert(table_screen() == rendered, 'Esc must restore the rendered table')
  end
  lua('vim.api.nvim_win_set_cursor(0, { 1, 0 })')
  vim.wait(150)
  assert(lua('return vim.wo.concealcursor') == '', 'table cursor conceal must reset after leaving the table')
end, debug.traceback)

vim.fn.jobstop(child)
assert(ok, err)
print('Table interaction passed: wheel-up, stable cursor rendering, insert/replace source, Esc restores rendering')
vim.cmd('qa!')
