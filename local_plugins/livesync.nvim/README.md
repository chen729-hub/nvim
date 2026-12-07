# livesync.nvim

Neovim 的 Self-hosted LiveSync 前端。用官方 CLI 同步本地笔记目录与 CouchDB，和 Obsidian 的 Self-hosted LiveSync 共享文件格式、分块、加密及同步核心。

当前是可测试的第一版：编辑器前端和本地配置工具可独立测试；真实的 Obsidian ↔ CouchDB ↔ Neovim 互通仍须安装官方引擎并连接测试库验收。模拟 CLI 测试不代表真实同步测试通过。

## 架构

```mermaid
flowchart LR
  N[Neovim 插件] -->|进程控制、状态、日志| C[官方 LiveSync CLI]
  C <-->|监视、写入文件| V[本地 Vault]
  C <--> P[独立 PouchDB 状态目录]
  P <-->|官方复制与加密实现| D[CouchDB]
  D <--> O[Obsidian Self-hosted LiveSync]
```

Lua 不自行生成 CouchDB Metadata/Chunks，也不重新实现笔记加密。引擎固定到官方 `1.0.43`、提交 `f00d09e91e884f8daaa7515d1ffec328946c6bc7`，该版本锁定 Commonlib `0.2.2`。

## 安装引擎

需要 Neovim 0.10+、Node.js 22.12+、npm、Git、curl，以及编译引擎原生依赖需要的构建工具。

```sh
cd ~/tools/livesync.nvim
bash scripts/install-engine.sh --plan
bash scripts/install-engine.sh
```

脚本下载固定提交、执行 `npm ci`、构建 CLI workspace 并检查 `--help`。成功后入口位于
`~/.local/share/nvim/livesync.nvim/engine/bin/livesync-cli`。安装不会启动同步、创建远端数据库或安装后台服务。
它保留完整上游代码、构建产物及运行依赖，不仅复制 `index.cjs`。

## 导入设置

从已有 Obsidian Vault 导入完整设置，不能只填写 CouchDB 密码并猜测加密选项。

```sh
node scripts/prepare-settings.mjs \
  --source '/path/to/vault/.obsidian/plugins/obsidian-livesync/data.json' \
  --output "$HOME/.config/livesync.nvim/settings.json"
```

工具保持原文件不变，新文件使用 `0600` 权限，目标已存在时拒绝覆盖。连接密码、笔记加密口令和配置加密口令是不同的东西。
当前导入器支持明文配置和 `%$` 格式的配置加密；默认配置加密可自动解开，自定义配置口令从 `LIVESYNC_CONFIG_PASSPHRASE` 环境变量读取。
解密仅针对配置包装，内容加密仍由官方引擎处理。暂不导入 `idDerivationVersion=1` 的配置，避免生成不能被上游校验通过的 ID 密钥设置。

导入保留既有加密、路径混淆、大小写、hash 和 chunk 参数；缺少的新标识设置采用旧库兼容值，不生成新 ID 密钥或启用 NFC 路径迁移。
运行策略开启双向 LiveSync，关闭 P2P、隐藏文件同步和自动选择较新冲突版本。私有设置应放在笔记目录和插件 Git 仓库外。

## Neovim 配置

先使用空的独立测试目录，不要把本机现有 Obsidian Vault 同时交给两个文件监视器。

```lua
{
  dir = vim.fn.expand("~/tools/livesync.nvim"),
  name = "livesync.nvim",
  cmd = {
    "LiveSyncStart", "LiveSyncStop", "LiveSyncStatus",
    "LiveSyncLog", "LiveSyncCheck", "LiveSyncInfo",
  },
  opts = {
    cli = { vim.fn.stdpath("data") .. "/livesync.nvim/engine/bin/livesync-cli" },
    vault = vim.fn.stdpath("data") .. "/livesync.nvim/test-vault",
    database_dir = vim.fn.stdpath("data") .. "/livesync.nvim/state",
    settings_file = vim.fn.stdpath("config") .. "/../livesync.nvim/settings.json",
    autostart = false,
  },
}
```

`vault` 必须事先创建。数据库状态和私有设置不得放进被同步的目录；不要让多个实例共用同一份 PouchDB 状态。
异常退出可能留下状态目录里的 `.nvim-livesync.lock`；确认旧 CLI 已退出后才可手动移除，插件不会自动抢占锁。

| 命令 | 行为 |
| --- | --- |
| `:LiveSyncCheck` | 严格只读检查 HTTPS、登录身份和数据库访问；不启动引擎 |
| `:LiveSyncStart` | 启动官方 daemon，持续双向同步已保存的文件 |
| `:LiveSyncStop` | 停止同步，并关闭本次自动恢复 |
| `:LiveSyncStatus` | 查看本地进程状态；“运行”不代表已追平远端 |
| `:LiveSyncLog` | 查看经过脱敏的有界内存日志 |
| `:LiveSyncInfo` | daemon 停止后，查看当前笔记在本地数据库里的版本信息 |
| `:checkhealth livesync` | 检查依赖、路径及配置；不连接远端 |

可单独运行只读探测：`node scripts/probe.mjs --settings /path/to/settings.json`。
探测只使用 GET，拒绝跳转，验证 TLS，不在参数、输出或错误中显示密码，也不自动创建不存在的数据库。

## 编辑和冲突

有未保存的 Vault buffer 时拒绝启动。开始编辑时暂停同步进程，保存所有修改后恢复；显式停止后不会自动恢复。
远端文件更新只刷新干净 buffer。保存前检查磁盘内容是否偏离 buffer 的基线；发现变化时拒绝直接覆盖，让用户先另存或合并。
这是一层编辑保护，不是与外部进程共享的事务锁，不能保证停止信号与已经在途的磁盘写入之间完全没有竞态。

PouchDB/LiveSync 保留及检测远端修订冲突。第一版提供版本检查，复杂冲突可在 Obsidian 中处理；尚未提供 Neovim 三方合并界面。
不会把 `fetch`/`rebuild` 当普通同步，也不暴露数据库重建或自动解锁命令。

官方 `sync` 只复制数据库，不扫描和回写笔记，所以本插件用 daemon 完成文件双向同步。离线删除并非都能由上游 `mirror` 推断；删除、重命名和多端冲突需要真实互通测试。
官方 daemon 会在运行时跳过一部分配置不匹配检查，因此同一套加密、路径和分块参数的导入与互通验收不能省略。

## 测试

```sh
make check
make test
```

本地测试覆盖配置解密失败、参数保留、私有文件创建、只读 HTTP 语义、进程生命周期、未保存内容保护、磁盘覆盖保护和日志脱敏。
HTTP 与 CLI 使用测试替身，不会上传笔记。真实验收应在专用测试库中验证：中文路径、双向新增/修改、二进制附件、加密内容、断网恢复、删除/重命名及两端并发编辑。

上游参考：[CLI 说明](https://github.com/vrtmrz/obsidian-livesync/blob/1.0.43/src/apps/cli/README.md)、[Self-hosted LiveSync](https://github.com/vrtmrz/obsidian-livesync)、[Commonlib](https://github.com/vrtmrz/livesync-commonlib)。
