local M = {}

local function notify(message)
  vim.notify(message, vim.log.levels.INFO, { title = "Obsidian" })
end

local function escaped(line, index)
  local first = index
  while first > 1 and line:sub(first - 1, first - 1) == "\\" do first = first - 1 end
  return (index - first) % 2 == 1
end

local function unescape(value)
  return (value:gsub("\\(%p)", "%1"):gsub("&amp;", "&"))
end

local function external(target)
  return target:match("^[%a][%w+.-]*:") and not target:match("^%a:[/\\]")
end

local function destination(value)
  value = vim.trim(value)
  return value:match("^<([^>]+)>") or value:match([[^(.-)%s+["'].*["']$]]) or value
end

local function excluded(document, buf, row, col)
  if document then
    local range = require("obsidian.range").new(row, col, row, col + 1)
    return document:intersects(range, require("obsidian.parse.document").INLINE_EXCLUSIONS)
  end
  if not buf then return false end
  local ok, node = pcall(vim.treesitter.get_node, { bufnr = buf, pos = { row, col } })
  if not ok then return false end
  while node do
    local kind = node:type()
    if kind == "fenced_code_block" or kind == "indented_code_block" or kind == "code_span"
        or kind == "html_block" or kind == "html_comment" then return true end
    node = node:parent()
  end
  return false
end

local function scan(line, row, document, buf)
  local refs = {}
  local function add(kind, target, first, last)
    if target ~= "" and not escaped(line, first) and not excluded(document, buf, row, first - 1) then
      for _, ref in ipairs(refs) do
        if first - 1 < ref.last and last > ref.col then return end
      end
      refs[#refs + 1] = { kind = kind, target = unescape(target), row = row, col = first - 1, last = last,
        raw = line:sub(first, last) }
    end
  end

  for first, value, last in line:gmatch("()!?%[%[(.-)%]%]()") do
    local target = value:match("^([^|]+)")
    if target then add("wiki", vim.trim((target:gsub("\\$", ""))), first, last - 1) end
  end
  if line:find("](", 1, true) then
    local ok, parser = pcall(vim.treesitter.get_string_parser, line, "markdown_inline")
    if ok then
      local function visit(node)
        local kind = node:type()
        for child in node:iter_children() do
          if (kind == "inline_link" or kind == "image") and child:type() == "link_destination" then
            local _, first, _, last = node:range()
            add("markdown", destination(vim.treesitter.get_node_text(child, line)), first + 1, last)
          elseif child:named_child_count() > 0 then
            visit(child)
          end
        end
      end
      visit(parser:parse()[1]:root())
    end
  end
  -- Byte ranges refer to the source even when the entire table cell is concealed.
  for first, _, value, last in line:gmatch("()!?(%b[])(%b())()") do
    add("markdown", destination(value:sub(2, -2)), first, last - 1)
  end
  for first, value, last in line:gmatch("()<([^<>%s]+)>()") do
    if external(value) then add("markdown", value, first, last - 1) end
  end
  table.sort(refs, function(a, b) return a.col < b.col end)
  return refs
end

local function context(buf, source_path)
  local path = source_path or vim.api.nvim_buf_get_name(buf)
  local ctx = { buf = buf, path = path, dir = path ~= "" and vim.fs.dirname(path) or vim.uv.cwd() }
  if buf then
    local has_document, document = pcall(require, "obsidian.document")
    if has_document then ctx.document = document.get(buf) end
  end
  if Obsidian and Obsidian.opts and path ~= "" then
    local workspace = require("obsidian.api").find_workspace(path)
    if workspace then ctx.vault = tostring(workspace.root) end
  end
  return ctx
end

local function parts(value)
  local file_uri = value:lower():match("^file://")
  if external(value) and not file_uri then return value end
  local hash = value:find("#", 1, true)
  local target = hash and value:sub(1, hash - 1) or value
  local fragment = hash and vim.uri_decode(value:sub(hash + 1)) or nil
  if file_uri then target = vim.uri_to_fname(target) else target = vim.uri_decode(target) end
  return target, fragment ~= "" and fragment or nil
end

local function existing(path)
  local stat = vim.uv.fs_stat(path)
  if stat and stat.type == "file" then return vim.uv.fs_realpath(path) or path end
end

local function direct_path(ctx, target, kind)
  if target == "" then return ctx.path ~= "" and ctx.path or nil end
  local explicit = target:match("^%.%.?/")
  local absolute = target:match("^[/~]") or target:match("^%a:[/\\]")
  local candidates = {}
  if not absolute then
    local vault_first = ctx.vault and kind == "wiki" and not explicit and target:find("/", 1, true)
    if vault_first then candidates[#candidates + 1] = vim.fs.joinpath(ctx.vault, target) end
    candidates[#candidates + 1] = vim.fs.joinpath(ctx.dir, target)
    if ctx.vault and not explicit and not vault_first then
      candidates[#candidates + 1] = vim.fs.joinpath(ctx.vault, target)
    end
  else
    candidates[1] = target
    if ctx.vault and target:sub(1, 1) == "/" then
      candidates[2] = vim.fs.joinpath(ctx.vault, target:sub(2))
    end
  end
  for _, candidate in ipairs(candidates) do
    candidate = vim.fs.normalize(candidate, { expand_env = false })
    local path = existing(candidate)
      or (not candidate:lower():match("%.md$") and existing(candidate .. ".md"))
    if path then return path end
  end
end

local function wiki_suffix(path, target, kind)
  if kind ~= "wiki" or not target:find("/", 1, true) or target:match("^[~/.]") then return false end
  local lower, suffix = path:lower(), "/" .. target:lower()
  return vim.endswith(lower, suffix) or vim.endswith(lower, suffix .. ".md")
end

local function jump(path, row, col)
  if vim.api.nvim_buf_get_name(0) ~= path then
    local ok, err = pcall(vim.cmd.edit, { args = { path }, magic = { file = false } })
    if not ok then return notify(err) end
  else
    vim.cmd.normal({ args = { "m'" }, bang = true })
  end
  vim.api.nvim_win_set_cursor(0, { math.min(row or 1, vim.api.nvim_buf_line_count(0)), col or 0 })
  vim.cmd.normal({ args = { "zv" }, bang = true })
  return vim.api.nvim_get_current_buf()
end

local function open_file(path, fragment)
  local ext = path:match("%.([^./]+)$")
  ext = ext and ext:lower()
  if ext ~= "md" and ext ~= "markdown" and ext ~= "qmd" and ext ~= "base" and ext ~= "txt" then
    local _, err = vim.ui.open(path)
    if err then notify(err) end
    return
  end

  if not fragment then return jump(path) end
  local original = vim.api.nvim_win_get_cursor(0)
  local same_note = vim.api.nvim_buf_get_name(0) == path
  local buf = jump(path)
  if not buf then return end
  local block = fragment:match("^%^(.*)$")
  local note_ok, Note = pcall(require, "obsidian.note")
  local row
  if note_ok and Obsidian and Obsidian.opts and require("obsidian.api").find_workspace(path) then
    local note = Note.from_buffer(0, { collect_anchor_links = not block, collect_blocks = block ~= nil,
      max_lines = vim.api.nvim_buf_line_count(0) })
    local match = block and note:resolve_block(block) or (not block and note:resolve_anchor_link(fragment))
    row = match and match.section and match.section.range.start_row + 1
  else
    local function slug(value) return vim.trim(value):lower():gsub("%s+", "-") end
    for index, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      local heading = line:match("^%s*#+%s+(.+)$")
      if (block and line:match("%s%^([%w-]+)%s*$") == block)
          or (not block and heading and slug(heading) == slug(fragment)) then
        row = index
        break
      end
    end
  end
  if row then
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    vim.cmd.normal({ args = { "zv" }, bang = true })
  else
    if same_note then vim.api.nvim_win_set_cursor(0, original) end
    notify("未找到笔记定位：#" .. fragment)
  end
  return buf
end

function M.resolve_attachment(target, source_path, callback)
  if not Obsidian or not Obsidian.opts or source_path == ""
      or not require("obsidian.api").find_workspace(source_path) then return false end
  local attachment = require("obsidian.attachment")
  if not attachment.is_attachment_path(parts(target)) then return false end
  attachment._resolve_async(target, { filename = source_path }, callback)
  return true
end

local function follow(ctx, ref, opts)
  local target, fragment = parts(ref.target)
  if external(target) then
    local _, err = vim.ui.open(target)
    if err then notify(err) end
    return
  end
  local function open_path(path)
    local buf = open_file(path, fragment)
    if buf and opts and opts.on_open then opts.on_open(buf) end
  end
  local path = direct_path(ctx, target, ref.kind)
  if path then return open_path(path) end
  local function missing() notify("未找到链接目标：" .. target) end
  if not ctx.vault or target == "" then return missing() end

  local function choose(paths)
    if #paths == 0 then return missing() end
    if #paths == 1 then return open_path(paths[1]) end
    vim.ui.select(paths, { prompt = "选择链接目标", format_item = function(item)
      return vim.fs.relpath(ctx.vault, item) or item
    end }, function(item)
      if item then open_path(item) end
    end)
  end

  if M.resolve_attachment(ref.target, ctx.path, function(path, _, matches)
    choose(path and { path } or matches or {})
  end) then return end

  local search = require("obsidian.search")
  if target:find("/", 1, true) then
    if ref.kind ~= "wiki" or target:match("^[~/.]") then return missing() end
    local paths = {}
    return search.find_async(ctx.vault, vim.fs.basename(target), {}, function(path)
      if wiki_suffix(path, target, ref.kind) then paths[#paths + 1] = path end
    end, function() choose(paths) end)
  end
  search.resolve_note_async(target, function(notes)
    local paths = {}
    for _, note in ipairs(notes) do
      if vim.list_contains(note:reference_ids({ lowercase = true }), target:lower()) then
        paths[#paths + 1] = tostring(note.path)
      end
    end
    choose(paths)
  end, { dir = ctx.vault, buf_dir = ctx.dir })
end

function M.open_target(target, source_path, kind, opts)
  return follow(context(nil, source_path or vim.api.nvim_buf_get_name(0)), { target = target, kind = kind or "wiki" }, opts)
end

function M.links_in_line(line)
  local result = {}
  for _, ref in ipairs(scan(line, 0)) do
    result[#result + 1] = { first = ref.col + 1, last = ref.last, target = ref.target, kind = ref.kind }
  end
  return result
end

function M.follow()
  local ctx = context(vim.api.nvim_get_current_buf())
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  for _, ref in ipairs(scan(vim.api.nvim_get_current_line(), row - 1, ctx.document, ctx.buf)) do
    if ref.col <= col and col < ref.last then return follow(ctx, ref) end
  end
  if require("config.excalidraw_links").follow(ctx.buf, M, row) then return end
  notify("光标处没有链接")
end

function M.outgoing()
  local ctx = context(vim.api.nvim_get_current_buf())
  if require("config.excalidraw_links").follow(ctx.buf, M) then return end
  local refs = {}
  for row, line in ipairs(vim.api.nvim_buf_get_lines(ctx.buf, 0, -1, false)) do
    vim.list_extend(refs, scan(line, row - 1, ctx.document, ctx.buf))
  end
  if #refs == 0 then return notify("当前笔记没有出链") end
  vim.ui.select(refs, { prompt = "当前笔记出链", format_item = function(ref)
    return string.format("%d  %s", ref.row + 1, ref.raw)
  end }, function(ref)
    if not ref or not vim.api.nvim_buf_is_valid(ctx.buf) then return end
    vim.api.nvim_set_current_buf(ctx.buf)
    vim.api.nvim_win_set_cursor(0, { ref.row + 1, ref.col })
    follow(ctx, ref)
  end)
end

function M.backlinks()
  local ctx = context(vim.api.nvim_get_current_buf())
  if not ctx.vault then return notify("当前文件不在 Obsidian 笔记库内") end
  local note = require("obsidian.api").current_note(ctx.buf)
  if not note then return notify("当前文件不是 Obsidian 笔记") end

  local ids = note:reference_ids({ lowercase = true })
  local paths = note:get_reference_paths({ urlencode = true })
  local identity = existing(ctx.path) or ctx.path
  local results, documents = {}, {}
  local Document = require("obsidian.parse.document")
  -- Search by target names first so table-escaped aliases and relative paths
  -- reach the same source parser as ordinary outgoing links.
  local terms = vim.list_extend(paths, ids)
  for _, id in ipairs(ids) do terms[#terms + 1] = vim.uri_encode(id) end
  local on_match = vim.schedule_wrap(function(match)
    local source = match.path.text
    if source == ctx.path then return end
    if documents[source] == nil then
      local ok, lines = pcall(vim.fn.readfile, source)
      documents[source] = ok and Document.parse(lines) or false
    end
    local document = documents[source]
    local row = match.line_number - 1
    if not document or not document.lines[row + 1] then return end
    local dir = vim.fs.dirname(source)
    for _, ref in ipairs(scan(document.lines[row + 1], row, document)) do
      local target = parts(ref.target)
      if target ~= "" and not external(target) then
        local path = direct_path({ dir = dir, vault = ctx.vault }, target, ref.kind)
        if path == identity or (not path and (vim.list_contains(ids, target:lower())
            or wiki_suffix(identity, target, ref.kind))) then
          results[#results + 1] = { path = source, row = row + 1, col = ref.col, raw = ref.raw }
        end
      end
    end
  end)
  local on_exit = vim.schedule_wrap(function(code)
    if code > 1 then return notify("反链搜索失败") end
    if #results == 0 then return notify("当前笔记没有反链") end
    table.sort(results, function(a, b)
      if a.path ~= b.path then return a.path < b.path end
      if a.row ~= b.row then return a.row < b.row end
      return a.col < b.col
    end)
    vim.ui.select(results, { prompt = "当前笔记反链", format_item = function(ref)
      return string.format("%s:%d  %s", vim.fs.relpath(ctx.vault, ref.path) or ref.path, ref.row, ref.raw)
    end }, function(ref)
      if ref then jump(ref.path, ref.row, ref.col) end
    end)
  end)
  require("obsidian.search").search_async(ctx.vault, terms, { fixed_strings = true, ignore_case = true }, on_match, on_exit)
end

return M
