local M = {}

local bits = { { 1, 8 }, { 2, 16 }, { 4, 32 }, { 64, 128 } }
local braille = {}
local widths = {}

local function color(value)
  if type(value) ~= "string" then
    return
  end
  local short = value:match("^#(%x%x%x)$")
  if short then
    value = "#" .. short:gsub(".", "%0%0")
  end
  return value:lower():match("^#%x%x%x%x%x%x$")
end

local function blend(fg, bg, opacity)
  if opacity >= 1 or fg == bg then
    return fg
  end
  local rgb = {}
  for offset = 2, 6, 2 do
    local front = tonumber(fg:sub(offset, offset + 1), 16)
    local back = tonumber(bg:sub(offset, offset + 1), 16)
    rgb[#rgb + 1] = math.floor(back + (front - back) * opacity + 0.5)
  end
  return ("#%02x%02x%02x"):format(unpack(rgb))
end

local function geometry(element)
  local x, y = element.x or 0, element.y or 0
  local w, h = element.width or 0, element.height or 0
  local kind = element.type
  local points = {}
  if type(element.points) == "table" and #element.points > 0 then
    for _, p in ipairs(element.points) do
      points[#points + 1] = { p[1], p[2] }
    end
  elseif kind == "ellipse" then
    for step = 0, 39 do
      local angle = step * math.pi / 20
      points[#points + 1] = { w * (1 + math.cos(angle)) / 2, h * (1 + math.sin(angle)) / 2 }
    end
  elseif kind == "diamond" then
    points = { { w / 2, 0 }, { w, h / 2 }, { w / 2, h }, { 0, h / 2 } }
  elseif kind == "rectangle" and element.roundness and element.roundness ~= vim.NIL then
    local radius = math.min(w / 4, h / 4, element.roundness.value or 32)
    for i, center in ipairs({ { w - radius, radius }, { w - radius, h - radius },
      { radius, h - radius }, { radius, radius } }) do
      for step = 0, 4 do
        local angle = (i - 2 + step / 4) * math.pi / 2
        points[#points + 1] = { center[1] + radius * math.cos(angle), center[2] + radius * math.sin(angle) }
      end
    end
  else
    points = { { 0, 0 }, { w, 0 }, { w, h }, { 0, h } }
  end

  local angle = kind ~= "text" and element.angle or 0
  if angle and angle ~= 0 then
    local cosine, sine = math.cos(angle), math.sin(angle)
    local center_x, center_y = w / 2, h / 2
    if element.points and #points > 0 then
      local left, top, right, bottom = math.huge, math.huge, -math.huge, -math.huge
      for _, p in ipairs(points) do
        left, top = math.min(left, p[1]), math.min(top, p[2])
        right, bottom = math.max(right, p[1]), math.max(bottom, p[2])
      end
      center_x, center_y = (left + right) / 2, (top + bottom) / 2
    end
    for _, p in ipairs(points) do
      local dx, dy = p[1] - center_x, p[2] - center_y
      p[1], p[2] = center_x + dx * cosine - dy * sine, center_y + dx * sine + dy * cosine
    end
  end

  local box = { left = math.huge, top = math.huge, right = -math.huge, bottom = -math.huge }
  for _, p in ipairs(points) do
    p[1], p[2] = x + p[1], y + p[2]
    box.left, box.top = math.min(box.left, p[1]), math.min(box.top, p[2])
    box.right, box.bottom = math.max(box.right, p[1]), math.max(box.bottom, p[2])
  end
  return points, box
end

function M.bounds(scene)
  local box = { left = math.huge, top = math.huge, right = -math.huge, bottom = -math.huge }
  for _, element in ipairs(scene.elements or {}) do
    if not element.isDeleted then
      local _, extent = geometry(element)
      box.left, box.top = math.min(box.left, extent.left), math.min(box.top, extent.top)
      box.right, box.bottom = math.max(box.right, extent.right), math.max(box.bottom, extent.bottom)
    end
  end
  if box.left == math.huge then
    return { left = 0, top = 0, right = 0, bottom = 0 }
  end
  return box
end

-- Clip in subcell coordinates before sampling, even while zoomed in on a long connector.
local function clip(x, y, dx, dy, width, height)
  local start, finish = 0, 1
  for _, limit in ipairs({ { -dx, x }, { dx, width - x }, { -dy, y }, { dy, height - y } }) do
    local p, q = unpack(limit)
    if p < 0 then
      start = math.max(start, q / p)
    elseif p > 0 then
      finish = math.min(finish, q / p)
    elseif q < 0 then
      return
    end
  end
  if start <= finish then
    return start, finish
  end
end

local function char_width(char)
  local width = widths[char]
  if not width then
    width = vim.fn.strdisplaywidth(char)
    widths[char] = width
  end
  return width
end

function M.render(scene, view, links_by_id)
  local cols, rows = view.cols, view.rows
  local sx, sy = view.sx, view.sy
  local result = { lines = {}, marks = {}, hits = {}, highlights = {} }
  local linked = links_by_id or {}
  local app_state = type(scene.appState) == "table" and scene.appState or {}
  local background = color(app_state.viewBackgroundColor) or "#ffffff"
  local board, labels = {}, {}
  local container_links = {}
  for row = 1, rows do
    board[row], labels[row] = {}, {}
  end
  for _, element in ipairs(scene.elements or {}) do
    if not element.isDeleted and linked[element.id] and type(element.containerId) == "string" then
      container_links[element.containerId] = element.id
    end
  end

  local function cell(row, col)
    board[row][col] = board[row][col] or {}
    return board[row][col]
  end

  local function pixel(world_x, world_y)
    return (world_x - view.x) / sx * 2, (world_y - view.y) / sy * 4
  end

  local function line(a, b, style, phase, solid)
    local x, y = pixel(a[1], a[2])
    local end_x, end_y = pixel(b[1], b[2])
    local dx, dy = end_x - x, end_y - y
    local distance = math.sqrt(dx * dx + dy * dy)
    local start, finish = clip(x, y, dx, dy, cols * 2 - 0.001, rows * 4 - 0.001)
    if not start then
      return distance
    end

    local count = math.max(1, math.ceil(distance * (finish - start)))
    for step = 0, count do
      local t = start + (finish - start) * step / count
      local position = phase + distance * t
      if solid or (style.pattern == "dashed" and position % 10 < 6)
        or (style.pattern == "dotted" and position % 5 < 1.5) then
        local sub_x, sub_y = math.floor(x + dx * t), math.floor(y + dy * t)
        local row, col = math.floor(sub_y / 4) + 1, math.floor(sub_x / 2) + 1
        if row >= 1 and row <= rows and col >= 1 and col <= cols then
          local current = cell(row, col)
          local dot = bits[sub_y % 4 + 1][sub_x % 2 + 1]
          if current.fg ~= style.fg then
            current.mask = 0
          end
          current.text, current.skip = nil, nil
          current.mask = bit.bor(current.mask or 0, dot)
          current.fg, current.opacity, current.link = style.fg, style.opacity, style.link
          if style.link then
            current.hit = style.link
          end
        end
      end
    end
    return distance
  end

  local function area_hit(box, id, order, priority)
    result.hits[#result.hits + 1] = {
      id = id, order = order, priority = priority,
      left = math.floor((box.left - view.x) / sx) + 1,
      right = math.floor((box.right - view.x) / sx) + 1,
      top = math.floor((box.top - view.y) / sy) + 1,
      bottom = math.floor((box.bottom - view.y) / sy) + 1,
    }
  end

  local function fill(points, first, last, style)
    for row = first, last do
      local intersections = {}
      local y = view.y + (row - 0.5) * sy
      local previous = points[#points]
      for _, point in ipairs(points) do
        if (point[2] > y) ~= (previous[2] > y) then
          local x = point[1] + (y - point[2]) * (previous[1] - point[1]) / (previous[2] - point[2])
          intersections[#intersections + 1] = (x - view.x) / sx
        end
        previous = point
      end
      table.sort(intersections)
      for i = 1, #intersections - 1, 2 do
        local left = math.max(1, math.ceil(intersections[i] + 0.5))
        local right = math.min(cols, math.floor(intersections[i + 1] + 0.5))
        for col = left, right do
          local current = cell(row, col)
          current.bg = blend(style.bg, current.bg or background, style.opacity)
        end
      end
    end
  end

  local function arrowhead(points, index, previous, kind, style)
    if type(kind) ~= "string" or #points < 2 then
      return
    end
    local tip, adjacent = points[index], points[previous]
    local dx, dy = tip[1] - adjacent[1], tip[2] - adjacent[2]
    local distance = math.sqrt(dx * dx + dy * dy)
    if distance == 0 then
      return
    end

    local size = math.min(26, distance * 0.65)
    local ux, uy = dx / distance, dy / distance
    local base_x, base_y = tip[1] - ux * size, tip[2] - uy * size
    local left, right = { base_x - uy * size / 2, base_y + ux * size / 2 },
      { base_x + uy * size / 2, base_y - ux * size / 2 }
    line(tip, left, style, 0, true)
    line(tip, right, style, 0, true)
    if kind == "triangle" or kind == "triangle_outline" then
      line(left, right, style, 0, true)
    end
  end

  local function queue_text(element, style, order)
    local container = type(element.containerId) == "string" and element.containerId or nil
    local target = style.link or (linked[container] and container)
    local value = element.text or element.originalText or ""
    value = value:gsub("!?%[%[([^%]]-)|([^%]]-)%]%]", "%2"):gsub("!?%[%[([^%]]-)%]%]", "%1")
    local max_width = math.max(2, math.floor((element.width or 0) / sx + 0.5))
    local line_height = (element.fontSize or 20) * (element.lineHeight or 1.25)
    local y = (element.y or 0) - view.y
    local left = math.floor(((element.x or 0) - view.x) / sx) + 1

    for _, text in ipairs(vim.split(value, "\n", { plain = true })) do
      local row = math.floor((y + line_height / 2) / sy) + 1
      if row >= 1 and row <= rows and text:find("%S") then
        text = text:gsub("%c", " ")
        local chars, width = {}, 0
        for i = 0, vim.fn.strchars(text, true) - 1 do
          local char = vim.fn.strcharpart(text, i, 1, true)
          local size = char_width(char)
          if size > 0 then
            chars[#chars + 1] = { char, size }
            width = width + size
          end
        end
        local col = left
        local extra = math.max(0, max_width - width)
        if element.textAlign == "center" then
          col = col + math.floor(extra / 2)
        elseif element.textAlign == "right" then
          col = col + extra
        end
        labels[row][#labels[row] + 1] = { col = col, width = width, max_width = max_width, order = order,
          chars = chars, fg = style.fg, opacity = style.opacity, target = target, y = y }
      end
      y = y + line_height
    end
  end

  for _, kind in ipairs({ "geometry", "text" }) do
    for order, element in ipairs(scene.elements or {}) do
      local is_text = element.type == "text"
      local opacity = (element.opacity or 100) / 100
      if not element.isDeleted and opacity > 0 and (kind == "text") == is_text then
        local points, box = geometry(element)
        local left = math.floor((box.left - view.x) / sx) + 1
        local right = math.floor((box.right - view.x) / sx) + 1
        local top = math.floor((box.top - view.y) / sy) + 1
        local bottom = math.floor((box.bottom - view.y) / sy) + 1
        if left <= cols and right >= 1 and top <= rows and bottom >= 1 then
          local link = linked[element.id] and element.id or container_links[element.id]
          local style = { fg = color(element.strokeColor) or "#1e1e1e", bg = color(element.backgroundColor),
            opacity = opacity, pattern = element.strokeStyle, link = link }
          if is_text then
            queue_text(element, style, order)
          else
            local closed = element.type ~= "line" and element.type ~= "arrow" and element.type ~= "freedraw"
            if closed and style.bg then
              fill(points, math.max(1, top), math.min(rows, bottom), style)
            end
            local phase = 0
            local solid = style.pattern ~= "dashed" and style.pattern ~= "dotted"
            for i = 1, #points - 1 do
              phase = phase + line(points[i], points[i + 1], style, phase, solid)
            end
            if closed or element.polygon then
              line(points[#points], points[1], style, phase, solid)
            end
            if element.type == "arrow" or element.type == "line" then
              arrowhead(points, #points, #points - 1, element.endArrowhead, style)
              arrowhead(points, 1, 2, element.startArrowhead, style)
            end
          end
          if link and (is_text or (element.type ~= "arrow" and element.type ~= "line" and element.type ~= "freedraw")) then
            area_hit(box, link, order, is_text and 3 or (linked[element.id] and 2 or 1))
          end
        end
      end
    end
  end

  -- At reading scale, borrow free columns so wide CJK glyphs can fit next to the drawing.
  for row, entries in ipairs(labels) do
    table.sort(entries, function(a, b)
      if a.col ~= b.col then return a.col < b.col end
      if a.y ~= b.y then return a.y < b.y end
      return a.order < b.order
    end)
    local slots = {}
    for _, entry in ipairs(entries) do
      if #slots == 0 or slots[#slots].col ~= entry.col then
        slots[#slots + 1] = entry
      end
    end
    for i, entry in ipairs(slots) do
      local next_entry = slots[i + 1]
      local budget = sx <= 16 and entry.width or math.min(entry.width, entry.max_width)
      if next_entry then
        budget = math.min(budget, next_entry.col - entry.col - 1)
      end
      local col = entry.col
      for _, char in ipairs(entry.chars) do
        local glyph, size = unpack(char)
        if size > budget or col > cols then
          break
        end
        if col >= 1 and col + size - 1 <= cols then
          local current = cell(row, col)
          current.text = glyph
          current.fg, current.opacity, current.link = entry.fg, entry.opacity, entry.target
          for offset = 0, size - 1 do
            local part = cell(row, col + offset)
            part.hit = entry.target or part.hit
            part.skip = offset > 0
          end
        end
        col, budget = col + size, budget - size
      end
    end
  end

  local function highlight(fg, bg, is_link)
    local name = "ExcalidrawCell" .. (fg and fg:sub(2) or "none") .. bg:sub(2) .. (is_link and "Link" or "")
    if not result.highlights[name] then
      result.highlights[name] = { fg = fg, bg = bg, underline = is_link or nil }
    end
    return name
  end

  result.targets = {}
  for row = 1, rows do
    local byte_col, chunks, last_mark = 0, {}, nil
    local targets = {}
    for col = 1, cols do
      local current = board[row][col] or {}
      targets[col] = current.hit
      if not current.skip then
        local glyph = current.text or " "
        local bg = current.bg or background
        local fg = current.fg and blend(current.fg, bg, current.opacity)
        if not current.text and current.mask and current.mask > 0 then
          local mask = current.mask
          braille[mask] = braille[mask] or vim.fn.nr2char(0x2800 + mask)
          glyph = braille[mask]
        end
        chunks[#chunks + 1] = glyph
        local hl = highlight(fg, bg, current.text and current.link ~= nil)
        local next_col = byte_col + #glyph
        if last_mark and last_mark.hl == hl then
          last_mark.end_col = next_col
        else
          last_mark = { row = row - 1, col = byte_col, end_col = next_col, hl = hl }
          result.marks[#result.marks + 1] = last_mark
        end
        byte_col = next_col
      end
    end
    result.lines[row] = table.concat(chunks)
    result.targets[row] = targets
  end
  return result
end

function M.hit(result, row, col)
  local cell_target = result.targets[row] and result.targets[row][col]
  if cell_target then
    return cell_target
  end
  local nearest
  for _, hit in ipairs(result.hits) do
    if hit.left <= col and col <= hit.right and hit.top <= row and row <= hit.bottom then
      if not nearest or hit.priority > nearest.priority or (hit.priority == nearest.priority and hit.order > nearest.order) then
        nearest = hit
      end
    end
  end
  return nearest and nearest.id
end

return M
