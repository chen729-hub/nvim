-- Run with: nvim --headless -u NONE -l tests/ai-panel.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

vim.o.columns = 160
vim.o.lines = 42
vim.cmd("redraw")

-- 用轻量假 toggleterm 模拟 Terminal 行为（专注校验真实 Neovim 窗口布局）
package.loaded["toggleterm.ui"] = {
  set_origin_window = function() end,
  hl_term = function() end,
}

package.loaded["toggleterm.terminal"] = {
  Terminal = {
    new = function(_, opts)
      local self = vim.tbl_extend("force", {}, opts)
      function self:spawn()
        self.bufnr = vim.api.nvim_create_buf(false, true)
      end
      function self:is_open()
        return self.window ~= nil
          and vim.api.nvim_win_is_valid(self.window)
          and vim.api.nvim_win_get_buf(self.window) == self.bufnr
      end
      function self:close()
        if self:is_open() then
          vim.api.nvim_win_close(self.window, true)
        end
        self.window = nil
      end
      return self
    end,
  },
}

local ai_panel = require("config.ai_panel")
local editor_win = vim.api.nvim_get_current_win()

local function check_column(expected_n)
  local wins = ai_panel._open_ai_windows()
  assert(#wins == expected_n, ("expected %d AI wins, got %d"):format(expected_n, #wins))

  local editor_w = vim.api.nvim_win_get_width(editor_win)
  local col0 = vim.api.nvim_win_get_position(wins[1].win)[2]
  -- 右侧 AI 栏始终紧贴编辑器右侧（不新增多余竖列）
  assert(col0 == editor_w + 1,
    ("AI column drifted: col0=%d, editor_w=%d"):format(col0, editor_w))

  local min_h, max_h = 1e9, 0
  for _, item in ipairs(wins) do
    local w = vim.api.nvim_win_get_width(item.win)
    local h = vim.api.nvim_win_get_height(item.win)
    local col = vim.api.nvim_win_get_position(item.win)[2]
    assert(w == ai_panel.WIDTH, ("AI %s width=%d, want %d"):format(item.name, w, ai_panel.WIDTH))
    assert(vim.wo[item.win].winfixwidth == true, "AI window must have winfixwidth=true")
    assert(vim.wo[item.win].number == false and vim.wo[item.win].relativenumber == false, "AI window must hide line numbers")
    assert(vim.wo[item.win].signcolumn == "no" and vim.wo[item.win].foldcolumn == "0", "AI window must hide sign/fold columns")
    assert(col == col0, ("AI %s not in same right column: col=%d vs %d"):format(item.name, col, col0))
    if h < min_h then min_h = h end
    if h > max_h then max_h = h end
  end
  assert(max_h - min_h <= 1,
    ("AI heights not evenly split for n=%d: min=%d max=%d"):format(expected_n, min_h, max_h))
  return min_h, max_h
end

-- 1 个 AI：右侧固定 56 列，占满高度
ai_panel.toggle("omp", { cmd = "omp" })
local h1_min, h1_max = check_column(1)

-- 2 个 AI：右侧仍固定 56 列，二等分高度
ai_panel.toggle("codex", { cmd = "codex" })
local h2_min, h2_max = check_column(2)
assert(h2_max < h1_min, "2 AI windows should split height")

-- 3 个 AI：右侧仍固定 56 列，三等分高度
ai_panel.toggle("antigravity", { cmd = "agy" })
local h3_min, h3_max = check_column(3)
assert(h3_max < h2_min, "3 AI windows should split height into thirds")

-- 关闭中间的 codex：剩余 2 个自动重新二等分
ai_panel.toggle("codex", { cmd = "codex" })
vim.wait(50)
check_column(2)

-- 再关闭 antigravity：剩余 1 个恢复全高且保持 56 列
ai_panel.toggle("antigravity", { cmd = "agy" })
vim.wait(50)
local h1_back = check_column(1)
assert(h1_back == h1_min, ("expected full height %d back, got %d"):format(h1_min, h1_back))

print(("OK: AI panel verified (w=%d, 1->h=%d, 2->h=%d..%d, 3->h=%d..%d)"):format(
  ai_panel.WIDTH, h1_min, h2_min, h2_max, h3_min, h3_max
))
