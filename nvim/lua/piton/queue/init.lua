-- The source's queue: queued (Todo and Backlog) work from the nearest
-- `[tracker]` of piton's configuration chain (`config.toml`), and incoming
-- pull requests from the nearest `[forge]`, each read with the credential its
-- own MCP registration names, supplied to curl by the user's
-- `queue.with_credential` hook. All of it comes from `piton config get`; the
-- plugin reads no configuration file itself, and piton validates both roles,
-- so an `on` role's config is complete. Keys are as the file has them
-- (snake_case: `mcp_server`, `owner_type`).

---@class QueueParent
---@field mention string How a workflow command names the Epic.
---@field marker string? Short reference, when the tracker has one.
---@field title string

---@alias QueueTaskParent
---| { kind: "epic", epic: QueueParent } One of an Epic's Tasks.
---| { kind: "none" } A standalone Task.

---@alias QueueKind
---| { kind: "epic" }
---| { kind: "task", parent: QueueTaskParent }
---| { kind: "pr", board: QueueStatus? } An incoming pull request; `board` is its Project Status when it's on the board.
---| { kind: "unclassified" } Top-level work in a tracker with no Epic Kind label configured to tell an Epic from a standalone Task.

---@alias QueueStatus
---| "todo"
---| "backlog"

--- Where the picker lists an item: issues by their queue status, every incoming pull request in one section after them.
---@alias QueueSection
---| "todo"
---| "backlog"
---| "pull_requests"

---@class QueueItem
---@field id string Stable identity, stored as the agent's `agent.itemId`.
---@field section QueueSection
---@field mention string How a workflow command names the item.
---@field marker string? Short reference, when the tracker has one (`#12`, `ENG-42`).
---@field title string
---@field url string
---@field kind QueueKind
---@field readiness QueueReadiness

--- Whether an item waits on other work: its open blockers, as blocked-by
--- relations on the tracker record them. A pull request is always ready.
---@alias QueueReadiness
---| { kind: "ready" }
---| { kind: "blocked", blockers: QueueBlocker[] } Only the open blockers, in the tracker's order.

---@class QueueBlocker
---@field reference string `#12`, `owner/repo#12` outside the tracker's repository, `ENG-12`, or a Linear Project's name.
---@field title string
---@field url string
---@field status string The Status to show: the board's, or the provider's own state off the board.

--- A configured lifecycle value, as the tracker's status table names it.
---@alias QueueLifecycle
---| "backlog"
---| "todo"
---| "in_progress"
---| "in_review"
---| "done"
---| "canceled"

--- Where a blocker stands, read fresh. `board`: its tracker Status is a
--- configured lifecycle value. `native`: it's off the board (or its Status
--- isn't configured), so the provider's own state decides.
---@alias QueueProgress
---| { kind: "board", lifecycle: QueueLifecycle }
---| { kind: "native", resolution: "open"|"completed"|"canceled" }

--- A related item as a provider reads it: what to show, and where it stands.
---@class QueueRelated
---@field blocker QueueBlocker
---@field progress QueueProgress

--- One configured role (`[tracker]` or `[forge]`) and how to reach it.
---@class QueueConnection
---@field source string
---@field config table The role's table of `config.toml`.
---@field credential string Name of the environment variable holding the token.

---@alias QueueTrackerRole
---| { kind: "off", reason: string } Why there's no tracker, for the refusal when there's no forge either.
---| { kind: "github", connection: QueueConnection }
---| { kind: "linear", connection: QueueConnection }

---@alias QueueForgeRole
---| { kind: "none", reason: string } No forge to list pull requests from: missing or off.
---| { kind: "github", connection: QueueConnection }

--- A role as `piton config get tracker|forge` returns it.
---@alias ResolvedRole
---| { state: "on", path: string, config: table }
---| { state: "off", reason: "absent" }
---| { state: "off", reason: "disabled", path: string }

--- What a tracker contributes: its queued issues in listing order, and the
--- pull requests on its board (a GitHub Project), in board order.
---@class QueueTrackerWork
---@field issues QueueItem[]
---@field board QueueItem[]

local util = require("piton.util")
local cli = require("piton.cli")

local M = {}

--- Queued items, Todo before Backlog, each in tracker priority order, then
--- the forge's incoming pull requests. Refuses when a configured role can't be
--- read, or when there's neither a tracker nor a GitHub forge.
---@param source string
---@return QueueItem[]
function M.load(source)
    local tracker = M.tracker(source)
    local forge = M.forge(source)
    if tracker.kind == "off" and forge.kind == "none" then
        util.refuse(("No tracker or GitHub forge configured: %s; %s"):format(tracker.reason, forge.reason))
    end
    local work = M.tracker_work(tracker)
    return M.group_by_section(vim.list_extend(work.issues, M.pull_requests(forge, work.board)))
end

---@param tracker QueueTrackerRole
---@return QueueTrackerWork
function M.tracker_work(tracker)
    if tracker.kind == "off" then
        return { issues = {}, board = {} }
    elseif tracker.kind == "github" then
        return require("piton.queue.github").load(tracker.connection)
    elseif tracker.kind == "linear" then
        return require("piton.queue.linear").load(tracker.connection)
    end
    error("unknown tracker role: " .. vim.inspect(tracker))
end

--- The forge's incoming pull requests, merged with the tracker's board ones.
---@param forge QueueForgeRole
---@param board QueueItem[]
---@return QueueItem[]
function M.pull_requests(forge, board)
    if forge.kind == "none" then
        return {}
    elseif forge.kind == "github" then
        local github = require("piton.queue.github")
        local open, viewer = github.pull_requests(forge.connection)
        local repository = forge.connection.config.repository
        return github.incoming(repository.owner .. "/" .. repository.repo, board, open, viewer)
    end
    error("unknown forge role: " .. vim.inspect(forge))
end

--- A role's configuration, or why it's off. Refuses (through `cli.config`)
--- when the role's files can't be used, with piton's message.
---@param part "tracker"|"forge"
---@param source string
---@return table? config
---@return string? off Why the role is off.
local function role(part, source)
    ---@type ResolvedRole
    local resolved = cli.config(part, source)
    if resolved.state == "on" then
        return resolved.config, nil
    elseif resolved.state == "off" and resolved.reason == "absent" then
        return nil, ("no [%s] in %s/.piton/config.toml or its parent folders"):format(part, source)
    elseif resolved.state == "off" and resolved.reason == "disabled" then
        return nil, ("the %s is turned off (provider = \"none\" in %s)"):format(part, resolved.path)
    end
    error("unknown " .. part .. " role: " .. vim.inspect(resolved))
end

--- The nearest `[tracker]`.
---@param source string
---@return QueueTrackerRole
function M.tracker(source)
    local tracker, off = role("tracker", source)
    if not tracker then
        return { kind = "off", reason = off }
    elseif tracker.provider == "github" or tracker.provider == "linear" then
        return { kind = tracker.provider, connection = M.connect(source, tracker) }
    end
    error("unknown tracker provider: " .. vim.inspect(tracker.provider))
end

--- The nearest `[forge]`.
---@param source string
---@return QueueForgeRole
function M.forge(source)
    local forge, off = role("forge", source)
    if not forge then
        return { kind = "none", reason = off }
    elseif forge.provider == "github" then
        return { kind = "github", connection = M.connect(source, forge) }
    end
    error("unknown forge provider: " .. vim.inspect(forge.provider))
end

---@param source string
---@param config table A role's validated configuration.
---@return QueueConnection
function M.connect(source, config)
    return { source = source, config = config, credential = M.credential(source, config.mcp_server) }
end

--- The environment variable the MCP registration authorizes with, from the
--- same resolved MCP servers piton's pi package registers.
---@param source string
---@param server string
---@return string
function M.credential(source, server)
    local mcp = cli.config("mcp", source)
    local registration
    for _, entry in ipairs(type(mcp) == "table" and type(mcp.servers) == "table" and mcp.servers or {}) do
        if type(entry) == "table" and entry.name == server then
            registration = entry.config
        end
    end
    if type(registration) ~= "table" then
        util.refuse("MCP server " .. server .. " isn't registered in " .. source .. "'s configuration (mcp.json)")
    end
    local authorization = type(registration.headers) == "table" and registration.headers.Authorization or nil
    local variable = type(authorization) == "string" and authorization:match("^Bearer %${([%a_][%w_]*)}$")
    if not variable then
        util.refuse("MCP server " .. server .. " has no `Authorization: Bearer ${VAR}` header")
    end
    return variable
end

---@class QueueResponse
---@field status integer HTTP status.
---@field body any Decoded JSON body.

--- POST a GraphQL request with curl, in the source checkout. curl imports the
--- credential from its own environment (`--variable %VAR`) and expands it into
--- the header, so the value never passes through Neovim; the user's
--- `queue.with_credential` hook wraps the command to supply that environment.
---@param connection QueueConnection
---@param url string
---@param authorization string Authorization header, with `{{VAR}}` for the credential.
---@param query string
---@param variables table
---@return QueueResponse
function M.post(connection, url, authorization, query, variables)
    local var = connection.credential
    local curl = {
        "curl",
        "--silent",
        "--show-error",
        "--max-time",
        "20",
        "--variable",
        "%" .. var,
        "--expand-header",
        "Authorization: " .. authorization:gsub("{{VAR}}", "{{" .. var .. "}}"),
        "--header",
        "Content-Type: application/json",
        "--data-binary",
        "@-",
        "--write-out",
        "\n%{http_code}",
        url,
    }
    local result = util.exec(M.with_credential(curl, { variable = var, source = connection.source }), {
        cwd = connection.source,
        -- An empty Lua table encodes as a JSON array; GraphQL needs an object.
        stdin = vim.json.encode({ query = query, variables = next(variables) and variables or vim.empty_dict() }),
    })

    if result.code ~= 0 then
        local stderr = vim.trim(result.stderr or "")
        if stderr:find("Variable '" .. var .. "' import fail", 1, true) then
            util.refuse(
                ("%s isn't set for queue requests in %s. Supply it through piton's queue.with_credential option "
                    .. "(see the plugin's README)."):format(var, connection.source)
            )
        end
        util.refuse("Request to " .. url .. " failed: " .. stderr)
    end

    local body, status = (result.stdout or ""):match("^(.*)\n(%d+)$")
    if not status then
        util.refuse("Unexpected response from " .. url)
    end
    local ok, decoded = pcall(vim.json.decode, body, { luanil = { object = true, array = true } })
    return {
        status = tonumber(status) --[[@as integer]],
        body = ok and decoded or body,
    }
end

--- `command` as the user's `queue.with_credential` hook wraps it; refuses when
--- the hook doesn't return a command.
---@param command string[]
---@param credential PitonCredential
---@return string[]
function M.with_credential(command, credential)
    local wrapped = require("piton.config").get().queue.with_credential(vim.deepcopy(command), credential)
    local valid = type(wrapped) == "table" and #wrapped > 0 and vim.islist(wrapped)
    for _, arg in ipairs(valid and wrapped or {}) do
        valid = valid and type(arg) == "string"
    end
    if not valid then
        util.refuse("piton's queue.with_credential must return a command (a non-empty list of strings)")
    end
    return wrapped
end

--- The `data` of a successful GraphQL response; refuses otherwise.
---@param url string
---@param response QueueResponse
---@return table
function M.data(url, response)
    local body = response.body
    local errors = type(body) == "table" and body.errors or nil
    if response.status ~= 200 or type(errors) == "table" or type(body) ~= "table" or type(body.data) ~= "table" then
        util.refuse(
            ("Request to %s failed (HTTP %d):\n%s"):format(url, response.status, M.error_detail(response))
        )
    end
    return body.data
end

--- The error messages of a failed GraphQL response, or its raw body.
---@param response QueueResponse
---@return string
function M.error_detail(response)
    local body = response.body
    local errors = type(body) == "table" and body.errors or nil
    local messages = {}
    for _, err in ipairs(type(errors) == "table" and errors or {}) do
        table.insert(messages, type(err) == "table" and tostring(err.message) or tostring(err))
    end
    return #messages > 0 and table.concat(messages, "\n") or vim.inspect(body):sub(1, 300)
end

--- Fetch every page of a connection. `page` receives the cursor and returns
--- the connection's `nodes` and `pageInfo`.
---@param page fun(cursor: string?): {nodes: table[], pageInfo: {hasNextPage: boolean, endCursor: string?}}
---@return table[]
function M.paginate(page)
    local nodes, cursor = {}, nil
    for _ = 1, 50 do
        local connection = page(cursor)
        vim.list_extend(nodes, connection.nodes)
        if not connection.pageInfo.hasNextPage then
            return nodes
        end
        cursor = connection.pageInfo.endCursor
    end
    util.refuse("Too many pages of results")
    error("unreachable")
end

-- Queue statuses, in the order the picker lists them.
---@type QueueStatus[]
M.STATUSES = { "todo", "backlog" }

-- Picker sections, top to bottom.
---@type QueueSection[]
M.SECTIONS = { "todo", "backlog", "pull_requests" }

--- The queue status a tracker status name maps to; nil for any other status.
---@param name string?
---@param values {todo: string, backlog: string} Configured status names.
---@return QueueStatus?
function M.status_of(name, values)
    for _, status in ipairs(M.STATUSES) do
        if name == values[status] then
            return status
        end
    end
    return nil
end

-- Configured lifecycle values, as the tracker's status tables name them.
---@type QueueLifecycle[]
M.LIFECYCLES = { "backlog", "todo", "in_progress", "in_review", "done", "canceled" }

--- The configured lifecycle value a Status name maps to; nil for any other.
---@param name string?
---@param values table<QueueLifecycle, string> Configured status names.
---@return QueueLifecycle?
function M.lifecycle_of(name, values)
    for _, lifecycle in ipairs(M.LIFECYCLES) do
        if name ~= nil and name == values[lifecycle] then
            return lifecycle
        end
    end
    return nil
end

--- The one definition of an open blocker: anything not Done or Canceled.
--- Mirrors `blockerState` in the pi package's
--- `workflows/extensions/integrations/blockers.ts`; change both together.
---@param progress QueueProgress
---@return boolean
function M.is_open(progress)
    if progress.kind == "board" then
        local lifecycle = progress.lifecycle
        if lifecycle == "done" or lifecycle == "canceled" then
            return false
        elseif lifecycle == "backlog" or lifecycle == "todo" or lifecycle == "in_progress" or lifecycle == "in_review" then
            return true
        end
        error("unknown lifecycle: " .. vim.inspect(lifecycle))
    elseif progress.kind == "native" then
        local resolution = progress.resolution
        if resolution == "completed" or resolution == "canceled" then
            return false
        elseif resolution == "open" then
            return true
        end
        error("unknown resolution: " .. vim.inspect(resolution))
    end
    error("unknown progress: " .. vim.inspect(progress))
end

--- An item's readiness from its blockers, as a provider read them.
---@param related QueueRelated[]
---@return QueueReadiness
function M.readiness(related)
    local open = {} ---@type QueueBlocker[]
    for _, entry in ipairs(related) do
        if M.is_open(entry.progress) then
            table.insert(open, entry.blocker)
        end
    end
    return #open > 0 and { kind = "blocked", blockers = open } or { kind = "ready" }
end

--- Whether `item` waits on open blockers.
---@param item QueueItem
---@return boolean
local function blocked(item)
    local readiness = item.readiness
    if readiness.kind == "ready" then
        return false
    elseif readiness.kind == "blocked" then
        return true
    end
    error("unknown readiness: " .. vim.inspect(readiness))
end

--- `items` regrouped by section in `SECTIONS` order, ready items before
--- blocked ones within a section, keeping their order otherwise.
---@param items QueueItem[]
---@return QueueItem[]
function M.group_by_section(items)
    local result = {}
    for _, section in ipairs(M.SECTIONS) do
        for _, want_blocked in ipairs({ false, true }) do
            for _, item in ipairs(items) do
                if item.section == section and blocked(item) == want_blocked then
                    table.insert(result, item)
                end
            end
        end
    end
    return result
end

---@class QueueOrder
---@field rank integer? Priority rank, 1 the highest; nil when unset.
---@field position number The tracker's manual order.

--- Sort `items` the way tracker views order by priority: by rank, unset
--- last, then by manual position.
---@generic T
---@param items T[]
---@param order fun(item: T): QueueOrder
function M.sort_by_priority(items, order)
    local keys = {}
    for _, item in ipairs(items) do
        keys[item] = order(item)
    end
    table.sort(items, function(a, b)
        local ka, kb = keys[a], keys[b]
        if ka.rank ~= kb.rank then
            if ka.rank == nil or kb.rank == nil then
                return kb.rank == nil
            end
            return ka.rank < kb.rank
        end
        return ka.position < kb.position
    end)
end

--- The workflow command that starts `item`, naming it by reference and
--- title, with a trailing space so comments can follow; nil when its kind
--- is unknown.
---@param item QueueItem
---@return string?
function M.command(item)
    local subject = item.mention .. " " .. item.title
    local kind = item.kind
    if kind.kind == "epic" then
        return "/epic " .. subject .. " "
    elseif kind.kind == "task" then
        -- route_task finds the parent Epic from the issue itself.
        return "/task " .. subject .. " "
    elseif kind.kind == "pr" then
        return "/pr " .. subject .. " "
    elseif kind.kind == "unclassified" then
        return nil
    end
    error("unknown queue kind: " .. vim.inspect(kind))
end

local NAME_MAX = 48

--- Agent directory name: `<marker>-<title slug>`, cut at a word.
---@param item QueueItem
---@return string
function M.agent_name(item)
    local name = M.slugify((item.marker or "") .. " " .. item.title)
    if #name > NAME_MAX then
        name = name:sub(1, NAME_MAX):gsub("%-[^%-]*$", "")
    end
    return name
end

--- Agent label: the marker and the full title.
---@param item QueueItem
---@return string
function M.agent_label(item)
    return item.marker and (item.marker .. " " .. item.title) or item.title
end

---@param value string
---@return string
function M.slugify(value)
    local slug = value:lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
    return slug
end

return M
