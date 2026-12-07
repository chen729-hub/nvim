-- ~/.config/nvim/lua/config/html_render.lua
--
-- 纯 Lua HTML DOM 解析 + 终端富文本/表格渲染引擎：
--   - 支持常见 HTML 块级元素：table (thead/tbody/tfoot/caption/th/td/colspan/rowspan/border/align)、
--     h1-h6、ul/ol/li、dl/dt/dd、details/summary、blockquote、pre/code、hr、p/div/center、
--     form/input/button/select/textarea/progress/meter、video/audio/img
--   - 支持行内元素与样式：b/strong、i/em、u/ins、s/del/strike、mark、kbd、code、a、sub/sup、
--     font[color]、span[style="color:...; background-color:..."]、br 与 HTML 实体解码
--   - 返回 render-markdown / extmark 兼容的段数组：{ { { text, hl }, ... }, ... }

local M = {}

local VOID_TAGS = {
  area = true, base = true, br = true, col = true, embed = true,
  hr = true, img = true, input = true, link = true, meta = true,
  param = true, source = true, track = true, wbr = true,
}

local BLOCK_TAGS = {
  address = true, article = true, aside = true, blockquote = true,
  caption = true, center = true, dd = true, details = true, div = true,
  dl = true, dt = true, fieldset = true, figcaption = true, figure = true,
  footer = true, form = true, h1 = true, h2 = true, h3 = true,
  h4 = true, h5 = true, h6 = true, header = true, hr = true,
  li = true, main = true, nav = true, ol = true, p = true, pre = true,
  section = true, summary = true, table = true, tbody = true, td = true,
  tfoot = true, th = true, thead = true, tr = true, ul = true,
  video = true, audio = true,
}

local CSS_COLORS = {
  red = "#f38ba8", crimson = "#e64553", coral = "#fab387", orange = "#fab387",
  gold = "#f9e2af", yellow = "#f9e2af", green = "#a6e3a1", lime = "#7cff8d",
  teal = "#94e2d5", cyan = "#89dceb", aqua = "#89dceb", skyblue = "#7cc4ff",
  blue = "#89b4fa", navy = "#7287fd", indigo = "#b4befe", purple = "#cba6f7",
  violet = "#cba6f7", magenta = "#f5c2e7", pink = "#f5c2e7",
  white = "#cdd6f4", silver = "#bac2de", gray = "#9399b2", grey = "#9399b2",
  darkgray = "#6c7086", darkgrey = "#6c7086", black = "#1e1e2e",
  brown = "#d79921", maroon = "#eba0ac",
}

local ENTITIES = {
  lt = "<", gt = ">", amp = "&", quot = '"', apos = "'",
  nbsp = " ", copy = "©", reg = "®", trade = "™",
  mdash = "—", ndash = "–", hellip = "…", middot = "·",
  bull = "•", larr = "←", rarr = "→", uarr = "↑", darr = "↓",
  harr = "↔", times = "×", divide = "÷", plusmn = "±",
  le = "≤", ge = "≥", ne = "≠", infin = "∞", deg = "°",
  laquo = "«", raquo = "»", lsquo = "‘", rsquo = "’", ldquo = "“", rdquo = "”",
}

local SUP_MAP = {
  ["0"] = "⁰", ["1"] = "¹", ["2"] = "²", ["3"] = "³", ["4"] = "⁴",
  ["5"] = "⁵", ["6"] = "⁶", ["7"] = "⁷", ["8"] = "⁸", ["9"] = "⁹",
  ["+"] = "⁺", ["-"] = "⁻", ["="] = "⁼", ["("] = "⁽", [")"] = "⁾",
  ["n"] = "ⁿ", ["i"] = "ⁱ",
}

local SUB_MAP = {
  ["0"] = "₀", ["1"] = "₁", ["2"] = "₂", ["3"] = "₃", ["4"] = "₄",
  ["5"] = "₅", ["6"] = "₆", ["7"] = "₇", ["8"] = "₈", ["9"] = "₉",
  ["+"] = "₊", ["-"] = "₋", ["="] = "₌", ["("] = "₍", [")"] = "₎",
}

local HEADING_ICONS = { "󰲡 ", "󰲣 ", "󰲥 ", "󰲧 ", "󰲩 ", "󰲫 " }
local HEADING_HLS = {
  "RenderMarkdownH1", "RenderMarkdownH2", "RenderMarkdownH3",
  "RenderMarkdownH4", "RenderMarkdownH5", "RenderMarkdownH6",
}

-- ============================================================================
-- 高亮组管理（静态基础高亮 + 按需动态 CSS 颜色高亮）
-- ============================================================================

local dynamic_hl_cache = {}

function M.apply_highlights()
  dynamic_hl_cache = {}
  local hls = {
    HtmlRenderBold      = { bold = true },
    HtmlRenderItalic    = { italic = true },
    HtmlRenderUnderline = { underline = true },
    HtmlRenderStrike    = { strikethrough = true, fg = "#6c7086" },
    HtmlRenderMark      = { fg = "#1e1e2e", bg = "#f9e2af", bold = true },
    HtmlRenderKbd       = { fg = "#cdd6f4", bg = "#313244", bold = true },
    HtmlRenderCode      = { fg = "#7cff8d", bg = "#1e1e2e" },
    HtmlRenderLink      = { fg = "#7cc4ff", underline = true },
    HtmlRenderMuted     = { fg = "#6c7086" },
    HtmlRenderBorder    = { fg = "#6c7086" },
    HtmlRenderHead      = { fg = "#89b4fa", bold = true },
    HtmlRenderCell      = { fg = "#cdd6f4" },
    HtmlRenderCaption   = { fg = "#f9e2af", bold = true, italic = true },
    HtmlRenderButton    = { fg = "#1e1e2e", bg = "#89b4fa", bold = true },
    HtmlRenderInput     = { fg = "#cdd6f4", bg = "#313244" },
    HtmlRenderMedia     = { fg = "#cba6f7", bold = true },
    HtmlRenderDetails   = { fg = "#7cc4ff", bold = true },
    HtmlRenderQuote     = { fg = "#a6adc8", italic = true },
    HtmlRenderRule      = { fg = "#585b70" },
    HtmlRenderProgress  = { fg = "#7cff8d" },
  }
  for name, spec in pairs(hls) do
    vim.api.nvim_set_hl(0, name, spec)
  end
end

function M.normalize_color(raw)
  if type(raw) ~= "string" then return nil end
  local s = vim.trim(raw):lower()
  if CSS_COLORS[s] then return CSS_COLORS[s] end
  local hex6 = s:match("^#(%x%x%x%x%x%x)$")
  if hex6 then return "#" .. hex6 end
  local hex3 = s:match("^#(%x%x%x)$")
  if hex3 then
    return "#" .. hex3:gsub(".", "%0%0")
  end
  local r, g, b = s:match("^rgb%(%s*(%d+)%s*,%s*(%d+)%s*,%s*(%d+)%s*%)$")
  if r then
    return ("#%02x%02x%02x"):format(
      math.min(255, tonumber(r)),
      math.min(255, tonumber(g)),
      math.min(255, tonumber(b))
    )
  end
  return nil
end

function M.get_style_hl(style)
  local parts = {}
  if style.fg then parts[#parts + 1] = "fg" .. style.fg:sub(2) end
  if style.bg then parts[#parts + 1] = "bg" .. style.bg:sub(2) end
  if style.bold then parts[#parts + 1] = "b" end
  if style.italic then parts[#parts + 1] = "i" end
  if style.underline then parts[#parts + 1] = "u" end
  if style.strikethrough then parts[#parts + 1] = "s" end
  if #parts == 0 then
    return style.hl or "HtmlRenderCell"
  end

  local name = "HtmlRenderDyn_" .. table.concat(parts, "_")
  if not dynamic_hl_cache[name] then
    vim.api.nvim_set_hl(0, name, {
      fg = style.fg,
      bg = style.bg,
      bold = style.bold or nil,
      italic = style.italic or nil,
      underline = style.underline or nil,
      strikethrough = style.strikethrough or nil,
    })
    dynamic_hl_cache[name] = true
  end
  return name
end

-- ============================================================================
-- 实体解码与属性解析
-- ============================================================================

local function utf8_from_codepoint(cp)
  if not cp or cp < 0 or cp > 0x10FFFF then return nil end
  if cp <= 0x7F then
    return string.char(cp)
  elseif cp <= 0x7FF then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + (cp % 0x40))
  elseif cp <= 0xFFFF then
    return string.char(
      0xE0 + math.floor(cp / 0x1000),
      0x80 + (math.floor(cp / 0x40) % 0x40),
      0x80 + (cp % 0x40)
    )
  else
    return string.char(
      0xF0 + math.floor(cp / 0x40000),
      0x80 + (math.floor(cp / 0x1000) % 0x40),
      0x80 + (math.floor(cp / 0x40) % 0x40),
      0x80 + (cp % 0x40)
    )
  end
end

function M.decode_entities(str)
  if not str or not str:find("&", 1, true) then return str or "" end
  return (str:gsub("&(#?[a-zA-Z0-9]+);", function(ent)
    if ent:sub(1, 2) == "#x" or ent:sub(1, 2) == "#X" then
      return utf8_from_codepoint(tonumber(ent:sub(3), 16)) or ("&" .. ent .. ";")
    elseif ent:sub(1, 1) == "#" then
      return utf8_from_codepoint(tonumber(ent:sub(2), 10)) or ("&" .. ent .. ";")
    end
    return ENTITIES[ent:lower()] or ("&" .. ent .. ";")
  end))
end

function M.parse_attrs(attr_str)
  local attrs = {}
  if not attr_str or attr_str == "" then return attrs end
  local i, len = 1, #attr_str
  while i <= len do
    local s, e, name = attr_str:find("^%s*([%w_%-%:]+)", i)
    if not s then break end
    name = name:lower()
    i = e + 1
    local eq_s, eq_e = attr_str:find("^%s*=%s*", i)
    if eq_s then
      i = eq_e + 1
      local q = attr_str:sub(i, i)
      if q == '"' or q == "'" then
        local close = attr_str:find(q, i + 1, true)
        if close then
          attrs[name] = M.decode_entities(attr_str:sub(i + 1, close - 1))
          i = close + 1
        else
          attrs[name] = M.decode_entities(attr_str:sub(i + 1))
          break
        end
      else
        local vs, ve, val = attr_str:find("^([^%s/>]+)", i)
        if vs then
          attrs[name] = M.decode_entities(val)
          i = ve + 1
        end
      end
    else
      attrs[name] = true
    end
  end
  return attrs
end

function M.parse_inline_css(style_str)
  local css = {}
  if type(style_str) ~= "string" then return css end
  for decl in style_str:gmatch("[^;]+") do
    local k, v = decl:match("^%s*([%w%-]+)%s*:%s*(.-)%s*$")
    if k and v and v ~= "" then
      css[k:lower()] = v
    end
  end
  return css
end

-- ============================================================================
-- 容错 HTML DOM 解析器（支持自闭合、未闭合、注释、script/style 忽略）
-- ============================================================================

function M.parse(html)
  local root = { type = "root", children = {} }
  local stack = { root }
  local i, len = 1, #(html or "")

  local function current()
    return stack[#stack]
  end

  local function push_text(raw)
    if raw == "" then return end
    local cur = current()
    cur.children[#cur.children + 1] = { type = "text", text = M.decode_entities(raw) }
  end

  while i <= len do
    local lt = html:find("<", i, true)
    if not lt then
      push_text(html:sub(i))
      break
    end
    if lt > i then
      push_text(html:sub(i, lt - 1))
    end

    -- 注释 <!-- ... -->
    if html:sub(lt, lt + 3) == "<!--" then
      local close = html:find("-->", lt + 4, true)
      i = close and (close + 3) or (len + 1)
    -- DOCTYPE / CDATA / 处理指令
    elseif html:sub(lt, lt + 1) == "<!" or html:sub(lt, lt + 1) == "<?" then
      local close = html:find(">", lt + 2, true)
      i = close and (close + 1) or (len + 1)
    -- 结束标签 </tag>
    elseif html:sub(lt, lt + 1) == "</" then
      local close = html:find(">", lt + 2, true)
      if not close then
        push_text(html:sub(lt))
        break
      end
      local name = vim.trim(html:sub(lt + 2, close - 1)):lower()
      for idx = #stack, 2, -1 do
        if stack[idx].tag == name then
          while #stack >= idx do
            table.remove(stack)
          end
          break
        end
      end
      i = close + 1
    else
      -- 开始标签 <tag ...>
      local close = html:find(">", lt + 1, true)
      if not close then
        push_text(html:sub(lt))
        break
      end
      local inside = html:sub(lt + 1, close - 1)
      local tag, rest = inside:match("^([%w_%-%:]+)(.*)$")
      if not tag then
        push_text("<")
        i = lt + 1
      else
        tag = tag:lower()
        local self_close = rest:match("/%s*$") ~= nil
        if self_close then
          rest = rest:gsub("/%s*$", "")
        end
        local attrs = M.parse_attrs(rest)

        -- script / style 标签直接跳过内容
        if (tag == "script" or tag == "style") and not self_close then
          local close_pat = "</" .. tag .. "%s*>"
          local _, ce = html:lower():find(close_pat, close + 1)
          i = ce and (ce + 1) or (len + 1)
        else
          -- 常见隐式闭合处理（如连续 <li>、<tr>、<td>、<th>、<p>）
          local parent_tag = current().tag
          if (tag == "td" or tag == "th") and (parent_tag == "td" or parent_tag == "th") then
            table.remove(stack)
          elseif tag == "tr" and (parent_tag == "td" or parent_tag == "th") then
            table.remove(stack)
            if current().tag == "tr" then table.remove(stack) end
          elseif tag == "tr" and parent_tag == "tr" then
            table.remove(stack)
          elseif tag == "li" and parent_tag == "li" then
            table.remove(stack)
          elseif tag == "p" and parent_tag == "p" then
            table.remove(stack)
          end

          local node = {
            type = "element",
            tag = tag,
            attrs = attrs,
            children = {},
          }
          current().children[#current().children + 1] = node
          if not self_close and not VOID_TAGS[tag] then
            stack[#stack + 1] = node
          end
          i = close + 1
        end
      end
    end
  end

  return root
end

-- ============================================================================
-- 行内节点渲染为段列表：{ { text, hl }, ... }
-- ============================================================================

local function clone_style(s)
  return {
    fg = s.fg, bg = s.bg, bold = s.bold, italic = s.italic,
    underline = s.underline, strikethrough = s.strikethrough, hl = s.hl,
  }
end

local function apply_node_style(base, node)
  local st = clone_style(base)
  local tag = node.tag
  local attrs = node.attrs or {}

  if tag == "b" or tag == "strong" then st.bold = true
  elseif tag == "i" or tag == "em" or tag == "cite" or tag == "var" then st.italic = true
  elseif tag == "u" or tag == "ins" then st.underline = true
  elseif tag == "s" or tag == "del" or tag == "strike" then
    st.strikethrough = true
    st.fg = st.fg or "#6c7086"
  elseif tag == "mark" then
    st.fg = "#1e1e2e"
    st.bg = "#f9e2af"
    st.bold = true
  elseif tag == "code" or tag == "tt" then
    st.fg = "#7cff8d"
    st.bg = "#1e1e2e"
  elseif tag == "kbd" then
    st.fg = "#cdd6f4"
    st.bg = "#313244"
    st.bold = true
  elseif tag == "a" then
    st.fg = "#7cc4ff"
    st.underline = true
  elseif tag == "small" then
    st.fg = "#9399b2"
  end

  if attrs.color then
    local c = M.normalize_color(attrs.color)
    if c then st.fg = c end
  end
  if attrs.bgcolor then
    local c = M.normalize_color(attrs.bgcolor)
    if c then st.bg = c end
  end
  if type(attrs.style) == "string" then
    local css = M.parse_inline_css(attrs.style)
    if css["color"] then
      local c = M.normalize_color(css["color"])
      if c then st.fg = c end
    end
    local bg = css["background-color"] or css["background"]
    if bg then
      local c = M.normalize_color(bg)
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

  return st
end

local function collapse_ws(text)
  return (text:gsub("[\r\n\t]+", " "):gsub("  +", " "))
end

local function map_script(text, tbl)
  return (text:gsub(".", function(ch) return tbl[ch] or ch end))
end

local function plain_text(node)
  if node.type == "text" then return node.text or "" end
  local out = {}
  for _, ch in ipairs(node.children or {}) do
    out[#out + 1] = plain_text(ch)
  end
  return table.concat(out)
end

local function render_input(node)
  local a = node.attrs or {}
  local t = type(a.type) == "string" and a.type:lower() or "text"
  if t == "checkbox" then
    return { { a.checked and "☑" or "☐", a.checked and "HtmlRenderProgress" or "HtmlRenderMuted" } }
  elseif t == "radio" then
    return { { a.checked and "◉" or "○", a.checked and "HtmlRenderDetails" or "HtmlRenderMuted" } }
  elseif t == "button" or t == "submit" or t == "reset" then
    local label = type(a.value) == "string" and a.value or (t == "submit" and "提交" or (t == "reset" and "重置" or "按钮"))
    return { { " " .. label .. " ", "HtmlRenderButton" } }
  elseif t == "range" then
    return { { "──●────", "HtmlRenderDetails" } }
  elseif t == "color" then
    local c = M.normalize_color(type(a.value) == "string" and a.value or "#7cc4ff") or "#7cc4ff"
    return { { "■ ", M.get_style_hl({ fg = c }) }, { c, "HtmlRenderMuted" } }
  elseif t == "hidden" then
    return {}
  else
    local ph = type(a.value) == "string" and a.value
      or (type(a.placeholder) == "string" and a.placeholder or "      ")
    if t == "password" and type(a.value) == "string" then
      ph = ("•"):rep(math.min(12, vim.fn.strchars(a.value)))
    end
    return { { " " .. ph .. " ", "HtmlRenderInput" } }
  end
end

local function render_progress(node)
  local a = node.attrs or {}
  local val = tonumber(a.value) or 0
  local maxv = tonumber(a.max) or 100
  if maxv <= 0 then maxv = 100 end
  local ratio = math.max(0, math.min(1, val / maxv))
  local width = 12
  local filled = math.floor(ratio * width + 0.5)
  local pct = math.floor(ratio * 100 + 0.5)
  return {
    { ("█"):rep(filled), "HtmlRenderProgress" },
    { ("░"):rep(width - filled), "HtmlRenderMuted" },
    { (" %d%%"):format(pct), "HtmlRenderMuted" },
  }
end

local function render_media_inline(node)
  local a = node.attrs or {}
  local tag = node.tag
  local src = type(a.src) == "string" and a.src or nil
  if not src then
    for _, ch in ipairs(node.children or {}) do
      if ch.type == "element" and ch.tag == "source" and type(ch.attrs.src) == "string" then
        src = ch.attrs.src
        break
      end
    end
  end
  local name = src and vim.fn.fnamemodify(src, ":t") or ""
  if tag == "video" then
    local ctrl = a.controls and " [▶ ──●────]" or ""
    return {
      { "󰕧 Video", "HtmlRenderMedia" },
      { ctrl, "HtmlRenderDetails" },
      { name ~= "" and (" " .. name) or "", "HtmlRenderMuted" },
    }
  elseif tag == "audio" then
    local ctrl = a.controls and " [▶ ──●────]" or ""
    return {
      { "󰎈 Audio", "HtmlRenderMedia" },
      { ctrl, "HtmlRenderDetails" },
      { name ~= "" and (" " .. name) or "", "HtmlRenderMuted" },
    }
  elseif tag == "img" then
    local alt = type(a.alt) == "string" and a.alt ~= "" and a.alt or (name ~= "" and name or "Image")
    return {
      { "󰋩 ", "HtmlRenderDetails" },
      { alt, "HtmlRenderLink" },
    }
  end
  return {}
end

-- 将节点列表渲染为多行（按 <br> 切分），每行是 { { text, hl }, ... }
local function render_inline_lines(nodes, base_style)
  local lines = { {} }
  local function cur_line() return lines[#lines] end
  local function push_seg(text, hl)
    if not text or text == "" then return end
    local l = cur_line()
    if #l > 0 and l[#l][2] == hl then
      l[#l][1] = l[#l][1] .. text
    else
      l[#l + 1] = { text, hl }
    end
  end

  local function walk(list, style)
    for _, n in ipairs(list or {}) do
      if n.type == "text" then
        local txt = collapse_ws(n.text or "")
        push_seg(txt, M.get_style_hl(style))
      elseif n.type == "element" then
        local tag = n.tag
        if tag == "br" then
          lines[#lines + 1] = {}
        elseif tag == "input" then
          for _, seg in ipairs(render_input(n)) do push_seg(seg[1], seg[2]) end
        elseif tag == "button" then
          local txt = vim.trim(plain_text(n))
          push_seg(" " .. (txt ~= "" and txt or "按钮") .. " ", "HtmlRenderButton")
        elseif tag == "select" then
          local chosen = nil
          for _, ch in ipairs(n.children or {}) do
            if ch.type == "element" and ch.tag == "option" then
              local t = vim.trim(plain_text(ch))
              if ch.attrs.selected or not chosen then chosen = t end
            end
          end
          push_seg(" " .. (chosen or "选择") .. " ▾ ", "HtmlRenderInput")
        elseif tag == "textarea" then
          local txt = vim.trim(plain_text(n))
          local ph = type(n.attrs.placeholder) == "string" and n.attrs.placeholder or "多行文本"
          push_seg(" " .. (txt ~= "" and txt or ph) .. " ", "HtmlRenderInput")
        elseif tag == "progress" or tag == "meter" then
          for _, seg in ipairs(render_progress(n)) do push_seg(seg[1], seg[2]) end
        elseif tag == "video" or tag == "audio" or tag == "img" then
          for _, seg in ipairs(render_media_inline(n)) do push_seg(seg[1], seg[2]) end
        elseif tag == "sup" then
          local txt = map_script(vim.trim(collapse_ws(plain_text(n))), SUP_MAP)
          push_seg(txt, M.get_style_hl(style))
        elseif tag == "sub" then
          local txt = map_script(vim.trim(collapse_ws(plain_text(n))), SUB_MAP)
          push_seg(txt, M.get_style_hl(style))
        elseif tag == "kbd" then
          local txt = vim.trim(collapse_ws(plain_text(n)))
          push_seg(" " .. txt .. " ", "HtmlRenderKbd")
        elseif tag == "a" then
          local st = apply_node_style(style, n)
          push_seg("󰌹 ", "HtmlRenderDetails")
          walk(n.children, st)
        else
          local st = apply_node_style(style, n)
          walk(n.children, st)
        end
      end
    end
  end

  walk(nodes, base_style or {})

  -- 清理每行首尾多余空格
  local cleaned = {}
  for _, line in ipairs(lines) do
    while #line > 0 and line[1][1]:match("^%s+$") do table.remove(line, 1) end
    while #line > 0 and line[#line][1]:match("^%s+$") do table.remove(line) end
    if #line > 0 then
      line[1][1] = line[1][1]:gsub("^%s+", "")
      line[#line][1] = line[#line][1]:gsub("%s+$", "")
      if line[1][1] == "" then table.remove(line, 1) end
      if #line > 0 and line[#line][1] == "" then table.remove(line) end
    end
    cleaned[#cleaned + 1] = line
  end
  return cleaned
end

local function segs_width(segs)
  local w = 0
  for _, seg in ipairs(segs or {}) do
    w = w + vim.fn.strdisplaywidth(seg[1] or "")
  end
  return w
end

local function pad_segs(segs, target_w, align)
  local w = segs_width(segs)
  local pad = math.max(0, target_w - w)
  local out = {}
  local left_pad, right_pad = 0, pad
  if align == "center" then
    left_pad = math.floor(pad / 2)
    right_pad = pad - left_pad
  elseif align == "right" then
    left_pad = pad
    right_pad = 0
  end
  if left_pad > 0 then out[#out + 1] = { (" "):rep(left_pad), "HtmlRenderCell" } end
  for _, seg in ipairs(segs or {}) do out[#out + 1] = { seg[1], seg[2] } end
  if right_pad > 0 then out[#out + 1] = { (" "):rep(right_pad), "HtmlRenderCell" } end
  return out
end

-- ============================================================================
-- HTML <table> 渲染（支持 thead/tbody/tfoot/caption/th/td/colspan/rowspan）
-- ============================================================================

local function collect_table_parts(table_node)
  local caption = nil
  local rows = {}

  local function collect_tr(node, in_head)
    for _, ch in ipairs(node.children or {}) do
      if ch.type == "element" then
        if ch.tag == "caption" and not caption then
          caption = vim.trim(collapse_ws(plain_text(ch)))
        elseif ch.tag == "thead" then
          collect_tr(ch, true)
        elseif ch.tag == "tbody" or ch.tag == "tfoot" then
          collect_tr(ch, false)
        elseif ch.tag == "tr" then
          local cells = {}
          for _, cell in ipairs(ch.children or {}) do
            if cell.type == "element" and (cell.tag == "td" or cell.tag == "th") then
              local is_head = in_head or cell.tag == "th"
              local base = is_head and { hl = "HtmlRenderHead", bold = true, fg = "#89b4fa" } or { hl = "HtmlRenderCell" }
              local cell_lines = render_inline_lines(cell.children, base)
              if #cell_lines == 0 then cell_lines = { {} } end
              local align = type(cell.attrs.align) == "string" and cell.attrs.align:lower() or (is_head and "center" or "left")
              cells[#cells + 1] = {
                is_head = is_head,
                colspan = math.max(1, tonumber(cell.attrs.colspan) or 1),
                rowspan = math.max(1, tonumber(cell.attrs.rowspan) or 1),
                align = align,
                lines = cell_lines,
              }
            end
          end
          if #cells > 0 then
            rows[#rows + 1] = cells
          end
        end
      end
    end
  end

  collect_tr(table_node, false)
  return caption, rows
end

local function render_table(table_node)
  local caption, raw_rows = collect_table_parts(table_node)
  if #raw_rows == 0 then return {} end

  -- 展开 colspan / rowspan 到二维网格
  local grid = {}
  local num_cols = 0
  for r = 1, #raw_rows do grid[r] = grid[r] or {} end

  for r, row_cells in ipairs(raw_rows) do
    local c = 1
    for _, cell in ipairs(row_cells) do
      while grid[r][c] ~= nil do c = c + 1 end
      for dr = 0, cell.rowspan - 1 do
        grid[r + dr] = grid[r + dr] or {}
        for dc = 0, cell.colspan - 1 do
          grid[r + dr][c + dc] = {
            origin = (dr == 0 and dc == 0),
            cell = cell,
            dr = dr,
            dc = dc,
            colspan = cell.colspan,
            rowspan = cell.rowspan,
          }
        end
      end
      if c + cell.colspan - 1 > num_cols then
        num_cols = c + cell.colspan - 1
      end
      c = c + cell.colspan
    end
  end

  if num_cols == 0 then return {} end

  -- 计算每列最小内容宽度（先算单列，再按需为 colspan 均摊扩容）
  local col_w = {}
  for c = 1, num_cols do col_w[c] = 1 end

  for r = 1, #grid do
    for c = 1, num_cols do
      local slot = grid[r][c]
      if slot and slot.origin and slot.colspan == 1 then
        for _, line in ipairs(slot.cell.lines) do
          col_w[c] = math.max(col_w[c], segs_width(line))
        end
      end
    end
  end

  for r = 1, #grid do
    for c = 1, num_cols do
      local slot = grid[r][c]
      if slot and slot.origin and slot.colspan > 1 then
        local need = 0
        for _, line in ipairs(slot.cell.lines) do
          need = math.max(need, segs_width(line))
        end
        local span_w = 0
        for dc = 0, slot.colspan - 1 do
          span_w = span_w + col_w[c + dc] + (dc > 0 and 3 or 0)
        end
        if need > span_w then
          local extra = need - span_w
          local per = math.floor(extra / slot.colspan)
          local rem = extra - per * slot.colspan
          for dc = 0, slot.colspan - 1 do
            col_w[c + dc] = col_w[c + dc] + per + (dc < rem and 1 or 0)
          end
        end
      end
    end
  end

  local show_border = tostring((table_node.attrs or {}).border or "1") ~= "0"
  local bhl = "HtmlRenderBorder"
  local out = {}

  local total_w = 1
  for c = 1, num_cols do total_w = total_w + col_w[c] + 3 end

  if caption and caption ~= "" then
    local cap_line = pad_segs({ { caption, "HtmlRenderCaption" } }, total_w, "center")
    out[#out + 1] = cap_line
  end

  local function hborder(left, mid, right, fill)
    local parts = { left }
    for c = 1, num_cols do
      parts[#parts + 1] = fill:rep(col_w[c] + 2)
      parts[#parts + 1] = (c < num_cols) and mid or right
    end
    return { { table.concat(parts), bhl } }
  end

  if show_border then
    out[#out + 1] = hborder("┌", "┬", "┐", "─")
  end

  for r = 1, #grid do
    local row_h = 1
    for c = 1, num_cols do
      local slot = grid[r][c]
      if slot and slot.origin then
        row_h = math.max(row_h, #slot.cell.lines)
      end
    end

    for li = 1, row_h do
      local line = {}
      if show_border then line[#line + 1] = { "│", bhl } end
      local c = 1
      while c <= num_cols do
        local slot = grid[r][c]
        local span = slot and slot.colspan or 1
        local cell_w = 0
        for dc = 0, span - 1 do
          cell_w = cell_w + col_w[c + dc] + (dc > 0 and 3 or 0)
        end
        local segs = (slot and slot.origin and slot.cell.lines[li]) or {}
        local align = slot and slot.cell.align or "left"
        line[#line + 1] = { " ", "HtmlRenderCell" }
        vim.list_extend(line, pad_segs(segs, cell_w, align))
        line[#line + 1] = { " ", "HtmlRenderCell" }
        if show_border then
          line[#line + 1] = { "│", bhl }
        elseif c + span <= num_cols then
          line[#line + 1] = { "  ", "HtmlRenderCell" }
        end
        c = c + span
      end
      out[#out + 1] = line
    end

    if show_border and r < #grid then
      -- 检测上下单元格是否有 rowspan / colspan 合并，正确绘制交点与横线
      local sep_line = {}
      local first_next = grid[r + 1] and grid[r + 1][1]
      sep_line[#sep_line + 1] = { (first_next and first_next.dr > 0) and "│" or "├", bhl }
      for c = 1, num_cols do
        local next_slot = grid[r + 1] and grid[r + 1][c]
        local merged_v = next_slot and next_slot.dr > 0
        sep_line[#sep_line + 1] = { (merged_v and " " or "─"):rep(col_w[c] + 2), bhl }
        if c < num_cols then
          local cur_r = grid[r][c + 1]
          local next_r = grid[r + 1] and grid[r + 1][c + 1]
          local up_split = not (cur_r and cur_r.dc > 0)
          local dn_split = not (next_r and next_r.dc > 0)
          local left_h = not merged_v
          local right_h = not (next_r and next_r.dr > 0)
          local junc = "┼"
          if not left_h and not right_h then
            junc = (up_split or dn_split) and "│" or " "
          elseif left_h and right_h then
            if up_split and not dn_split then junc = "┴"
            elseif not up_split and dn_split then junc = "┬"
            elseif not up_split and not dn_split then junc = "─"
            end
          elseif left_h and not right_h then
            junc = "┤"
          elseif not left_h and right_h then
            junc = "├"
          end
          sep_line[#sep_line + 1] = { junc, bhl }
        else
          sep_line[#sep_line + 1] = { merged_v and "│" or "┤", bhl }
        end
      end
      out[#out + 1] = sep_line
    end
  end

  if show_border then
    out[#out + 1] = hborder("└", "┴", "┘", "─")
  end

  return out
end

-- ============================================================================
-- 块级递归渲染入口
-- ============================================================================

local function is_block_node(node)
  return node.type == "element" and BLOCK_TAGS[node.tag] == true
end

local function prefix_lines(lines, prefix_segs)
  local out = {}
  for _, l in ipairs(lines) do
    local nl = {}
    for _, p in ipairs(prefix_segs) do nl[#nl + 1] = { p[1], p[2] } end
    for _, seg in ipairs(l) do nl[#nl + 1] = seg end
    out[#out + 1] = nl
  end
  return out
end

local function render_blocks(nodes, ctx)
  ctx = ctx or { indent = 0, width = 72 }
  local out = {}
  local inline_buf = {}

  local function flush_inline()
    if #inline_buf == 0 then return end
    local lines = render_inline_lines(inline_buf, { hl = "HtmlRenderCell" })
    inline_buf = {}
    for _, l in ipairs(lines) do
      if #l > 0 then
        if ctx.align == "center" then
          out[#out + 1] = pad_segs(l, ctx.width, "center")
        elseif ctx.align == "right" then
          out[#out + 1] = pad_segs(l, ctx.width, "right")
        else
          out[#out + 1] = l
        end
      end
    end
  end

  for _, node in ipairs(nodes or {}) do
    if node.type == "text" then
      if vim.trim(node.text or "") ~= "" or #inline_buf > 0 then
        inline_buf[#inline_buf + 1] = node
      end
    elseif node.type == "element" then
      local tag = node.tag
      if not is_block_node(node) then
        inline_buf[#inline_buf + 1] = node
      else
        flush_inline()

        if tag == "table" then
          vim.list_extend(out, render_table(node))
        elseif tag:match("^h[1-6]$") then
          local lv = tonumber(tag:sub(2)) or 1
          local hl = HEADING_HLS[lv] or "HtmlRenderHead"
          local icon = HEADING_ICONS[lv] or ""
          local txt = vim.trim(collapse_ws(plain_text(node)))
          if txt ~= "" then
            local segs = { { icon .. txt, hl } }
            local align = type(node.attrs.align) == "string" and node.attrs.align:lower() or ctx.align
            if align == "center" or align == "right" then
              out[#out + 1] = pad_segs(segs, ctx.width, align)
            else
              out[#out + 1] = segs
            end
          end
        elseif tag == "hr" then
          out[#out + 1] = { { ("─"):rep(math.min(ctx.width, 60)), "HtmlRenderRule" } }
        elseif tag == "ul" or tag == "ol" then
          local ordered = (tag == "ol")
          local idx = tonumber((node.attrs or {}).start) or 1
          local depth = ctx.list_depth or 0
          local bullets = { "● ", "○ ", "◆ " }
          for _, ch in ipairs(node.children or {}) do
            if ch.type == "element" and ch.tag == "li" then
              local sub = render_blocks(ch.children, {
                indent = ctx.indent + 2,
                width = ctx.width - 2,
                list_depth = depth + 1,
              })
              local marker = ordered and (tostring(idx) .. ". ") or (bullets[(depth % #bullets) + 1])
              idx = idx + 1
              local pad = ("  "):rep(depth)
              for li, line in ipairs(sub) do
                local pre = li == 1
                  and { { pad .. marker, "HtmlRenderDetails" } }
                  or { { pad .. (" "):rep(vim.fn.strdisplaywidth(marker)), "HtmlRenderCell" } }
                local merged = {}
                for _, p in ipairs(pre) do merged[#merged + 1] = p end
                for _, s in ipairs(line) do merged[#merged + 1] = s end
                out[#out + 1] = merged
              end
            end
          end
        elseif tag == "dl" then
          for _, ch in ipairs(node.children or {}) do
            if ch.type == "element" and ch.tag == "dt" then
              local lines = render_inline_lines(ch.children, { bold = true, fg = "#89b4fa" })
              for _, l in ipairs(lines) do if #l > 0 then out[#out + 1] = l end end
            elseif ch.type == "element" and ch.tag == "dd" then
              local sub = render_blocks(ch.children, { indent = ctx.indent + 2, width = ctx.width - 2 })
              vim.list_extend(out, prefix_lines(sub, { { "  ", "HtmlRenderCell" } }))
            end
          end
        elseif tag == "details" then
          local summary = "详情"
          local body_nodes = {}
          for _, ch in ipairs(node.children or {}) do
            if ch.type == "element" and ch.tag == "summary" then
              summary = vim.trim(collapse_ws(plain_text(ch)))
            else
              body_nodes[#body_nodes + 1] = ch
            end
          end
          out[#out + 1] = { { "╭─ ", "HtmlRenderBorder" }, { "▾ " .. summary, "HtmlRenderDetails" } }
          local sub = render_blocks(body_nodes, { indent = ctx.indent + 2, width = ctx.width - 2 })
          vim.list_extend(out, prefix_lines(sub, { { "│ ", "HtmlRenderBorder" } }))
          out[#out + 1] = { { "╰" .. ("─"):rep(math.min(40, math.max(12, vim.fn.strdisplaywidth(summary) + 6))), "HtmlRenderBorder" } }
        elseif tag == "blockquote" then
          local sub = render_blocks(node.children, { indent = ctx.indent + 2, width = ctx.width - 2 })
          vim.list_extend(out, prefix_lines(sub, { { "▎ ", "HtmlRenderDetails" } }))
        elseif tag == "pre" then
          local raw = plain_text(node):gsub("^\r?\n", ""):gsub("\r?\n$", "")
          local code_lines = vim.split(raw, "\n", { plain = true })
          out[#out + 1] = { { "┌─ code ──────────────────────────", "HtmlRenderBorder" } }
          for _, cl in ipairs(code_lines) do
            out[#out + 1] = { { "│ ", "HtmlRenderBorder" }, { cl, "HtmlRenderCode" } }
          end
          out[#out + 1] = { { "└─────────────────────────────────", "HtmlRenderBorder" } }
        elseif tag == "video" or tag == "audio" then
          out[#out + 1] = render_media_inline(node)
        elseif tag == "center" then
          local sub = render_blocks(node.children, { indent = ctx.indent, width = ctx.width, align = "center" })
          vim.list_extend(out, sub)
        else
          local align = type((node.attrs or {}).align) == "string" and node.attrs.align:lower() or ctx.align
          if type((node.attrs or {}).style) == "string" then
            local css = M.parse_inline_css(node.attrs.style)
            if css["text-align"] then align = css["text-align"]:lower() end
          end
          local sub = render_blocks(node.children, {
            indent = ctx.indent,
            width = ctx.width,
            align = align,
            list_depth = ctx.list_depth,
          })
          vim.list_extend(out, sub)
        end
      end
    end
  end

  flush_inline()
  return out
end

--- 将原始 HTML 字符串渲染为 virt_lines 格式：{ { { text, hl }, ... }, ... }
--- @param html string
--- @param opts? { width?: integer }
function M.render(html, opts)
  opts = opts or {}
  local dom = M.parse(html)
  return render_blocks(dom.children, {
    indent = 0,
    width = opts.width or 72,
  })
end

return M
