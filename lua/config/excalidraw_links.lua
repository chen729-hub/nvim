local M = {}
local api = vim.api
local document = require("config.excalidraw_document")

local function notify(message)
  vim.notify(message, vim.log.levels.INFO, { title = "Excalidraw" })
end

function M.is_drawing(buf)
  return document.is_excalidraw(api.nvim_buf_get_lines(buf, 0, math.min(64, api.nvim_buf_line_count(buf)), false))
end

local function display_label(text)
  local label = (text or ""):gsub("!?%[%[(.-)%]%]", function(value)
    return value:match("|(.+)$") or vim.fs.basename(value)
  end)
  return vim.trim((label:gsub("%s+", " ")))
end

function M.items(drawing, links)
  local items = {}
  for _, entry in ipairs(drawing.entries) do
    local seen = {}
    local label = display_label(entry.text)
    local function add(ref)
      local key = ref.kind .. "\0" .. ref.target
      if seen[key] then return end
      seen[key] = true
      items[#items + 1] = {
        id = entry.id, target = ref.target, kind = ref.kind, label = label,
        row = entry.row, last_row = entry.last_row, link_row = entry.link_row,
      }
    end

    for _, line in ipairs(vim.split(entry.text or "", "\n", { plain = true })) do
      for _, ref in ipairs(links.links_in_line(line)) do add(ref) end
    end
    if type(entry.link) == "string" and vim.trim(entry.link) ~= "" then
      local refs = links.links_in_line(entry.link)
      if #refs > 0 then
        for _, ref in ipairs(refs) do add(ref) end
      else
        add({ target = vim.trim(entry.link), kind = "wiki" })
      end
    end
  end
  return items
end

function M.choose(items, open)
  vim.ui.select(items, {
    prompt = "Excalidraw 画布链接",
    format_item = function(item)
      if item.label == "" then return item.target end
      return item.label .. "  →  " .. item.target
    end,
  }, open)
end

function M.follow(buf, links, row)
  if not M.is_drawing(buf) then return false end
  local source = api.nvim_buf_get_name(buf)
  local drawing = document.parse(api.nvim_buf_get_lines(buf, 0, -1, false))
  local items = M.items(drawing, links)
  local function open(item)
    if item then links.open_target(item.target, source, item.kind) end
  end

  local current = {}
  if row then
    for _, item in ipairs(items) do
      if row == item.link_row or (item.row and row >= item.row and row <= item.last_row) then
        current[#current + 1] = item
      end
    end
    if #current == 1 then
      open(current[1])
      return true
    end
  end

  if #items == 0 then
    notify(drawing.scene_error and "无法读取画布数据，未找到可跳转的链接" or "画布中没有找到链接")
  else
    M.choose(#current > 0 and current or items, open)
  end
  return true
end

return M
