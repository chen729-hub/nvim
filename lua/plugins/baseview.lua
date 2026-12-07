local vault = require("config.local_settings").vault_path
if not vault then return {} end

return {
  {
    dir = vim.fs.joinpath(vim.fn.stdpath("config"), "local_plugins", "baseview.nvim"),
    name = "baseview.nvim",
    main = "baseview",
    lazy = false,
    init = function()
      vim.filetype.add({ extension = { base = "yaml" } })
    end,
    config = function()
      local baseview = require("baseview")
      local links = require("config.obsidian_links")
      baseview.setup({
        vault = vault,
        python = vim.fn.exepath("python3"),
        auto_open = true,
        parse_links = links.links_in_line,
        follow_link = function(link, opts)
          if not _G.Obsidian then require("lazy").load({ plugins = { "obsidian.nvim" } }) end
          links.open_target(link.target, link.source, link.kind, opts)
        end,
      })
      vim.api.nvim_create_autocmd("FileType", {
        group = vim.api.nvim_create_augroup("UserBaseViewLinks", { clear = true }),
        pattern = "baseview",
        callback = function(args)
          vim.keymap.set("n", "<leader>ml", baseview.follow_link, {
            buffer = args.buf, silent = true, desc = "打开表格链接或当前行笔记",
          })
        end,
      })
    end,
  },
}
