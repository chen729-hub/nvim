-- ~/.config/nvim/lua/plugins/coderun.lua
-- -------------------------------------------------------------------
-- 代码运行器：解释型语言和编译型语言走 bubblewrap 沙盒，
-- 编译型语言在沙盒里编译+运行，
-- shell 类不沙盒（用户脚本常需要系统交互）。
-- 沙盒网络由 <leader>c 后按 n 控制，默认开启。
--
-- 逃生通道（在文件里设置 vim 命令时也用得上）：
--   SANDBOX=0        完全关闭沙盒
--   SANDBOX_NET=1    保留网络（pip install / go mod tidy 等）

-- 沙盒脚本路径
local SANDBOX = vim.fn.stdpath("config") .. "/scripts/sandbox-run"

-- 保留包含当前文件的工作目录。从家目录或其他目录打开单文件时，
-- 切到文件目录，让 sandbox-run 挂载脚本所在目录。
local function run_directory()
  local cwd = vim.fn.getcwd()
  local dir = vim.fs.dirname(vim.fn.expand("%:p"))
  if dir and dir ~= "" and dir ~= cwd then
    if cwd == vim.env.HOME or cwd == "/" or not vim.startswith(dir, cwd .. "/") then
      return dir, "cd $dir && "
    end
  end
  return cwd, ""
end

local function sandboxed(command)
  return function()
    local cwd, prefix = run_directory()
    local cmd = command
    if type(command) == "function" then
      cmd = command(cwd)
    end
    local network = require("config.sandbox").network_enabled()
        and "SANDBOX_NET=1 " or "SANDBOX_NET=0 "
    return prefix .. network .. vim.fn.shellescape(SANDBOX) .. " " .. cmd
  end
end

return {
  "CRAG666/code_runner.nvim",
  config = function()
    require("code_runner").setup({
      mode = "float",
      focus = true,
      startinsert = false,
      float = {
        border = "rounded",
        width_ratio = 0.8,
        height_ratio = 0.6,
      },

      filetype = {
        -- ============================================================
        -- Python：检测项目本地 venv，没有就退回系统 python
        -- 网络由 <leader>c 后按 n 控制
        -- ============================================================
        python = sandboxed(function(cwd)
          local venv_python = nil

          local venv_paths = {
            cwd .. "/.venv/bin/python",
            cwd .. "/venv/bin/python",
            cwd .. "/env/bin/python",
            vim.env.HOME .. "/.venv/bin/python",
          }
          for _, p in ipairs(venv_paths) do
            if vim.fn.executable(p) == 1 then
              venv_python = p
              break
            end
          end

          local py = venv_python or "python3"
          return vim.fn.shellescape(py) .. " -u $file"
        end),

        -- ============================================================
        -- JavaScript / TypeScript / Deno / Lua / Ruby / PHP / Perl
        -- ============================================================
        -- $file 由 code_runner 在执行时替换并转义。
        javascript = sandboxed("node $file"),
        typescript = sandboxed("deno run $file"),
        lua        = sandboxed("lua $file"),
        ruby       = sandboxed("ruby $file"),
        php        = sandboxed("php $file"),
        perl       = sandboxed("perl $file"),

        -- ============================================================
        -- Go：go run 可能拉取模块，网络由代码菜单开关控制。
        -- 显式 GOPATH/GOCACHE/GOMODCACHE 绝对路径：沙盒把 HOME 改成 CWD，
        --   不写死 Go 会去 $CWD 建缓存 → 每次全量重编译 + 污染项目目录。
        go = sandboxed(function()
          local home = vim.env.HOME
          return "env " .. vim.fn.shellescape("GOPATH=" .. home .. "/go")
              .. " " .. vim.fn.shellescape("GOCACHE=" .. home .. "/.cache/go-build")
              .. " " .. vim.fn.shellescape("GOMODCACHE=" .. home .. "/go/pkg/mod")
              .. " go run $file"
        end),

        -- ============================================================
        -- C / C++：gcc / g++ 编译并运行，全程沙盒。
        -- 编译产物落沙盒 /tmp（tmpfs），不污染源码目录；
        -- ============================================================
        c = sandboxed("sh -c 'gcc \"$1\" -o /tmp/cr_c_out && /tmp/cr_c_out' sh $file"),
        cpp = sandboxed("sh -c 'g++ \"$1\" -o /tmp/cr_cpp_out && /tmp/cr_cpp_out' sh $file"),

        -- ============================================================
        -- Rust：智能区分 cargo 项目 / 单文件
        --   CWD 有 Cargo.toml → cargo run（可能下载依赖）
        --   否则              → rustc 单文件，产物落沙盒 /tmp 不污染项目目录
        -- 关键：沙盒把 HOME 改成 CWD，rustup/cargo 会找不到 ~/.rustup、
        --   ~/.cargo，必须显式 RUSTUP_HOME / CARGO_HOME 绝对路径，否则报
        --   "rustup could not choose a version"。
        -- $file / $end 是 code_runner 占位符：$file 运行时替换为当前文件；
        --   $end 替换为空、阻止 code_runner 在命令尾追加文件名。
        -- ============================================================
        rust = sandboxed(function(cwd)
          local home = vim.env.HOME
          local envp = "env " .. vim.fn.shellescape("RUSTUP_HOME=" .. home .. "/.rustup")
              .. " " .. vim.fn.shellescape("CARGO_HOME=" .. home .. "/.cargo")
          if vim.fn.filereadable(cwd .. "/Cargo.toml") == 1 then
            return envp .. " cargo run $end"
          end
          return envp .. " sh -c 'rustc \"$1\" -o /tmp/cr_rust_out && /tmp/cr_rust_out' sh $file"
        end),

        -- ============================================================
        -- Java：javac 编译 + java 运行
        -- ============================================================
        java = sandboxed("sh -c 'javac \"$1\" && java -cp \"$2\" \"$3\"' sh $file $dir $fileNameWithoutExt"),

        -- ============================================================
        -- Shell：不沙盒！shell 脚本通常需要系统交互
        -- ============================================================
        sh   = "bash $file",
        bash = "bash $file",
        zsh  = "zsh $file",
      },

      project = {
        java = {
          "cd $project &&",
          "mvn compile &&",
          "mvn exec:java",
        },
      },
    })
  end,
}
