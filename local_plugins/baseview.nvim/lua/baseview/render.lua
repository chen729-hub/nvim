local M = {}

local function display_width(value)
  return vim.fn.strdisplaywidth(tostring(value or ""))
end

local function pad(value, width)
  value = tostring(value or "")
  return value .. string.rep(" ", math.max(width - display_width(value), 0))
end

local function chars(value)
  local out = {}
  for i = 0, vim.fn.strchars(value) - 1 do
    out[#out + 1] = vim.fn.strcharpart(value, i, 1)
  end
  return out
end

local function wrap_text(value, width)
  width = math.max(width, 1)
  local out, starts, first = {}, {}, 1
  for _, paragraph in ipairs(vim.split(tostring(value or ""), "\n", { plain = true })) do
    local line, line_width = "", 0
    for _, char in ipairs(chars(paragraph)) do
      local char_width = display_width(char)
      if line ~= "" and line_width + char_width > width then
        out[#out + 1] = line
        starts[#out] = first
        first = first + #line
        line, line_width = "", 0
      end
      line = line .. char
      line_width = line_width + char_width
    end
    out[#out + 1] = line
    starts[#out] = first
    first = first + #line + 1
  end
  return out, starts
end

local function cell_links(row, index, value, parse_links)
  local links = vim.list_extend({}, (row.cell_links or {})[index] or {})
  if not parse_links then return links end
  for _, link in ipairs(parse_links(value)) do
    local overlaps = false
    for _, typed in ipairs(links) do
      if link.first <= typed.last and typed.first <= link.last then
        overlaps = true
        break
      end
    end
    if not overlaps then links[#links + 1] = link end
  end
  return links
end

local function append_link_spans(out, links, first, text, offset)
  if not first or text == "" then return end
  local last = first + #text - 1
  for _, link in ipairs(links) do
    local left, right = math.max(first, link.first), math.min(last, link.last)
    if left <= right then
      out[#out + 1] = { first = offset + left - first + 1, last = offset + right - first + 1,
        target = link.target, kind = link.kind }
    end
  end
end

local function col_widths(data, width)
  local columns = data.columns or {}
  local widths, total = {}, #columns + 1
  for i, column in ipairs(columns) do
    local preferred = math.min(math.max(display_width(column.label) + 1, 8), 32)
    for _, row in ipairs(data.rows or {}) do
      preferred = math.max(preferred, math.min(display_width((row.cells or {})[i]) + 1, 32))
    end
    widths[i] = preferred
    total = total + preferred + 2
  end

  local budget = math.max((width or 100) - 2, #columns * 10 + #columns + 1)
  while total > budget do
    local largest
    for i, current in ipairs(widths) do
      if current > 6 and (not largest or current > widths[largest]) then largest = i end
    end
    if not largest then break end
    widths[largest] = widths[largest] - 1
    total = total - 1
  end
  while total < budget and #widths > 0 do
    local smallest
    for i, current in ipairs(widths) do
      if current < 32 and (not smallest or current < widths[smallest]) then smallest = i end
    end
    if not smallest then break end
    widths[smallest] = widths[smallest] + 1
    total = total + 1
  end
  return widths
end

local function border(widths, left, middle, right, fill)
  local parts = { left }
  for i, width in ipairs(widths) do
    parts[#parts + 1] = string.rep(fill, width + 2)
    parts[#parts + 1] = i == #widths and right or middle
  end
  return table.concat(parts)
end

local function group_line(group, width)
  local label = " " .. tostring(group or "") .. " "
  local spare = math.max(width - display_width(label), 0)
  local lhs = math.floor(spare / 2)
  return "├" .. string.rep("─", lhs) .. label .. string.rep("─", spare - lhs) .. "┤"
end

local function table_view(data, width, parse_links)
  local columns = data.columns or {}
  if #columns == 0 then return { "Base has no visible columns." }, {}, {} end
  local widths = col_widths(data, width)
  local lines, targets, links = {}, {}, {}
  local full_width = #columns + 1
  for _, n in ipairs(widths) do full_width = full_width + n + 2 end
  local top = border(widths, "┌", "┬", "┐", "─")
  local mid = border(widths, "├", "┼", "┤", "─")
  local bottom = border(widths, "└", "┴", "┘", "─")
  lines[#lines + 1] = top

  local headers = {}
  for i, column in ipairs(columns) do headers[i] = wrap_text(column.label, widths[i]) end
  local header_height = 1
  for _, value in ipairs(headers) do header_height = math.max(header_height, #value) end
  for row_index = 1, header_height do
    local cells = {}
    for i = 1, #columns do cells[i] = pad(headers[i][row_index] or "", widths[i]) end
    local parts = { "│" }
    for i, cell in ipairs(cells) do
      parts[#parts + 1] = " " .. cell .. " "
      parts[#parts + 1] = i == #cells and "│" or "│"
    end
    lines[#lines + 1] = table.concat(parts)
  end
  lines[#lines + 1] = mid

  local previous_group
  for _, row in ipairs(data.rows or {}) do
    if row.group and row.group ~= "" and row.group ~= previous_group then
      lines[#lines + 1] = group_line(row.group, full_width)
      previous_group = row.group
    elseif previous_group and (not row.group or row.group == "") then
      previous_group = nil
    end

    local wrapped, starts, spans, height = {}, {}, {}, 1
    for i = 1, #columns do
      local value = tostring((row.cells or {})[i] or "")
      wrapped[i], starts[i] = wrap_text(value, widths[i])
      spans[i] = cell_links(row, i, value, parse_links)
      height = math.max(height, #wrapped[i])
    end
    for line_index = 1, height do
      local parts, line_links, offset = { "│" }, {}, #"│"
      for i = 1, #columns do
        local fragment = wrapped[i][line_index] or ""
        append_link_spans(line_links, spans[i], starts[i][line_index], fragment, offset + 1)
        local part = " " .. pad(fragment, widths[i]) .. " │"
        parts[#parts + 1] = part
        offset = offset + #part
      end
      lines[#lines + 1] = table.concat(parts)
      targets[#lines] = row.path
      if #line_links > 0 then links[#lines] = line_links end
    end
    lines[#lines + 1] = mid
  end
  if #data.rows == 0 then
    lines[#lines + 1] = "│ " .. pad("No matching notes", math.max(full_width - 4, 1)) .. " │"
    lines[#lines + 1] = mid
  end
  lines[#lines] = bottom
  return lines, targets, links
end

local function card_view(data, width, parse_links)
  local columns = data.columns or {}
  local content_width = math.max((width or 100) - 4, 12)
  local inner_width = content_width - 2
  local lines, targets, links = {}, {}, {}
  local previous_group
  for _, row in ipairs(data.rows or {}) do
    if row.group and row.group ~= "" and row.group ~= previous_group then
      lines[#lines + 1] = group_line(row.group, content_width)
      previous_group = row.group
    elseif previous_group and (not row.group or row.group == "") then
      previous_group = nil
    end

    lines[#lines + 1] = "╭" .. string.rep("─", content_width - 2) .. "╮"
    for i = 1, math.max(1, #columns) do
      local value = tostring((row.cells or {})[i] or (i == 1 and (row.path or "Note")) or "")
      local prefix = i == 1 and "" or tostring(columns[i].label or columns[i].key or "") .. ": "
      local fragments, starts = wrap_text(prefix .. value, inner_width)
      local spans = cell_links(row, i, value, parse_links)
      for index, part in ipairs(fragments) do
        lines[#lines + 1] = "│ " .. pad(part, inner_width) .. " │"
        targets[#lines] = row.path
        local line_links = {}
        append_link_spans(line_links, spans, starts[index] - #prefix, part, #"│ ")
        if #line_links > 0 then links[#lines] = line_links end
      end
    end
    lines[#lines + 1] = "╰" .. string.rep("─", content_width - 2) .. "╯"
  end
  if #data.rows == 0 then lines[1] = "No matching notes." end
  return lines, targets, links
end

function M.build(data, width, parse_links)
  if data.view and data.view.type == "cards" then
    return card_view(data, width, parse_links)
  end
  return table_view(data, width, parse_links)
end

M._wrap_text = wrap_text
M._col_widths = col_widths
return M
