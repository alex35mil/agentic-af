# Piton for Neovim

Source and worker tabs, and worker deletion, over `piton worker`; pi.nvim joins the sessions Piton runs. The daemon
owns sessions, workers, sandbox settings, pi processes, and deletion. This plugin owns the editor UI, not a second
implementation of that work.

Sessions start in the Piton apps, or with `piton start` in a terminal. Neovim joins them: it can't create sessions or
workers, and has no tracker picker. A Neovim client of Piton's own protocol, which could, is #339.

## Requirements

- Neovim 0.12 (the tested version).
- `piton` on Neovim's PATH and the daemon running.
- [snacks.nvim](https://github.com/folke/snacks.nvim), with its picker enabled.
- [pi.nvim](https://github.com/alex35mil/pi.nvim), configured to attach through Piton (see
  [daemon setup](../docs/daemon.md#pinvim)).

## Setup

The plugin root is `nvim/` in this repository, **not** the repository root. For example, with lazy.nvim:

```lua
{
    name = "piton",
    dir = vim.fn.expand("~/Projects/personal/tooling/Piton/nvim"),
    dependencies = { "folke/snacks.nvim", "alex35mil/pi.nvim" },
    config = function()
        require("piton").setup()
    end,
}
```

Reuse your existing pi.nvim configuration if you already have one. Piton does not configure pi.nvim's process,
settings, or keybindings.

No keymaps, commands, or globals are installed. Map the actions yourself, for example:

```lua
local piton = require("piton")
vim.keymap.set({ "n", "i", "v", "t" }, "<C-S-t>", piton.pick, { desc = "Agent picker" })
```

Loading modules and calling `setup()` do not load pi.nvim or Snacks. Those dependencies are used when an action needs
them. All notifications use `vim.notify` with title `Piton`.

## Joining sessions

pi.nvim's `piton attach` connector joins a running session of the checkout its tab is in (the source or a worker),
and launches nothing:

- **`:Pi`** joins the checkout's session; with several running there, the one that changed last. With none, the
  connector says so and pi.nvim stops: start a session in the apps or with `piton start`, then `:Pi` again.
- **`:PiResume`, `:PiContinue`** move the tab to another of the checkout's conversations. One that isn't running is
  resumed as its Piton session first, in its own mode; the apps see it live.
- **`:PiNewSession`** starts a new conversation in the session's pi; the one it left is in the project's History in
  the apps.
- **A reconnect** (the daemon restarted, say) joins the checkout's session again and moves back to the tab's
  conversation. With several sessions running in that checkout, it may land on another one; pi.nvim warns, and
  `:PiResume` brings the tab back.

See "Attaching from pi.nvim" in [design](../docs/design.md) for the full contract.

## Public API

- **`setup(opts?)`** configures editor integration. Omitted options use defaults; another call replaces the previous
  configuration, rather than retaining old hooks. Unknown options and wrong types are rejected before changing it.
- **`pick()`** lists the current repository's source and workers, with their live sessions' status. Selecting an
  existing tab focuses it; otherwise it opens a tab, with the chat joined when a session runs in that worker, or a
  notice that none does.
- **`get(path)`** returns the agent (worker) containing a path, or nil. The record has `path`, `source`, `label`, and
  optional `item_id`. piton decides it (`piton worker info`, which works without the daemon), so the plugin never checks
  the folder layout itself. Use this from your own tab-close action to distinguish workers from ordinary tabs.
- **`close_tab(agent)`** offers “Close tab” or “Delete agent”. Closing only closes the editor tab: the daemon's pi keeps
  running. Deleting uses the daemon, which checks everything before changing anything, and confirms each question in
  turn: discarding modified buffers, a dirty/unpushed checkout, and, when the source's update changes protected files,
  applying them or else deleting without updating the source. Answering no to all keeps the agent. The worker's
  sessions stop and move to the project's History in the apps. Its tab stays open until the deletion succeeds; then it
  closes and the worker's buffers are removed.

## Editor integration

All configuration is optional:

```lua
require("piton").setup({
    tabs = {
        new = function()
            vim.cmd("tabnew")
        end,
        set_label = function(label)
            vim.t.piton_label = label
        end,
    },
    icons = { agent = "󰙅", source = "" },
    confirm = function(message)
        return vim.fn.confirm(message, "&Yes\n&No", 2) == 1
    end,
})
```

- **`tabs.new()`** must synchronously create and enter a new tab. This is where a caller dismisses a dashboard or
  welcome screen **before** `tabnew`. Piton then sets the tab-local cwd to the worker/source path.
- **`tabs.set_label({icon, name})`** runs in that tab after its cwd is set, before opening a corresponding file and chat.
  Agent names are shortened to 40 characters at a word boundary, with an ellipsis. A custom hook can rename a tabline
  tab and/or store its own metadata. The default just sets `vim.t.piton_label`; it installs no tabline.
- **`icons`** are shared by tab labels and the agent picker; either can be overridden independently.
- **`confirm(message)`** synchronously returns **true** to proceed or **false** to keep the worker. Adapt a dialog
  wrapper here. Do not pass `vim.fn.confirm` directly: its numeric result is rejected, not treated as truthy.

After opening a worker's tab and its corresponding file (when present), Piton calls pi.nvim's existing public API,
`require("pi").show({ layout = "float" })`, when a session runs there. Opening a source tab doesn't open chat. Reusing
an existing tab doesn't rename it or reopen chat. No hooks for copying or recreating pi.nvim, tabline, or dialog
implementations are needed.

## Checks

From the repository root:

```sh
mise run nvim:test
```

This starts clean headless Neovim, loads every module without the user's configuration or installed plugin
dependencies, and tests the configuration/API, tab and file handling, picker integration, notifications, and deletion
confirmations. pi.nvim, Snacks, and daemon calls are mocked. Tests never contact the installed daemon. The task is also
included in `mise run test`.
