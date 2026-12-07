local root = vim.fs.normalize(vim.fn.getcwd()):gsub("\\", "/"):gsub("/$", "")
vim.opt.runtimepath:prepend(root)
