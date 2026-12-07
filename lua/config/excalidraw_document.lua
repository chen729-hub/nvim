local M = {}

-- Excalidraw's compressed-json uses LZ-String Base64. The dictionary stores
-- UTF-16 code units, as in the JavaScript encoder.
local function decompress(encoded)
  local input = encoded:gsub("%s", ""):gsub("=+$", "")
  local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  local position, remaining, current = 1, 0, 0
  local function read(width)
    local value, place = 0, 1
    for _ = 1, width do
      if remaining == 0 then
        if position > #input then error("truncated compressed scene") end
        local symbol = alphabet:find(input:sub(position, position), 1, true)
        if not symbol then error("invalid compressed scene character") end
        current, remaining, position = symbol - 1, 6, position + 1
      end
      remaining = remaining - 1
      value = value + math.floor(current / 2 ^ remaining) % 2 * place
      place = place * 2
    end
    return value
  end

  local function literal(kind)
    local code = read(kind == 0 and 8 or 16)
    return string.char(code % 256, math.floor(code / 256))
  end

  local first = read(2)
  if first == 2 then return "" end
  if first > 2 then error("invalid compressed scene header") end
  local previous = literal(first)
  local output, dictionary = { previous }, { [3] = previous }
  local size, width = 4, 3

  while true do
    local code = read(width)
    if code == 2 then break end
    if code < 2 then
      dictionary[size] = literal(code)
      code, size = size, size + 1
      if size == 2 ^ width then width = width + 1 end
    end
    local entry = dictionary[code]
    if code == size then entry = previous .. previous:sub(1, 2) end
    if not entry then error("invalid compressed scene dictionary") end
    output[#output + 1] = entry
    dictionary[size] = previous .. entry:sub(1, 2)
    previous, size = entry, size + 1
    if size == 2 ^ width then width = width + 1 end
  end

  return vim.iconv(table.concat(output), "utf-16le", "utf-8")
end

function M.is_excalidraw(lines)
  if (lines[1] or ""):gsub("^\239\187\191", "") ~= "---" then return false end
  for row = 2, #lines do
    local line = lines[row]
    if line == "---" or line == "..." then return false end
    if line:match("^excalidraw%-plugin:%s*%S") then return true end
  end
  return false
end

local function text_entry(lines, first, last, tail)
  while first < last and lines[first]:match("^%s*$") do first = first + 1 end
  local text, link, link_row = {}
  for row = first, last do
    local line = row == last and tail or lines[row]
    local inline_link = line:match("^%%%%%*%*%*>>>text element%-link:(.-)<<<%*%*%*%%%%%s*$")
    if inline_link then
      link, link_row = inline_link, row
    else
      text[#text + 1] = line
    end
  end
  return vim.trim(table.concat(text, "\n")), first, link, link_row
end

local function scene_text(element)
  for _, key in ipairs({ "rawText", "originalText", "text" }) do
    if type(element[key]) == "string" and element[key] ~= "" then return element[key] end
  end
end

local sections = {
  ["Excalidraw Data"] = "root",
  ["Text Elements"] = "text",
  ["Element Links"] = "links",
  ["Embedded Files"] = "files",
  Drawing = "drawing",
}

local function scan(lines)
  local doc = { entries = {}, by_id = {} }
  local section, text_start, drawing_kind, fence
  local function entry(id, row)
    local item = doc.by_id[id]
    if not item then
      item = { id = id, row = row, last_row = row }
      doc.by_id[id] = item
      doc.entries[#doc.entries + 1] = item
    end
    return item
  end
  for row, line in ipairs(lines) do
    local marker, info = line:match("^%s*(\096\096\096+)(.-)%s*$")
    if fence then
      if marker == fence and info == "" then
        fence = nil
        if doc.drawing_row then
          doc.drawing_last_row = row
          break
        end
      end
    elseif marker then
      fence = marker
      if section == "drawing" and (info == "json" or info == "compressed-json" or info == "") then
        doc.drawing_row, drawing_kind = row, info
      end
    else
      local heading = line:match("^##?%s+([^#]-)%s*$")
      local next_section = sections[heading]
      if next_section then
        section, text_start = next_section, row + 1
      elseif section == "text" then
        local tail, id = line:match("^(.-)%s*%^([%w_-]+)%s*$")
        if id then
          local text, first, link, link_row = text_entry(lines, text_start, row, tail)
          local item = entry(id, first)
          item.text, item.last_row = text, row
          item.link, item.link_row = item.link or link, item.link_row or link_row
          text_start = row + 1
        end
      elseif section == "links" then
        local id, link = line:match("^([%w_-]+):%s*(%S.*)$")
        if link then
          local item = entry(id, row)
          item.link, item.link_row = link, row
        end
      end
    end
  end
  if doc.drawing_row and doc.drawing_last_row then
    local payload = table.concat(vim.list_slice(lines, doc.drawing_row + 1, doc.drawing_last_row - 1), "\n")
    local ok, result = pcall(function()
      if drawing_kind == "compressed-json" then payload = decompress(payload) end
      local scene = vim.json.decode(payload)
      if type(scene) ~= "table" or not vim.islist(scene.elements) then error("invalid Excalidraw scene") end
      return scene
    end)
    if ok then doc.scene = result else doc.scene_error = tostring(result) end
  else
    doc.scene_error = "missing Excalidraw Drawing section"
  end

  for _, element in ipairs(doc.scene and doc.scene.elements or {}) do
    if type(element) == "table" and not element.isDeleted and type(element.id) == "string" then
      local has_link = type(element.link) == "string" and element.link ~= ""
      local text = element.type == "text" and scene_text(element)
      local item = doc.by_id[element.id]
      if item or has_link or text then
        item = item or entry(element.id)
        item.element = element
        item.link = item.link or (has_link and element.link or nil)
        item.text = item.text or text or scene_text(element)
      end
    end
  end
  return doc
end

function M.parse(lines)
  if M.is_excalidraw(lines) then return scan(lines) end
end

return M
