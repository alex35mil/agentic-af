-- The new-agent picker: adopt a queued Todo or Backlog item or review an
-- incoming pull request, or create a plain agent named by what's typed,
-- always offered as the last row. Queued items load when it opens: Todo,
-- Backlog, then pull requests.

---@alias NewAgentEntry
---| { kind: "queued", item: QueueItem }
---| { kind: "named" } Named by the typed text, which its `text` mirrors so it always matches.

---@alias NewAgentQueueState
---| { kind: "loading" }
---| { kind: "loaded", todo: integer, backlog: integer, pull_requests: integer }
---| { kind: "unavailable", message: string }

local util = require("piton.util")
local log = require("piton.notify")
local lookup = require("piton.lookup")
local create = require("piton.create")
local queue = require("piton.queue")

local M = {}

local ISSUE_ICON = ""
local PR_ICON = ""

-- Picker groups, top to bottom; `sort` keeps them apart whatever the score.
local NAMED_GROUP = 3

---@param section QueueSection
---@return integer
local function section_group(section)
    if section == "todo" then
        return 0
    elseif section == "backlog" then
        return 1
    elseif section == "pull_requests" then
        return 2
    end
    error("unknown queue section: " .. vim.inspect(section))
end

---@param status QueueStatus
---@return string
local function status_text(status)
    if status == "todo" then
        return "Todo"
    elseif status == "backlog" then
        return "Backlog"
    end
    error("unknown queue status: " .. vim.inspect(status))
end

---@param state NewAgentQueueState
---@return string
local function title(state)
    if state.kind == "loading" then
        return "New agent · loading queue…"
    elseif state.kind == "loaded" then
        return ("New agent · %d Todo%s · %d Backlog · %d PR%s"):format(
            state.todo,
            state.todo == 1 and "" or "s",
            state.backlog,
            state.pull_requests,
            state.pull_requests == 1 and "" or "s"
        )
    elseif state.kind == "unavailable" then
        return "New agent · queue unavailable"
    end
    error("unknown queue state: " .. vim.inspect(state))
end

--- Where the item stands: its queue status, or for a pull request its board
--- Status, when it has one.
---@param item QueueItem
---@return string?
local function position_text(item)
    local kind = item.kind
    if kind.kind == "pr" then
        return kind.board and status_text(kind.board) or nil
    elseif kind.kind == "epic" or kind.kind == "task" or kind.kind == "unclassified" then
        local section = item.section
        if section == "todo" or section == "backlog" then
            return status_text(section)
        elseif section == "pull_requests" then
            error("an issue in the pull-request section: " .. vim.inspect(item))
        end
        error("unknown queue section: " .. vim.inspect(section))
    end
    error("unknown queue kind: " .. vim.inspect(kind))
end

---@param item QueueItem
---@return string
local function kind_text(item)
    local kind = item.kind
    if kind.kind == "epic" then
        return "Epic"
    elseif kind.kind == "task" then
        local parent = kind.parent
        if parent.kind == "epic" then
            return "Task of Epic " .. (parent.epic.marker or parent.epic.title)
        elseif parent.kind == "none" then
            return "Task"
        end
        error("unknown Task parent: " .. vim.inspect(parent))
    elseif kind.kind == "pr" then
        return "Pull request"
    elseif kind.kind == "unclassified" then
        return "Unclassified (no Epic Kind label configured)"
    end
    error("unknown queue kind: " .. vim.inspect(kind))
end

--- The open blockers of `item`; empty when it's ready.
---@param item QueueItem
---@return QueueBlocker[]
local function open_blockers(item)
    local readiness = item.readiness
    if readiness.kind == "ready" then
        return {}
    elseif readiness.kind == "blocked" then
        return readiness.blockers
    end
    error("unknown readiness: " .. vim.inspect(readiness))
end

--- `blocked by #440, #442`, or nil when `item` is ready.
---@param item QueueItem
---@return string?
function M.blocked_text(item)
    local references = vim.tbl_map(function(blocker)
        return blocker.reference
    end, open_blockers(item))
    return #references > 0 and ("blocked by " .. table.concat(references, ", ")) or nil
end

--- The preview's lines for `item`.
---@param item QueueItem
---@param source string
---@return string[]
function M.preview_lines(item, source)
    local lines = {
        item.title,
        "",
        "Kind: " .. kind_text(item),
        "Status: " .. (position_text(item) or "not on the board"),
    }
    local blockers = open_blockers(item)
    if #blockers > 0 then
        table.insert(lines, "Blocked by:")
        for _, blocker in ipairs(blockers) do
            table.insert(
                lines,
                ("  %s %s (%s) %s"):format(blocker.reference, blocker.title, blocker.status, blocker.url)
            )
        end
    end
    vim.list_extend(lines, {
        "URL: " .. item.url,
        "Agent: " .. (queue.agent_name(item) ~= "" and queue.agent_name(item) or "(no name)"),
        "Source: " .. source,
        "Prompt: " .. (queue.command(item) or "(empty)"),
    })
    return lines
end

--- The text the picker matches typed input against.
---@param item QueueItem
---@return string
function M.search_text(item)
    return table.concat({
        item.marker or "",
        item.title,
        kind_text(item),
        position_text(item) or "",
        M.blocked_text(item) or "",
    }, " ")
end

---@param item QueueItem
---@return string
function M.icon(item)
    local kind = item.kind
    if kind.kind == "pr" then
        return PR_ICON
    elseif kind.kind == "epic" or kind.kind == "task" or kind.kind == "unclassified" then
        return ISSUE_ICON
    end
    error("unknown queue kind: " .. vim.inspect(kind))
end

function M.pick()
    local source = lookup.current_source()
    if not source then
        log.error("Not in a git repository")
        return
    end

    local named = { text = "", group = NAMED_GROUP, entry = { kind = "named" } }
    local queued_items = {} ---@type snacks.picker.finder.Item[]
    ---@type NewAgentQueueState
    local state = { kind = "loading" }

    local picker = require("snacks").picker({
        title = title(state),
        finder = function()
            local items = vim.list_extend({}, queued_items)
            table.insert(items, named)
            return items
        end,
        filter = {
            -- Runs before matching on every input change.
            transform = function(_, filter)
                named.text = filter.pattern
            end,
        },
        sort = { fields = { "group", "score:desc", "idx" } },
        format = function(item)
            local entry = item.entry ---@type NewAgentEntry
            if entry.kind == "named" then
                if item.text == "" then
                    return { { "+ ", "SnacksPickerIcon" }, { "New agent: type a name", "Comment" } }
                end
                return { { "+ ", "SnacksPickerIcon" }, { "New agent: ", "Comment" }, { item.text } }
            end
            local queued = entry.item
            local parts = { { M.icon(queued) .. " ", "SnacksPickerIcon" } }
            if queued.marker then
                table.insert(parts, { queued.marker .. " ", "Comment" })
            end
            table.insert(parts, { queued.title })
            local kind = queued.kind
            if kind.kind == "task" then
                local parent = kind.parent
                if parent.kind == "epic" then
                    table.insert(parts, { " · Epic " .. (parent.epic.marker or parent.epic.title), "Comment" })
                elseif parent.kind == "none" then
                    -- A standalone Task: nothing to add.
                else
                    error("unknown Task parent: " .. vim.inspect(parent))
                end
            elseif kind.kind == "epic" then
                table.insert(parts, { " · Epic", "Comment" })
            elseif kind.kind == "pr" or kind.kind == "unclassified" then
                -- The plain case: nothing to add.
            end
            local position = position_text(queued)
            if queued.section == "todo" then
                -- The default: nothing to add.
            elseif position then
                table.insert(parts, { " · " .. position, "Comment" })
            end
            local blocked = M.blocked_text(queued)
            if blocked then
                table.insert(parts, { " · " .. blocked, "DiagnosticWarn" })
            end
            return parts
        end,
        preview = function(ctx)
            local entry = ctx.item.entry ---@type NewAgentEntry
            if entry.kind == "named" then
                ctx.preview:set_lines({
                    "Plain agent, no tracker item",
                    "",
                    "Agent: " .. (vim.trim(ctx.item.text) ~= "" and ctx.item.text or "(type a name)"),
                    "Source: " .. source,
                })
                return
            end
            ctx.preview:set_lines(M.preview_lines(entry.item, source))
        end,
        confirm = function(p, item)
            if not item then
                return
            end
            local entry = item.entry ---@type NewAgentEntry
            if entry.kind == "queued" then
                p:close()
                create.create({ kind = "queued", item = entry.item })
            elseif entry.kind == "named" then
                local name = vim.trim(p.input:get() or "")
                if name ~= "" then
                    p:close()
                    create.create({ kind = "named", name = name })
                end
            end
        end,
    })

    ---@param next_state NewAgentQueueState
    local function update(next_state)
        state = next_state
        if picker.closed then
            return
        end
        picker.title = title(state)
        picker:update_titles()
        picker:find({ refresh = true })
    end

    util.async(function()
        local result = util.catch(function()
            -- Items an agent was already created for are left out.
            local started = {} ---@type table<string, true>
            for _, entry in ipairs(lookup.list(source)) do
                if entry.agent.item_id then
                    started[entry.agent.item_id] = true
                end
            end
            return { started = started, items = queue.load(source) }
        end)
        if result.kind == "ok" then
            local started = result.value.started ---@type table<string, true>
            local counts = { todo = 0, backlog = 0, pull_requests = 0 } ---@type table<QueueSection, integer>
            for _, queued in
                ipairs(result.value.items --[[@as QueueItem[] ]])
            do
                if not started[queued.id] then
                    table.insert(queued_items, {
                        text = M.search_text(queued),
                        group = section_group(queued.section),
                        entry = { kind = "queued", item = queued },
                    })
                    counts[queued.section] = counts[queued.section] + 1
                end
            end
            update({
                kind = "loaded",
                todo = counts.todo,
                backlog = counts.backlog,
                pull_requests = counts.pull_requests,
            })
        elseif result.kind == "refused" then
            log.warn(result.message)
            update({ kind = "unavailable", message = result.message })
        elseif result.kind == "crashed" then
            log.error(result.message)
            update({ kind = "unavailable", message = result.message })
        end
    end)
end

return M
