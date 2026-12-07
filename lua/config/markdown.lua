-- ~/.config/nvim/lua/config/markdown.lua
--
-- Markdown 编辑增强：
--   格式化快捷键（buffer-local，仅 markdown 生效），风格贴近 Obsidian。
--   表格对齐交给 render-markdown.nvim 渲染阶段统一处理，不在源码中自动添空格。
--
-- 关于快捷键的妥协（终端硬限制）：
--   * <C-i> 在终端里等于 <Tab>，不能用作"斜体"——故斜体改用 <C-e>
--   * <C-e> 在普通文件里是 cmp 取消补全；markdown 里本键改做斜体，
--     关补全弹窗请按 <Esc>

local M = {}

-- ========================================================
-- 1. 格式化快捷键
-- ========================================================

-- 插入模式：插入空标记并把光标放中间
local function ins(buf, key, desc, rhs)
  vim.keymap.set("i", key, rhs, { buffer = buf, silent = true, desc = "Markdown：" .. desc })
end

-- 可视模式：用 left/right 包裹选区
-- 用纯 RHS 序列（c 选区 -> <C-r>" 粘回 -> 右标记 -> Esc），与插入模式同机制
-- 代价：会占用无名寄存器 "，对格式化键可接受
local function vis(buf, key, desc, rhs)
  vim.keymap.set("x", key, rhs, { buffer = buf, silent = true, desc = "Markdown 选区：" .. desc })
end

function M.keys(buf)
  -- 插入模式（插入空标记，光标停在中间）
  ins(buf, "<C-b>",  "加粗",     "****<Esc>F*i")       -- **|**
  ins(buf, "<C-e>",  "斜体",     "**<Esc>F*a")         -- *|*   (<C-i> 是 Tab，见文件头)
  ins(buf, "<C-]>",  "行内代码",  "``<Esc>F`a")         -- `|`
  ins(buf, "<C-k>",  "链接",     "[]()<Esc>F[a")       -- [|]()
  -- 可视模式（包裹选区）
  vis(buf, "<C-b>",  "加粗",     'c**<C-r>"**<Esc>')
  vis(buf, "<C-e>",  "斜体",     'c*<C-r>"*<Esc>')
  vis(buf, "<C-]>",  "行内代码",  'c`<C-r>"`<Esc>')
  vis(buf, "<C-k>",  "链接",     'c[<C-r>"]()<Esc>F(a')  -- [选区](|) 光标停在 URL

  local links = require("config.obsidian_links")
  vim.keymap.set("n", "<leader>ml", links.follow, { buffer = buf, silent = true, desc = "打开光标处链接" })
  vim.keymap.set("n", "<leader>mo", links.outgoing, { buffer = buf, silent = true, desc = "查看当前笔记出链" })
  vim.keymap.set("n", "<leader>mb", links.backlinks, { buffer = buf, silent = true, desc = "查看当前笔记反链" })
  local drawing = require("config.excalidraw_links")
  if drawing.is_drawing(buf) then
    vim.keymap.set("n", "<leader>md", function() require("config.excalidraw_canvas").open() end, {
      buffer = buf, silent = true, desc = "打开 Excalidraw 画布",
    })
  end
end

function M.setup(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  M.keys(buf)
end

return M
