-- Run with: nvim --headless -u NONE -l tests/html-render.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local hr = require("config.html_render")
hr.apply_highlights()

local function to_plain(lines)
  local out = {}
  for i, segs in ipairs(lines) do
    local s = {}
    for _, seg in ipairs(segs) do s[#s + 1] = seg[1] end
    out[i] = table.concat(s)
  end
  return out
end

-- 1. 复现用户截图里的纯 HTML 表格
local table_html = [[
<table border="1" cellspacing="0">
  <tr>
    <td>Header 1</td>
    <td>Header 2</td>
  </tr>
  <tr>
    <td>row 1,cell 1</td>
    <td>row 1,cell 2</td>
  </tr>
  <tr>
    <td>row 2,cell 1</td>
    <td>row 2,cell 2</td>
  </tr>
</table>
]]

local tbl_lines = to_plain(hr.render(table_html))
assert(#tbl_lines == 7, "expected 7 lines for 3-row bordered table, got " .. #tbl_lines)
assert(tbl_lines[1]:find("┌", 1, true) and tbl_lines[1]:find("┬", 1, true) and tbl_lines[1]:find("┐", 1, true))
assert(tbl_lines[2]:find("Header 1", 1, true) and tbl_lines[2]:find("Header 2", 1, true))
assert(tbl_lines[4]:find("row 1,cell 1", 1, true) and tbl_lines[4]:find("row 1,cell 2", 1, true))
assert(tbl_lines[7]:find("└", 1, true) and tbl_lines[7]:find("┴", 1, true) and tbl_lines[7]:find("┘", 1, true))

-- 每行显示宽度严格一致（表格边框对齐）
local w0 = vim.fn.strdisplaywidth(tbl_lines[1])
for i, l in ipairs(tbl_lines) do
  assert(vim.fn.strdisplaywidth(l) == w0, ("table row %d width mismatch: %d vs %d -> %s"):format(i, vim.fn.strdisplaywidth(l), w0, l))
end

-- 2. 测试 colspan / rowspan / caption / 中文宽字符对齐
local complex_table = [[
<table border="1">
  <caption>课程表</caption>
  <thead><tr><th colspan="2">上午</th></tr></thead>
  <tbody>
    <tr><td rowspan="2">语文</td><td>数学</td></tr>
    <tr><td>英语</td></tr>
  </tbody>
</table>
]]
local c_lines = to_plain(hr.render(complex_table))
assert(c_lines[1]:find("课程表", 1, true))
local cw = vim.fn.strdisplaywidth(c_lines[2])
for i = 2, #c_lines do
  assert(vim.fn.strdisplaywidth(c_lines[i]) == cw, ("complex table line %d misaligned: %s"):format(i, c_lines[i]))
end

-- 3. 测试 details / 列表 / 表单控件 / 进度条 / 视频 / 实体解码
local rich_html = [[
<h2>章节 &amp; 控件</h2>
<details><summary>展开详情</summary><p>内部说明 &lt;div&gt;</p></details>
<ul><li>第一项</li><li>第二项</li></ul>
<form><input type="checkbox" checked> 同意 <button>提交</button> <progress value="50" max="100"></progress></form>
<video src="demo.mp4" controls></video>
]]
local r_lines = to_plain(hr.render(rich_html))
local joined = table.concat(r_lines, "\n")
assert(joined:find("章节 & 控件", 1, true), "entity decoding failed")
assert(joined:find("展开详情", 1, true) and joined:find("内部说明 <div>", 1, true), "details failed")
assert(joined:find("● 第一项", 1, true), "list failed")
assert(joined:find("☑", 1, true) and joined:find("提交", 1, true) and joined:find("50%", 1, true), "form/progress failed")
assert(joined:find("Video", 1, true) and joined:find("demo.mp4", 1, true), "video failed")

-- 4. 测试动态颜色解析
assert(hr.normalize_color("red") == "#f38ba8")
assert(hr.normalize_color("#0f8") == "#00ff88")
assert(hr.normalize_color("rgb(12, 34, 56)") == "#0c2238")

print("OK: all html_render unit tests passed")
for _, l in ipairs(tbl_lines) do print(l) end
