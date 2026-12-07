-- Only presentation is translated. Protocol/state keys stay stable for the bridge.
local M = {}

local phases = {
  reviewing = "手动比较中",
  stopped = "已停止", starting = "正在启动", connecting = "正在连接数据库",
  scanning_local = "正在扫描本地文件", scanning_remote = "正在扫描远端记录",
  syncing = "正在对账同步", watching = "实时同步中", stopping = "正在停止", error = "发生错误",
}

local messages = {
  ["versions changed; refresh the comparison"] = "版本已变化，请按 r 刷新并重新比较",
  ["preview supports UTF-8 files up to 256 KiB"] = "仅支持预览 256 KiB 以内的 UTF-8 文本",
  ["remote document is unreadable"] = "远端版本暂时无法读取",
  ["fetch failed"] = "连接失败，请检查网络、数据库地址和临时 DNS 设置",
  ["bridge is not running"] = "同步后台尚未运行，请先启动同步",
  ["bridge exited before replying"] = "同步后台在回复前退出",
  ["bridge is already configured"] = "同步后台已经配置",
  ["bridge error"] = "同步后台发生错误",
  ["already running"] = "同步已经在运行",
  ["a document was skipped"] = "已跳过一篇无法读取的笔记",
  ["no conflicts"] = "当前没有同步冲突",
  ["current buffer is outside the configured vault"] = "当前文件不在配置的笔记库内",
  ["vault_path is required"] = "请配置笔记库路径 vault_path",
  ["connection.data_path is required for obsidian_data"] = "请配置 Obsidian 设置文件路径 connection.data_path",
  ["connection.source must be obsidian_data or explicit"] = "连接来源 connection.source 必须为 obsidian_data 或 explicit",
  ["sync.initial currently supports only 'safe'"] = "首次同步策略 sync.initial 目前只支持 safe（安全模式）",
  ["sync.remote_delete must be 'trash' or 'delete'"] = "删除策略 sync.remote_delete 必须为 trash（备份后删除）或 delete（直接删除）",
  ["call require('nvim_livesync').setup({...}) first"] = "请先调用 require('nvim_livesync').setup({...}) 配置插件",
  ["bridge/cli.mjs was not found on runtimepath"] = "插件目录中未找到同步后台 bridge/cli.mjs",
  ["buffer has unsaved changes"] = "编辑缓冲区中有未保存的修改",
  ["buffer has unsaved changes; save before pushing"] = "编辑缓冲区中有未保存的修改，请先保存再推送",
  ["remote deletion conflicts with unsaved buffer"] = "远端删除与本地未保存的修改冲突",
  ["remote changed while local file was deleted"] = "本地文件删除期间，远端内容发生了变化",
  ["local and remote both exist without a shared baseline"] = "两端都有此文件，但尚无共同的同步基线",
  ["local and remote changed concurrently"] = "本地和远端同时发生了修改",
  ["remote file was deleted"] = "远端文件已删除",
  ["remote changed during local write"] = "推送期间远端内容发生了变化",
  ["remote deletion conflicts with local changes"] = "远端删除与本地修改冲突",
  ["remote change conflicts with local changes"] = "远端修改与本地修改冲突",
  ["initial local and remote contents differ"] = "首次同步时两端内容不同",
  ["local and remote changed while offline"] = "离线期间本地和远端都发生了修改",
  ["state does not match either side"] = "同步基线与两端内容不一致",
  ["remote deletion conflicts with offline local change"] = "远端删除与离线期间的本地修改冲突",
  ["local deletion conflicts with remote change"] = "本地删除与远端修改冲突",
}

local prefixes = {
  { "Corrupted document: ", "无法读取远端笔记：" },
  { "vault_path is not a directory: ", "笔记库路径不是有效目录：" },
  { "Obsidian LiveSync data.json is not readable: ", "无法读取 Obsidian 同步设置：" },
  { "bridge exited with code ", "同步后台已退出，退出码：" },
  { "CouchDB database probe failed with HTTP ", "数据库连接检查失败，HTTP 状态码：" },
  { "remote delete failed for ", "远端删除失败：" },
  { "symbolic links are not synchronised: ", "不会同步符号链接：" },
  { "connection.resolve_ip is not a valid IP address: ", "临时 DNS 地址 resolve_ip 无效：" },
}

function M.message(value)
  local text = tostring(value or "")
  if messages[text] then return messages[text] end
  for _, pair in ipairs(prefixes) do
    if text:sub(1, #pair[1]) == pair[1] then return pair[2] .. text:sub(#pair[1] + 1) end
  end
  local path, reason = text:match("^skipped unreadable remote document: (.*); local file preserved %((.*)%)$")
  if path then return "已跳过无法读取的远端笔记，本地文件保持不变：" .. path .. "\n原因：" .. M.message(reason) end
  -- Unknown upstream errors are retained verbatim for troubleshooting.
  return text
end

function M.status(status)
  status = status or {}
  local lines = { "同步状态：" .. (phases[status.phase] or status.phase or "未知") }
  local function field(key, label, suffix)
    if status[key] ~= nil then lines[#lines + 1] = label .. "：" .. tostring(status[key]) .. (suffix or "") end
  end
  field("database", "数据库")
  field("scanned_local", "本地已扫描", " 个文件")
  field("scanned_remote", "远端已扫描", " 条记录")
  if status.phase == "scanning_local" or status.phase == "scanning_remote" then
    lines[#lines + 1] = "扫描数不代表已完成同步数；扫描结束后开始对账。"
  elseif status.phase == "syncing" and status.current and status.total then
    local percent = status.total > 0 and math.floor(status.current * 100 / status.total) or 100
    lines[#lines + 1] = ("对账进度：%d / %d（%d%%）"):format(status.current, status.total, percent)
  end
  field("pushed", "本次已推送")
  field("pulled", "本次已拉取")
  field("conflicts", "本次冲突")
  field("unreadable", "暂时无法读取")
  if status.unreadable_paths and #status.unreadable_paths > 0 then
    lines[#lines + 1] = "未读取文件：\n  " .. table.concat(status.unreadable_paths, "\n  ")
  end
  if status.last_error then lines[#lines + 1] = "最近错误：" .. M.message(status.last_error) end
  if status.last_warning then lines[#lines + 1] = "最近提醒：" .. M.message(status.last_warning) end
  field("conflicts_dir", "冲突副本目录")
  return table.concat(lines, "\n")
end

function M.doctor(info)
  local function yes(value) return value and "是" or "否" end
  return table.concat({
    "数据库连接：" .. (info.connected and "正常" or "未连接"),
    "数据库：" .. tostring(info.database or "未知"),
    "数据库文档数（包含分块等记录）：" .. tostring(info.doc_count or "未知"),
    "已启用加密：" .. yes(info.encrypted),
    "已启用路径混淆：" .. yes(info.path_obfuscation),
    "协议版本：" .. tostring(info.version or "未知"),
    "路径标识派生版本：" .. tostring(info.id_derivation_version or 0),
    "同步协调记录存在：" .. yes(info.milestone_present),
    "数据库更新序号：" .. tostring(info.update_seq or "未知"),
    "已用协议功能：" .. (#(info.used_features or {}) > 0 and table.concat(info.used_features, "、") or "无"),
  }, "\n")
end

function M.outcome(value)
  return ({ pushed = "已推送", pulled = "已拉取", unchanged = "内容一致，无需修改",
    conflict = "发现冲突，已保留副本", skipped = "已跳过，文件保持不变",
    ignored = "不在同步范围内", complete = "完成" })[value] or value or "完成"
end

return M
