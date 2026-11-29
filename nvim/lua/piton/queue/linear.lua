-- Todo and Backlog work of a Linear team: Todo first, and within each status
-- Projects (Epics) first, then issues (Epic Tasks in a Project, standalone Tasks without one),
-- each ordered by priority, then by Linear's manual order within a priority,
-- with each one's blockers: `blocks` issue relations, and Project dependencies
-- from the blocker's end to the item's start.

local util = require("piton.util")
local queue = require("piton.queue")

local M = {}

local URL = "https://api.linear.app/graphql"

-- 50 Projects a page: with their relations, 100 is over Linear's query
-- complexity limit (10,000).
local PROJECTS = [[
query($team: String!, $status: String!, $cursor: String) {
  projects(first: 50, after: $cursor, filter: {
    status: { name: { eq: $status } },
    accessibleTeams: { some: { name: { eq: $team } } }
  }) {
    pageInfo { hasNextPage endCursor }
    nodes {
      id name url priority prioritySortOrder
      relations(first: 10) {
        nodes { type anchorType relatedAnchorType relatedProject { id name url status { name type } } }
      }
      inverseRelations(first: 10) {
        nodes { type anchorType relatedAnchorType project { id name url status { name type } } }
      }
    }
  }
}]]

local ISSUES = [[
query($team: String!, $state: String!, $cursor: String) {
  issues(first: 100, after: $cursor, filter: {
    team: { name: { eq: $team } },
    state: { name: { eq: $state } }
  }) {
    pageInfo { hasNextPage endCursor }
    nodes {
      id identifier title url priority prioritySortOrder project { id name url }
      inverseRelations(first: 20) { nodes { type issue { identifier title url state { name type } } } }
    }
  }
}]]

--- Linear has no board pull requests: incoming ones come from the forge.
---@param tracker QueueConnection
---@return QueueTrackerWork
function M.load(tracker)
    local config = tracker.config
    local authorization = M.authorization(tracker)

    ---@param query string
    ---@param variables table
    ---@param field string
    local function fetch(query, variables, field)
        local nodes = queue.paginate(function(cursor)
            local response =
                queue.post(tracker, URL, authorization, query, vim.tbl_extend("force", variables, { cursor = cursor }))
            return queue.data(URL, response)[field]
        end)
        queue.sort_by_priority(nodes, function(node)
            -- 0 is "No priority"; 1 (Urgent) to 4 (Low) are ranks already.
            return { rank = node.priority ~= 0 and node.priority or nil, position = node.prioritySortOrder }
        end)
        return nodes
    end

    local result = {} ---@type QueueItem[]
    for _, status in ipairs(queue.STATUSES) do
        vim.list_extend(result, M.projects(fetch, config, status))
        vim.list_extend(result, M.issues(fetch, config, status))
    end
    return { issues = result, board = {} }
end

---@alias LinearFetch fun(query: string, variables: table, field: string): table[]

---@param fetch LinearFetch
---@param config table
---@param status QueueStatus
---@return QueueItem[]
function M.projects(fetch, config, status)
    local result = {}
    for _, project in
        ipairs(fetch(PROJECTS, { team = config.team, status = config.statuses.projects[status] }, "projects"))
    do
        ---@type QueueItem
        local item = {
            id = "linear:project:" .. project.id,
            section = status,
            mention = project.url,
            title = project.name,
            url = project.url,
            kind = { kind = "epic" },
            readiness = queue.readiness(M.project_blockers(project, config)),
        }
        table.insert(result, item)
    end
    return result
end

---@param fetch LinearFetch
---@param config table
---@param status QueueStatus
---@return QueueItem[]
function M.issues(fetch, config, status)
    local result = {}
    for _, issue in ipairs(fetch(ISSUES, { team = config.team, state = config.statuses.issues[status] }, "issues")) do
        local project = issue.project
        ---@type QueueItem
        local item = {
            id = "linear:issue:" .. issue.id,
            section = status,
            mention = issue.identifier,
            marker = issue.identifier,
            title = issue.title,
            url = issue.url,
            kind = type(project) == "table"
                    and {
                        kind = "task",
                        parent = { kind = "epic", epic = { mention = project.url, title = project.name } },
                    }
                or { kind = "task", parent = { kind = "none" } },
            readiness = queue.readiness(M.issue_blockers(issue, config)),
        }
        table.insert(result, item)
    end
    return result
end

--- Where a blocker stands: a configured lifecycle value, or Linear's own
--- state type. Mirrors `progress` in the pi package's
--- `workflows/extensions/integrations/blockers-linear.ts`.
---@param values table<QueueLifecycle, string> Configured status names.
---@param state {name: string, type: string}
---@return QueueProgress
function M.progress(values, state)
    local lifecycle = queue.lifecycle_of(state.name, values)
    if lifecycle then
        return { kind = "board", lifecycle = lifecycle }
    elseif state.type == "completed" then
        return { kind = "native", resolution = "completed" }
    elseif state.type == "canceled" then
        return { kind = "native", resolution = "canceled" }
    end
    -- backlog, unstarted, started, triage, planned, paused, and any type Linear adds later.
    return { kind = "native", resolution = "open" }
end

--- An issue's blockers: its inverse `blocks` relations, whose `issue` blocks it.
---@param issue table
---@param config table
---@return QueueRelated[]
function M.issue_blockers(issue, config)
    local result = {} ---@type QueueRelated[]
    for _, relation in ipairs(vim.tbl_get(issue, "inverseRelations", "nodes") or {}) do
        local blocker = relation.issue
        if relation.type == "blocks" and type(blocker) == "table" then
            table.insert(result, {
                blocker = {
                    reference = blocker.identifier,
                    title = blocker.title,
                    url = blocker.url,
                    status = blocker.state.name,
                },
                progress = M.progress(config.statuses.issues, blocker.state),
            })
        end
    end
    return result
end

--- A Project's blockers: `dependency` relations where the other Project's
--- end anchors this one's start, whichever Project stores the relation.
--- Other anchor pairs only schedule.
---@param project table
---@param config table
---@return QueueRelated[]
function M.project_blockers(project, config)
    local others = {} ---@type table[]
    -- Stored on this Project: it's `project`, the other is `relatedProject`.
    for _, relation in ipairs(vim.tbl_get(project, "relations", "nodes") or {}) do
        if relation.type == "dependency" and relation.anchorType == "start" and relation.relatedAnchorType == "end" then
            table.insert(others, relation.relatedProject)
        end
    end
    -- Stored on the other Project: it's `project`, this one is `relatedProject`.
    for _, relation in ipairs(vim.tbl_get(project, "inverseRelations", "nodes") or {}) do
        if relation.type == "dependency" and relation.anchorType == "end" and relation.relatedAnchorType == "start" then
            table.insert(others, relation.project)
        end
    end
    local result = {} ---@type QueueRelated[]
    for _, other in ipairs(others) do
        if type(other) == "table" then
            table.insert(result, {
                blocker = { reference = other.name, title = other.name, url = other.url, status = other.status.name },
                progress = M.progress(config.statuses.projects, other.status),
            })
        end
    end
    return result
end

--- Linear API keys go in the header as is, OAuth tokens as `Bearer`; try
--- the key form first, like piton's pi package does.
---@param tracker QueueConnection
---@return string
function M.authorization(tracker)
    local failures = {}
    for _, authorization in ipairs({ "{{VAR}}", "Bearer {{VAR}}" }) do
        local response = queue.post(tracker, URL, authorization, "query { viewer { id } }", {})
        if response.status ~= 401 and response.status ~= 400 then
            queue.data(URL, response)
            return authorization
        end
        local form = authorization:gsub("{{VAR}}", tracker.credential)
        table.insert(failures, ("%s (HTTP %d): %s"):format(form, response.status, queue.error_detail(response)))
    end
    util.refuse("Linear rejected " .. tracker.credential .. ":\n" .. table.concat(failures, "\n"))
    error("unreachable")
end

return M
