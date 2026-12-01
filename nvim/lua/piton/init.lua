-- Agent pickers, tabs, and worker deletion over `piton worker`; pi.nvim joins the sessions Piton runs.
-- No globals, keymaps, or commands: the caller decides how to expose these actions.

local M = {}

---@param opts? PitonOptions
function M.setup(opts)
    require("piton.config").setup(opts)
end

--- Pick an existing agent or its source checkout.
function M.pick()
    require("piton.picker").pick()
end

--- The agent containing `path`, or nil when it isn't inside one.
---@param path string
---@return Agent?
function M.get(path)
    return require("piton.lookup").get(path)
end

--- Offer to close an agent's tab or delete its checkout (through the daemon).
---@param agent Agent
function M.close_tab(agent)
    require("piton.close").close_tab(agent)
end

return M
