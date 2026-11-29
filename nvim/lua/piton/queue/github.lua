-- GitHub as a tracker: Todo and Backlog items of a GitHub Project, Todo first,
-- each ordered by the configured Priority, then by the Project's manual
-- order, with each issue's blockers (issue dependencies), and the pull
-- requests on the board. GitHub as a forge: the open pull
-- requests of its repository. `incoming` merges the two into the listed pull
-- requests: the forge's open ones not authored by the viewer, each once.

local util = require("piton.util")
local queue = require("piton.queue")

local M = {}

local URL = "https://api.github.com/graphql"

---@param owner_type string
---@return string
local function items_query(owner_type)
    return ([[
query($owner: String!, $number: Int!, $status: String!, $priority: String!, $queued: String!, $cursor: String) {
  owner: %s(login: $owner) {
    projectV2(number: $number) {
      items(first: 100, after: $cursor, query: $queued, orderBy: {field: POSITION, direction: ASC}) {
        pageInfo { hasNextPage endCursor }
        nodes {
          status: fieldValueByName(name: $status) {
            ... on ProjectV2ItemFieldSingleSelectValue { name }
          }
          priority: fieldValueByName(name: $priority) {
            ... on ProjectV2ItemFieldSingleSelectValue { name }
            ... on ProjectV2ItemIssueFieldValue {
              issueFieldValue { ... on IssueFieldSingleSelectValue { name } }
            }
          }
          content {
            __typename
            ... on PullRequest {
              number title url state
              repository { nameWithOwner }
            }
            ... on Issue {
              number title url state
              repository { nameWithOwner }
              labels(first: 50) { nodes { name } }
              parent { number title labels(first: 50) { nodes { name } } }
              blockedBy(first: 20) {
                nodes {
                  number title url state stateReason
                  repository { nameWithOwner }
                  projectItems(first: 20) {
                    nodes {
                      project { number owner { ... on User { login } ... on Organization { login } } }
                      status: fieldValueByName(name: $status) {
                        ... on ProjectV2ItemFieldSingleSelectValue { name }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}]]):format(owner_type == "org" and "organization" or "user")
end

local PULL_REQUESTS = [[
query($owner: String!, $repo: String!, $cursor: String) {
  viewer { login }
  repository(owner: $owner, name: $repo) {
    pullRequests(first: 100, after: $cursor, states: OPEN, orderBy: {field: CREATED_AT, direction: ASC}) {
      pageInfo { hasNextPage endCursor }
      nodes { number title url author { login } }
    }
  }
}]]

---@class GitHubPullRequest
---@field number integer
---@field title string
---@field url string
---@field author string? Login; nil for a deleted account.

--- Open pull requests of the forge's repository, oldest first, and the
--- viewer's login.
---@param forge QueueConnection
---@return GitHubPullRequest[], string
function M.pull_requests(forge)
    local config = forge.config
    local viewer ---@type string?
    local nodes = queue.paginate(function(cursor)
        local response = queue.post(forge, URL, "Bearer {{VAR}}", PULL_REQUESTS, {
            owner = config.repository.owner,
            repo = config.repository.repo,
            cursor = cursor,
        })
        local data = queue.data(URL, response)
        viewer = vim.tbl_get(data, "viewer", "login")
        local connection = vim.tbl_get(data, "repository", "pullRequests")
        if not connection then
            util.refuse(
                ("GitHub repository %s/%s not found"):format(config.repository.owner, config.repository.repo)
            )
        end
        return connection
    end)
    if type(viewer) ~= "string" then
        util.refuse("GitHub didn't return the authenticated user")
    end
    ---@cast viewer string
    local result = {} ---@type GitHubPullRequest[]
    for _, node in ipairs(nodes) do
        table.insert(result, {
            number = node.number,
            title = node.title,
            url = node.url,
            author = vim.tbl_get(node, "author", "login"),
        })
    end
    return result, viewer
end

--- Incoming pull requests: the forge's open PRs not authored by `viewer`.
--- Those also on the board come first, in board order, carrying their board
--- Status; then the rest, oldest first. Each PR appears once, matched by id.
--- A board PR that isn't an open PR of the forge's repository isn't listed.
---@param repository string The forge's `owner/repo`.
---@param board QueueItem[] The tracker's board pull requests, in board order; empty without a GitHub Project.
---@param open GitHubPullRequest[]
---@param viewer string
---@return QueueItem[]
function M.incoming(repository, board, open, viewer)
    local incoming = {} ---@type QueueItem[]
    local by_id = {} ---@type table<string, QueueItem>
    for _, pr in ipairs(open) do
        if pr.author ~= viewer then
            local marker = "#" .. pr.number
            ---@type QueueItem
            local item = {
                id = M.item_id(repository, pr.number),
                section = "pull_requests",
                mention = marker,
                marker = marker,
                title = pr.title,
                url = pr.url,
                kind = { kind = "pr" },
                readiness = { kind = "ready" },
            }
            table.insert(incoming, item)
            by_id[item.id] = item
        end
    end
    local result = {} ---@type QueueItem[]
    local listed = {} ---@type table<string, true>
    for _, item in ipairs(board) do
        if by_id[item.id] and not listed[item.id] then
            listed[item.id] = true
            table.insert(result, item)
        end
    end
    for _, item in ipairs(incoming) do
        if not listed[item.id] then
            listed[item.id] = true
            table.insert(result, item)
        end
    end
    return result
end

--- The stable identity of an issue or pull request; the two share one number
--- sequence per repository.
---@param repository string `owner/repo`
---@param number integer
---@return string
function M.item_id(repository, number)
    return "github:" .. repository .. "#" .. number
end

--- The tracker's queued issues and its board pull requests.
---@param tracker QueueConnection
---@return QueueTrackerWork
function M.load(tracker)
    local config = tracker.config
    local project = config.project
    local status = config.fields.status
    local priority = config.fields.priority
    local repository = config.repository.owner .. "/" .. config.repository.repo
    local epic_label = vim.tbl_get(config, "labels", "groups", "kind", "values", "epic", "name")

    local nodes = queue.paginate(function(cursor)
        local response = queue.post(tracker, URL, "Bearer {{VAR}}", items_query(project.owner_type), {
            owner = project.owner,
            number = project.number,
            status = status.field,
            priority = priority.field,
            queued = M.queued_filter(status),
            cursor = cursor,
        })
        local items = vim.tbl_get(queue.data(URL, response), "owner", "projectV2", "items")
        if not items then
            util.refuse(("GitHub Project %s/%d not found"):format(project.owner, project.number))
        end
        return items
    end)

    local result = {} ---@type QueueItem[]
    local orders = {} ---@type table<QueueItem, QueueOrder>
    for position, node in ipairs(nodes) do
        local content = node.content
        local queue_status = queue.status_of(vim.tbl_get(node, "status", "name"), status.values)
        local owner_repo = type(content) == "table" and vim.tbl_get(content, "repository", "nameWithOwner") or nil
        local pull_request = type(content) == "table" and content.__typename == "PullRequest"
        -- Issues come from the tracker's repository; board pull requests from
        -- any, and the forge decides which of them are listed.
        if
            queue_status
            and type(content) == "table"
            and content.number
            and content.state == "OPEN"
            and type(owner_repo) == "string"
            and (pull_request or owner_repo == repository)
        then
            local marker = "#" .. content.number
            ---@type QueueItem
            local item = {
                id = M.item_id(owner_repo, content.number),
                section = pull_request and "pull_requests" or queue_status,
                mention = marker,
                marker = marker,
                title = content.title,
                url = content.url,
                kind = pull_request and { kind = "pr", board = queue_status } or M.kind(content, epic_label),
                readiness = pull_request and { kind = "ready" }
                    or queue.readiness(M.blockers(content, config)),
            }
            table.insert(result, item)
            orders[item] = { rank = M.priority_rank(node.priority, priority.values), position = position }
        end
    end
    queue.sort_by_priority(result, function(item)
        return orders[item]
    end)
    local work = { issues = {}, board = {} } ---@type QueueTrackerWork
    for _, item in ipairs(result) do
        table.insert(item.section == "pull_requests" and work.board or work.issues, item)
    end
    return work
end

--- The Project items filter for queued work, `"Status":"Todo","Backlog"`
--- with the configured names, so blocker reads don't multiply over finished
--- items. GitHub's filter syntax has no escape for a double quote.
---@param status table The configured `fields.status`.
---@return string
function M.queued_filter(status)
    local values = {}
    for _, queued in ipairs(queue.STATUSES) do
        table.insert(values, '"' .. status.values[queued] .. '"')
    end
    return ('"%s":%s'):format(status.field, table.concat(values, ","))
end

--- An issue's blockers, each with where it stands: its Status in the
--- configured Project when it's on the board under a configured lifecycle
--- value, otherwise the issue's own state. Mirrors `progress` in the pi
--- package's `workflows/extensions/integrations/blockers-github.ts`.
---@param issue table The issue's `content`.
---@param config table The tracker's configuration.
---@return QueueRelated[]
function M.blockers(issue, config)
    local repository = (config.repository.owner .. "/" .. config.repository.repo):lower()
    local result = {} ---@type QueueRelated[]
    for _, node in ipairs(vim.tbl_get(issue, "blockedBy", "nodes") or {}) do
        local board ---@type string?
        for _, entry in ipairs(vim.tbl_get(node, "projectItems", "nodes") or {}) do
            local login = vim.tbl_get(entry, "project", "owner", "login")
            if
                vim.tbl_get(entry, "project", "number") == config.project.number
                and type(login) == "string"
                and login:lower() == config.project.owner:lower()
            then
                board = vim.tbl_get(entry, "status", "name")
            end
        end
        local lifecycle = queue.lifecycle_of(board, config.fields.status.values)
        local progress ---@type QueueProgress
        if lifecycle then
            progress = { kind = "board", lifecycle = lifecycle }
        else
            progress = { kind = "native", resolution = M.resolution(node.state, node.stateReason) }
        end
        local owner_repo = vim.tbl_get(node, "repository", "nameWithOwner") or ""
        table.insert(result, {
            blocker = {
                reference = (owner_repo:lower() == repository and "" or owner_repo) .. "#" .. node.number,
                title = node.title,
                url = node.url,
                status = board or M.state_text(node.state, node.stateReason),
            },
            progress = progress,
        })
    end
    return result
end

--- An issue's own state, off the board: open, or closed as completed or
--- canceled (not planned, duplicate).
---@param state string
---@param reason string?
---@return "open"|"completed"|"canceled"
function M.resolution(state, reason)
    if state == "OPEN" then
        return "open"
    elseif reason == "NOT_PLANNED" or reason == "DUPLICATE" then
        return "canceled"
    end
    return "completed"
end

--- An issue's own state as text, for a blocker off the board.
---@param state string
---@param reason string?
---@return string
function M.state_text(state, reason)
    if state == "OPEN" then
        return "open"
    elseif reason == "NOT_PLANNED" then
        return "closed as not planned"
    elseif reason == "DUPLICATE" then
        return "closed as duplicate"
    end
    return "closed"
end

--- Rank of an item's Priority value in the configured order, whether the
--- field is the Project's own or an issue field shown on the Project; nil
--- when unset or not a configured value.
---@param value table? The item's `priority` field value.
---@param values string[] Configured Priority options, highest first.
---@return integer?
function M.priority_rank(value, values)
    if type(value) ~= "table" then
        return nil
    end
    local name = value.name or vim.tbl_get(value, "issueFieldValue", "name")
    for rank, option in ipairs(values) do
        if option == name then
            return rank
        end
    end
    return nil
end

---@param issue table
---@param label string?
---@return boolean
local function has_label(issue, label)
    for _, node in ipairs(vim.tbl_get(issue, "labels", "nodes") or {}) do
        if node.name == label then
            return true
        end
    end
    return false
end

--- An Epic Task is a sub-issue of an Epic; an Epic or a standalone Task is top-level, told
--- apart by the configured Epic Kind label.
---@param issue table
---@param epic_label string?
---@return QueueKind
function M.kind(issue, epic_label)
    local parent = issue.parent
    if type(parent) == "table" and (not epic_label or has_label(parent, epic_label)) then
        local marker = "#" .. parent.number
        return {
            kind = "task",
            parent = { kind = "epic", epic = { mention = marker, marker = marker, title = parent.title } },
        }
    end
    if not epic_label then
        return { kind = "unclassified" }
    end
    if has_label(issue, epic_label) then
        return { kind = "epic" }
    end
    return { kind = "task", parent = { kind = "none" } }
end

return M
