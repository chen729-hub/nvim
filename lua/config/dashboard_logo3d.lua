-- ~/.config/nvim/lua/config/dashboard_logo3d.lua
--
-- 纯 Lua 实时 3D 立体旋转 ASCII 标题渲染引擎（C7CVIM）：
--   - 基于体素挤压（Extrusion）+ 内部面剔除构建真正带厚度的 3D 字母网格
--   - 透视投影 + Z-Buffer 深度消隐 + Lambert 方向光照着色
--   - 正面 / 侧面厚度 / 背面采用不同 ASCII 字符与配色分层，立体感鲜明
--   - 通过独立浮层 + uv 定时器低开销刷新，不影响看板其余区域与快捷键响应

local M = {}

local uv = vim.uv or vim.loop

M.WIDTH = 58
M.HEIGHT = 9

-- 5x7 / 4x7 像素字模（C 7 C  V I M），留出充足字间距以凸显 3D 挤压厚度
local GLYPHS = {
  C = {
    " ###",
    "#  #",
    "#   ",
    "#   ",
    "#   ",
    "#  #",
    " ###",
  },
  ["7"] = {
    "####",
    "   #",
    "  # ",
    "  # ",
    " #  ",
    " #  ",
    " #  ",
  },
  V = {
    "#   #",
    "#   #",
    "#   #",
    "#   #",
    "#   #",
    " # # ",
    "  #  ",
  },
  I = {
    "###",
    " # ",
    " # ",
    " # ",
    " # ",
    " # ",
    "###",
  },
  M = {
    "#   #",
    "## ##",
    "# # #",
    "#   #",
    "#   #",
    "#   #",
    "#   #",
  },
}

-- 构建体素位图并预计算带法线的 3D 表面点云（仅在模块加载时执行一次）
local function build_mesh()
  local seq = { "C", "7", "C", " ", "V", "I", "M" }
  local rows = 7
  local bitmap = {}
  for y = 1, rows do bitmap[y] = {} end

  local cursor_x = 0
  for idx, ch in ipairs(seq) do
    if ch == " " then
      cursor_x = cursor_x + 2
    else
      local g = GLYPHS[ch]
      local gw = #g[1]
      for y = 1, rows do
        for x = 1, gw do
          if g[y]:sub(x, x) == "#" then
            bitmap[y][cursor_x + x] = true
          end
        end
      end
      cursor_x = cursor_x + gw
      if idx < #seq and seq[idx + 1] ~= " " then
        cursor_x = cursor_x + 2
      end
    end
  end

  local total_w = cursor_x
  local cx = (total_w + 1) * 0.5
  local cy = (rows + 1) * 0.5
  local half_d = 1.05 -- 3D 挤压半厚度：字间距加宽后可呈现更饱满的立体厚度

  local function solid(x, y)
    return bitmap[y] and bitmap[y][x] == true
  end

  -- 点格式：{ x, y, z, nx, ny, nz, face, gy }
  -- face: 1 = 正面, 2 = 侧面挤压壁, 3 = 背面
  local points = {}
  local function add_pt(x, y, z, nx, ny, nz, face, gy)
    points[#points + 1] = { x, y, z, nx, ny, nz, face, gy }
  end

  local sub3 = { -0.32, 0.0, 0.32 }
  local z_steps = 4

  for y = 1, rows do
    for x = 1, total_w do
      if solid(x, y) then
        local bx = x - cx
        local by = y - cy

        -- 正面 (+Z) 与背面 (-Z)：3x3 致密采样，任意角度无空洞
        for _, oy in ipairs(sub3) do
          for _, ox in ipairs(sub3) do
            add_pt(bx + ox, by + oy,  half_d, 0, 0,  1, 1, y)
            add_pt(bx + ox, by + oy, -half_d, 0, 0, -1, 3, y)
          end
        end

        -- 仅对暴露的外侧壁采样（略向内缩 0.08 避免在正视图边缘压过正面）
        local dirs = {
          { dx = -1, dy =  0, nx = -1, ny =  0 },
          { dx =  1, dy =  0, nx =  1, ny =  0 },
          { dx =  0, dy = -1, nx =  0, ny = -1 },
          { dx =  0, dy =  1, nx =  0, ny =  1 },
        }
        for _, d in ipairs(dirs) do
          if not solid(x + d.dx, y + d.dy) then
            for iz = 1, z_steps - 1 do
              local z = -half_d + (2 * half_d) * (iz / z_steps)
              for _, o in ipairs(sub3) do
                local px = bx + (d.dx ~= 0 and (d.dx * 0.44) or o)
                local py = by + (d.dy ~= 0 and (d.dy * 0.44) or o)
                add_pt(px, py, z, d.nx, d.ny, 0, 2, y)
              end
            end
          end
        end
      end
    end
  end

  return points
end

local MESH = build_mesh()

-- 光照方向（左上方偏前，已归一化）
local LX, LY, LZ = -0.32, -0.42, 0.85

-- ASCII 立体明暗字符表（纯 ASCII，层次清晰）
local FRONT_CHARS = { "+", "*", "%", "#", "@" }
local SIDE_CHARS  = { ".", ":", "-", "=", "+", "*" }
local BACK_CHARS  = { ":", "-", "+", "%", "#" }

-- 正面按行（1..7）对应渐变高亮，凸显冰蓝 → 霓虹青 → 薄荷绿质感
local FRONT_ROW_HLS = {
  "Dash3DFront1",
  "Dash3DFront2",
  "Dash3DFront3",
  "Dash3DFront4",
  "Dash3DFront5",
  "Dash3DFront6",
  "Dash3DFront6",
}

function M.apply_highlights()
  local hls = {
    Dash3DFront1     = { fg = "#abd9ff", bold = true },
    Dash3DFront2     = { fg = "#89dceb", bold = true },
    Dash3DFront3     = { fg = "#7cc4ff", bold = true },
    Dash3DFront4     = { fg = "#60b8ff", bold = true },
    Dash3DFront5     = { fg = "#74e8c0", bold = true },
    Dash3DFront6     = { fg = "#7cff8d", bold = true },

    Dash3DSideBright = { fg = "#cba6f7", bold = true },
    Dash3DSideMid    = { fg = "#89b4fa" },
    Dash3DSideDark   = { fg = "#585b70" },

    Dash3DBackBright = { fg = "#94e2d5", bold = true },
    Dash3DBackMid    = { fg = "#74c7ec" },
    Dash3DBackDark   = { fg = "#45475a" },
  }
  for name, spec in pairs(hls) do
    vim.api.nvim_set_hl(0, name, spec)
  end
end

-- 渲染单帧：返回 lines[1..H] 与 extmarks（每格高亮合并为同色连续段，极低开销）
function M.render_frame(yaw, pitch, width, height)
  width = width or M.WIDTH
  height = height or M.HEIGHT
  yaw = yaw or 0
  pitch = pitch or 0

    -- 绕 Y 轴旋转（双面正向牌匾：过 90° 后平滑切换到正向背面，两面都正读 C7CVIM）
    local effective_yaw = yaw % (math.pi * 2)
    local is_back_half = effective_yaw > math.pi * 0.5 and effective_yaw < math.pi * 1.5
    local render_yaw = is_back_half and (effective_yaw - math.pi) or effective_yaw
    local cos_y, sin_y = math.cos(render_yaw), math.sin(render_yaw)
    local cos_x, sin_x = math.cos(pitch), math.sin(pitch)

  local total = width * height
  local zbuf = {}
  local cbuf = {}
  local hbuf = {}
  for i = 1, total do
    zbuf[i] = -1e9
    cbuf[i] = " "
    hbuf[i] = nil
  end

  -- 相机与投影参数：长焦透视（减少边缘畸变），保持 58x9 内完整居中且字母间距清晰
  local cam_dist = 50.0
  local fov_x = 68.0
  local fov_y = 48.0
  local half_w = width * 0.5 + 0.5
  local half_h = height * 0.5 + 0.5

  for i = 1, #MESH do
    local p = MESH[i]
    local x, y, z = p[1], p[2], p[3]
    local nx, ny, nz = p[4], p[5], p[6]

    -- 绕 Y 轴旋转（水平 360° 旋转）
    local x1 = x * cos_y + z * sin_y
    local z1 = -x * sin_y + z * cos_y
    local nx1 = nx * cos_y + nz * sin_y
    local nz1 = -nx * sin_y + nz * cos_y

    -- 绕 X 轴轻微俯仰摆动（增强 3D 空间感）
    local y2 = y * cos_x - z1 * sin_x
    local z2 = y * sin_x + z1 * cos_x
    local ny2 = ny * cos_x - nz1 * sin_x
    local nz2 = ny * sin_x + nz1 * cos_x

    -- 仅保留面向镜头的表面（使用真实视线方向 (0, 0, cam_dist) - (x1, y2, z2) 做精准背面剔除）
    local vx, vy, vz = -x1, -y2, cam_dist - z2
    if nx1 * vx + ny2 * vy + nz2 * vz > 0 then
      local denom = cam_dist - z2
      if denom > 1.0 then
        local inv = 1.0 / denom
        local sx = math.floor(half_w + x1 * fov_x * inv + 0.5)
        local sy = math.floor(half_h + y2 * fov_y * inv + 0.5)
        if sx >= 1 and sx <= width and sy >= 1 and sy <= height then
          local idx = (sy - 1) * width + sx
          -- 正面/背面在接缝处略优先于侧面，保持字形轮廓锐利
          local z_cmp = z2 + (p[7] == 2 and -0.15 or 0.0)
          if z_cmp > zbuf[idx] then
            zbuf[idx] = z_cmp
            local diff = nx1 * LX + ny2 * LY + nz2 * LZ
            if diff < 0 then diff = 0 end
            if diff > 1 then diff = 1 end

            local face = p[7]
            if face == 1 then
              local ci = math.max(1, math.min(#FRONT_CHARS, math.floor(diff * (#FRONT_CHARS - 1) + 1.5)))
              cbuf[idx] = is_back_half and BACK_CHARS[ci] or FRONT_CHARS[ci]
              if is_back_half then
                hbuf[idx] = diff > 0.62 and "Dash3DBackBright" or (diff > 0.28 and "Dash3DBackMid" or "Dash3DBackDark")
              else
                hbuf[idx] = FRONT_ROW_HLS[p[8]] or "Dash3DFront3"
              end
            elseif face == 2 then
              local ci = math.max(1, math.min(#SIDE_CHARS, math.floor(diff * (#SIDE_CHARS - 1) + 1.5)))
              cbuf[idx] = SIDE_CHARS[ci]
              if diff > 0.62 then
                hbuf[idx] = "Dash3DSideBright"
              elseif diff > 0.28 then
                hbuf[idx] = "Dash3DSideMid"
              else
                hbuf[idx] = "Dash3DSideDark"
              end
            else
              local ci = math.max(1, math.min(#BACK_CHARS, math.floor(diff * (#BACK_CHARS - 1) + 1.5)))
              cbuf[idx] = BACK_CHARS[ci]
              if diff > 0.62 then
                hbuf[idx] = "Dash3DBackBright"
              elseif diff > 0.28 then
                hbuf[idx] = "Dash3DBackMid"
              else
                hbuf[idx] = "Dash3DBackDark"
              end
            end
          end
        end
      end
    end
  end

  local lines = {}
  local runs = {} -- runs[row] = { { col_start, col_end, hl }, ... }（0-indexed 字节列）
  for r = 1, height do
    local base = (r - 1) * width
    local row_chars = {}
    local row_runs = {}
    local cur_hl = nil
    local run_start = 0

    for c = 1, width do
      local ch = cbuf[base + c]
      local hl = hbuf[base + c]
      row_chars[c] = ch
      if hl ~= cur_hl then
        if cur_hl then
          row_runs[#row_runs + 1] = { run_start, c - 1, cur_hl }
        end
        cur_hl = hl
        run_start = c - 1
      end
    end
    if cur_hl then
      row_runs[#row_runs + 1] = { run_start, width, cur_hl }
    end

    lines[r] = table.concat(row_chars)
    runs[r] = row_runs
  end

  return lines, runs
end

-- 生成静态首帧（作为 snacks.dashboard 占位内容，同时用于 headless 检验）
function M.static_text(yaw, pitch)
  local lines, runs = M.render_frame(yaw or 0.28, pitch or 0.14, M.WIDTH, M.HEIGHT)
  local spans = {}
  for r = 1, #lines do
    if r > 1 then spans[#spans + 1] = { "\n" } end
    local line = lines[r]
    local pos = 0
    for _, seg in ipairs(runs[r]) do
      local s, e, hl = seg[1], seg[2], seg[3]
      if s > pos then
        spans[#spans + 1] = { line:sub(pos + 1, s) }
      end
      spans[#spans + 1] = { line:sub(s + 1, e), hl = hl }
      pos = e
    end
    if pos < #line then
      spans[#spans + 1] = { line:sub(pos + 1) }
    end
  end
  return spans
end

-- 挂载到 snacks.dashboard 的 item.render：起轻量浮层 + 定时器做实时 3D 旋转
local anim_ns = vim.api.nvim_create_namespace("c7c_dashboard_logo3d")
local anim_enabled = true

function M.toggle_anim()
  anim_enabled = not anim_enabled
  return anim_enabled
end

function M.is_anim_enabled()
  return anim_enabled
end

function M.attach(dashboard, pos)
  if not (dashboard and dashboard.win and vim.api.nvim_win_is_valid(dashboard.win)) then
    return
  end

  local closed = false
  local win, buf, timer
  local angle = 0.25

  local function cleanup()
    if closed then return end
    closed = true
    if timer then
      pcall(function()
        timer:stop()
        timer:close()
      end)
      timer = nil
    end
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    win = nil
    if buf and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    buf = nil
  end

  dashboard.on("UpdatePre", vim.schedule_wrap(cleanup), dashboard.augroup)
  dashboard.on("Closed", vim.schedule_wrap(cleanup), dashboard.augroup)

  -- 在 render_buf 将行写入 dashboard.buf 之后再挂浮层，确保 bufpos 精确对齐
  vim.schedule(function()
    if closed then return end
    if not (dashboard.win and vim.api.nvim_win_is_valid(dashboard.win)
        and dashboard.buf and vim.api.nvim_buf_is_valid(dashboard.buf)) then
      return
    end

    buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].buflisted = false
    vim.bo[buf].filetype = "snacks_dashboard"
    vim.bo[buf].swapfile = false
    vim.bo[buf].undofile = false

    local line_count = vim.api.nvim_buf_line_count(dashboard.buf)
    local anchor_row = math.max(0, math.min(line_count - 1, pos[1] - 1))
    local anchor_col = math.max(0, pos[2] + 1)
    local dash_cfg = vim.api.nvim_win_get_config(dashboard.win)
    local zindex = (dash_cfg.relative ~= "" and (dash_cfg.zindex or 10) + 1) or 1

    local ok_win, opened_win = pcall(vim.api.nvim_open_win, buf, false, {
      relative = "win",
      win = dashboard.win,
      bufpos = { anchor_row, anchor_col },
      row = 0,
      col = 0,
      width = M.WIDTH,
      height = M.HEIGHT,
      focusable = false,
      noautocmd = true,
      style = "minimal",
      border = "none",
      zindex = zindex,
    })
    if not ok_win then
      cleanup()
      return
    end
    win = opened_win

    pcall(function()
      vim.wo[win].winhighlight = "Normal:SnacksDashboardNormal,NormalFloat:SnacksDashboardNormal"
      vim.wo[win].wrap = false
      vim.wo[win].cursorline = false
      vim.wo[win].number = false
      vim.wo[win].relativenumber = false
      vim.wo[win].signcolumn = "no"
      vim.wo[win].statuscolumn = ""
      vim.wo[win].winbar = ""
    end)

    local hidden = false

    local function should_show()
      if closed then return false end
      if not (win and vim.api.nvim_win_is_valid(win)
          and buf and vim.api.nvim_buf_is_valid(buf)
          and dashboard.win and vim.api.nvim_win_is_valid(dashboard.win)
          and dashboard.buf and vim.api.nvim_buf_is_valid(dashboard.buf)) then
        return false
      end
      if vim.api.nvim_get_current_win() ~= dashboard.win then
        return false
      end
      if vim.api.nvim_win_get_buf(dashboard.win) ~= dashboard.buf then
        return false
      end
      -- 只要有任意其他浮窗（Telescope / ProjectMgr / Lazy / which-key 等）打开，立刻隐藏并停绘
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if w ~= win and w ~= dashboard.win then
          local cfg = vim.api.nvim_win_get_config(w)
          if cfg and cfg.relative ~= "" and not cfg.hide then
            return false
          end
        end
      end
      return true
    end

    local function set_hidden(flag)
      if hidden == flag or not (win and vim.api.nvim_win_is_valid(win)) then return end
      hidden = flag
      pcall(vim.api.nvim_win_set_config, win, { hide = flag })
    end

    local function draw()
      if closed then return end
      if not (win and vim.api.nvim_win_is_valid(win)
          and buf and vim.api.nvim_buf_is_valid(buf)
          and dashboard.win and vim.api.nvim_win_is_valid(dashboard.win)) then
        cleanup()
        return
      end

      if not should_show() then
        set_hidden(true)
        return
      end
      set_hidden(false)

      local pitch = 0.11 * math.sin(angle * 2.0)
      local lines, runs = M.render_frame(angle, pitch, M.WIDTH, M.HEIGHT)

      vim.bo[buf].modifiable = true
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.bo[buf].modifiable = false

      vim.api.nvim_buf_clear_namespace(buf, anim_ns, 0, -1)
      for r = 1, #runs do
        for _, seg in ipairs(runs[r]) do
          vim.api.nvim_buf_set_extmark(buf, anim_ns, r - 1, seg[1], {
            end_col = seg[2],
            hl_group = seg[3],
          })
        end
      end

      if anim_enabled then
        angle = (angle + 0.065) % (math.pi * 2)
      end
    end

    -- 焦点离开看板或弹出任意浮窗时，不等下一帧定时器，立即隐藏浮层
    vim.api.nvim_create_autocmd({ "WinNew", "WinEnter", "WinLeave", "WinClosed", "BufLeave" }, {
      group = dashboard.augroup,
      callback = vim.schedule_wrap(function()
        if closed then return end
        set_hidden(not should_show())
      end),
    })

    draw()

    timer = uv.new_timer()
    if timer then
      timer:start(60, 60, vim.schedule_wrap(draw))
    end
  end)
end

return M
