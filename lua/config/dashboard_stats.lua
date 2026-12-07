-- ~/.config/nvim/lua/config/dashboard_stats.lua
--
-- 启动看板数据引擎：
--   1. GitHub 贡献日历异步抓取 + 本地磁盘缓存（零启动阻塞，支持代理兜底）
--   2. 本地 Neovim 码字活跃度统计（保存次数、活跃天数、语言占比）
--   3. 本地 Git 提交热力扫描（离线可用，可与 GitHub 切换或合并）

local M = {}

local uv = vim.uv or vim.loop

local CACHE_TTL = 1800 -- 30 分钟
local DEFAULT_WEEKS = 25
local DEFAULT_PROXY = "http://127.0.0.1:2080"

local state = {
  user = nil,
  mode = "github", -- "github" | "combined" | "local"
  github = nil,    -- { user, fetched_at, total_year, days = { {date, level, count} } }
  github_status = "idle", -- "idle" | "loading" | "ok" | "error"
  github_err = nil,
  local_git_days = nil, -- { ["YYYY-MM-DD"] = count }
  local_git_loading = false,
  activity = nil,  -- { days = { [date] = { saves, files = { [path]=true } } }, langs = { [lang]=n } }
  activity_dirty = false,
  flush_timer = nil,
  tracker_started = false,
}

-- ============================================================================
-- 路径与 JSON 读写工具
-- ============================================================================

local function github_cache_path()
  return vim.fn.stdpath("cache") .. "/c7c_dashboard_github.json"
end

local function activity_state_path()
  return vim.fn.stdpath("state") .. "/c7c_dashboard_activity.json"
end

local function user_override_path()
  return vim.fn.stdpath("state") .. "/c7c_dashboard_user.txt"
end

local function read_file_str(path)
  local fd = uv.fs_open(path, "r", 438)
  if not fd then return nil end
  local stat = uv.fs_fstat(fd)
  local data = stat and stat.size > 0 and uv.fs_read(fd, stat.size, 0) or nil
  uv.fs_close(fd)
  return data
end

local function write_file_str(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = uv.fs_open(path, "w", 438)
  if not fd then return false end
  uv.fs_write(fd, content, 0)
  uv.fs_close(fd)
  return true
end

local function read_json(path)
  local raw = read_file_str(path)
  if not raw or raw == "" then return nil end
  local ok, decoded = pcall(vim.json.decode, raw)
  if ok and type(decoded) == "table" then
    return decoded
  end
  return nil
end

local function write_json(path, tbl)
  local ok, encoded = pcall(vim.json.encode, tbl)
  if not ok then return false end
  return write_file_str(path, encoded)
end

local function today_date()
  return os.date("%Y-%m-%d")
end

local function parse_ymd(ymd)
  local y, m, d = ymd:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
  if not y then return nil end
  return os.time({
    year = tonumber(y),
    month = tonumber(m),
    day = tonumber(d),
    hour = 12,
  })
end

local function fmt_ymd(ts)
  return os.date("%Y-%m-%d", ts)
end

-- ============================================================================
-- GitHub 用户名解析
-- ============================================================================

local function parse_github_owner_from_remote(url)
  if not url or url == "" then return nil end
  -- git@github.com:owner/repo.git 或 https://github.com/owner/repo.git
  local owner = url:match("github%.com[:/]([%w%-_%.]+)/")
  return owner
end

local function remote_owner_in(dir)
  if not dir or dir == "" then return nil end
  local git_cfg = dir .. "/.git/config"
  local raw = read_file_str(git_cfg)
  if not raw then return nil end
  for line in raw:gmatch("[^\r\n]+") do
    local url = line:match("^%s*url%s*=%s*(.+)$")
    if url then
      local owner = parse_github_owner_from_remote(vim.trim(url))
      if owner then return owner end
    end
  end
  return nil
end

function M.detect_github_user()
  if state.user and state.user ~= "" then
    return state.user
  end

  local ok_local, local_cfg = pcall(require, "config.local_settings")
  if ok_local and type(local_cfg) == "table"
      and type(local_cfg.github_user) == "string"
      and local_cfg.github_user ~= "" then
    state.user = vim.trim(local_cfg.github_user)
    return state.user
  end

  local override = read_file_str(user_override_path())
  if override and vim.trim(override) ~= "" then
    state.user = vim.trim(override)
    return state.user
  end

  local owner = remote_owner_in(vim.fn.getcwd())
    or remote_owner_in(vim.fn.stdpath("config"))
  if owner then
    state.user = owner
    return state.user
  end

  return nil
end

function M.set_github_user(user)
  user = vim.trim(user or "")
  if user == "" then return false end
  state.user = user
  state.github = nil
  write_file_str(user_override_path(), user .. "\n")
  M.refresh_github({ force = true })
  return true
end

-- ============================================================================
-- GitHub Contributions HTML 解析（纯 Lua，零外部依赖）
-- ============================================================================

function M.parse_github_html(html)
  if type(html) ~= "string" or html == "" then
    return nil, "empty response"
  end

  -- 1. 提取年度总数
  local total_str = html:match('id="js%-contribution%-activity%-description"[^>]*>%s*([%d,]+)%s+contribution')
  local total_year = total_str and tonumber((total_str:gsub(",", ""))) or nil

  -- 2. 先建立 tooltip id -> count 映射
  local tooltip_counts = {}
  for for_id, body in html:gmatch('<tool%-tip[^>]-for="([^"]+)"[^>]*>([^<]+)</tool%-tip>') do
    if body:find("No contributions", 1, true) then
      tooltip_counts[for_id] = 0
    else
      local n = body:match("([%d,]+)%s+contribution")
      tooltip_counts[for_id] = n and tonumber((n:gsub(",", ""))) or 0
    end
  end

  -- 3. 提取所有日期单元格
  local by_date = {}
  for tag in html:gmatch("<td[^>]-ContributionCalendar%-day[^>]*>") do
    local date = tag:match('data%-date="(%d%d%d%d%-%d%d%-%d%d)"')
    local level = tonumber(tag:match('data%-level="(%d+)"')) or 0
    local id = tag:match('id="([^"]+)"')
    if date then
      local count = id and tooltip_counts[id] or nil
      if count == nil then
        -- 兜底估算（仅在 GitHub 改版去掉 tooltip 时）
        count = level == 0 and 0 or level
      end
      by_date[date] = {
        date = date,
        level = math.max(0, math.min(4, level)),
        count = count,
      }
    end
  end

  local days = {}
  for _, item in pairs(by_date) do
    days[#days + 1] = item
  end
  if #days == 0 then
    return nil, "no contribution cells parsed"
  end
  table.sort(days, function(a, b) return a.date < b.date end)

  if not total_year then
    total_year = 0
    for _, d in ipairs(days) do
      total_year = total_year + (d.count or 0)
    end
  end

  return {
    total_year = total_year,
    days = days,
  }
end

-- ============================================================================
-- 指标 & 热力网格计算
-- ============================================================================

local MONTH_NAMES = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

local function count_to_level(count, max_count)
  if not count or count <= 0 then return 0 end
  if max_count <= 4 then
    return math.min(4, count)
  end
  local ratio = count / max_count
  if ratio <= 0.25 then return 1 end
  if ratio <= 0.50 then return 2 end
  if ratio <= 0.75 then return 3 end
  return 4
end

function M.compute_metrics(days, opts)
  opts = opts or {}
  local weeks = opts.weeks or DEFAULT_WEEKS
  local today = opts.today or today_date()
  local today_ts = parse_ymd(today) or os.time()

  local day_map = {}
  local sum_all = 0
  local active_days = 0
  local best_day = { date = nil, count = 0 }

  for _, d in ipairs(days or {}) do
    local c = d.count or 0
    day_map[d.date] = { date = d.date, count = c, level = d.level or 0 }
    sum_all = sum_all + c
    if c > 0 then
      active_days = active_days + 1
      if c > best_day.count then
        best_day = { date = d.date, count = c }
      end
    end
  end

  -- 近 30 天 & 近 7 天 & 今日
  local last_30 = 0
  local this_week = 0
  local today_count = (day_map[today] and day_map[today].count) or 0
  for offset = 0, 29 do
    local key = fmt_ymd(today_ts - offset * 86400)
    local c = (day_map[key] and day_map[key].count) or 0
    last_30 = last_30 + c
    if offset < 7 then
      this_week = this_week + c
    end
  end

  -- 最长连续天数（按完整日期序列计算）
  local longest_streak = 0
  local run = 0
  for offset = 365, 0, -1 do
    local key = fmt_ymd(today_ts - offset * 86400)
    local c = (day_map[key] and day_map[key].count) or 0
    if c > 0 then
      run = run + 1
      if run > longest_streak then longest_streak = run end
    else
      run = 0
    end
  end

  -- 当前连续天数（今日未提交时允许从昨天起算）
  local current_streak = 0
  local start_offset = today_count > 0 and 0 or 1
  for offset = start_offset, 365 do
    local key = fmt_ymd(today_ts - offset * 86400)
    local c = (day_map[key] and day_map[key].count) or 0
    if c > 0 then
      current_streak = current_streak + 1
    else
      break
    end
  end

  -- 构建 7 行（周日=1..周六=7）× weeks 列网格
  local today_wday = tonumber(os.date("%w", today_ts)) -- 0=Sun .. 6=Sat
  local end_week_sun = today_ts - today_wday * 86400
  local start_sun = end_week_sun - (weeks - 1) * 7 * 86400

  local grid = {}
  for r = 1, 7 do grid[r] = {} end

  local months = {}
  local last_month = nil
  local last_month_col = -10

  for w = 1, weeks do
    local week_sun = start_sun + (w - 1) * 7 * 86400
    local week_end = math.min(week_sun + 6 * 86400, today_ts)
    -- 按该周末尾日期判定新月份，避免跨月首周漏标当前月（如 12 月首周周日在 11 月底）
    local m_num = tonumber(os.date("%m", week_end))
    if m_num ~= last_month and (w - last_month_col) >= 3 then
      months[#months + 1] = { col = w, label = MONTH_NAMES[m_num] }
      last_month = m_num
      last_month_col = w
    end

    for r = 1, 7 do
      local ts = week_sun + (r - 1) * 86400
      if ts > today_ts then
        grid[r][w] = { future = true, level = -1, count = 0, date = fmt_ymd(ts) }
      else
        local key = fmt_ymd(ts)
        local entry = day_map[key]
        grid[r][w] = {
          future = false,
          date = key,
          count = entry and entry.count or 0,
          level = entry and entry.level or 0,
        }
      end
    end
  end

  -- 近 12 周每周总量（用于柱状趋势图）
  local weekly_totals = {}
  local spark_weeks = 12
  local spark_start = math.max(1, weeks - spark_weeks + 1)
  for w = spark_start, weeks do
    local total_w = 0
    for r = 1, 7 do
      local cell = grid[r][w]
      if cell and not cell.future then
        total_w = total_w + (cell.count or 0)
      end
    end
    weekly_totals[#weekly_totals + 1] = total_w
  end

  return {
    total_year = opts.total_year or sum_all,
    last_30_days = last_30,
    this_week = this_week,
    today_count = today_count,
    active_days = active_days,
    current_streak = current_streak,
    longest_streak = longest_streak,
    best_day = best_day,
    grid = grid,
    weeks = weeks,
    months = months,
    weekly_totals = weekly_totals,
  }
end

-- ============================================================================
-- GitHub 异步抓取 + 缓存 + 代理兜底
-- ============================================================================

local function notify_dashboard_update()
  vim.schedule(function()
    local ok, snacks = pcall(require, "snacks")
    if ok and snacks.dashboard and type(snacks.dashboard.update) == "function" then
      pcall(snacks.dashboard.update)
    end
  end)
end

local function load_github_cache(user)
  if state.github and state.github.user == user then
    return state.github
  end
  local cached = read_json(github_cache_path())
  if cached and cached.user == user and type(cached.days) == "table" and #cached.days > 0 then
    state.github = cached
    state.github_status = "ok"
    return cached
  end
  return nil
end

local function get_configured_proxy()
  local ok_local, local_cfg = pcall(require, "config.local_settings")
  if ok_local and type(local_cfg) == "table"
      and type(local_cfg.github_proxy) == "string"
      and local_cfg.github_proxy ~= "" then
    return local_cfg.github_proxy
  end
  return nil
end

local function has_env_proxy()
  for _, k in ipairs({ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY", "http_proxy", "HTTP_PROXY" }) do
    local v = os.getenv(k)
    if v and v ~= "" then
      return true
    end
  end
  return false
end

local function fetch_url(url, proxy, cb)
  local cmd = {
    "curl", "-sS", "-L",
    "--connect-timeout", "5",
    "--max-time", "10",
    "-A", "Mozilla/5.0 (X11; Linux x86_64) NeovimDashboard",
  }
  if proxy and proxy ~= "" then
    cmd[#cmd + 1] = "-x"
    cmd[#cmd + 1] = proxy
  end
  cmd[#cmd + 1] = url

  vim.system(cmd, { text = true }, function(res)
    vim.schedule(function()
      cb(res.code == 0, res.stdout or "", res.stderr or "")
    end)
  end)
end

function M.refresh_github(opts)
  opts = opts or {}
  local user = opts.user or M.detect_github_user()
  if not user or user == "" then
    state.github_status = "error"
    state.github_err = "未检测到 GitHub 用户名"
    return
  end

  local cached = load_github_cache(user)
  local fresh = cached and cached.fetched_at and (os.time() - cached.fetched_at < CACHE_TTL)
  if fresh and not opts.force then
    return
  end

  if state.github_status == "loading" and not opts.force then
    return
  end
  if vim.fn.executable("curl") ~= 1 then
    state.github_status = "error"
    state.github_err = "缺少 curl"
    return
  end

  state.github_status = "loading"
  state.github_err = nil
  local url = ("https://github.com/users/%s/contributions"):format(user)
  local explicit_proxy = get_configured_proxy()

  local function finish(ok, stdout, stderr, retried_proxy)
    if ok and stdout ~= "" then
      local parsed, perr = M.parse_github_html(stdout)
      if parsed then
        state.github = {
          user = user,
          fetched_at = os.time(),
          total_year = parsed.total_year,
          days = parsed.days,
        }
        state.github_status = "ok"
        state.github_err = nil
        vim.schedule(function()
          write_json(github_cache_path(), state.github)
          notify_dashboard_update()
          if opts.notify then
            vim.notify(("GitHub 活跃度已更新（@%s，年度 %d 次）"):format(user, parsed.total_year), vim.log.levels.INFO)
          end
        end)
        return
      end
      stderr = perr or "解析失败"
    end

    -- 直连失败且未显式配代理时，自动尝试本地 2080 代理
    if not retried_proxy and not explicit_proxy and not has_env_proxy() then
      fetch_url(url, DEFAULT_PROXY, function(ok2, out2, err2)
        finish(ok2, out2, err2, true)
      end)
      return
    end

    state.github_status = cached and "ok" or "error"
    state.github_err = vim.trim(stderr ~= "" and stderr or "网络请求失败")
    vim.schedule(function()
      notify_dashboard_update()
      if opts.notify then
        vim.notify("GitHub 活跃度刷新失败: " .. state.github_err, vim.log.levels.WARN)
      end
    end)
  end

  fetch_url(url, explicit_proxy, function(ok, stdout, stderr)
    finish(ok, stdout, stderr, explicit_proxy ~= nil)
  end)
end

-- ============================================================================
-- 本地 Neovim 码字活跃度统计 + 本地 Git 提交扫描
-- ============================================================================

local EXT_LANG = {
  lua = "Lua", py = "Python", rs = "Rust", go = "Go",
  ts = "TypeScript", tsx = "TSX", js = "JavaScript", jsx = "JSX",
  md = "Markdown", c = "C", h = "C/C++", cpp = "C++", cc = "C++", hpp = "C++",
  sh = "Shell", bash = "Shell", zsh = "Shell", fish = "Fish",
  java = "Java", php = "PHP", rb = "Ruby", json = "JSON",
  toml = "TOML", yaml = "YAML", yml = "YAML", html = "HTML", css = "CSS",
  sql = "SQL", vim = "Vimscript",
}

local FT_LANG = {
  lua = "Lua", python = "Python", rust = "Rust", go = "Go",
  typescript = "TypeScript", typescriptreact = "TSX",
  javascript = "JavaScript", javascriptreact = "JSX",
  markdown = "Markdown", c = "C", cpp = "C++",
  sh = "Shell", bash = "Shell", zsh = "Shell", fish = "Fish",
  java = "Java", php = "PHP", ruby = "Ruby", json = "JSON",
  toml = "TOML", yaml = "YAML", html = "HTML", css = "CSS",
  sql = "SQL", vim = "Vimscript",
}

local function load_activity()
  if state.activity then return state.activity end
  local data = read_json(activity_state_path())
  if type(data) ~= "table" then
    data = { days = {}, langs = {} }
  end
  data.days = type(data.days) == "table" and data.days or {}
  data.langs = type(data.langs) == "table" and data.langs or {}
  state.activity = data
  return data
end

local function flush_activity()
  if not state.activity_dirty or not state.activity then return end
  state.activity_dirty = false
  -- 只保留最近 400 天记录，避免文件无限增长
  local cutoff = fmt_ymd(os.time() - 400 * 86400)
  for d in pairs(state.activity.days) do
    if d < cutoff then state.activity.days[d] = nil end
  end
  write_json(activity_state_path(), state.activity)
end

local function schedule_flush()
  state.activity_dirty = true
  if state.flush_timer then return end
  state.flush_timer = uv.new_timer()
  state.flush_timer:start(15000, 0, vim.schedule_wrap(function()
    if state.flush_timer then
      state.flush_timer:stop()
      state.flush_timer:close()
      state.flush_timer = nil
    end
    flush_activity()
  end))
end

function M.setup_tracker()
  if state.tracker_started then return end
  state.tracker_started = true

  local group = vim.api.nvim_create_augroup("C7CDashboardActivity", { clear = true })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(ev)
      local path = vim.api.nvim_buf_get_name(ev.buf)
      if path == "" or vim.bo[ev.buf].buftype ~= "" then return end

      local act = load_activity()
      local d = today_date()
      local entry = act.days[d]
      if type(entry) ~= "table" then
        entry = { saves = 0, files = {} }
        act.days[d] = entry
      end
      entry.saves = (entry.saves or 0) + 1
      entry.files = type(entry.files) == "table" and entry.files or {}
      entry.files[path] = true

      local ft = vim.bo[ev.buf].filetype
      local ext = vim.fn.fnamemodify(path, ":e"):lower()
      local lang = FT_LANG[ft] or EXT_LANG[ext]
      if lang then
        act.langs[lang] = (act.langs[lang] or 0) + 1
      end
      schedule_flush()
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = flush_activity,
  })
end

-- 异步扫描本地 Git 仓库近 180 天提交
local function collect_local_git_roots()
  local roots = {}
  local seen = {}
  local function add_root(dir)
    if not dir or dir == "" or seen[dir] then return end
    if uv.fs_stat(dir .. "/.git") then
      seen[dir] = true
      roots[#roots + 1] = dir
    end
  end

  add_root(vim.fn.getcwd())
  add_root(vim.fn.stdpath("config"))

  for i, file in ipairs(vim.v.oldfiles or {}) do
    if i > 60 or #roots >= 8 then break end
    local dir = vim.fn.fnamemodify(file, ":h")
    local git_dir = vim.fs.find(".git", { path = dir, upward = true })[1]
    if git_dir then
      add_root(vim.fn.fnamemodify(git_dir, ":h"))
    end
  end
  return roots
end

function M.refresh_local_git()
  if state.local_git_loading or vim.fn.executable("git") ~= 1 then return end
  local roots = collect_local_git_roots()
  if #roots == 0 then
    state.local_git_days = {}
    return
  end

  state.local_git_loading = true
  local counts = {}
  local pending = #roots

  for _, root in ipairs(roots) do
    vim.system(
      { "git", "-C", root, "log", "--since=200 days ago", "--format=%ad", "--date=short" },
      { text = true },
      function(res)
        if res.code == 0 and res.stdout then
          for line in res.stdout:gmatch("[^\r\n]+") do
            local d = line:match("^(%d%d%d%d%-%d%d%-%d%d)$")
            if d then
              counts[d] = (counts[d] or 0) + 1
            end
          end
        end
        pending = pending - 1
        if pending == 0 then
          state.local_git_days = counts
          state.local_git_loading = false
          notify_dashboard_update()
        end
      end
    )
  end
end

-- ============================================================================
-- 综合视图数据输出
-- ============================================================================

function M.get_mode()
  return state.mode
end

function M.cycle_mode()
  local order = { github = "combined", combined = "local", ["local"] = "github" }
  state.mode = order[state.mode] or "github"
  if state.mode ~= "github" and not state.local_git_days then
    M.refresh_local_git()
  end
  notify_dashboard_update()
  return state.mode
end

function M.get_heatmap_snapshot(weeks)
  weeks = weeks or DEFAULT_WEEKS
  local user = M.detect_github_user()
  local gh = user and load_github_cache(user) or nil
  local act = load_activity()

  if not state.local_git_days and not state.local_git_loading then
    M.refresh_local_git()
  end

  local mode = state.mode
  local days = {}
  local source_label = "GitHub"
  local total_override = nil

  if mode == "github" then
    if gh and gh.days then
      days = gh.days
      total_override = gh.total_year
    end
    source_label = "GitHub"
  elseif mode == "local" then
    source_label = "本地"
    local merged = {}
    local max_c = 0
    for d, c in pairs(state.local_git_days or {}) do
      merged[d] = (merged[d] or 0) + c
    end
    for d, entry in pairs(act.days or {}) do
      merged[d] = (merged[d] or 0) + (entry.saves or 0)
    end
    for _, c in pairs(merged) do
      if c > max_c then max_c = c end
    end
    for d, c in pairs(merged) do
      days[#days + 1] = { date = d, count = c, level = count_to_level(c, max_c) }
    end
    table.sort(days, function(a, b) return a.date < b.date end)
  else
    -- combined: GitHub + 本地 Git + Neovim 保存
    source_label = "综合"
    local merged = {}
    local max_c = 0
    if gh and gh.days then
      for _, item in ipairs(gh.days) do
        merged[item.date] = (merged[item.date] or 0) + (item.count or 0)
      end
    end
    for d, c in pairs(state.local_git_days or {}) do
      merged[d] = (merged[d] or 0) + c
    end
    for d, entry in pairs(act.days or {}) do
      merged[d] = (merged[d] or 0) + (entry.saves or 0)
    end
    for _, c in pairs(merged) do
      if c > max_c then max_c = c end
    end
    for d, c in pairs(merged) do
      days[#days + 1] = { date = d, count = c, level = count_to_level(c, max_c) }
    end
    table.sort(days, function(a, b) return a.date < b.date end)
  end

  local metrics = M.compute_metrics(days, {
    weeks = weeks,
    total_year = total_override,
  })

  return {
    user = user,
    mode = mode,
    source_label = source_label,
    status = state.github_status,
    err = state.github_err,
    fetched_at = gh and gh.fetched_at or nil,
    has_github = gh ~= nil,
    metrics = metrics,
  }
end

-- 当前目录 Git 信息（纯文件读取 + 轻量检查，零卡顿）
function M.get_cwd_git_info()
  local cwd = vim.fn.getcwd()
  local git_entry = vim.fs.find(".git", { path = cwd, upward = true })[1]
  if not git_entry then
    return nil
  end
  local repo_root = vim.fn.fnamemodify(git_entry, ":h")
  local head = read_file_str(git_entry .. "/HEAD")
  if not head then return nil end
  local branch = head:match("ref:%s*refs/heads/([^\r\n]+)") or head:sub(1, 7)
  return {
    repo = vim.fn.fnamemodify(repo_root, ":t"),
    branch = vim.trim(branch),
  }
end

-- 本地码字脉冲 & 语言分布（首日即可从 oldfiles 计算，之后融合保存记录）
function M.get_local_pulse()
  local act = load_activity()
  local today = today_date()
  local today_entry = act.days[today]
  local today_saves = today_entry and today_entry.saves or 0

  -- 统计近 7 日活跃文件 & 语言占比
  local week_cutoff = os.time() - 7 * 86400
  local week_files_set = {}
  local lang_counts = {}

  -- 先计入已持久化保存记录
  local recorded_total = 0
  for lang, cnt in pairs(act.langs or {}) do
    lang_counts[lang] = (lang_counts[lang] or 0) + cnt
    recorded_total = recorded_total + cnt
  end
  for offset = 0, 6 do
    local d = fmt_ymd(os.time() - offset * 86400)
    local entry = act.days[d]
    if entry and type(entry.files) == "table" then
      for f in pairs(entry.files) do
        week_files_set[f] = true
      end
    end
  end

  -- 本地保存累计 < 10 次前，融合 vim.v.oldfiles 作为冷启动基线，避免刚保存 1 次就变成单一语言 100%
  local use_oldfiles_langs = recorded_total < 10
  local scanned = 0
  for _, file in ipairs(vim.v.oldfiles or {}) do
    if scanned >= 60 then break end
    local st = uv.fs_stat(file)
    if st and st.type == "file" then
      scanned = scanned + 1
      if st.mtime and st.mtime.sec >= week_cutoff then
        week_files_set[file] = true
      end
      if use_oldfiles_langs then
        local ext = vim.fn.fnamemodify(file, ":e"):lower()
        local lang = EXT_LANG[ext]
        if lang then
          lang_counts[lang] = (lang_counts[lang] or 0) + 1
        end
      end
    end
  end

  local week_files = 0
  for _ in pairs(week_files_set) do week_files = week_files + 1 end

  local total_lang = 0
  local lang_list = {}
  for name, cnt in pairs(lang_counts) do
    total_lang = total_lang + cnt
    lang_list[#lang_list + 1] = { name = name, count = cnt }
  end
  table.sort(lang_list, function(a, b)
    if a.count ~= b.count then return a.count > b.count end
    return a.name < b.name
  end)

  local top_langs = {}
  for i = 1, math.min(4, #lang_list) do
    local item = lang_list[i]
    top_langs[#top_langs + 1] = {
      name = item.name,
      count = item.count,
      pct = total_lang > 0 and math.floor(item.count * 100 / total_lang + 0.5) or 0,
    }
  end

  return {
    today_saves = today_saves,
    week_files = week_files,
    languages = top_langs,
    git = M.get_cwd_git_info(),
  }
end

return M
