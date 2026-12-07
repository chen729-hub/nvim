-- ~/.config/nvim/lua/plugins/ui.lua

return {
  -- 状态栏
  {
    "nvim-lualine/lualine.nvim",
    dependencies = { "nvim-tree/nvim-web-devicons" },
    opts = { sections = { lualine_a = { { "mode", fmt = require("config.chinese").mode } } } },
    config = true,
  },

  -- 顶部标签页：改用自写的 per-window winbar（见 lua/config/winbar.lua）。
  -- bufferline 是全局 tabline，分屏 / neo-tree 上方也会被占住，不合需求。
  -- { "akinsho/bufferline.nvim", ... },

  -- 方式一：仅安装 bufremove 模块（推荐）
 {
    'nvim-mini/mini.bufremove',
    version = false,  -- 使用 main 分支，获取最新更新
    config = function()
        -- 可选：设置静默模式，关闭非错误提示
        require('mini.bufremove').setup({
            silent = true,  -- 删除时不显示 "[Deleted]" 等信息
        })
    end,
  },

  -- 启动看板已升级为 snacks.dashboard + lua/config/dashboard.lua
  -- （支持双栏布局、GitHub 贡献热力图、活跃度趋势与语言分布）


-- 快捷键提示
  {
    "folke/which-key.nvim",
    event = "VeryLazy",
    config = function()
      local wk = require("which-key")
      wk.setup({ replace = { desc = { require("config.chinese").whichkey_desc } } })
      ------------------------------------------------------------------
      -- 纯前缀组注册中文组名：否则按 <leader> 后只看到 "+n keymaps"
      -- 单个 leader 动作键（b断点 / e文件树 / g lazygit / l临时文件
      -- / o大纲）自带 desc，which-key 自动显示，无需在此注册。
      -- r 既是动作(运行)又有子键(rp/rc)，保持显示动作名最顺手，故不注册组。
      ------------------------------------------------------------------
      wk.add({
        { "<leader>a", group = "智能助手", icon = "󰚩" },
        { "<leader>c", group = "代码",      icon = "󰅲" },
        { "<leader>d", group = "调试",      icon = "󰆴" },
        { "<leader>f", group = "查找",      icon = "󰍉" },
        { "<leader>h", group = "Git 修改块", icon = "󰊢" },
        { "<leader>m", group = "笔记工具", icon = "󰈙" },
        { "<leader>n", group = "笔记同步", icon = "󰓦" },
        { "<leader>q", group = "会话",      icon = "󰐗" },
        { "<leader>s", group = "搜索替换", icon = "󰈔" },
        { "<leader>w", group = "窗口",      icon = "󱂬" },
        { "<leader>x", group = "诊断",      icon = "󰒍" },
        { "<leader>z", group = "折叠",      icon = "󰁂" },
      })
    end,
  },

  -- 主题（例如 catppuccin）
  -- transparent_background：让 Normal 等背景透明，
  -- 露出 kitty 的 background_opacity（0.8）与 niri 的模糊（blur.kdl）。
  -- 不开它，实色 bg 会盖死 kitty 的半透明，背景就是纯黑。
  {
    "catppuccin/nvim",
    name = "catppuccin",
    priority = 1000,
    config = function()
      require("catppuccin").setup({
        transparent_background = true,
      })
      vim.cmd.colorscheme("catppuccin")
    end,
  },
}
