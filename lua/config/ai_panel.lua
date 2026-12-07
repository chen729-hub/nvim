-- ~/.config/nvim/lua/config/ai_panel.lua
--
-- 右侧固定宽度 AI 助手面板管理器（omp / Codex / Antigravity 共用）：
--   - 所有 AI 助手统一在最右侧单列打开，宽度固定为 WIDTH（56 列，winfixwidth=true）
--   - 召唤多个 AI 助手时在右侧同一列上下堆叠，高度自动平均分配：
--       1 个 = 全高，2 个 = 二等分，3 个 = 三等分
--   - 关闭/隐藏任意一个或终端尺寸变化时，其余 AI 助手自动重新均分高度并保持固定宽度

local M = {}

M.WIDTH = 56

local ai_terms = {}
local ai_order = {}
local initialized = false

local function register_name(name)
  for _, existing in ipairs(ai_order) do
    if existing == name then return end
  end
  ai_order[#ai_order + 1] = name
end

local function is_ai_window(win)
  for _, name in ipairs(ai_order) do
    local t = ai_terms[name]
    if t and t.window == win and t:is_open() then
      return true
    end
  end
  return false
end

local function open_ai_windows()
  local wins = {}
  for _, name in ipairs(ai_order) do
    local t = ai_terms[name]
    if t and t:is_open() and t.window and vim.api.nvim_win_is_valid(t.window) then
      wins[#wins + 1] = { name = name, term = t, win = t.window }
    end
  end
  table.sort(wins, function(a, b)
    local pa = vim.api.nvim_win_get_position(a.win)
    local pb = vim.api.nvim_win_get_position(b.win)
    if pa[1] ~= pb[1] then return pa[1] < pb[1] end
    return pa[2] < pb[2]
  end)
  return wins
end

local function configure_ai_win(win)
  vim.wo[win].winfixwidth = true
  vim.wo[win].winfixheight = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].cursorline = false
  vim.wo[win].scrolloff = 0
  vim.wo[win].sidescrolloff = 0
end

-- 锁死右侧 AI 栏宽度并按当前打开数量均分高度
function M.rebalance()
  local wins = open_ai_windows()
  local n = #wins
  if n == 0 then return end

  for _, item in ipairs(wins) do
    if vim.api.nvim_win_is_valid(item.win) then
      configure_ai_win(item.win)
      pcall(vim.api.nvim_win_set_width, item.win, M.WIDTH)
    end
  end

  if n == 1 then return end

  local total_h = 0
  for _, item in ipairs(wins) do
    total_h = total_h + vim.api.nvim_win_get_height(item.win)
  end
  local base = math.floor(total_h / n)
  local rem = total_h - base * n

  -- 自上而下设置前 n-1 个窗口高度，最下方窗口自动获得精确余量
  for i = 1, n - 1 do
    local h = math.max(3, base + (i <= rem and 1 or 0))
    pcall(vim.api.nvim_win_set_height, wins[i].win, h)
  end

  -- 再次确认宽度被写死为 WIDTH
  for _, item in ipairs(wins) do
    if vim.api.nvim_win_is_valid(item.win) then
      pcall(vim.api.nvim_win_set_width, item.win, M.WIDTH)
    end
  end
end

function M.setup()
  if initialized then return end
  initialized = true

  local group = vim.api.nvim_create_augroup("C7CAiPanelLayout", { clear = true })
  vim.api.nvim_create_autocmd({ "WinClosed", "VimResized" }, {
    group = group,
    callback = function()
      vim.schedule(M.rebalance)
    end,
  })
end

--- 切换某个 AI 助手终端
--- @param name string 唯一标识（"omp" | "codex" | "antigravity"）
--- @param opts table { cmd, bin?, missing_msg?, auto_scroll?, on_open?, on_create? }
function M.toggle(name, opts)
  M.setup()
  register_name(name)

  local term = ai_terms[name]
  if term and term:is_open() then
    pcall(function() term:close() end)
    term.window = nil
    vim.schedule(M.rebalance)
    return
  end

  if opts.bin and vim.fn.executable(opts.bin) ~= 1 then
    vim.notify(opts.missing_msg or ("找不到 " .. opts.bin .. "，请确认已安装并在 PATH 中"), vim.log.levels.ERROR)
    return
  end

  if not term then
    local Terminal = require("toggleterm.terminal").Terminal
    term = Terminal:new({
      cmd = opts.cmd,
      auto_scroll = opts.auto_scroll,
      dir = vim.fn.getcwd(),
      direction = "vertical",
      hidden = true,
      close_on_exit = true,
      size = M.WIDTH,
      -- 默认不继承全局 on_create 的 venv 激活脚本，避免向 AI TUI 注入命令
      on_create = opts.on_create or function() end,
      on_open = opts.on_open,
    })
    ai_terms[name] = term
  end

  local existing = open_ai_windows()
  local ui = require("toggleterm.ui")
  if not is_ai_window(vim.api.nvim_get_current_win()) then
    ui.set_origin_window()
  end

  -- 先建好目标尺寸窗口并锁死宽度/均分高度，再 spawn 进程，避免 TUI 首帧按编辑区宽度错排
  if #existing == 0 then
    vim.cmd("botright vertical " .. M.WIDTH .. "split")
  else
    vim.api.nvim_set_current_win(existing[#existing].win)
    vim.cmd("belowright split")
  end

  local win = vim.api.nvim_get_current_win()
  configure_ai_win(win)
  pcall(vim.api.nvim_win_set_width, win, M.WIDTH)

  if not (term.bufnr and vim.api.nvim_buf_is_valid(term.bufnr)) then
    term.dir = vim.fn.getcwd()
    term:spawn()
  end

  term.window = win
  vim.api.nvim_win_set_buf(win, term.bufnr)
  ui.hl_term(term)

  M.rebalance()

  if term.on_open then
    term:on_open()
  end
  vim.cmd("startinsert")
end

-- 导出给单元测试检查
M._open_ai_windows = open_ai_windows

return M
