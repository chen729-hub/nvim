local api = vim.api
local config_module = require("nvim_livesync.config")

local M = {
  current = nil,
}

local ns = api.nvim_create_namespace("LiveSyncSettings")

local SECTIONS = {
  {
    title = "基础设置",
    fields = {
      { path = { "vault_path" }, label = "本地笔记库目录", kind = "path", placeholder = "例如 ~/Documents/笔记/笔记" },
      { path = { "auto_start" }, label = "启动时自动同步", kind = "boolean" },
      {
        path = { "sync", "remote_delete" },
        label = "远端删除处理",
        kind = "enum",
        options = {
          { value = "trash", label = "trash（移入本地回收站）" },
          { value = "delete", label = "delete（直接删除本地文件）" },
        },
      },
    },
  },
  {
    title = "连接模式",
    fields = {
      {
        path = { "connection", "source" },
        label = "连接来源",
        kind = "enum",
        options = {
          { value = "explicit", label = "explicit（直接填写服务器连接信息）" },
          { value = "obsidian_data", label = "obsidian_data（读取 Obsidian data.json）" },
        },
      },
    },
  },
  {
    title = "服务器连接信息（explicit 模式）",
    mode = "explicit",
    fields = {
      { path = { "connection", "url" }, label = "服务器地址 (URL)", kind = "string", placeholder = "https://couchdb.example.com" },
      { path = { "connection", "database" }, label = "数据库名", kind = "string", placeholder = "obsidian" },
      { path = { "connection", "username" }, label = "用户名", kind = "string", placeholder = "admin" },
      { path = { "connection", "password" }, label = "密码", kind = "secret", placeholder = "未设置" },
      { path = { "connection", "passphrase" }, label = "端到端加密口令", kind = "secret", placeholder = "留空表示未开启加密" },
      { path = { "connection", "obfuscate_passphrase" }, label = "路径混淆口令", kind = "secret", placeholder = "可选，留空表示不启用" },
      { path = { "connection", "resolve_ip" }, label = "自定义解析 IP", kind = "string", placeholder = "可选，留空使用系统 DNS" },
      { path = { "connection", "allow_initialize_empty" }, label = "允许初始化空库", kind = "boolean" },
    },
  },
  {
    title = "Obsidian 配置读取（obsidian_data 模式）",
    mode = "obsidian_data",
    fields = {
      { path = { "connection", "data_path" }, label = "data.json 路径", kind = "path", placeholder = "留空则自动从笔记库 .obsidian 目录读取" },
      { path = { "connection", "database_override" }, label = "覆盖数据库名", kind = "string", placeholder = "可选，留空使用 Obsidian 配置中的库名" },
      { path = { "connection", "resolve_ip" }, label = "自定义解析 IP", kind = "string", placeholder = "可选，留空使用系统 DNS" },
      { path = { "connection", "allow_initialize_empty" }, label = "允许初始化空库", kind = "boolean" },
    },
  },
}

local HINT = "j/k 移动  Enter/e 编辑  c 清空  v 显隐密码  s 保存  r 重载  o 打开文件  q 关闭"

local function get_in(tbl, path)
  local cur = tbl
  for _, key in ipairs(path) do
    if type(cur) ~= "table" then
      return nil
    end
    cur = cur[key]
  end
  return cur
end

local function set_in(tbl, path, value)
  local cur = tbl
  for i = 1, #path - 1 do
    local key = path[i]
    if type(cur[key]) ~= "table" then
      cur[key] = {}
    end
    cur = cur[key]
  end
  cur[path[#path]] = value
end

local function display_path(path)
  if not path or path == "" then
    return ""
  end
  return vim.fn.fnamemodify(path, ":~")
end

local function format_value(field, value, show_secrets)
  if field.kind == "boolean" then
    return value == true and "开启 (true)" or "关闭 (false)", value == true and "DiagnosticOk" or "Comment"
  end
  if field.kind == "enum" then
    for _, opt in ipairs(field.options) do
      if opt.value == value then
        return opt.label, "Type"
      end
    end
    return tostring(value or ""), "Type"
  end
  local str = type(value) == "string" and value or ""
  if str == "" then
    return "(" .. (field.placeholder or "未设置") .. ")", "Comment"
  end
  if field.kind == "secret" and not show_secrets then
    return string.rep("•", math.min(12, math.max(6, #str))) .. "（已设置）", "Special"
  end
  if field.kind == "path" then
    return display_path(str), "String"
  end
  return str, "String"
end

local function compute_geometry()
  local columns = vim.o.columns
  local lines = vim.o.lines - vim.o.cmdheight
  local width = math.min(92, math.max(56, columns - 8))
  local height = math.min(34, math.max(20, lines - 6))
  local row = math.max(1, math.floor((lines - height) / 2) - 1)
  local col = math.max(1, math.floor((columns - width) / 2))
  return {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = height,
    border = "rounded",
    style = "minimal",
    title = " LiveSync · 连接与服务器设置 ",
    title_pos = "center",
    footer = " " .. HINT .. " ",
    footer_pos = "center",
    zindex = 60,
  }
end

local function pad_label(label, target_width)
  local w = vim.fn.strdisplaywidth(label)
  if w >= target_width then
    return label
  end
  return label .. string.rep(" ", target_width - w)
end

local function render(panel)
  if not panel or not api.nvim_buf_is_valid(panel.buf) then
    return
  end
  local lines = {}
  local highlights = {}
  panel.row_to_field = {}
  panel.field_rows = {}

  local exists = panel.config_file and vim.uv.fs_stat(panel.config_file) ~= nil
  local file_tag = exists and "已存在（持久化保留）" or "尚未创建（按 s 保存后生成）"
  local dirty_tag = panel.dirty and "  [未保存]" or ""
  local secret_tag = panel.show_secrets and "密码：明文" or "密码：已隐藏"

  lines[#lines + 1] = "  配置文件：" .. display_path(panel.config_file) .. "  (" .. file_tag .. ")" .. dirty_tag
  highlights[#highlights + 1] = { #lines - 1, 0, -1, panel.dirty and "DiagnosticWarn" or "Comment" }

  local status_line = "  当前状态：" .. (panel.status_text or "就绪") .. "   │   " .. secret_tag
  lines[#lines + 1] = status_line
  highlights[#highlights + 1] = { #lines - 1, 0, -1, panel.status_hl or "Comment" }

  lines[#lines + 1] = "  " .. string.rep("─", math.max(20, panel.width - 4))
  highlights[#highlights + 1] = { #lines - 1, 0, -1, "FloatBorder" }

  local active_source = get_in(panel.draft, { "connection", "source" }) or "obsidian_data"

  for _, section in ipairs(SECTIONS) do
    local is_inactive = section.mode ~= nil and section.mode ~= active_source
    local header = "  ▸ " .. section.title .. (is_inactive and "（当前模式未启用）" or "")
    lines[#lines + 1] = header
    highlights[#highlights + 1] = { #lines - 1, 0, -1, is_inactive and "Comment" or "Title" }

    for _, field in ipairs(section.fields) do
      local value = get_in(panel.draft, field.path)
      local rendered_val, val_hl = format_value(field, value, panel.show_secrets)
      local prefix = "    " .. pad_label(field.label, 22) .. "  "
      local line = prefix .. rendered_val
      lines[#lines + 1] = line
      local row_1 = #lines
      panel.row_to_field[row_1] = field
      panel.field_rows[#panel.field_rows + 1] = row_1

      if is_inactive then
        highlights[#highlights + 1] = { row_1 - 1, 0, -1, "Comment" }
      else
        highlights[#highlights + 1] = { row_1 - 1, 0, #prefix, "Identifier" }
        highlights[#highlights + 1] = { row_1 - 1, #prefix, -1, val_hl }
      end
    end
    lines[#lines + 1] = ""
  end

  vim.bo[panel.buf].modifiable = true
  api.nvim_buf_set_lines(panel.buf, 0, -1, false, lines)
  vim.bo[panel.buf].modifiable = false
  api.nvim_buf_clear_namespace(panel.buf, ns, 0, -1)
  for _, hl in ipairs(highlights) do
    local opts = { hl_group = hl[4] }
    if hl[3] == -1 then
      opts.end_col = #lines[hl[1] + 1]
    else
      opts.end_col = hl[3]
    end
    api.nvim_buf_set_extmark(panel.buf, ns, hl[1], hl[2], opts)
  end

  if api.nvim_win_is_valid(panel.win) then
    local target = panel.cursor_row
    if not target or not panel.row_to_field[target] then
      target = panel.field_rows[1] or 1
    end
    panel.cursor_row = target
    api.nvim_win_set_cursor(panel.win, { target, 4 })
  end
end

local function move_field(panel, delta)
  if #panel.field_rows == 0 then
    return
  end
  local current = api.nvim_win_get_cursor(panel.win)[1]
  local idx = 1
  for i, row in ipairs(panel.field_rows) do
    if row == current then
      idx = i
      break
    elseif row > current then
      idx = delta > 0 and (i - 1) or i
      break
    else
      idx = i
    end
  end
  local next_idx = ((idx - 1 + delta) % #panel.field_rows) + 1
  local target_row = panel.field_rows[next_idx]
  panel.cursor_row = target_row
  api.nvim_win_set_cursor(panel.win, { target_row, 4 })
end

function M._get_field_at_cursor(panel)
  panel = panel or M.current
  if not panel or not api.nvim_win_is_valid(panel.win) then
    return nil
  end
  local row = api.nvim_win_get_cursor(panel.win)[1]
  return panel.row_to_field[row]
end

function M._set_field_value(panel, field, value)
  set_in(panel.draft, field.path, value)
  panel.dirty = true
  panel.confirm_close = false
  panel.status_text = "已修改「" .. field.label .. "」，按 s 保存生效"
  panel.status_hl = "DiagnosticWarn"
  render(panel)
end

local function edit_current(panel)
  local field = M._get_field_at_cursor(panel)
  if not field then
    return
  end
  local current = get_in(panel.draft, field.path)
  if field.kind == "boolean" then
    M._set_field_value(panel, field, not (current == true))
    return
  end
  if field.kind == "enum" then
    local next_val = field.options[1].value
    for i, opt in ipairs(field.options) do
      if opt.value == current then
        next_val = field.options[(i % #field.options) + 1].value
        break
      end
    end
    M._set_field_value(panel, field, next_val)
    return
  end

  local default_text = ""
  local prompt = field.label .. ": "
  if field.kind == "secret" and not panel.show_secrets then
    if type(current) == "string" and current ~= "" then
      prompt = field.label .. "（输入新值覆盖，直接取消则保留原值）: "
    end
    default_text = ""
  else
    default_text = type(current) == "string" and current or ""
  end

  local completion = field.kind == "path" and "file" or nil
  vim.ui.input({ prompt = prompt, default = default_text, completion = completion }, function(input)
    if input == nil then
      return
    end
    if M.current ~= panel then
      return
    end
    local cleaned = vim.trim(input)
    if field.kind == "secret" and not panel.show_secrets and cleaned == "" and type(current) == "string" and current ~= "" then
      return
    end
    M._set_field_value(panel, field, cleaned)
  end)
end

local function clear_current(panel)
  local field = M._get_field_at_cursor(panel)
  if not field then
    return
  end
  if field.kind == "boolean" then
    M._set_field_value(panel, field, false)
  elseif field.kind ~= "enum" then
    M._set_field_value(panel, field, "")
  end
end

function M._save(panel)
  panel = panel or M.current
  if not panel then
    return false, "settings panel is not open"
  end
  local ok, err = config_module.write_file(panel.config_file, panel.draft)
  if not ok then
    panel.status_text = err
    panel.status_hl = "DiagnosticError"
    render(panel)
    return false, err
  end
  panel.dirty = false
  panel.confirm_close = false

  local reload_ok, valid, valid_err, running = true, true, nil, false
  if panel.on_save then
    reload_ok, valid, valid_err, running = pcall(panel.on_save, panel.config_file)
  end

  if not reload_ok then
    panel.status_text = "已保存，但重载失败：" .. tostring(valid)
    panel.status_hl = "DiagnosticError"
  elseif not valid then
    panel.status_text = "已保存到配置文件（待完善：" .. tostring(valid_err) .. "）"
    panel.status_hl = "DiagnosticWarn"
  elseif running then
    panel.status_text = "已保存并重载；同步正在运行，请先停止再启动以应用新连接"
    panel.status_hl = "DiagnosticOk"
  else
    panel.status_text = "已保存并重载配置，文件权限 0600，配置校验通过"
    panel.status_hl = "DiagnosticOk"
  end
  render(panel)
  return true, nil
end

local function reload_from_disk(panel)
  local file_data, file_err = config_module.read_file(panel.config_file)
  if file_err then
    panel.status_text = file_err
    panel.status_hl = "DiagnosticError"
    render(panel)
    return
  end
  local merged = vim.tbl_deep_extend("force", panel.base_editable, file_data or {})
  panel.draft = config_module.extract_editable(merged)
  panel.dirty = false
  panel.confirm_close = false
  panel.status_text = file_data and "已从配置文件重新加载" or "配置文件尚未创建，已恢复默认草稿"
  panel.status_hl = "DiagnosticInfo"
  render(panel)
end

local function open_raw_file(panel)
  if not vim.uv.fs_stat(panel.config_file) then
    local ok, err = config_module.write_file(panel.config_file, panel.draft)
    if not ok then
      panel.status_text = err
      panel.status_hl = "DiagnosticError"
      render(panel)
      return
    end
    panel.dirty = false
  elseif panel.dirty then
    M._save(panel)
  end
  local target = panel.config_file
  M.close()
  vim.cmd.edit(vim.fn.fnameescape(target))
end

function M.close()
  local panel = M.current
  if not panel then
    return
  end
  M.current = nil
  if panel.group then
    pcall(api.nvim_del_augroup_by_id, panel.group)
  end
  if api.nvim_win_is_valid(panel.win) then
    api.nvim_win_close(panel.win, true)
  end
  if panel.origin and api.nvim_win_is_valid(panel.origin) then
    api.nvim_set_current_win(panel.origin)
  end
end

local function try_close(panel)
  if panel.dirty and not panel.confirm_close then
    panel.confirm_close = true
    panel.status_text = "有未保存修改：按 s 保存，再按一次 q 或 Esc 放弃修改并关闭"
    panel.status_hl = "DiagnosticWarn"
    render(panel)
    return
  end
  M.close()
end

function M.open(opts)
  if M.current and api.nvim_win_is_valid(M.current.win) then
    api.nvim_set_current_win(M.current.win)
    return M.current
  end

  local config_file = (opts and opts.config_file) or config_module.default_config_file()
  local base_editable = config_module.extract_editable(opts and opts.current_config or {})
  local file_data, file_err = config_module.read_file(config_file)
  local draft = config_module.extract_editable(
    vim.tbl_deep_extend("force", vim.deepcopy(base_editable), file_data or {})
  )

  local geom = compute_geometry()
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "livesync-settings"
  vim.bo[buf].modifiable = false

  local origin = api.nvim_get_current_win()
  local win = api.nvim_open_win(buf, true, geom)
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = true
  vim.wo[win].winhighlight = "Normal:NormalFloat,FloatBorder:FloatBorder,FloatTitle:Title"

  local panel = {
    buf = buf,
    win = win,
    origin = origin,
    width = geom.width,
    config_file = config_file,
    base_editable = base_editable,
    draft = draft,
    dirty = false,
    confirm_close = false,
    show_secrets = false,
    on_save = opts and opts.on_save,
    status_text = file_err or (opts and opts.running and "同步运行中（修改后需重启同步）" or "按 Enter/e 编辑当前项，按 s 保存"),
    status_hl = file_err and "DiagnosticError" or "Comment",
    group = api.nvim_create_augroup("LiveSyncSettingsPanel", { clear = true }),
  }
  M.current = panel

  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end

  map("j", function() move_field(panel, 1) end)
  map("<Down>", function() move_field(panel, 1) end)
  map("k", function() move_field(panel, -1) end)
  map("<Up>", function() move_field(panel, -1) end)
  map("<CR>", function() edit_current(panel) end)
  map("e", function() edit_current(panel) end)
  map("<Space>", function() edit_current(panel) end)
  map("c", function() clear_current(panel) end)
  map("x", function() clear_current(panel) end)
  map("v", function()
    panel.show_secrets = not panel.show_secrets
    panel.status_text = panel.show_secrets and "已切换为明文显示密码与口令" or "已隐藏密码与口令"
    panel.status_hl = "Comment"
    render(panel)
  end)
  map("s", function() M._save(panel) end)
  map("w", function() M._save(panel) end)
  map("r", function() reload_from_disk(panel) end)
  map("o", function() open_raw_file(panel) end)
  map("q", function() try_close(panel) end)
  map("<Esc>", function() try_close(panel) end)

  api.nvim_create_autocmd("WinClosed", {
    group = panel.group,
    pattern = tostring(win),
    callback = function()
      vim.schedule(function()
        if M.current == panel then
          M.close()
        end
      end)
    end,
  })
  api.nvim_create_autocmd("VimResized", {
    group = panel.group,
    callback = function()
      if M.current == panel and api.nvim_win_is_valid(panel.win) then
        local updated = compute_geometry()
        panel.width = updated.width
        api.nvim_win_set_config(panel.win, updated)
        render(panel)
      end
    end,
  })

  render(panel)
  return panel
end

return M
