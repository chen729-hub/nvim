-- Run with: nvim --headless -u NONE -l tests/dashboard.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local stats = require("config.dashboard_stats")
local dashboard = require("config.dashboard")

-- 1. 测试 GitHub Contributions HTML 解析
local sample_html = [[
<h2 tabindex="-1" id="js-contribution-activity-description" class="f4">
  42
  contributions
  in the last year
</h2>
<td data-date="2026-12-03" id="c-1" data-level="1" class="ContributionCalendar-day"></td>
<tool-tip for="c-1">1 contribution on December 3rd.</tool-tip>
<td data-date="2026-12-04" id="c-2" data-level="3" class="ContributionCalendar-day"></td>
<tool-tip for="c-2">5 contributions on December 4th.</tool-tip>
<td data-date="2026-12-05" id="c-3" data-level="0" class="ContributionCalendar-day"></td>
<tool-tip for="c-3">No contributions on December 5th.</tool-tip>
]]

local parsed, err = stats.parse_github_html(sample_html)
assert(parsed, "parse_github_html failed: " .. tostring(err))
assert(parsed.total_year == 42, "expected total_year 42, got " .. tostring(parsed.total_year))
assert(#parsed.days == 3, "expected 3 days, got " .. #parsed.days)
assert(parsed.days[1].date == "2026-12-03" and parsed.days[1].count == 1 and parsed.days[1].level == 1)
assert(parsed.days[2].date == "2026-12-04" and parsed.days[2].count == 5 and parsed.days[2].level == 3)
assert(parsed.days[3].date == "2026-12-05" and parsed.days[3].count == 0 and parsed.days[3].level == 0)

-- 2. 测试指标计算（连续天数允许今天 0 时从昨天算起）
local m = stats.compute_metrics(parsed.days, { today = "2026-12-05", weeks = 25, total_year = 42 })
assert(m.total_year == 42)
assert(m.current_streak == 2, "expected current_streak 2, got " .. tostring(m.current_streak))
assert(m.longest_streak == 2, "expected longest_streak 2, got " .. tostring(m.longest_streak))
assert(m.active_days == 2)
assert(m.best_day.count == 5 and m.best_day.date == "2026-12-04")
assert(#m.weekly_totals == 12, "expected 12 weekly totals, got " .. #m.weekly_totals)
assert(#m.grid == 7 and #m.grid[1] == 25)

-- 3. 测试卡片每一行的精确显示宽度（严格等于 PANE_WIDTH = 58）
local function assert_card_widths(name, card)
  local lines = {}
  local cur = ""
  for _, sp in ipairs(card.text) do
    if sp[1] == "\n" then
      lines[#lines + 1] = cur
      cur = ""
    else
      cur = cur .. sp[1]
    end
  end
  if cur ~= "" then lines[#lines + 1] = cur end
  assert(#lines >= 3, name .. " too short")
  for idx, line in ipairs(lines) do
    local w = vim.api.nvim_strwidth(line)
    assert(w == dashboard._PANE_WIDTH,
      ("%s line %d width mismatch: got %d, want %d -> %s"):format(name, idx, w, dashboard._PANE_WIDTH, line))
  end
end

assert_card_widths("heatmap", dashboard._build_heatmap_card())
assert_card_widths("activity", dashboard._build_activity_card())
assert_card_widths("workspace", dashboard._build_workspace_card())

-- 4. 测试 3D 旋转 ASCII C7CVIM 标题帧尺寸与动态变化
local logo3d = require("config.dashboard_logo3d")
local f0, r0 = logo3d.render_frame(0.0, 0.0)
local f1, r1 = logo3d.render_frame(0.4, 0.08)
assert(#f0 == logo3d.HEIGHT and #f1 == logo3d.HEIGHT, "unexpected 3D frame height")
for i = 1, logo3d.HEIGHT do
  assert(vim.api.nvim_strwidth(f0[i]) == logo3d.WIDTH, "frame 0 width mismatch at row " .. i)
  assert(vim.api.nvim_strwidth(f1[i]) == logo3d.WIDTH, "frame 1 width mismatch at row " .. i)
end
assert(table.concat(f0, "\n") ~= table.concat(f1, "\n"), "3D frames should differ across rotation angles")
assert(#r0 > 0 and #r1 > 0, "expected highlight runs on 3D frames")

print("OK: all dashboard unit tests passed")
