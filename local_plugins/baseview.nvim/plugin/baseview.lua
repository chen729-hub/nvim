vim.filetype.add({ extension = { base = "yaml" } })

local group = vim.api.nvim_create_augroup("BaseViewAutoOpen", { clear = true })

local function try_open(buf)
  if not vim.api.nvim_buf_is_valid(buf) or vim.b[buf].baseview_pending then return end
  vim.b[buf].baseview_pending = true
  vim.schedule(function()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    vim.b[buf].baseview_pending = false
    require("baseview").auto_open(buf)
  end)
end

vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter" }, {
  group = group,
  pattern = "*.base",
  callback = function(args) try_open(args.buf) end,
})

for _, buf in ipairs(vim.api.nvim_list_bufs()) do
  if vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_name(buf):match("%.base$") then
    try_open(buf)
  end
end
