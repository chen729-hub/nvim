# baseview.nvim

Read-only Obsidian Bases views inside Neovim. Opening a `.base` file displays
its evaluated table or card view in a normal Neovim buffer; the YAML source is
preserved and can be opened with `e`.

The query engine reads `.base` and note frontmatter with PyYAML's safe loader.
Formula expressions use a small allow-listed parser and are never passed to
Python `eval`, JavaScript, or a shell. Unsupported expressions appear as
warnings in the view. Files outside the configured vault and ignored folders
are excluded.

## Setup

```lua
{
  dir = vim.fn.expand("~/tools/baseview.nvim"),
  name = "baseview.nvim",
  main = "baseview",
  lazy = false,
  config = function()
    require("baseview").setup({
      vault = "~/Documents/笔记/笔记",
      python = "python3",
      auto_open = true,
    })
  end,
}
```

Requirements: Neovim 0.10+, Python 3, and PyYAML. Set `auto_open = false` to
keep `.base` files in YAML source mode and open a view with `:BaseView`.

## Commands And Keys

Opening a `.base` file automatically displays its first view when
`auto_open = true`. `:BaseView [path]` opens a named file; `:BaseView` without
an argument offers the vault's Bases files. `:BaseViewSelect` selects a view,
`:BaseRefresh` recomputes it, and `:BaseSource` returns to the YAML source.

In the view, `<Tab>` / `<S-Tab>` cycle views, `v` selects a view, `/` searches
displayed values, and `s` selects a sort column. `<CR>` opens the note under
the cursor, `o` opens it in a vertical split, `e` shows the `.base` source,
and `q` closes the view and restores the previous buffer. `h` / `l` or the
arrow keys scroll wide tables horizontally; `?` lists the controls.

The YAML file remains the source of truth. Table cells are read-only; opening
a note returns to its normal editing buffer and its existing Markdown plugins.
