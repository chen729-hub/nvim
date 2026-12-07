-- ~/.config/nvim/lua/config/markdown_html.lua
--
-- 为 render-markdown.nvim 扩展原生纯 HTML 渲染能力 + 独立 .html 文件实时预览：
--   1. Markdown 内的块级纯 HTML（如 <table> / <details> / <ul> / <form> / <video> 等）
--      直接原地替换为渲染后的富文本/表格（光标移入自动展开源码编辑，移出自动渲染）
--   2. Markdown 内的行内 HTML（<font color> / <span style> / <mark> / <b> / <i> / <u> / <s> /
--      <kbd> / <code> / <a> / <br> / <input> 等）自动隐藏标签并应用真实颜色与样式
--   3. 严格跳过 ```html 围栏代码块与行内代码，不破坏源码展示
--   4. 提供 :HtmlPreview（<leader>mh）用于 .html 文件侧栏实时预览，及 :HtmlRenderToggle 开关

local M = {}

-- 保留 render-markdown 内置 HTML 注释隐藏等行为
M.extends = true

local html_render = require("config.html_render")

local enabled = true

local INLINE_STYLE_TAGS = {
  b = true, strong = true, i = true, em = true,
  u = true, ins = true, s = true, del = true, strike = true,
  mark = true, kbd = true, code = true, font = true,
  span = true, a = true, sub = true, sup = true, small = true,
}

-- ============================================================================
-- 判断当前 html 注入树在父 markdown 树中的归属（跳过代码块）
-- ============================================================================

local function inspect_markdown_parent(buf, sr, sc)
  local ok, parser = pcall(vim.treesitter.get_parser, buf, "markdown")
  if not ok or not parser then return false, nil end
  local trees = parser:trees()
  local root = trees and trees[1] and trees[1]:root()
  if not root then return false, nil end

  local node = root:named_descendant_for_range(sr, sc, sr, sc)
  local html_block = nil
  while node do
    local t = node:type()
    if t == "fenced_code_block" or t == "code_fence_content"
        or t == "indented_code_block" or t == "code_span" then
      return true, nil
    end
    if t == "html_block" then
      html_block = node
    end
    node = node:parent()
  end
  return false, html_block
end

local function is_comment_only(raw)
  local stripped = raw:gsub("<!%-%-.-%-%->", "")
  return vim.trim(stripped) == ""
end

local function get_render_width(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_is_valid(win) then
      return math.max(40, vim.api.nvim_win_get_width(win) - 8)
    end
  end
  return 72
end

-- ============================================================================
-- 块级 HTML 渲染（复用 render-markdown 的 replace + conceal_lines）
-- ============================================================================

local function has_snacks_media(raw)
  local lower = raw:lower()
  if lower:find("<svg[%s>]", 1) then return true end
  if lower:find("<img[%s>]", 1) and lower:find("src%s*=", 1) then return true end
  return false
end

local function render_block_html(buf, block_node, config)
  local sr, sc, er, ec = block_node:range()
  local last_row = (ec == 0 and er > sr) and (er - 1) or er
  local raw_lines = vim.api.nvim_buf_get_lines(buf, sr, last_row + 1, false)
  local raw = table.concat(raw_lines, "\n")
  if raw == "" or is_comment_only(raw) or has_snacks_media(raw) then
    return {}
  end

  local rendered = html_render.render(raw, { width = get_render_width(buf) })
  if not rendered or #rendered == 0 then
    return {}
  end

  return {
    {
      conceal = true,
      modes = config.render_modes,
      start_row = sr,
      start_col = sc,
      opts = {
        end_row = er,
        end_col = ec,
        conceal_lines = "",
      },
      replace = rendered,
    },
  }
end

-- ============================================================================
-- 行内 HTML 渲染（隐藏标签 + 动态着色 / 样式 / 控件）
-- ============================================================================

local function style_for_tag(tag, attr_str)
  local attrs = html_render.parse_attrs(attr_str)
  local st = {}

  if tag == "b" or tag == "strong" then st.bold = true
  elseif tag == "i" or tag == "em" then st.italic = true
  elseif tag == "u" or tag == "ins" then st.underline = true
  elseif tag == "s" or tag == "del" or tag == "strike" then
    st.strikethrough = true
    st.fg = "#6c7086"
  elseif tag == "mark" then
    st.fg = "#1e1e2e"
    st.bg = "#f9e2af"
    st.bold = true
  elseif tag == "kbd" then
    st.fg = "#cdd6f4"
    st.bg = "#313244"
    st.bold = true
  elseif tag == "code" then
    st.fg = "#7cff8d"
    st.bg = "#1e1e2e"
  elseif tag == "a" then
    st.fg = "#7cc4ff"
    st.underline = true
  elseif tag == "small" or tag == "sub" or tag == "sup" then
    st.fg = "#9399b2"
  end

  if attrs.color then
    local c = html_render.normalize_color(attrs.color)
    if c then st.fg = c end
  end
  if attrs.bgcolor then
    local c = html_render.normalize_color(attrs.bgcolor)
    if c then st.bg = c end
  end
  if type(attrs.style) == "string" then
    local css = html_render.parse_inline_css(attrs.style)
    if css["color"] then
      local c = html_render.normalize_color(css["color"])
      if c then st.fg = c end
    end
    local bg = css["background-color"] or css["background"]
    if bg then
      local c = html_render.normalize_color(bg)
      if c then st.bg = c end
    end
    if css["font-weight"] and (css["font-weight"]:find("bold") or (tonumber(css["font-weight"]) or 0) >= 600) then
      st.bold = true
    end
    if css["font-style"] == "italic" then st.italic = true end
    if css["text-decoration"] then
      if css["text-decoration"]:find("underline") then st.underline = true end
      if css["text-decoration"]:find("line%-through") then st.strikethrough = true end
    end
  end

  return st, attrs
end

local function render_inline_html(buf, root, config)
  local marks = {}
  local modes = config.render_modes

  local function add_conceal(node)
    local sr, sc, er, ec = node:range()
    marks[#marks + 1] = {
      conceal = true,
      modes = modes,
      start_row = sr,
      start_col = sc,
      opts = { end_row = er, end_col = ec, conceal = "" },
    }
  end

  local function walk(node)
    if node:type() == "element" then
      local start_tag, end_tag, self_tag
      for child in node:iter_children() do
        local ct = child:type()
        if ct == "start_tag" then start_tag = child
        elseif ct == "end_tag" then end_tag = child
        elseif ct == "self_closing_tag" then self_tag = child
        end
      end

      local open_tag = start_tag or self_tag
      if open_tag then
        local tag_text = vim.treesitter.get_node_text(open_tag, buf) or ""
        local name, attr_str = tag_text:match("^<([%w_%-%:]+)(.-)/?>$")
        name = name and name:lower() or nil

        if name == "br" then
          add_conceal(open_tag)
          local sr, sc = open_tag:range()
          marks[#marks + 1] = {
            conceal = true,
            modes = modes,
            start_row = sr,
            start_col = sc,
            opts = { virt_text = { { "↵", "HtmlRenderMuted" } }, virt_text_pos = "inline" },
          }
        elseif name == "input" then
          add_conceal(open_tag)
          local rendered = html_render.render(tag_text)
          if rendered[1] and #rendered[1] > 0 then
            local sr, sc = open_tag:range()
            marks[#marks + 1] = {
              conceal = true,
              modes = modes,
              start_row = sr,
              start_col = sc,
              opts = { virt_text = rendered[1], virt_text_pos = "inline" },
            }
          end
        elseif name and INLINE_STYLE_TAGS[name] and start_tag and end_tag then
          add_conceal(start_tag)
          add_conceal(end_tag)

          local st = style_for_tag(name, attr_str or "")
          local hl = html_render.get_style_hl(st)
          local _, _, inner_sr, inner_sc = start_tag:range()
          local inner_er, inner_ec = end_tag:range()

          if name == "a" then
            marks[#marks + 1] = {
              conceal = true,
              modes = modes,
              start_row = inner_sr,
              start_col = inner_sc,
              opts = { virt_text = { { "󰌹 ", "HtmlRenderDetails" } }, virt_text_pos = "inline" },
            }
          end

          if inner_er > inner_sr or inner_ec > inner_sc then
            marks[#marks + 1] = {
              conceal = true,
              modes = modes,
              start_row = inner_sr,
              start_col = inner_sc,
              opts = { end_row = inner_er, end_col = inner_ec, hl_group = hl },
            }
          end
        end
      end
    end

    for child in node:iter_children() do
      walk(child)
    end
  end

  walk(root)
  return marks
end

-- ============================================================================
-- render-markdown.nvim custom_handlers.html 入口
-- ----------------------------------------------------------------------------
-- 注意：markdown 的 html 注入会合并（combined）多个 html_block 到同一棵 html 树，
-- 因此对块级 HTML 需遍历父 markdown 树中落在当前范围的所有 html_block，逐个渲染。
-- ============================================================================

local html_block_query = nil
local function get_html_block_query()
  if not html_block_query then
    html_block_query = vim.treesitter.query.parse("markdown", "(html_block) @block")
  end
  return html_block_query
end

local function collect_html_blocks(buf, min_row, max_row, view)
  local ok, parser = pcall(vim.treesitter.get_parser, buf, "markdown")
  if not ok or not parser then return {} end
  local trees = parser:trees()
  local root = trees and trees[1] and trees[1]:root()
  if not root then return {} end

  local blocks = {}
  local query = get_html_block_query()
  for _, node in query:iter_captures(root, buf, min_row, max_row + 1) do
    local sr, sc, er = node:range()
    if sr >= min_row and sr <= max_row and (not view or view:overlaps(node)) then
      local in_code = inspect_markdown_parent(buf, sr, sc)
      if not in_code then
        blocks[#blocks + 1] = node
      end
    end
  end
  return blocks
end

function M.parse(ctx)
  if not enabled then return {} end
  local Context = require("render-markdown.request.context")
  local context = Context.get(ctx.buf)
  local config = context.config.html
  if not config or not config.enabled then
    return {}
  end

  local sr, sc, er, ec = ctx.root:range()
  local in_code, html_block = inspect_markdown_parent(ctx.buf, sr, sc)
  if in_code then
    return {}
  end

  if html_block then
    local last_row = (ec == 0 and er > sr) and (er - 1) or er
    local blocks = collect_html_blocks(ctx.buf, sr, last_row, context.view)
    local marks = {}
    for _, block in ipairs(blocks) do
      vim.list_extend(marks, render_block_html(ctx.buf, block, config))
    end
    return marks
  end

  return render_inline_html(ctx.buf, ctx.root, config)
end

-- ============================================================================
-- 独立 HTML 实时渲染预览窗口（适用于纯 .html 文件，也可预览当前 Markdown 中的 HTML）
-- ============================================================================

local preview_ns = vim.api.nvim_create_namespace("c7c_html_preview")
local preview_state = { src_buf = nil, buf = nil, win = nil }

local function render_into_preview(src_buf, dst_buf, dst_win)
  if not (vim.api.nvim_buf_is_valid(src_buf) and vim.api.nvim_buf_is_valid(dst_buf)) then
    return
  end
  local width = (dst_win and vim.api.nvim_win_is_valid(dst_win))
    and math.max(40, vim.api.nvim_win_get_width(dst_win) - 4)
    or 72

  local raw = table.concat(vim.api.nvim_buf_get_lines(src_buf, 0, -1, false), "\n")
  local rendered = html_render.render(raw, { width = width })

  local plain_lines = {}
  local marks = {}
  for r, segs in ipairs(rendered) do
    local parts = {}
    local col = 0
    for _, seg in ipairs(segs) do
      local txt, hl = seg[1] or "", seg[2]
      parts[#parts + 1] = txt
      if hl and #txt > 0 then
        marks[#marks + 1] = { r - 1, col, col + #txt, hl }
      end
      col = col + #txt
    end
    plain_lines[r] = table.concat(parts)
  end
  if #plain_lines == 0 then
    plain_lines = { "（无可渲染的 HTML 内容）" }
  end

  vim.bo[dst_buf].modifiable = true
  vim.api.nvim_buf_set_lines(dst_buf, 0, -1, false, plain_lines)
  vim.bo[dst_buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(dst_buf, preview_ns, 0, -1)
  for _, m in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(dst_buf, preview_ns, m[1], m[2], {
      end_col = m[3],
      hl_group = m[4],
    })
  end
end

function M.toggle_preview()
  if preview_state.win and vim.api.nvim_win_is_valid(preview_state.win) then
    vim.api.nvim_win_close(preview_state.win, true)
    pcall(vim.api.nvim_del_augroup_by_name, "C7CHtmlLivePreview")
    preview_state.win = nil
    preview_state.buf = nil
    preview_state.src_buf = nil
    return
  end

  local src_buf = vim.api.nvim_get_current_buf()
  local dst_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[dst_buf].buftype = "nofile"
  vim.bo[dst_buf].bufhidden = "wipe"
  vim.bo[dst_buf].buflisted = false
  vim.bo[dst_buf].swapfile = false
  vim.bo[dst_buf].filetype = "html_preview"

  vim.cmd("botright vsplit")
  local dst_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(dst_win, dst_buf)
  vim.wo[dst_win].number = false
  vim.wo[dst_win].relativenumber = false
  vim.wo[dst_win].signcolumn = "no"
  vim.wo[dst_win].wrap = true
  vim.wo[dst_win].cursorline = false

  preview_state = { src_buf = src_buf, buf = dst_buf, win = dst_win }
  render_into_preview(src_buf, dst_buf, dst_win)

  vim.keymap.set("n", "q", M.toggle_preview, { buffer = dst_buf, silent = true, desc = "关闭 HTML 预览" })
  vim.cmd("wincmd p")

  local group = vim.api.nvim_create_augroup("C7CHtmlLivePreview", { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufWritePost" }, {
    group = group,
    buffer = src_buf,
    callback = function()
      if preview_state.win and vim.api.nvim_win_is_valid(preview_state.win)
          and preview_state.buf and vim.api.nvim_buf_is_valid(preview_state.buf) then
        render_into_preview(src_buf, preview_state.buf, preview_state.win)
      end
    end,
  })
end

function M.toggle_inline()
  enabled = not enabled
  local ok, rm = pcall(require, "render-markdown")
  if ok and rm.enable then
    pcall(function()
      require("render-markdown.core.ui").update(vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win(), "HtmlRenderToggle", true)
    end)
  end
  vim.notify("Markdown 纯 HTML 渲染已" .. (enabled and "开启" or "关闭"), vim.log.levels.INFO)
end

local setup_done = false
function M.setup()
  if setup_done then return end
  setup_done = true

  html_render.apply_highlights()
  local group = vim.api.nvim_create_augroup("C7CHtmlRender", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = html_render.apply_highlights,
  })

  vim.api.nvim_create_user_command("HtmlPreview", M.toggle_preview, {
    desc = "开关纯 HTML 侧栏实时渲染预览",
  })
  vim.api.nvim_create_user_command("HtmlRenderToggle", M.toggle_inline, {
    desc = "开关 Markdown 内纯 HTML 原地渲染",
  })

  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = { "html", "markdown" },
    callback = function(ev)
      vim.keymap.set("n", "<leader>mh", M.toggle_preview, {
        buffer = ev.buf, silent = true, desc = "切换 HTML 渲染预览",
      })
    end,
  })
end

return M
