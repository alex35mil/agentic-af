-- Creating an agent next to its source, in `<parent>/<repo>.workers/<name>`.
-- piton creates the checkout (`piton worker create`) and returns its path; this
-- plans it and opens its tab.

---@alias AgentRequest
---| { kind: "named", name: string } A plain agent with a typed name.
---| { kind: "queued", item: QueueItem } An agent that adopts queued tracker work.

local util = require("piton.util")
local log = require("piton.notify")
local lookup = require("piton.lookup")
local cli = require("piton.cli")
local tabs = require("piton.tabs")
local queue = require("piton.queue")
local config = require("piton.config")

local M = {}

--- What approving a protected update does.
M.PROTECTED_UPDATE_NOTE =
    "The sandbox can't write them, so Piton writes exactly these files from that commit; the rest, your Git hooks included, runs in the sandbox."

---@class AgentPlan
---@field name string The worker's name; piton normalizes it into its folder name.
---@field label string
---@field item_id string?
---@field draft string? Kickoff command pre-filled in the Pi prompt.

---@param request AgentRequest
---@return AgentPlan
function M.plan(request)
    if request.kind == "named" then
        return { name = request.name, label = request.name }
    elseif request.kind == "queued" then
        local item = request.item
        return {
            name = queue.agent_name(item),
            label = queue.agent_label(item),
            item_id = item.id,
            draft = queue.command(item),
        }
    end
    error("unknown agent request: " .. vim.inspect(request))
end

---@param request AgentRequest
function M.create(request)
    local source, root = lookup.current_source()
    local relative_file = root and tabs.relative_file(root)
    local plan = M.plan(request)

    util.async(function()
        if not source then
            util.refuse("Not in a git repository")
        end
        ---@cast source string

        log.info("Creating agent from " .. source .. "…")
        local request = { source = source, name = plan.name, label = plan.label, item_id = plan.item_id }
        local result = cli.create(request)
        if result.kind == "refused" and result.refusal.kind == "protected_files_update" then
            local refusal = result.refusal --[[@as { kind: "protected_files_update", target: string }]]
            local question = cli.describe(refusal)
                .. "\n\n"
                .. M.PROTECTED_UPDATE_NOTE
                .. "\n\nWrite these files and create the agent?"
            if not config.confirm(question) then
                log.info("No agent created")
                return
            end
            request.update = { kind = "approve", target = refusal.target }
            result = cli.create(request)
        end
        local path
        if result.kind == "created" then
            path = result.worker.path
        elseif result.kind == "refused" then
            util.refuse(M.refusal_message(result.refusal))
        end

        if request.kind == "queued" and request.item.kind.kind == "unclassified" then
            log.warn(
                ("Couldn't classify %s as an Epic or a Task: the tracker has no Epic Kind label configured. Opening Pi without a prompt."):format(
                    queue.agent_label(request.item)
                )
            )
        end
        tabs.open({ path = path, label = plan.label }, relative_file, plan.draft)
    end)
end

--- What the user sees when piton won't create the agent.
---@param refusal PitonWorkerRefusal
---@return string
function M.refusal_message(refusal)
    local kind = refusal.kind
    if
        kind == "unknown_default"
        or kind == "fetch"
        or kind == "protected_files_update"
        or kind == "update_denied"
        or kind == "bad_workers_dir"
    then
        return "Can't create an agent: " .. cli.describe(refusal)
    elseif
        kind == "invalid_name"
        or kind == "exists"
        or kind == "integration_unavailable"
        or kind == "not_a_repository"
        or kind == "not_a_worker"
        or kind == "leftovers"
        or kind == "invalid_configuration"
        or kind == "failed"
    then
        return cli.describe(refusal)
    end
    error("unknown piton refusal: " .. vim.inspect(refusal))
end

return M
