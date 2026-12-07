# nvim-livesync

让 Neovim 与 Obsidian Self-hosted LiveSync 共用同一个 CouchDB 数据库。

当前版本针对 Obsidian Self-hosted LiveSync `1.0.38`，固定使用其对应的
`@vrtmrz/livesync-commonlib@0.1.42`。文件加密、路径混淆、分块、压缩和文档
ID 派生均交给官方库处理，不自行猜测数据库格式。

协议实现参考 [Self-hosted LiveSync](https://github.com/vrtmrz/obsidian-livesync)、
[livesync-commonlib](https://github.com/vrtmrz/livesync-commonlib) 和官方
[LiveSync Bridge](https://github.com/vrtmrz/livesync-bridge)。

## 已实现

- 本地文件新增、修改、删除实时推送；CouchDB 远端变化实时拉取。
- 文本和二进制文件。
- 直接读取 Obsidian 插件的加密 `data.json`，Lua 配置中无需保存 CouchDB 密码或
  vault 加密口令。
- 离线双改、首次内容不一致、Neovim 未保存缓冲区均生成冲突副本，不静默覆盖。
- 默认排除 `.obsidian`、`.git`、`.trash` 和 `.nvim-livesync`。
- 空数据库默认拒绝初始化，防止误连错库。
- 远端删除默认先备份到 `state_dir/trash/`，再从 vault 移除。
- `:LiveSyncDiff` 提供本地/远端差异面板、文本预览和逐文件方向选择。
- 已删除记录只读取元数据，不依赖可能已回收的正文分块；单篇未删除笔记读取失败时
  单独跳过，不中止整个同步，也不会把读取失败当作删除或空内容。

冲突副本保存在 `state_dir/conflicts/`，原文件保持不变。

## 要求

- Neovim 0.11 或更高版本。
- Node.js 20.18.1 或更高版本。
- CouchDB 模式的 Self-hosted LiveSync；不支持 Object Storage 和 P2P 模式。

## 安装

项目目录先安装固定版本依赖：

```powershell
cd C:\Users\Administrator\nvim-livesync
npm ci --omit=dev
```

lazy.nvim 本地插件配置示例：

```lua
return {
  dir = vim.fn.expand("~/nvim-livesync"),
  name = "nvim-livesync",
  main = "nvim_livesync",
  lazy = false,
  build = "npm ci --omit=dev",
  opts = {
    auto_start = false,
    vault_path = "E:/笔记/笔记",
    state_dir = vim.fn.expand("~/nvim-livesync-state/living"),
    connection = {
      source = "obsidian_data",
      data_path = "E:/笔记/笔记/.obsidian/plugins/obsidian-livesync/data.json",
      -- 仅在本机 DNS/CDN 节点不可达时临时使用：
      resolve_ip = "192.0.2.1",
    },
    sync = {
      remote_delete = "trash", -- 改成 "delete" 才会永久删除本地文件
    },
  },
}
```

`database_override` 留空时使用 Obsidian 配置中的同一个数据库。调试时可设为隔离库，
例如 `living_nvim_dev`；只有隔离空库才应设置 `allow_initialize_empty = true`。
`state_dir` 建议放在 vault 外，避免 Obsidian 把状态、冲突或回收副本再次同步。

## 首次使用

建议先保持 `auto_start = false`：

1. 执行 `:LiveSyncStart`。
2. 执行 `:LiveSyncDoctor`，确认数据库、加密与路径混淆状态。
3. 新建一份测试笔记，在 Obsidian 和 Neovim 两端分别修改验证。
4. 用 `:LiveSyncStatus` 查看统计，用 `:LiveSyncDiff` 比较本地与远端版本。

验证稳定后可把 `auto_start` 改为 `true`。首次同步采用安全策略：两端同路径但内容不同
时只生成冲突副本，不选择任一方覆盖。

启动时会完整扫描两端文件，大库可能需要较长时间。`:LiveSyncStatus` 中的
`scanning_local` / `scanning_remote` 是扫描阶段，`syncing` 会显示当前进度，
进入 `watching` 才表示实时同步已就绪。`:LiveSyncStop` 可以取消启动。

如出现 `skipped unreadable remote document`，可在 `:LiveSyncStatus` 的 `unreadable`
和 `unreadable_paths` 查看被跳过的文件。其本地文件与同步基线不会改动；远端内容
恢复后可运行 `:LiveSyncNow` 重试。强制推送/拉取也不会覆盖无法读取的远端文件。

同一台机器、同一个本地 vault 上，不要同时运行 Obsidian LiveSync 和本插件的同步引擎；
这会让两个客户端同时响应同一文件事件。此时请关闭 Obsidian，或临时停止其中一个同步
引擎。不同机器上的 Obsidian 与 Neovim 正是本插件支持的正常场景。

## 命令

| 命令 | 作用 |
| --- | --- |
| `:LiveSyncStart` | 连接并开始双向监听 |
| `:LiveSyncStop` | 保存状态并停止 bridge |
| `:LiveSyncNow` | 立即进行一次完整对账 |
| `:LiveSyncDiff` | 打开版本比对窗口。选中笔记即并排显示两端内容，按 `u` 上传或 `d` 下载，再按回车确认 |
| `:LiveSyncStatus` | 查看连接状态与计数 |
| `:LiveSyncDoctor` | 查看不含密钥的远端诊断信息 |
| `:LiveSyncPush[!]` | 推送当前文件；`!` 明确用本地解决冲突 |
| `:LiveSyncPull[!]` | 拉取当前文件；`!` 明确用远端解决冲突 |
| `:LiveSyncConflicts` | 在 quickfix 中打开冲突列表 |

也可运行 `:checkhealth nvim_livesync` 检查 Node、依赖、vault 和 Obsidian 配置文件。

## 空格快捷键

本机配置及 `examples/lazy.lua` 已提供以下普通模式快捷键（`<leader>` 为空格）：

| 按键（依次按） | 操作 |
| --- | --- |
| 空格 `n s` | 启动同步 |
| 空格 `n x` | 停止同步 |
| 空格 `n n` | 立即同步整个笔记库 |
| 空格 `n i` | 查看状态 |
| 空格 `n p` | 打开本地与远端差异面板 |
| 空格 `n h` | 连接诊断 |

空格 `n p` 可直接打开比较窗口，即使实时同步尚未启动。用 `/` 按路径筛选，
用 `j/k` 选笔记，`Tab` 切换到正文滚动查看，`r` 重新扫描，`q` 关闭。

本机 which-key 菜单显示“笔记同步”，按空格 `n` 稍等即可看到全部操作；
空格 `t` 的快捷键备忘面板也已更新。快捷键不执行强制覆盖，也不会自动保存未保存内容。
移植配置时可用 `require("which-key").add({ { "<leader>n", group = "笔记同步" } })`
注册分组名。插件本身不强制设置 leader 或全局按键，绑定由 lazy.nvim 配置控制。

## 安全设计

- bridge 的 stdout 只传 JSON 协议；第三方库日志被隔离到 stderr。
- 连接密钥只在 Node bridge 内存中解密，不回传给 Neovim。
- 远端写入前核对已知 revision 和内容哈希。
- 远端删除默认保留可恢复副本。
- 未保存缓冲区会在首次同步前登记，远端写入不会覆盖它。
- 强制推送/拉取都不会绕过未保存缓冲区保护；请先保存或放弃缓冲区修改。
- 差异面板的覆盖操作会再次确认；文本预览仅支持 UTF-8 且不超过 256 KiB 的文件。
- 远端路径必须通过相对路径和 include/exclude 检查，符号链接不会被扫描。

## 开发验证

```powershell
npm run check
npm test
npm run test:lua
```

线上 smoke test 应只使用名称以 `_nvim_dev` 结尾的隔离数据库，测试工具会拒绝其他
数据库名。设置 `NVIM_LIVESYNC_SMOKE_DATABASE`、`NVIM_LIVESYNC_SMOKE_VAULT`、
`NVIM_LIVESYNC_SMOKE_DATA` 和可选的 `NVIM_LIVESYNC_SMOKE_RESOLVE_IP` 后执行
`npm run test:live`。

## 当前限制

- 与底层 DirectFileManipulator 的默认规则一致，不同步笔记库根目录以 `.` 开头的文件或目录（例如 `.env.obf`、`.obsidian/`）；这些路径会在扫描、监听和手动推拉时跳过，本地文件保留。
- 冲突会保留双方副本，但不做 Markdown 自动合并。
- 与其他 LiveSync 版本的兼容性需按其锁定的 `livesync-commonlib` 版本重新验证。
- `resolve_ip` 是 DNS/CDN 故障的临时绕行方案；CDN 地址可能变化，长期应修复域名解析。
