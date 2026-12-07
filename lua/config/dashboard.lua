-- ~/.config/nvim/lua/config/dashboard.lua
--
-- C7C 定制启动看板（基于 snacks.dashboard 双栏响应式引擎）：
--   左侧：渐变 ASCII 标题 + 问候/环境条 + 快捷操作 + 工作区状态卡 + 启动性能
--   右侧：GitHub 贡献热力图卡片（支持 m 切换 GitHub/综合/本地、u 实时刷新）
--         + 12 周活跃度趋势柱状图 & 语言分布条 + 最近文件

local M = {}

local stats = require("config.dashboard_stats")
local logo3d = require("config.dashboard_logo3d")

local PANE_WIDTH = 58
local CARD_INNER = PANE_WIDTH - 2  -- 56（扣除左右边框 │）
local CARD_CONTENT = PANE_WIDTH - 4 -- 54（再扣除左右各 1 格内边距）

local SPARK_CHARS = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }
local BAR_HLS = { "DashBar1", "DashBar2", "DashBar3", "DashBar4" }
local WEEKDAYS_ZH = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" }

-- ============================================================================
-- 高亮定义（与 Catppuccin Mocha + dankcolors.lua 冰蓝/薄荷色系协调）
-- ============================================================================

function M.apply_highlights()
  local hls = {
    -- 渐变标题（冰蓝 → 霓虹青 → 薄荷绿）
    DashHeader1 = { fg = "#abd9ff", bold = true },
    DashHeader2 = { fg = "#7cc4ff", bold = true },
    DashHeader3 = { fg = "#60b8ff", bold = true },
    DashHeader4 = { fg = "#74c7ec", bold = true },
    DashHeader5 = { fg = "#89dceb", bold = true },
    DashHeader6 = { fg = "#7cff8d", bold = true },

    -- GitHub 贡献热力 5 级（透明 Kitty 背景下高辨识度）
    DashLevel0  = { fg = "#313244" },
    DashLevel1  = { fg = "#1b5e3a" },
    DashLevel2  = { fg = "#2ea043" },
    DashLevel3  = { fg = "#46d160" },
    DashLevel4  = { fg = "#7cff8d" },

    -- 卡片与界面元素
    DashBorder  = { fg = "#45475a" },
    DashTitle   = { fg = "#89b4fa", bold = true },
    DashSubtle  = { fg = "#6c7086" },
    DashText    = { fg = "#cdd6f4" },
    DashAccent  = { fg = "#7cc4ff", bold = true },
    DashGold    = { fg = "#f9e2af", bold = true },
    DashGreen   = { fg = "#7cff8d", bold = true },
    DashPink    = { fg = "#f38ba8", bold = true },
    DashMauve   = { fg = "#cba6f7", bold = true },
    DashPeach   = { fg = "#fab387", bold = true },
    DashBadge   = { fg = "#1e1e2e", bg = "#7cc4ff", bold = true },

    -- 语言占比条
    DashBar1    = { fg = "#7cc4ff" },
    DashBar2    = { fg = "#7cff8d" },
    DashBar3    = { fg = "#cba6f7" },
    DashBar4    = { fg = "#f9e2af" },

    -- SnacksDashboard 语义高亮
    SnacksDashboardHeader  = { fg = "#7cc4ff", bold = true },
    SnacksDashboardTitle   = { fg = "#89b4fa", bold = true },
    SnacksDashboardIcon    = { fg = "#7cc4ff" },
    SnacksDashboardDesc    = { fg = "#cdd6f4" },
    SnacksDashboardKey     = { fg = "#f38ba8", bold = true },
    SnacksDashboardFile    = { fg = "#cdd6f4" },
    SnacksDashboardDir     = { fg = "#6c7086" },
    SnacksDashboardFooter  = { fg = "#6c7086", italic = true },
    SnacksDashboardSpecial = { fg = "#7cff8d", bold = true },
  }
  for name, spec in pairs(hls) do
    vim.api.nvim_set_hl(0, name, spec)
  end
  logo3d.apply_highlights()
end

-- ============================================================================
-- 严格按显示宽度对齐的卡片拼装工具（兼容中文宽字符与 Nerd Font 图标）
-- ============================================================================

local function strw(s)
  return vim.api.nvim_strwidth(s or "")
end

local function spans_width(spans)
  local w = 0
  for _, sp in ipairs(spans) do
    w = w + strw(sp[1])
  end
  return w
end

local function truncate_str(s, max_w)
  if max_w <= 0 then return "" end
  if strw(s) <= max_w then return s end
  local chars = vim.fn.strchars(s)
  local out = ""
  for i = 0, chars - 1 do
    local ch = vim.fn.strcharpart(s, i, 1)
    if strw(out .. ch) > max_w then
      break
    end
    out = out .. ch
  end
  return out
end

local function fit_spans(spans, target_w)
  local out = {}
  local used = 0
  for _, sp in ipairs(spans) do
    local s = sp[1] or ""
    local w = strw(s)
    if used + w <= target_w then
      out[#out + 1] = { s, hl = sp.hl }
      used = used + w
    else
      local rem = target_w - used
      if rem > 0 then
        local trimmed = truncate_str(s, rem)
        out[#out + 1] = { trimmed, hl = sp.hl }
        used = used + strw(trimmed)
      end
      break
    end
  end
  if used < target_w then
    out[#out + 1] = { (" "):rep(target_w - used), hl = "DashText" }
  end
  return out
end

local function push_line(buf, spans)
  if #buf > 0 then
    buf[#buf + 1] = { "\n" }
  end
  for _, sp in ipairs(spans) do
    buf[#buf + 1] = sp
  end
end

local function card_top(buf, left_spans, right_spans)
  left_spans = left_spans or {}
  right_spans = right_spans or {}
  local lw = spans_width(left_spans)
  local rw = spans_width(right_spans)
  local fill = math.max(1, CARD_INNER - 2 - lw - rw)
  local line = { { "╭─", hl = "DashBorder" } }
  for _, sp in ipairs(left_spans) do line[#line + 1] = sp end
  line[#line + 1] = { ("─"):rep(fill), hl = "DashBorder" }
  for _, sp in ipairs(right_spans) do line[#line + 1] = sp end
  line[#line + 1] = { "─╮", hl = "DashBorder" }
  push_line(buf, line)
end

local function card_sep(buf)
  push_line(buf, { { "├" .. ("─"):rep(CARD_INNER) .. "┤", hl = "DashBorder" } })
end

local function card_bottom(buf)
  push_line(buf, { { "╰" .. ("─"):rep(CARD_INNER) .. "╯", hl = "DashBorder" } })
end

local function card_row(buf, content_spans)
  local fitted = fit_spans(content_spans, CARD_CONTENT)
  local line = { { "│ ", hl = "DashBorder" } }
  for _, sp in ipairs(fitted) do line[#line + 1] = sp end
  line[#line + 1] = { " │", hl = "DashBorder" }
  push_line(buf, line)
end

-- ============================================================================
-- 左栏组件：渐变标题、问候条、工作区状态卡
-- ============================================================================

local function build_header()
  return {
    align = "center",
    text = logo3d.static_text(),
    padding = 1,
    render = function(dashboard, pos)
      logo3d.attach(dashboard, pos)
    end,
  }
end

local function greeting_text()
  local h = tonumber(os.date("%H")) or 12
  if h < 6 then return "夜深了"
  elseif h < 12 then return "早上好"
  elseif h < 14 then return "中午好"
  elseif h < 18 then return "下午好"
  else return "晚上好"
  end
end

local function build_subtitle()
  local wday = WEEKDAYS_ZH[tonumber(os.date("%w")) + 1] or ""
  local date_str = os.date("%Y-%m-%d") .. " " .. wday
  local git = stats.get_cwd_git_info()

  local spans = {
    { "✦ ", hl = "DashGreen" },
    { greeting_text() .. "，C7C", hl = "DashAccent" },
    { "  ·  " .. date_str, hl = "DashSubtle" },
  }
  if git then
    spans[#spans + 1] = { "  ·   " .. git.branch, hl = "DashMauve" }
  end
  return {
    align = "center",
    text = spans,
    padding = 1,
  }
end

local function build_workspace_card()
  local cwd = vim.fn.fnamemodify(vim.fn.getcwd(), ":~")
  local git = stats.get_cwd_git_info()
  local ver = vim.version()
  local ver_str = ("v%d.%d.%d"):format(ver.major, ver.minor, ver.patch)

  local buf = {}
  card_top(buf, { { " 󰚩 工作区与 AI 助手 ", hl = "DashTitle" } }, { { " " .. ver_str .. " ", hl = "DashSubtle" } })

  local cwd_display = truncate_str(cwd, CARD_CONTENT - 10)
  local row1 = {
    { "󰉋 ", hl = "DashAccent" },
    { cwd_display, hl = "DashText" },
  }
  if git then
    local branch_str = "   " .. truncate_str(git.branch, 16)
    if spans_width(row1) + strw(branch_str) <= CARD_CONTENT then
      row1[#row1 + 1] = { branch_str, hl = "DashMauve" }
    end
  end
  card_row(buf, row1)

  card_row(buf, {
    { "AI: ", hl = "DashSubtle" },
    { "<Space>ao", hl = "DashGreen" },
    { " omp  ", hl = "DashSubtle" },
    { "<Space>ac", hl = "DashAccent" },
    { " Codex  ", hl = "DashSubtle" },
    { "<Space>aa", hl = "DashMauve" },
    { " Agy", hl = "DashSubtle" },
  })
  card_bottom(buf)

  return {
    text = buf,
    padding = 1,
  }
end

-- ============================================================================
-- 右栏组件 1：GitHub 贡献热力图卡片
-- ============================================================================

local function build_month_line(months, weeks)
  local total_w = weeks * 2
  local chars = {}
  for i = 1, total_w do chars[i] = " " end
  for _, m in ipairs(months or {}) do
    local pos = math.min((m.col - 1) * 2 + 1, total_w - #m.label + 1)
    for i = 1, #m.label do
      if pos + i - 1 >= 1 and pos + i - 1 <= total_w then
        chars[pos + i - 1] = m.label:sub(i, i)
      end
    end
  end
  return "    " .. table.concat(chars)
end

local function build_heatmap_card()
  local snap = stats.get_heatmap_snapshot(25)
  local m = snap.metrics
  local buf = {}

  local user_tag = snap.user and ("@" .. snap.user) or "未配置用户"
  local status_badge
  if snap.mode == "github" and snap.status == "loading" and not snap.has_github then
    status_badge = { { " 同步中… ", hl = "DashGold" } }
  elseif snap.mode == "github" and snap.status == "error" and not snap.has_github then
    status_badge = { { " 离线 ", hl = "DashPink" } }
  else
    status_badge = { { " " .. snap.source_label .. " ", hl = "DashGreen" } }
  end

  card_top(
    buf,
    {
      { "  贡献热力 ", hl = "DashTitle" },
      { user_tag .. " ", hl = "DashSubtle" },
    },
    status_badge
  )

  -- 月份行
  card_row(buf, { { build_month_line(m.months, m.weeks), hl = "DashSubtle" } })

  -- 7 行（周日..周六），在周一/周三/周五显示星期缩写
  local day_labels = {
    [1] = "    ",
    [2] = "Mon ",
    [3] = "    ",
    [4] = "Wed ",
    [5] = "    ",
    [6] = "Fri ",
    [7] = "    ",
  }

  for r = 1, 7 do
    local row = { { day_labels[r], hl = "DashSubtle" } }
    for w = 1, m.weeks do
      local cell = m.grid[r][w]
      if not cell or cell.future then
        row[#row + 1] = { "  ", hl = "DashSubtle" }
      else
        local lv = math.max(0, math.min(4, cell.level or 0))
        row[#row + 1] = { "■ ", hl = "DashLevel" .. lv }
      end
    end
    card_row(buf, row)
  end

  -- 底部图例 + 操作提示
  local left_hint = {
    { "m", hl = "DashPink" },
    { " 切源  ", hl = "DashSubtle" },
    { "u", hl = "DashPink" },
    { " 刷新", hl = "DashSubtle" },
  }
  local legend = {
    { "少 ", hl = "DashSubtle" },
    { "■ ", hl = "DashLevel0" },
    { "■ ", hl = "DashLevel1" },
    { "■ ", hl = "DashLevel2" },
    { "■ ", hl = "DashLevel3" },
    { "■ ", hl = "DashLevel4" },
    { "多", hl = "DashSubtle" },
  }
  local gap = math.max(1, CARD_CONTENT - spans_width(left_hint) - spans_width(legend))
  local legend_row = {}
  for _, sp in ipairs(left_hint) do legend_row[#legend_row + 1] = sp end
  legend_row[#legend_row + 1] = { (" "):rep(gap), hl = "DashSubtle" }
  for _, sp in ipairs(legend) do legend_row[#legend_row + 1] = sp end
  card_row(buf, legend_row)

  card_sep(buf)

  -- 6 项核心指标（分两行，左右 3 列等宽排布）
  local function metric_col(icon, icon_hl, label, val, val_hl, col_w)
    local s = {
      { icon .. " ", hl = icon_hl },
      { label .. " ", hl = "DashSubtle" },
      { tostring(val), hl = val_hl },
    }
    return fit_spans(s, col_w)
  end

  local row_a = {}
  vim.list_extend(row_a, metric_col("󰄬", "DashGreen", "年度", m.total_year .. "次", "DashText", 18))
  vim.list_extend(row_a, metric_col("󰈸", "DashPeach", "连续", m.current_streak .. "天", "DashGold", 18))
  vim.list_extend(row_a, metric_col("󰀘", "DashGold", "最长", m.longest_streak .. "天", "DashAccent", 18))
  card_row(buf, row_a)

  local row_b = {}
  vim.list_extend(row_b, metric_col("󰃭", "DashAccent", "近30天", m.last_30_days .. "次", "DashText", 18))
  vim.list_extend(row_b, metric_col("󰓅", "DashMauve", "活跃", m.active_days .. "天", "DashText", 18))
  vim.list_extend(row_b, metric_col("★", "DashGold", "峰值", (m.best_day.count or 0) .. "次", "DashGreen", 18))
  card_row(buf, row_b)

  card_bottom(buf)

  return {
    text = buf,
    padding = 1,
  }
end

-- ============================================================================
-- 右栏组件 2：12 周趋势柱状图 + 本地活跃脉冲 + 语言占比条
-- ============================================================================

local function build_activity_card()
  local snap = stats.get_heatmap_snapshot(25)
  local m = snap.metrics
  local pulse = stats.get_local_pulse()
  local buf = {}

  card_top(buf, { { " 󰄪 活跃度与编码分布 ", hl = "DashTitle" } }, { { " 近12周 ", hl = "DashSubtle" } })

  -- 1. 12 周柱状 Sparkline
  local weekly = m.weekly_totals or {}
  local max_w = 0
  for _, v in ipairs(weekly) do
    if v > max_w then max_w = v end
  end

  local spark_row = { { "周活跃趋势  ", hl = "DashSubtle" } }
  for _, v in ipairs(weekly) do
    if max_w == 0 or v == 0 then
      spark_row[#spark_row + 1] = { "▁ ", hl = "DashLevel0" }
    else
      local idx = math.max(1, math.min(8, math.ceil((v / max_w) * 8)))
      local lv = math.max(1, math.min(4, math.ceil((v / max_w) * 4)))
      spark_row[#spark_row + 1] = { SPARK_CHARS[idx] .. " ", hl = "DashLevel" .. lv }
    end
  end
  local week_badge = {
    { "本周 ", hl = "DashSubtle" },
    { "+" .. tostring(m.this_week or 0), hl = (m.this_week or 0) > 0 and "DashGreen" or "DashSubtle" },
  }
  local spark_gap = math.max(1, CARD_CONTENT - spans_width(spark_row) - spans_width(week_badge))
  spark_row[#spark_row + 1] = { (" "):rep(spark_gap), hl = "DashSubtle" }
  vim.list_extend(spark_row, week_badge)
  card_row(buf, spark_row)

  -- 2. 本地 Neovim 码字脉冲
  card_row(buf, {
    { "󰆓 今日保存 ", hl = "DashSubtle" },
    { tostring(pulse.today_saves) .. " 次", hl = pulse.today_saves > 0 and "DashGreen" or "DashText" },
    { "   ·   󰈙 近7日活跃 ", hl = "DashSubtle" },
    { tostring(pulse.week_files) .. " 文件", hl = "DashAccent" },
  })

  -- 3. 彩色堆叠语言占比条 + 图例
  local langs = pulse.languages or {}
  if #langs > 0 then
    local total_cnt = 0
    for _, l in ipairs(langs) do total_cnt = total_cnt + l.count end

    local bar = {}
    local used_w = 0
    for i, l in ipairs(langs) do
      local seg_w
      if i == #langs then
        seg_w = math.max(1, CARD_CONTENT - used_w)
      else
        seg_w = math.max(1, math.floor(CARD_CONTENT * (l.count / math.max(1, total_cnt)) + 0.5))
        if used_w + seg_w > CARD_CONTENT - (#langs - i) then
          seg_w = math.max(1, CARD_CONTENT - used_w - (#langs - i))
        end
      end
      bar[#bar + 1] = { ("━"):rep(seg_w), hl = BAR_HLS[i] or "DashAccent" }
      used_w = used_w + seg_w
    end
    card_row(buf, bar)

    local legend = {}
    for i, l in ipairs(langs) do
      if i > 1 then legend[#legend + 1] = { "  ", hl = "DashSubtle" } end
      legend[#legend + 1] = { "● ", hl = BAR_HLS[i] or "DashAccent" }
      legend[#legend + 1] = { l.name .. " ", hl = "DashText" }
      legend[#legend + 1] = { l.pct .. "%", hl = "DashSubtle" }
    end
    card_row(buf, legend)
  else
    card_row(buf, { { "开始编辑代码后将自动统计语言占比", hl = "DashSubtle" } })
  end

  card_bottom(buf)

  return {
    text = buf,
    padding = 1,
  }
end

-- ============================================================================
-- Snacks Dashboard 配置构造
-- ============================================================================

function M.opts()
  return {
    enabled = true,
    width = PANE_WIDTH,
    pane_gap = 4,
    preset = {
      keys = {
        { icon = "󰈞 ", key = "f", desc = "查找文件", action = ":Telescope find_files" },
        { icon = "󰱼 ", key = "g", desc = "全局搜索", action = ":Telescope live_grep" },
        { icon = "󰋚 ", key = "r", desc = "最近文件", action = ":Telescope oldfiles" },
        { icon = "󰉋 ", key = "p", desc = "项目列表", action = ":ProjectMgr" },
        { icon = "󰦛 ", key = "s", desc = "恢复会话", action = function() require("persistence").load() end },
        { icon = "󰈔 ", key = "t", desc = "临时文件", action = ":TempFile" },
        { icon = " ", key = "c", desc = "编辑配置", action = ":e $MYVIMRC" },
        { icon = "󰒲 ", key = "L", desc = "插件管理", action = ":Lazy" },
        { icon = "󰑐 ", key = "u", desc = "刷新活跃度", action = function()
            stats.refresh_github({ force = true, notify = true })
            stats.refresh_local_git()
          end },
        { icon = "󰔡 ", key = "m", desc = "切换热力源", action = function()
            stats.cycle_mode()
          end },
        { icon = "󰠚 ", key = "q", desc = "退出 Neovim", action = ":qa" },
      },
    },
    sections = {
      -- 左栏 (pane = 1)
      function() return build_header() end,
      function() return build_subtitle() end,
      { icon = "󰌌 ", title = "快捷操作", section = "keys", indent = 2, padding = 1 },
      function() return build_workspace_card() end,
      { section = "startup" },

      -- 右栏 (pane = 2)
      { pane = 2, function() return build_heatmap_card() end },
      { pane = 2, function() return build_activity_card() end },
      { pane = 2, icon = "󰈙 ", title = "最近文件", section = "recent_files", limit = 5, indent = 2, padding = 1 },
    },
  }
end

-- ============================================================================
-- 初始化：高亮、追踪器、后台异步刷新、用户命令
-- ============================================================================

local initialized = false

function M.setup()
  if initialized then return end
  initialized = true

  M.apply_highlights()
  stats.setup_tracker()

  local group = vim.api.nvim_create_augroup("C7CDashboard", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = M.apply_highlights,
  })

  -- 看板打开时按 TTL 后台刷新 GitHub 与本地 Git 贡献，不阻塞启动
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "SnacksDashboardOpened",
    callback = function()
      stats.refresh_github()
      stats.refresh_local_git()
    end,
  })

  vim.api.nvim_create_user_command("Dashboard", function()
    require("snacks").dashboard.open()
  end, { desc = "打开启动看板" })

  vim.api.nvim_create_user_command("DashboardRefresh", function()
    stats.refresh_github({ force = true, notify = true })
    stats.refresh_local_git()
  end, { desc = "强制刷新看板 GitHub 与本地活跃度" })

  vim.api.nvim_create_user_command("DashboardUser", function(cmd_opts)
    if cmd_opts.args == "" then
      vim.notify("当前看板 GitHub 用户: " .. (stats.detect_github_user() or "未设置"), vim.log.levels.INFO)
      return
    end
    stats.set_github_user(cmd_opts.args)
    vim.notify("已切换看板 GitHub 用户为 @" .. vim.trim(cmd_opts.args) .. "，正在同步…", vim.log.levels.INFO)
  end, { nargs = "?", desc = "查看或切换看板 GitHub 用户名" })

  vim.api.nvim_create_user_command("DashboardAnimToggle", function()
    local on = logo3d.toggle_anim()
    vim.notify("看板 3D 标题旋转已" .. (on and "开启" or "暂停"), vim.log.levels.INFO)
  end, { desc = "暂停或恢复看板 3D ASCII 标题旋转" })
end

-- 导出内部渲染函数供单元测试校验宽度与结构
M._build_heatmap_card = build_heatmap_card
M._build_activity_card = build_activity_card
M._build_workspace_card = build_workspace_card
M._PANE_WIDTH = PANE_WIDTH

return M
