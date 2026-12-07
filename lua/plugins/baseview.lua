local settings = require("config.local_settings")

local function resolve_vault()
  if settings.vault_path and settings.vault_path ~= "" then
    return settings.vault_path
  end
  local ls_path = vim.fs.joinpath(vim.fn.stdpath("config"), "livesync.json")
  local stat = vim.uv.fs_stat(ls_path)
  if stat then
    local fd = vim.uv.fs_open(ls_path, "r", 438)
    if fd then
      local content = vim.uv.fs_read(fd, stat.size, 0)
      vim.uv.fs_close(fd)
      local ok, data = pcall(vim.json.decode, content or "")
      if ok and type(data) == "table" and type(data.vault_path) == "string" and data.vault_path ~= "" then
        return vim.fn.expand(data.vault_path)
      end
    end
  end
  return nil
end

local function plugin_dir(name)
  local external = vim.fn.expand("~/tools/" .. name)
  if vim.fn.isdirectory(external) == 1 then return external end
  return vim.fs.joinpath(vim.fn.stdpath("config"), "local_plugins", name)
end

local vault = resolve_vault()
if not vault then return {} end

return {
  {
    dir = plugin_dir("baseview.nvim"),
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
