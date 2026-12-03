---
paths:
    - "nvim/**"
---

# Neovim plugin code structure

`nvim/lua/piton/` has one module per concern, each returning a table `M`:

- `init.lua`: the public API (`nvim/README.md`). Integration hooks go here and nowhere else.
- `config.lua`: options and their defaults.
- `cli.lua`: every `piton` call. No other module runs the CLI.
- `picker.lua`, `tabs.lua`, `close.lua`, `lookup.lua`: each a feature of the plugin.
- `notify.lua`: messages to the user.
- `util.lua`: async process helpers shared by the modules.

A new feature gets its own module, named for it. Shared helpers go in `util.lua` only when more than one module uses
them. No globals and no built-in keymaps. Headless tests live in `nvim/tests/run.lua` (`mise run nvim:test`).
