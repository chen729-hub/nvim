-- ~/.config/nvim/lua/config/options.lua
--
-- Neovim 全局选项。这里只放纯选项，DAP 图标已移到 lua/plugins/dap.lua。

-- 编码 / 文件
vim.opt.encoding = "utf-8"
vim.opt.fileencoding = "utf-8"

-- UI
vim.opt.number = true                 -- 行号
vim.opt.relativenumber = false
vim.opt.cursorline = true
vim.opt.signcolumn = "yes"            -- 始终显示 sign 列，避免布局抖动
vim.opt.showmode = false              -- 状态栏已显示模式，命令行不再重复
vim.opt.cmdheight = 1
vim.opt.laststatus = 3                -- 全局状态栏：分屏之间改画真正的分隔线（WinSeparator）
                                      -- laststatus=2 时水平分屏的边界就是上方窗口的状态栏，画不出分隔线
vim.opt.termguicolors = true

-- 缩进
vim.opt.expandtab = true              -- Tab → 空格
vim.opt.shiftwidth = 2
vim.opt.tabstop = 2
vim.opt.smartindent = true

-- 搜索
vim.opt.ignorecase = true
vim.opt.smartcase = true
-- 默认关闭持久搜索高亮，且读 shada（含 ProjectMgr 切换项目）时不恢复上次高亮
vim.opt.hlsearch = false
vim.opt.shada:append("h")

local search_group = vim.api.nvim_create_augroup("UserAutoHlSearch", { clear = true })

-- 启动时清空 shada 残留的旧搜索寄存器（需在 vim.schedule 中执行，避开 autocmd 自动还原 @/）
vim.api.nvim_create_autocmd("VimEnter", {
  group = search_group,
  once = true,
  callback = function()
    vim.schedule(function()
      pcall(vim.fn.setreg, "/", "")
      vim.opt.hlsearch = false
    end)
  end,
})

-- 只有真正进入 / 或 ? 搜索命令行时开启高亮；按 Esc 取消搜索则立即关闭
vim.api.nvim_create_autocmd("CmdlineEnter", {
  group = search_group,
  pattern = { "/", "?" },
  callback = function()
    vim.opt.hlsearch = true
  end,
})

vim.api.nvim_create_autocmd("CmdlineLeave", {
  group = search_group,
  pattern = { "/", "?" },
  callback = function()
    if vim.v.event and vim.v.event.abort then
      vim.opt.hlsearch = false
    end
  end,
})

vim.api.nvim_create_autocmd("InsertEnter", {
  group = search_group,
  callback = function()
    if vim.opt.hlsearch:get() then
      vim.opt.hlsearch = false
    end
  end,
})

-- 智能搜索高亮：严格检查用户原始按键 typed（不看映射展开后的 char），
-- 且 which-key 弹窗激活时不触发，避免 <leader> 组合键误开高亮
local search_nav_keys = { n = true, N = true }
local search_word_keys = { ["*"] = true, ["#"] = true }
local ignore_keys = {
  ["<Ignore>"] = true, ["<FocusGained>"] = true, ["<FocusLost>"] = true,
  ["<MouseMove>"] = true, ["<ScrollWheelUp>"] = true, ["<ScrollWheelDown>"] = true,
}

vim.on_key(function(_char, typed)
  if not typed or typed == "" then return end
  if vim.fn.mode() ~= "n" then return end

  local wk_state = package.loaded["which-key.state"]
  if wk_state and wk_state.state ~= nil then
    if vim.opt.hlsearch:get() then
      vim.opt.hlsearch = false
    end
    return
  end

  local key = vim.fn.keytrans(typed)
  if ignore_keys[key] then return end

  if search_word_keys[key] or (search_nav_keys[key] and vim.fn.getreg("/") ~= "") then
    if not vim.opt.hlsearch:get() then
      vim.opt.hlsearch = true
    end
  elseif vim.opt.hlsearch:get() then
    vim.opt.hlsearch = false
  end
end, vim.api.nvim_create_namespace("user_auto_hlsearch"))

-- 编辑体验
vim.opt.splitright = true
vim.opt.splitbelow = true
vim.opt.scrolloff = 4
vim.opt.sidescrolloff = 8
vim.opt.wrap = true                   -- 软换行：一行放不下时自动折到下一屏幕行显示（不产生真实换行）
-- 按屏幕显示行滚动，避免 Markdown 隐藏公式源码后滚轮被旧光标位置拉回。
vim.opt.smoothscroll = true
vim.opt.linebreak = true              -- 只在单词边界折行，不把单词从中间截断
vim.opt.breakindent = true            -- 折行后的续行保留原行缩进
vim.opt.breakindentopt = "shift:2"    -- 续行整体再缩进 2 格，与原行错开更好认
vim.opt.showbreak = "↳ "              -- 续行开头加标记，一眼看出是折出来的行
vim.opt.mouse = "a"
vim.opt.clipboard = "unnamedplus"     -- 系统剪切板
vim.opt.undofile = true               -- 持久化 undo
vim.opt.updatetime = 250              -- LSP / swap 写入节奏
vim.opt.timeoutlen = 400              -- which-key 延迟

-- 折叠（treesitter 驱动）
vim.opt.foldmethod = "expr"
vim.opt.foldexpr = "v:lua.vim.treesitter.foldexpr()"
vim.opt.foldlevel = 99                   -- 默认全部展开，不自动折叠
vim.opt.foldcolumn = "1"                -- 左侧折叠列（显示 ▸ ▾ 指示符）
vim.opt.fillchars:append({ foldopen = "▾", foldclose = "▸", foldsep = "│" })

-- 折叠预览：折叠后显示首行内容 + 行数
function _G.FoldText()
  local line = vim.fn.getline(vim.v.foldstart)
  local cnt = vim.v.foldend - vim.v.foldstart + 1
  return line .. "  [" .. cnt .. " 行]"
end
vim.opt.foldtext = "v:lua.FoldText()"

-- 会话持久化（persistence.nvim 用）
-- 只存布局/缓冲/标签/工作目录，不存 options/folds（避免插件 / 自写折叠串台）
vim.opt.sessionoptions = "buffers,curdir,tabpages,winsize"

-- 临时文件目录：让 backup/swap/undo 集中
vim.opt.backup = false
vim.opt.swapfile = false

-- per-window winbar：每个窗口顶部各一条可点击标签栏（取代 bufferline 的全局 tabline）
require("config.winbar").setup()
