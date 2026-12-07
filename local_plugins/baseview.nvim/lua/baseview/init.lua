local M = { _states = {}, _by_path = {} }

local renderer = require("baseview.render")
local config = {}
local plugin_root

local function notify(message, level)
  vim.notify("BaseView: " .. message, level or vim.log.levels.INFO)
end

local function is_valid(buf)
  return buf and vim.api.nvim_buf_is_valid(buf)
end

local function is_inside(path, root)
  return path == root or path:sub(1, #root + 1) == root .. "/"
end

local function real_path(path)
  return vim.uv.fs_realpath(path) or vim.fs.normalize(path)
end

local function base_path(path)
  if not path or path == "" then return nil end
  path = vim.fn.expand(path)
  if not path:match("^/") then
    local cwd_path = vim.fn.fnamemodify(path, ":p")
    if vim.uv.fs_stat(cwd_path) then
      path = cwd_path
    else
      path = vim.fs.joinpath(config.vault, path)
    end
  end
  path = real_path(vim.fn.fnamemodify(path, ":p"))
  if not is_inside(path, config.vault) then
    return nil, "base file must be inside the configured vault"
  end
  if not path:match("%.base$") then
    return nil, "expected a .base file"
  end
  if vim.fn.filereadable(path) ~= 1 then
    return nil, "base file does not exist: " .. path
  end
  return path
end

local function current_state()
  local buf = vim.api.nvim_get_current_buf()
  if M._states[buf] then return M._states[buf] end
  local viewer = vim.b[buf].baseview_viewer_buffer or vim.b[buf].baseview_return_buffer
  if viewer and M._states[viewer] then return M._states[viewer] end
  local path = vim.api.nvim_buf_get_name(buf)
  if path ~= "" then return M._by_path[real_path(path)] end
end

local function window_width(buf)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == buf then
      return vim.api.nvim_win_get_width(win)
    end
  end
  return vim.o.columns
end

local function title(state)
  local data = state.data or {}
  local view = data.view or {}
  local shown = data.shown or #(data.rows or {})
  local filtered = data.filtered or shown
  local total = data.total or filtered
  local suffix = state.search ~= "" and (" | / " .. state.search) or ""
  return string.format("%s  |  %d shown / %d filtered / %d total%s", view.name or "Base", shown, filtered, total, suffix)
end

local function render_state(state)
  if not is_valid(state.buf) or not state.data then return end
  local width = window_width(state.buf)
  local body, body_targets, body_links = renderer.build(state.data, width, config.parse_links)
  local lines = { title(state), "" }
  local targets, links = {}, {}
  for _, warning in ipairs(state.data.warnings or {}) do
    lines[#lines + 1] = "! " .. warning
  end
  if #lines > 2 then lines[#lines + 1] = "" end
  local offset = #lines
  for _, line in ipairs(body) do lines[#lines + 1] = line end
  for line, path in pairs(body_targets) do targets[line + offset] = path end
  for line, spans in pairs(body_links) do links[line + offset] = spans end

  local previous_path
  local cursor = vim.api.nvim_win_get_cursor(0)
  for win, _ in pairs(state.windows) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == state.buf then
      cursor = vim.api.nvim_win_get_cursor(win)
      previous_path = state.targets[cursor[1]]
      break
    end
  end

  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  vim.bo[state.buf].modifiable = false
  state.lines, state.targets, state.links = lines, targets, links

  for win in pairs(state.windows) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == state.buf then
      local line = math.min(cursor[1], #lines)
      if previous_path then
        for candidate, path in pairs(targets) do
          if path == previous_path then line = candidate; break end
        end
      end
      vim.api.nvim_win_set_cursor(win, { math.max(line, 1), 0 })
    else
      state.windows[win] = nil
    end
  end
end

local function apply_window_options(state, win)
  if not state.window_options[win] then
    state.window_options[win] = {
      wrap = vim.wo[win].wrap,
      spell = vim.wo[win].spell,
      conceallevel = vim.wo[win].conceallevel,
    }
  end
  vim.wo[win].wrap = false
  vim.wo[win].spell = false
  vim.wo[win].conceallevel = 0
end

local function restore_window_options(state, win)
  local saved = state.window_options[win]
  if not saved or not vim.api.nvim_win_is_valid(win) then return end
  vim.wo[win].wrap = saved.wrap
  vim.wo[win].spell = saved.spell
  vim.wo[win].conceallevel = saved.conceallevel
end

local function show_error(state, message)
  if not is_valid(state.buf) then return end
  local lines = {
    "BaseView  |  " .. vim.fs.basename(state.base),
    "",
    "Unable to render this base:",
    "",
  }
  for _, line in ipairs(vim.split(tostring(message), "\n", { plain = true })) do
    lines[#lines + 1] = line
  end
  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  vim.bo[state.buf].modifiable = false
  state.lines, state.targets, state.links = lines, {}, {}
end

local function request(state)
  if not is_valid(state.buf) then return end
  state.generation = state.generation + 1
  local generation = state.generation
  if state.proc then pcall(state.proc.kill, state.proc, 15) end

  local argv = {
    config.python,
    vim.fs.joinpath(plugin_root, "python", "baseview_engine.py"),
    "--base", state.base,
    "--vault", config.vault,
    "--view", tostring(state.view_index),
  }
  if state.search ~= "" then
    vim.list_extend(argv, { "--search", state.search })
  end
  if state.sort_key then
    vim.list_extend(argv, { "--sort", state.sort_key, "--direction", state.sort_direction })
  end

  local ok, proc_or_error = pcall(vim.system, argv, { text = true }, function(result)
    vim.schedule(function()
      if not is_valid(state.buf) or generation ~= state.generation then return end
      state.proc = nil
      local decoded_ok, data = pcall(vim.json.decode, result.stdout or "")
      if not decoded_ok then
        show_error(state, result.stderr ~= "" and result.stderr or "query engine returned invalid JSON")
        return
      end
      if result.code ~= 0 or data.error then
        show_error(state, data.error or result.stderr or ("query engine exited with " .. result.code))
        return
      end
      state.data = data
      render_state(state)
    end)
  end)
  if not ok then
    show_error(state, proc_or_error)
    return
  end
  state.proc = proc_or_error
end

local function install_view_buffer(state)
  local buf = vim.api.nvim_create_buf(false, true)
  state.buf = buf
  state.windows = {}
  M._states[buf] = state
  M._by_path[state.base] = state
  vim.api.nvim_buf_set_name(buf, "baseview://" .. vim.fn.fnamemodify(state.base, ":t:r"))
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "baseview"
  vim.bo[buf].buflisted = false

  local opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "<CR>", function() M.open_note() end, vim.tbl_extend("force", opts, { desc = "Open note under cursor" }))
  vim.keymap.set("n", "o", function() M.open_note(true) end, vim.tbl_extend("force", opts, { desc = "Open note in vertical split" }))
  vim.keymap.set("n", "h", "zh", vim.tbl_extend("force", opts, { desc = "Scroll columns left" }))
  vim.keymap.set("n", "l", "zl", vim.tbl_extend("force", opts, { desc = "Scroll columns right" }))
  vim.keymap.set("n", "<Left>", "zh", vim.tbl_extend("force", opts, { desc = "Scroll columns left" }))
  vim.keymap.set("n", "<Right>", "zl", vim.tbl_extend("force", opts, { desc = "Scroll columns right" }))
  vim.keymap.set("n", "<Tab>", function() M.cycle_view(1) end, vim.tbl_extend("force", opts, { desc = "Next base view" }))
  vim.keymap.set("n", "<S-Tab>", function() M.cycle_view(-1) end, vim.tbl_extend("force", opts, { desc = "Previous base view" }))
  vim.keymap.set("n", "v", function() M.select_view() end, vim.tbl_extend("force", opts, { desc = "Choose base view" }))
  vim.keymap.set("n", "/", function() M.search() end, vim.tbl_extend("force", opts, { desc = "Search base rows" }))
  vim.keymap.set("n", "s", function() M.sort() end, vim.tbl_extend("force", opts, { desc = "Sort base rows" }))
  vim.keymap.set("n", "r", function() M.refresh() end, vim.tbl_extend("force", opts, { desc = "Refresh base" }))
  vim.keymap.set("n", "e", function() M.source() end, vim.tbl_extend("force", opts, { desc = "Open .base source" }))
  vim.keymap.set("n", "q", function() M.close() end, vim.tbl_extend("force", opts, { desc = "Close base view" }))
  vim.keymap.set("n", "?", function() M.help() end, vim.tbl_extend("force", opts, { desc = "Base view keys" }))
  return buf
end

local function activate(state)
  if not is_valid(state.buf) then return end
  local win = vim.api.nvim_get_current_win()
  state.windows[win] = true
  vim.api.nvim_win_set_buf(win, state.buf)
  apply_window_options(state, win)
  if state.data then render_state(state) else request(state) end
end

local function make_state(path, source_buf, view_index, origin_buf)
  local state = {
    base = path,
    source_buf = source_buf,
    origin_buf = origin_buf or source_buf or vim.api.nvim_get_current_buf(),
    view_index = view_index or 0,
    search = "",
    sort_key = nil,
    sort_direction = "ASC",
    generation = 0,
    windows = {},
    window_options = {},
    targets = {},
    links = {},
  }
  install_view_buffer(state)
  if is_valid(source_buf) then
    vim.b[source_buf].baseview_viewer_buffer = state.buf
  end
  return state
end

local function state_for_path(path, source_buf, view_index, origin_buf)
  local state = M._by_path[path]
  if state and is_valid(state.buf) then
    if source_buf and is_valid(source_buf) then
      state.source_buf = source_buf
      vim.b[source_buf].baseview_viewer_buffer = state.buf
    end
    if view_index ~= nil then state.view_index = view_index end
    if origin_buf and is_valid(origin_buf) then state.origin_buf = origin_buf end
    return state
  end
  return make_state(path, source_buf, view_index, origin_buf)
end

local function list_bases()
  local found = {}
  for _, pattern in ipairs({ "*.base", "**/*.base" }) do
    for _, path in ipairs(vim.fn.globpath(config.vault, pattern, false, true)) do
      local normalized = real_path(path)
      if is_inside(normalized, config.vault) then found[normalized] = true end
    end
  end
  local paths = vim.tbl_keys(found)
  table.sort(paths)
  return paths
end

local function choose_base(origin_buf)
  local paths = list_bases()
  if #paths == 0 then
    notify("no .base files found in the vault", vim.log.levels.WARN)
    return
  end
  vim.ui.select(paths, {
    prompt = "Open Obsidian Base",
    format_item = function(path) return vim.fn.fnamemodify(path, ":~:.") end,
  }, function(path)
    if path then M.open(path, { origin_buf = origin_buf }) end
  end)
end

function M.open(path, opts)
  if not config.vault then
    notify("setup() has not been called", vim.log.levels.ERROR)
    return
  end
  opts = opts or {}
  local buf = opts.source_buf or vim.api.nvim_get_current_buf()
  local current_name = vim.api.nvim_buf_get_name(buf)
  if (not path or path == "") and current_name:match("%.base$") then path = current_name end
  if (not path or path == "") and (M._states[buf] or vim.b[buf].baseview_viewer_buffer or vim.b[buf].baseview_return_buffer) then
    local state = current_state()
    if state and is_valid(state.buf) then
      activate(state)
      return state.buf
    end
  end
  if not path or path == "" then
    choose_base(buf)
    return
  end

  local resolved, err = base_path(path)
  if not resolved then
    notify(err, vim.log.levels.ERROR)
    return
  end
  local source_buf = opts.source_buf
  if not source_buf and current_name == resolved then source_buf = buf end
  local origin_buf = opts.origin_buf or source_buf or buf
  if current_name == resolved then vim.b[buf].baseview_source = false end
  local state = state_for_path(resolved, source_buf, opts.view_index, origin_buf)
  activate(state)
  return state.buf
end

function M.auto_open(buf)
  if not config.vault or not config.auto_open or not is_valid(buf) then return end
  if vim.b[buf].baseview_source then
    vim.b[buf].baseview_source = false
    return
  end
  local path = vim.api.nvim_buf_get_name(buf)
  if path == "" or not path:match("%.base$") then return end
  local resolved = base_path(path)
  if not resolved then return end
  local state = M._by_path[resolved]
  if state and is_valid(state.buf) then
    vim.b[buf].baseview_viewer_buffer = state.buf
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, state.buf)
    state.windows[win] = true
    apply_window_options(state, win)
    render_state(state)
    return
  end
  M.open(resolved, { source_buf = buf })
end

function M.open_note(split)
  local state = current_state()
  if not state then return end
  local path = state.targets[vim.api.nvim_win_get_cursor(0)[1]]
  if not path or path == "" then return end
  if not is_inside(real_path(path), config.vault) then
    notify("refusing to open a note outside the vault", vim.log.levels.ERROR)
    return
  end
  local win = vim.api.nvim_get_current_win()
  if split then
    local saved = state.window_options[win]
    vim.cmd("vsplit")
    win = vim.api.nvim_get_current_win()
    if saved then
      state.window_options[win] = {
        wrap = saved.wrap,
        spell = saved.spell,
        conceallevel = saved.conceallevel,
      }
      vim.wo[win].wrap = saved.wrap
      vim.wo[win].spell = saved.spell
      vim.wo[win].conceallevel = saved.conceallevel
    end
  else
    restore_window_options(state, win)
    state.windows[win] = nil
  end
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  vim.b[vim.api.nvim_get_current_buf()].baseview_return_buffer = state.buf
end

function M.follow_link()
  local state = M._states[vim.api.nvim_get_current_buf()]
  if not state then return end
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  if config.follow_link then
    for _, link in ipairs(state.links[row] or {}) do
      if link.first <= col + 1 and col + 1 <= link.last then
        return config.follow_link({ target = link.target, kind = link.kind, source = state.targets[row] }, {
          on_open = function(buf)
            if is_valid(state.buf) and is_valid(buf) then vim.b[buf].baseview_return_buffer = state.buf end
          end,
        })
      end
    end
  end
  return M.open_note()
end

function M.refresh()
  local state = current_state()
  if not state then
    notify("no active base view", vim.log.levels.WARN)
    return
  end
  request(state)
end

function M.select_view()
  local state = current_state()
  if not state or not state.data then return end
  vim.ui.select(state.data.views or {}, {
    prompt = "Choose base view",
    format_item = function(view) return view.name or view.type or "View" end,
  }, function(view, index)
    if not view then return end
    state.view_index = index - 1
    state.sort_key, state.sort_direction = nil, "ASC"
    request(state)
  end)
end

function M.cycle_view(step)
  local state = current_state()
  if not state or not state.data or #(state.data.views or {}) == 0 then return end
  state.view_index = (state.view_index + step) % #state.data.views
  request(state)
end

function M.search()
  local state = current_state()
  if not state then return end
  vim.ui.input({ prompt = "Filter rows (empty clears): ", default = state.search }, function(value)
    if value == nil then return end
    state.search = value
    request(state)
  end)
end

function M.sort()
  local state = current_state()
  if not state or not state.data then return end
  local columns = state.data.columns or {}
  vim.ui.select(columns, {
    prompt = "Sort by column",
    format_item = function(column) return column.label or column.key end,
  }, function(column)
    if not column then return end
    if state.sort_key == column.key then
      state.sort_direction = state.sort_direction == "ASC" and "DESC" or "ASC"
    else
      state.sort_key, state.sort_direction = column.key, "ASC"
    end
    request(state)
  end)
end

function M.source()
  local state = current_state()
  if not state then
    local path = vim.api.nvim_buf_get_name(0)
    if path:match("%.base$") then
      vim.bo.filetype = "yaml"
      return
    end
    notify("no active base view", vim.log.levels.WARN)
    return
  end
  local buf = state.source_buf
  if not is_valid(buf) or vim.api.nvim_buf_get_name(buf) ~= state.base then
    buf = vim.fn.bufadd(state.base)
    vim.b[buf].baseview_source = true
    vim.b[buf].baseview_viewer_buffer = state.buf
    vim.fn.bufload(buf)
    state.source_buf = buf
  end
  if vim.api.nvim_get_current_buf() == buf then
    vim.bo[buf].filetype = "yaml"
    return
  end
  vim.b[buf].baseview_source = true
  vim.b[buf].baseview_viewer_buffer = state.buf
  vim.bo[buf].filetype = "yaml"
  local win = vim.api.nvim_get_current_win()
  restore_window_options(state, win)
  state.windows[win] = nil
  vim.api.nvim_win_set_buf(0, buf)
end

function M.close()
  local state = current_state()
  if not state then return end
  if state.proc then pcall(state.proc.kill, state.proc, 15) end
  local buf = state.buf
  local restore = is_valid(state.origin_buf) and state.origin_buf or state.source_buf
  for win in pairs(state.windows) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      if is_valid(restore) then
        restore_window_options(state, win)
        vim.api.nvim_win_set_buf(win, restore)
        if vim.api.nvim_buf_get_name(restore) == state.base then
          vim.b[restore].baseview_source = true
        end
      end
      state.windows[win] = nil
    end
  end
  M._states[buf] = nil
  M._by_path[state.base] = nil
  if is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
end

function M.help()
  notify("Enter open note | o split | Tab/S-Tab views | v choose view | / search | s sort | r refresh | e source | q close")
end

local function schedule_refresh()
  if M._refresh_timer then M._refresh_timer:stop() else M._refresh_timer = vim.uv.new_timer() end
  M._refresh_timer:start(250, 0, function()
    vim.schedule(function()
      for _, state in pairs(M._states) do request(state) end
    end)
  end)
end

local function register_commands()
  local commands = {
    BaseView = function(opts) M.open(opts.args ~= "" and opts.args or nil) end,
    BaseSource = function() M.source() end,
    BaseRefresh = function() M.refresh() end,
    BaseViewSelect = function() M.select_view() end,
  }
  for name, callback in pairs(commands) do
    if vim.fn.exists(":" .. name) == 2 then pcall(vim.api.nvim_del_user_command, name) end
    vim.api.nvim_create_user_command(name, callback, {
      nargs = name == "BaseView" and "*" or 0,
      complete = name == "BaseView" and "file" or nil,
    })
  end
end

function M.setup(opts)
  opts = opts or {}
  local root = opts.vault or opts.root
  if type(root) ~= "string" or root == "" then error("baseview requires a vault path") end
  config = {
    vault = real_path(vim.fn.fnamemodify(vim.fn.expand(root), ":p")),
    python = opts.python or vim.fn.exepath("python3"),
    auto_open = opts.auto_open ~= false,
    parse_links = opts.parse_links,
    follow_link = opts.follow_link,
  }
  if config.python == "" then config.python = "python3" end
  if vim.fn.isdirectory(config.vault) ~= 1 then
    error("baseview vault does not exist: " .. config.vault)
  end
  local src = debug.getinfo(1, "S").source:gsub("^@", "")
  plugin_root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(src)))
  register_commands()

  local group = vim.api.nvim_create_augroup("BaseView", { clear = true })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    callback = function(args)
      local state = M._states[args.buf]
      if not state then return end
      local win = vim.api.nvim_get_current_win()
      state.windows[win] = true
      apply_window_options(state, win)
      render_state(state)
    end,
  })
  vim.api.nvim_create_autocmd("BufWinLeave", {
    group = group,
    callback = function(args)
      local state = M._states[args.buf]
      if not state then return end
      local win = vim.api.nvim_get_current_win()
      state.windows[win] = nil
      restore_window_options(state, win)
    end,
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      for _, state in pairs(M._states) do
        if state.data then render_state(state) end
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    pattern = { "*.base", "*.md" },
    callback = function(args)
      local path = real_path(vim.api.nvim_buf_get_name(args.buf))
      if is_inside(path, config.vault) then schedule_refresh() end
    end,
  })
  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = schedule_refresh,
  })
end

return M
