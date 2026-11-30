-- Local, dependency-free tests: real headless Neovim, fake pi/Snacks/daemon/tracker boundaries.
-- Run from the repository root through `mise run nvim:test`.

local plugin = vim.fs.joinpath(vim.fn.getcwd(), "nvim")
vim.opt.runtimepath:prepend(plugin)

local tests = {}
local restores = {}
local scratch = vim.fn.tempname()
vim.fn.mkdir(scratch, "p")

local function test(name, run)
    tests[#tests + 1] = { name = name, run = run }
end

local function equal(expected, actual)
    assert(vim.deep_equal(expected, actual), "expected " .. vim.inspect(expected) .. ", got " .. vim.inspect(actual))
end

local function replace(object, key, value)
    local before = object[key]
    restores[#restores + 1] = function()
        object[key] = before
    end
    object[key] = value
end

local function fails(pattern, run)
    local ok, err = pcall(run)
    assert(not ok, "expected an error")
    -- Refusals are tables carrying the message shown to the user.
    local message = type(err) == "table" and tostring(err.message) or tostring(err)
    assert(message:find(pattern, 1, true), message)
end

-- A test must explicitly fake these boundaries: never call the installed daemon or real trackers.
vim.system = function()
    error("unexpected subprocess in nvim tests")
end

local before_globals = {}
for key in pairs(_G) do
    before_globals[key] = true
end
local before_maps = {}
for _, mode in ipairs({ "n", "i", "v", "t" }) do
    before_maps[mode] = vim.api.nvim_get_keymap(mode)
end

local piton = require("piton")
local config = require("piton.config")
local tabs = require("piton.tabs")
local close = require("piton.close")
local create = require("piton.create")
local lookup = require("piton.lookup")
local cli = require("piton.cli")
local util = require("piton.util")

local function directory(name)
    local path = vim.fs.joinpath(scratch, name)
    vim.fn.mkdir(path, "p")
    return vim.uv.fs_realpath(path)
end

local function fake_pi(show)
    replace(package.loaded, "pi", { show = show })
end

local function fake_picker(open)
    replace(package.loaded, "snacks", { picker = open })
end

-- Every tab asks the daemon about trust first: a repository with nothing to trust unless a test says otherwise.
local trust_state = { state = "nothing_to_trust", grants = {}, added = {}, resources = { pi = {}, mcp_servers = {} } }
cli.trust_status = function(path)
    return { source = path, trust = trust_state }
end

test("every module loads without dependencies, globals, or mappings", function()
    local files = vim.fn.globpath(plugin .. "/lua", "**/*.lua", false, true)
    assert(#files > 0)
    for _, file in ipairs(files) do
        local module = file:sub(#plugin + #"/lua/" + 1):gsub("%.lua$", ""):gsub("/init$", ""):gsub("/", ".")
        assert(type(require(module)) == "table", module)
    end
    piton.setup()
    assert(package.loaded.pi == nil and package.loaded.snacks == nil)
    for key in pairs(_G) do
        assert(before_globals[key], "plugin created global " .. key)
    end
    for mode, maps in pairs(before_maps) do
        equal(maps, vim.api.nvim_get_keymap(mode))
    end
    local exports = vim.tbl_keys(piton)
    table.sort(exports)
    equal({ "close_tab", "get", "new", "pick", "setup" }, exports)
end)

test("configuration merges defaults, resets, and rejects invalid options atomically", function()
    local initial = config.get()
    local new_tab = function() end
    piton.setup({ tabs = { new = new_tab }, icons = { source = "S" } })
    equal(new_tab, config.get().tabs.new)
    equal("S", config.get().icons.source)
    equal(initial.icons.agent, config.get().icons.agent)
    local configured = config.get()
    for _, invalid in ipairs({
        false,
        "bad",
        { surprise = true },
        { tabs = { new = true } },
        { tabs = { unknown = function() end } },
        { icons = { agent = 3 } },
        { icons = { worker = "W" } },
        { confirm = true },
        { queue = { with_credential = true } },
        { queue = { credential = function() end } },
    }) do
        local ok = pcall(piton.setup, invalid)
        assert(not ok, vim.inspect(invalid))
        equal(configured, config.get())
    end
    piton.setup()
    equal(initial.icons, config.get().icons)
    assert(config.get().tabs.new ~= new_tab)
end)

test("default confirmation is no by default; custom confirmation must return boolean", function()
    replace(vim.fn, "confirm", function(message, choices, default)
        equal("Really?", message)
        equal("&Yes\n&No", choices)
        equal(2, default)
        return 2
    end)
    equal(false, config.confirm("Really?"))
    replace(vim.fn, "confirm", function() return 1 end)
    equal(true, config.confirm("Really?"))
    piton.setup({ confirm = function() return true end })
    equal(true, config.confirm("Really?"))
    piton.setup({ confirm = function() return 1 end })
    fails("must return a boolean", function() config.confirm("Really?") end)
end)

test("default tab opens the relative file and calls pi.show after setting cwd and label", function()
    local path = directory("default agent")
    vim.fn.writefile({ "hello" }, path .. "/file.txt")
    local shown = 0
    fake_pi(function(opts)
        shown = shown + 1
        equal({ layout = "float", draft = "/task test " }, opts)
        equal(path, vim.fn.getcwd())
        equal(path .. "/file.txt", vim.api.nvim_buf_get_name(0))
        equal({ icon = config.get().icons.agent, name = "Fix login" }, vim.t.piton_label)
    end)
    local count = #vim.api.nvim_list_tabpages()
    tabs.open({ path = path, label = "Fix login" }, "file.txt", "/task test ")
    equal(count + 1, #vim.api.nvim_list_tabpages())
    equal(1, shown)
    equal(vim.api.nvim_get_current_tabpage(), tabs.find(path))
end)

test("tab hooks run in order and already-loaded modules see new options", function()
    local path = directory("custom agent")
    local source = directory("custom source")
    local calls = {}
    local old_cwd = vim.fn.getcwd()
    piton.setup({
        icons = { agent = "A", source = "S" },
        tabs = {
            new = function()
                calls[#calls + 1] = "new"
                -- A caller can dismiss its welcome screen here, before creating a tab.
                equal(old_cwd, vim.fn.getcwd())
                vim.cmd("tabnew")
            end,
            set_label = function(label)
                calls[#calls + 1] = label
                equal(#calls == 2 and path or source, vim.fn.getcwd())
            end,
        },
    })
    fake_pi(function(opts)
        calls[#calls + 1] = "chat"
        equal("float", opts.layout)
        equal(nil, opts.draft)
    end)
    tabs.open({ path = path, label = "Agent" })
    equal({ "new", { icon = "A", name = "Agent" }, "chat" }, calls)
    old_cwd = path
    tabs.switch_to_source(source)
    equal({ "new", { icon = "A", name = "Agent" }, "chat", "new", { icon = "S", name = "custom source" } }, calls)
    local count = #vim.api.nvim_list_tabpages()
    tabs.switch_to({ path = path, label = "Agent" })
    equal(path, vim.fn.getcwd())
    tabs.switch_to_source(source)
    equal(source, vim.fn.getcwd())
    equal(count, #vim.api.nvim_list_tabpages())
    equal(5, #calls)
end)

-- A repository that needs trust; `grants` as shown by the daemon on each read, in turn.
local function needing_trust(path, reads)
    local n = 0
    replace(cli, "trust_status", function(p)
        equal(path, p)
        n = math.min(n + 1, #reads)
        return {
            source = "/src",
            trust = {
                state = "needed",
                grants = reads[n],
                added = { reads[n][#reads[n]] },
                resources = { pi = { ".pi/extensions" }, mcp_servers = {} },
            },
        }
    end)
end

-- Answers each `vim.ui.select` with the next of `answers` (nil: dismissed), recording the prompts.
local function answering(answers)
    local prompts = {}
    replace(vim.ui, "select", function(items, opts, on_choice)
        equal({ "Trust", "Don't trust", "Cancel" }, items)
        prompts[#prompts + 1] = opts.prompt
        on_choice(table.remove(answers, 1))
    end)
    return prompts
end

local function wait_for(check)
    assert(vim.wait(1000, check), "timed out")
end

test("a repository that needs trust is asked about before its agent's tab opens", function()
    local path = directory("untrusted agent")
    needing_trust(path, { { 'sandbox.presets "rust"', 'sandbox.presets "swift"' } })
    local prompts = answering({ "Don't trust" })
    local decided = {}
    replace(cli, "trust_decide", function(p, decision, shown)
        decided[#decided + 1] = { p, decision, shown }
        return "recorded"
    end)
    local shown = 0
    fake_pi(function()
        shown = shown + 1
    end)
    tabs.open({ path = path, label = "Agent" })
    wait_for(function() return shown == 1 end)
    assert(prompts[1]:find('sandbox.presets "swift"  (new)', 1, true), prompts[1])
    assert(not prompts[1]:find('"rust"  (new)', 1, true), prompts[1])
    assert(prompts[1]:find(".pi/extensions", 1, true), prompts[1])
    equal({ { path, "deny", { 'sandbox.presets "rust"', 'sandbox.presets "swift"' } } }, decided)
end)

test("dismissing or cancelling the trust question records nothing and opens nothing", function()
    local path = directory("dismissed agent")
    needing_trust(path, { { 'sandbox.presets "rust"' } })
    replace(cli, "trust_decide", function() error("must not record") end)
    fake_pi(function() error("must not open") end)
    for _, answer in ipairs({ "Cancel", false }) do
        local prompts = answering({ answer or nil })
        local tabs_before = #vim.api.nvim_list_tabpages()
        tabs.open({ path = path, label = "Agent" })
        wait_for(function() return #prompts == 1 end)
        vim.wait(50)
        equal(tabs_before, #vim.api.nvim_list_tabpages())
    end
end)

test("grants that changed while the question was open are asked about again", function()
    local path = directory("changed agent")
    needing_trust(path, { { 'sandbox.presets "rust"' }, { 'sandbox.presets "rust"', 'sandbox.filesystem."~/.ssh" = "read"' } })
    local prompts = answering({ "Trust", "Trust" })
    local decided = {}
    replace(cli, "trust_decide", function(_, _, shown)
        decided[#decided + 1] = shown
        return #decided == 1 and "changed" or "recorded"
    end)
    local shown = 0
    fake_pi(function()
        shown = shown + 1
    end)
    tabs.open({ path = path, label = "Agent" })
    wait_for(function() return shown == 1 end)
    equal(2, #prompts)
    assert(prompts[2]:find("~/.ssh", 1, true), prompts[2])
    equal({ { 'sandbox.presets "rust"' }, { 'sandbox.presets "rust"', 'sandbox.filesystem."~/.ssh" = "read"' } }, decided)
end)

test("trust decisions pass the shown grants and read a change from the exit code", function()
    local calls = {}
    replace(util, "exec", function(cmd)
        calls[#calls + 1] = cmd
        return { code = #calls == 1 and 0 or 4, stdout = "", stderr = "" }
    end)
    equal("recorded", cli.trust_decide("/r", "allow", {}))
    equal({ "piton", "trust", "allow", "/r", "--grants", "[]" }, calls[1])
    equal("changed", cli.trust_decide("/r", "deny", { "a" }))
    equal('["a"]', calls[2][6])
end)

test("a decided repository opens without a question", function()
    local path = directory("trusted agent")
    replace(trust_state, "state", "trusted")
    replace(vim.ui, "select", function() error("must not ask") end)
    replace(cli, "trust_decide", function() error("must not record") end)
    local shown = 0
    fake_pi(function()
        shown = shown + 1
    end)
    tabs.open({ path = path, label = "Agent" })
    wait_for(function() return shown == 1 end)
end)

test("tab labels truncate Unicode at a word and source tabs don't open chat", function()
    equal("Short", tabs.tab_label("Short"))
    local long = ("猫 "):rep(30)
    assert(vim.fn.strchars(tabs.tab_label(long)) <= 41)
    assert(vim.endswith(tabs.tab_label(long), "…"))
    fake_pi(function() error("source must not open chat") end)
    local source = directory("source only")
    tabs.switch_to_source(source, "missing.txt")
    equal({ icon = config.get().icons.source, name = "source only" }, vim.t.piton_label)
end)

test("picker uses configured icons, explicit Snacks module, and current worker activity", function()
    local source = directory("picker source")
    local agent = { path = directory("picker worker"), source = source, label = "Worker" }
    piton.setup({ icons = { agent = "A", source = "S" } })
    replace(lookup, "current_source", function() return source, source end)
    replace(lookup, "list", function()
        return { { agent = agent, sessions = { { key = 1, status = "working" } } } }
    end)
    local opened = false
    fake_picker(function(opts)
        opened = true
        equal("Agents", opts.title)
        equal("S ", opts.format(opts.items[1])[1][1])
        local parts = opts.format(opts.items[2])
        equal("A ", parts[1][1])
        equal(" · working", parts[3][1])
    end)
    piton.pick()
    assert(opened)
end)

test("new-agent picker loads mocked queue without credentials or real providers", function()
    local source = directory("queue source")
    replace(lookup, "current_source", function() return source, source end)
    replace(lookup, "list", function() return {} end)
    local queue = require("piton.queue")
    replace(queue, "load", function() return {} end)
    local picker = { closed = false, update_titles = function() end, find = function() end }
    fake_picker(function(opts)
        assert(opts.title:find("loading", 1, true))
        equal("named", opts.finder()[1].entry.kind)
        return picker
    end)
    piton.new()
    assert(picker.title:find("0 Todo", 1, true))
end)

-- Queue fakes: `piton config get` answers for the tracker, the forge, and two MCP registrations, and one GraphQL
-- endpoint per provider. Nothing reaches a real daemon or provider.
local GITHUB_TRACKER = {
    provider = "github",
    mcp_server = "github-tracker",
    repository = { owner = "o", repo = "r" },
    project = { owner = "o", owner_type = "user", number = 1 },
    fields = {
        status = {
            field = "Status",
            values = {
                backlog = "Backlog",
                todo = "Todo",
                in_progress = "In Progress",
                in_review = "In Review",
                done = "Done",
                canceled = "Canceled",
            },
        },
        priority = { field = "Priority", values = {} },
    },
    labels = { groups = { kind = { values = { epic = { name = "Kind: Epic" } } } } },
}
local LINEAR_TRACKER = {
    provider = "linear",
    mcp_server = "linear",
    team = "ENG",
    statuses = {
        projects = {
            backlog = "Backlog",
            todo = "Planned",
            in_progress = "In Progress",
            in_review = "In Review",
            done = "Completed",
            canceled = "Canceled",
        },
        issues = {
            backlog = "Backlog",
            todo = "Todo",
            in_progress = "In Progress",
            in_review = "In Review",
            done = "Done",
            canceled = "Canceled",
        },
    },
}
local GITHUB_FORGE = { provider = "github", mcp_server = "github", repository = { owner = "o", repo = "r" } }

--- A role as `piton config get tracker|forge` prints it: nil is absent, `{ provider = "none" }` disabled, any other
--- table on with that config (piton validated it).
local function role(source, value)
    local path = source .. "/.piton/config.toml"
    if value == nil then
        return { state = "off", reason = "absent" }
    elseif value.provider == "none" then
        return { state = "off", reason = "disabled", path = path }
    end
    return { state = "on", path = path, config = value }
end

local function fake_roles(source, tracker, forge)
    local function part(value)
        return { code = 0, stdout = vim.json.encode(role(source, value)) }
    end
    local responses = {
        tracker = part(tracker),
        forge = part(forge),
        mcp = {
            code = 0,
            stdout = vim.json.encode({
                servers = {
                    { name = "github", config = { headers = { Authorization = "Bearer ${FORGE_TOKEN}" } } },
                    { name = "github-tracker", config = { headers = { Authorization = "Bearer ${TRACKER_TOKEN}" } } },
                    { name = "linear", config = { headers = { Authorization = "Bearer ${LINEAR_KEY}" } } },
                },
            }),
        },
    }
    replace(util, "exec", function(cmd)
        equal({ "piton", "config", "get" }, { cmd[1], cmd[2], cmd[3] })
        return assert(responses[cmd[4]], cmd[4])
    end)
end

local function board_item(status, typename, number, title, repository)
    return {
        status = { name = status },
        content = {
            __typename = typename,
            number = number,
            title = title,
            url = "https://github.com/o/r/" .. number,
            state = "OPEN",
            repository = { nameWithOwner = repository or "o/r" },
            labels = { nodes = {} },
        },
    }
end

local function pull_request(number, title, author)
    return { number = number, title = title, url = "https://github.com/o/r/" .. number, author = author }
end

-- Answers each provider query and records which ones ran: { query, credential, detail }, and the variables of
-- each, in the same order.
local function fake_providers(responses)
    local queue = require("piton.queue")
    local requests, sent = {}, {}
    replace(queue, "post", function(connection, _, _, query, variables)
        table.insert(sent, { query = query, variables = variables })
        local function ok(data)
            return { status = 200, body = { data = data } }
        end
        local function page(nodes)
            return { nodes = nodes, pageInfo = { hasNextPage = false } }
        end
        if query:find("pullRequests", 1, true) then
            table.insert(requests, { "pull_requests", connection.credential, variables.owner .. "/" .. variables.repo })
            return ok({ viewer = { login = "me" }, repository = { pullRequests = page(responses.open or {}) } })
        elseif query:find("projectV2", 1, true) then
            table.insert(requests, { "board", connection.credential })
            return ok({ owner = { projectV2 = { items = page(responses.board or {}) } } })
        elseif query:find("viewer { id }", 1, true) then
            return ok({ viewer = { id = "u" } })
        elseif query:find("projects(", 1, true) then
            return ok({ projects = page(variables.status == "Planned" and responses.linear_projects or {}) })
        elseif query:find("issues(", 1, true) then
            table.insert(requests, { "linear", connection.credential, variables.state })
            return ok({ issues = page(variables.state == "Todo" and responses.linear or {}) })
        end
        error("unexpected query: " .. query)
    end)
    return requests, sent
end

local function summary(items)
    return vim.tbl_map(function(item)
        -- A Task reads as `task:<parent>`.
        local kind = item.kind.kind == "task" and ("task:" .. item.kind.parent.kind) or item.kind.kind
        return { item.id, item.section, kind, item.kind.board }
    end, items)
end

local OPEN = {
    pull_request(5, "Off-board PR", { login = "alice" }),
    pull_request(7, "Board PR", { login = "bob" }),
    pull_request(8, "My PR", { login = "me" }),
    pull_request(9, "My board PR", { login = "me" }),
    pull_request(10, "Ghost PR"),
}

test("GitHub tracker and forge list each incoming pull request once, board ones first with their Status", function()
    local source = directory("github queue")
    local queue = require("piton.queue")
    fake_roles(source, GITHUB_TRACKER, GITHUB_FORGE)
    local requests = fake_providers({
        board = {
            board_item("Backlog", "PullRequest", 7, "Board PR"),
            board_item("Todo", "Issue", 3, "An issue"),
            board_item("Todo", "PullRequest", 9, "My board PR"),
            -- On the board, but not an open PR of the forge's repository.
            board_item("Todo", "PullRequest", 11, "Merged PR"),
            board_item("Todo", "PullRequest", 4, "Elsewhere", "o/other"),
            board_item("Todo", "Issue", 6, "Other repository's issue", "o/other"),
        },
        open = OPEN,
    })
    local items = queue.load(source)
    equal({
        { "github:o/r#3", "todo", "task:none", nil },
        { "github:o/r#7", "pull_requests", "pr", "backlog" },
        { "github:o/r#5", "pull_requests", "pr", nil },
        { "github:o/r#10", "pull_requests", "pr", nil },
    }, summary(items))
    equal("/pr #7 Board PR ", queue.command(items[2]))
    -- Each role reads with its own registration's credential.
    equal({ { "board", "TRACKER_TOKEN" }, { "pull_requests", "FORGE_TOKEN", "o/r" } }, requests)
end)

test("Linear tracker with a GitHub forge lists the forge's incoming pull requests after the issues", function()
    local source = directory("linear queue")
    local queue = require("piton.queue")
    fake_roles(source, LINEAR_TRACKER, {
        provider = "github",
        mcp_server = "github",
        repository = { owner = "acme", repo = "app" },
    })
    local requests = fake_providers({
        linear = {
            {
                id = "i1",
                identifier = "ENG-1",
                title = "A standalone Task",
                url = "https://linear.app/i1",
                priority = 0,
                prioritySortOrder = 1,
            },
        },
        open = OPEN,
    })
    local items = queue.load(source)
    equal({
        { "linear:issue:i1", "todo", "task:none", nil },
        { "github:acme/app#5", "pull_requests", "pr", nil },
        { "github:acme/app#7", "pull_requests", "pr", nil },
        { "github:acme/app#10", "pull_requests", "pr", nil },
    }, summary(items))
    equal({
        { "linear", "LINEAR_KEY", "Todo" },
        { "linear", "LINEAR_KEY", "Backlog" },
        { "pull_requests", "FORGE_TOKEN", "acme/app" },
    }, requests)
end)

test("without a GitHub forge the queue lists no pull requests, board ones included", function()
    local source = directory("no forge queue")
    local queue = require("piton.queue")
    local board = {
        board_item("Todo", "Issue", 3, "An issue"),
        board_item("Backlog", "PullRequest", 7, "Board PR"),
    }
    for _, forge in ipairs({ vim.NIL, { provider = "none" } }) do
        fake_roles(source, GITHUB_TRACKER, forge ~= vim.NIL and forge or nil)
        local requests = fake_providers({ board = board, open = OPEN })
        equal({ { "github:o/r#3", "todo", "task:none", nil } }, summary(queue.load(source)))
        equal({ { "board", "TRACKER_TOKEN" } }, requests)
    end
    fake_roles(source, LINEAR_TRACKER, { provider = "none" })
    fake_providers({ linear = {}, open = OPEN })
    equal({}, queue.load(source))
end)

test("without a tracker a GitHub forge still lists its pull requests", function()
    local source = directory("forge only queue")
    local queue = require("piton.queue")
    for _, tracker in ipairs({ vim.NIL, { provider = "none" } }) do
        fake_roles(source, tracker ~= vim.NIL and tracker or nil, GITHUB_FORGE)
        local requests = fake_providers({ open = OPEN })
        equal({
            { "github:o/r#5", "pull_requests", "pr", nil },
            { "github:o/r#7", "pull_requests", "pr", nil },
            { "github:o/r#10", "pull_requests", "pr", nil },
        }, summary(queue.load(source)))
        equal({ { "pull_requests", "FORGE_TOKEN", "o/r" } }, requests)
    end
end)

test("queue reads its tracker and credential through piton config get", function()
    local source = directory("config source")
    local queue = require("piton.queue")
    local calls = {}
    local function get(value)
        return { code = 0, stdout = vim.json.encode(role(source, value)) }
    end
    local responses = {
        tracker = get(LINEAR_TRACKER),
        forge = get(nil),
        mcp = {
            code = 0,
            stdout = vim.json.encode({
                servers = {
                    { name = "linear", config = { headers = { Authorization = "Bearer ${LINEAR_KEY}" } } },
                },
            }),
        },
    }
    replace(util, "exec", function(cmd)
        equal({ "piton", "config", "get" }, { cmd[1], cmd[2], cmd[3] })
        equal({ "--workspace", source }, { cmd[5], cmd[6] })
        calls[#calls + 1] = cmd[4]
        return responses[cmd[4]]
    end)
    equal("LINEAR_KEY", queue.credential(source, "linear"))
    -- An on role connects with its registration's credential.
    local tracker = queue.tracker(source)
    equal({ "linear", "LINEAR_KEY", "ENG" }, { tracker.kind, tracker.connection.credential, tracker.connection.config.team })
    equal({ "mcp", "tracker", "mcp" }, calls)

    -- Neither a tracker nor a GitHub forge: the queue is unavailable, saying why each is off.
    responses.tracker = get(nil)
    fails("No tracker or GitHub forge configured: no [tracker] in " .. source, function() queue.load(source) end)
    responses.tracker = get({ provider = "none" })
    fails("the tracker is turned off (provider = \"none\" in " .. source .. "/.piton/config.toml)", function()
        queue.load(source)
    end)
    -- A broken file: the resolver's message, unchanged.
    responses.tracker = {
        code = 3,
        stdout = vim.json.encode({ format = 1, error = { kind = "invalid", message = "invalid config.toml" } }),
    }
    fails("invalid config.toml", function() queue.load(source) end)
end)

test("queue tells Epic Tasks from standalone Tasks and starts both with /task", function()
    local queue = require("piton.queue")
    local github = require("piton.queue.github")
    local epic_label = "Kind: Epic"
    local labelled = function(...)
        return { nodes = vim.tbl_map(function(name)
            return { name = name }
        end, { ... }) }
    end
    equal({ kind = "epic" }, github.kind({ labels = labelled(epic_label) }, epic_label))
    equal({ kind = "task", parent = { kind = "none" } }, github.kind({ labels = labelled() }, epic_label))
    -- A sub-issue of an ordinary issue is standalone.
    equal(
        { kind = "task", parent = { kind = "none" } },
        github.kind({ parent = { number = 4, title = "Plain", labels = labelled() } }, epic_label)
    )
    local child = github.kind({ parent = { number = 9, title = "Rollout", labels = labelled(epic_label) } }, epic_label)
    equal({ kind = "task", parent = { kind = "epic", epic = { mention = "#9", marker = "#9", title = "Rollout" } } }, child)
    equal({ kind = "unclassified" }, github.kind({ labels = labelled() }, nil))
    local item = function(kind)
        return { id = "x", section = "todo", mention = "#5", marker = "#5", title = "Build", url = "u", kind = kind }
    end
    equal("/task #5 Build ", queue.command(item(child)))
    equal("/task #5 Build ", queue.command(item({ kind = "task", parent = { kind = "none" } })))
    equal(nil, queue.command(item({ kind = "unclassified" })))
end)

test("an open blocker is anything not Done or Canceled, on the board or off it", function()
    local queue = require("piton.queue")
    for lifecycle, open in pairs({
        backlog = true,
        todo = true,
        in_progress = true,
        in_review = true,
        done = false,
        canceled = false,
    }) do
        equal(open, queue.is_open({ kind = "board", lifecycle = lifecycle }))
    end
    equal(true, queue.is_open({ kind = "native", resolution = "open" }))
    equal(false, queue.is_open({ kind = "native", resolution = "completed" }))
    equal(false, queue.is_open({ kind = "native", resolution = "canceled" }))
    local function related(reference, progress)
        return { blocker = { reference = reference, title = reference, url = "u", status = "s" }, progress = progress }
    end
    equal({ kind = "ready" }, queue.readiness({}))
    equal(
        { kind = "blocked", blockers = { { reference = "#2", title = "#2", url = "u", status = "s" } } },
        queue.readiness({
            related("#1", { kind = "board", lifecycle = "done" }),
            related("#2", { kind = "native", resolution = "open" }),
        })
    )
end)

-- A GitHub blocker node: on the configured Project with `board` as its Status, or off it when nil.
local function github_blocker(number, board, state, reason, repository)
    local items = {}
    if board then
        table.insert(items, { project = { number = 9, owner = { login = "o" } }, status = { name = "Todo" } })
        table.insert(items, { project = { number = 1, owner = { login = "O" } }, status = { name = board } })
    end
    return {
        number = number,
        title = "Blocker " .. number,
        url = "https://github.com/o/r/" .. number,
        state = state or "OPEN",
        stateReason = reason,
        repository = { nameWithOwner = repository or "o/r" },
        projectItems = { nodes = items },
    }
end

local function readiness_summary(items)
    return vim.tbl_map(function(item)
        local readiness = item.readiness
        if readiness.kind == "ready" then
            return { item.id, "ready" }
        end
        return {
            item.id,
            vim.tbl_map(function(blocker)
                return blocker.reference .. " " .. blocker.status
            end, readiness.blockers),
        }
    end, items)
end

test("GitHub queue reads only queued items and marks issues with open blockers, ready ones first", function()
    local source = directory("github blockers")
    local queue = require("piton.queue")
    fake_roles(source, GITHUB_TRACKER, GITHUB_FORGE)
    local function blocked_issue(status, number, blockers)
        local node = board_item(status, "Issue", number, "Issue " .. number)
        node.content.blockedBy = { nodes = blockers }
        return node
    end
    local _, sent = fake_providers({
        board = {
            blocked_issue("Todo", 1, {
                github_blocker(10, "In Progress"),
                github_blocker(11, "Done"),
                -- Off the board: the issue's own state decides.
                github_blocker(12, nil),
                github_blocker(13, nil, "CLOSED", "COMPLETED"),
                github_blocker(14, nil, "CLOSED", "NOT_PLANNED"),
                -- On the board under a Status the configuration doesn't name.
                github_blocker(15, "Triage", "CLOSED", "DUPLICATE"),
                github_blocker(16, "Triage"),
                github_blocker(3, nil, nil, nil, "o/other"),
            }),
            blocked_issue("Todo", 2, { github_blocker(20, "Canceled", "CLOSED", "NOT_PLANNED") }),
            blocked_issue("Todo", 3, {}),
            blocked_issue("Backlog", 4, { github_blocker(40, "Backlog") }),
            blocked_issue("Backlog", 6, {}),
            board_item("Todo", "PullRequest", 7, "Board PR"),
        },
        open = OPEN,
    })
    local items = queue.load(source)
    equal({
        { "github:o/r#2", "ready" },
        { "github:o/r#3", "ready" },
        { "github:o/r#1", { "#10 In Progress", "#12 open", "#16 Triage", "o/other#3 open" } },
        { "github:o/r#6", "ready" },
        { "github:o/r#4", { "#40 Backlog" } },
        { "github:o/r#7", "ready" },
        { "github:o/r#5", "ready" },
        { "github:o/r#10", "ready" },
    }, readiness_summary(items))
    -- The board query asks only for queued items, with the configured names.
    equal('"Status":"Todo","Backlog"', sent[1].variables.queued)
    assert(sent[1].query:find("query: $queued", 1, true))
    -- A blocked item still starts with its usual prompt.
    equal("/task #1 Issue 1 ", queue.command(items[3]))
end)

test("Linear queue marks issues and Projects with open blockers, ready ones first", function()
    local source = directory("linear blockers")
    local queue = require("piton.queue")
    fake_roles(source, LINEAR_TRACKER, nil)
    local function issue(id, relations)
        return {
            id = id,
            identifier = "ENG-" .. id,
            title = "Issue " .. id,
            url = "https://linear.app/" .. id,
            priority = 0,
            prioritySortOrder = tonumber(id),
            inverseRelations = { nodes = relations },
        }
    end
    local function relation(kind, identifier, name, type)
        return {
            type = kind,
            issue = { identifier = identifier, title = identifier, url = "u", state = { name = name, type = type } },
        }
    end
    local function other(name, status, type)
        return { id = name, name = name, url = "https://linear.app/p/" .. name, status = { name = status, type = type } }
    end
    local function dependency(anchor, related_anchor, project)
        return {
            type = "dependency",
            anchorType = anchor,
            relatedAnchorType = related_anchor,
            relatedProject = project,
            project = project,
        }
    end
    local function project(id, relations, inverse)
        return {
            id = id,
            name = "Project " .. id,
            url = "https://linear.app/p/" .. id,
            priority = 0,
            prioritySortOrder = tonumber(id),
            relations = { nodes = relations },
            inverseRelations = { nodes = inverse },
        }
    end
    local _, sent = fake_providers({
        linear = {
            issue("1", {
                relation("blocks", "ENG-10", "In Progress", "started"),
                relation("blocks", "ENG-11", "Done", "completed"),
                relation("blocks", "ENG-12", "Triage", "triage"),
                relation("blocks", "ENG-13", "Won't do", "canceled"),
                -- Not a blocked-by relation.
                relation("related", "ENG-14", "Todo", "unstarted"),
                relation("duplicate", "ENG-15", "Todo", "unstarted"),
            }),
            issue("2", {}),
        },
        linear_projects = {
            -- Stored on this Project (its start waits on the other's end), and on the other Project.
            project("3", { dependency("start", "end", other("A", "In Progress", "started")) }, {
                dependency("end", "start", other("B", "Completed", "completed")),
                dependency("end", "start", other("C", "Paused", "paused")),
            }),
            -- Schedule-only anchors, and this Project blocking another: none block it.
            project("4", {
                dependency("end", "start", other("D", "Planned", "planned")),
                dependency("start", "start", other("E", "Planned", "planned")),
            }, { dependency("start", "end", other("F", "Planned", "planned")) }),
        },
    })
    equal({
        { "linear:project:4", "ready" },
        { "linear:issue:2", "ready" },
        -- A Project blocker is named by its name.
        { "linear:project:3", { "A In Progress", "C Paused" } },
        { "linear:issue:1", { "ENG-10 In Progress", "ENG-12 Triage" } },
    }, readiness_summary(queue.load(source)))
    -- Projects page at 50, under Linear's complexity limit.
    for _, request in ipairs(sent) do
        if request.query:find("projects(", 1, true) then
            assert(request.query:find("projects(first: 50,", 1, true), request.query)
        end
    end
end)

test("the new-agent picker names a blocked item's open blockers in its row, preview, and search text", function()
    local new = require("piton.new")
    local queue = require("piton.queue")
    local item = {
        id = "github:o/r#1",
        section = "todo",
        mention = "#1",
        marker = "#1",
        title = "Build",
        url = "https://github.com/o/r/1",
        kind = { kind = "task", parent = { kind = "none" } },
        readiness = {
            kind = "blocked",
            blockers = {
                { reference = "#440", title = "Relations", url = "https://github.com/o/r/440", status = "In Progress" },
                { reference = "#442", title = "Graph", url = "https://github.com/o/r/442", status = "Todo" },
            },
        },
    }
    equal("blocked by #440, #442", new.blocked_text(item))
    assert(new.search_text(item):find("blocked by #440, #442", 1, true))
    local lines = new.preview_lines(item, "/src")
    equal("Blocked by:", lines[5])
    equal("  #440 Relations (In Progress) https://github.com/o/r/440", lines[6])
    equal("  #442 Graph (Todo) https://github.com/o/r/442", lines[7])
    equal("Prompt: /task #1 Build ", lines[#lines])

    local ready = vim.tbl_extend("force", item, { readiness = { kind = "ready" } })
    equal(nil, new.blocked_text(ready))
    equal("URL: https://github.com/o/r/1", new.preview_lines(ready, "/src")[5])

    -- The row ends with the marker, highlighted as a warning.
    local source = directory("blocked picker")
    replace(lookup, "current_source", function() return source, source end)
    replace(lookup, "list", function() return {} end)
    replace(queue, "load", function() return { item } end)
    local opts
    local picker = { closed = false, update_titles = function() end, find = function() end }
    fake_picker(function(o)
        opts = o
        return picker
    end)
    replace(util, "async", function(run) run() end)
    piton.new()
    local row = opts.format(opts.finder()[1])
    equal({ " · blocked by #440, #442", "DiagnosticWarn" }, row[#row])
end)

test("queue requests run curl in the source through the configured credential hook", function()
    local queue = require("piton.queue")
    local connection = { source = "/p/repo", config = {}, credential = "TOKEN" }
    local runs = {}
    local result = { code = 0, stdout = '{"data":{}}\n200' }
    replace(util, "exec", function(cmd, opts)
        runs[#runs + 1] = { cmd = cmd, cwd = opts.cwd, stdin = opts.stdin }
        return result
    end)
    local function post()
        return queue.post(connection, "https://api", "Bearer {{VAR}}", "query", {})
    end

    -- Default: bare curl, which imports the variable itself; the value never appears in the command.
    equal({ status = 200, body = { data = {} } }, post())
    local curl = runs[1].cmd
    equal("curl", curl[1])
    assert(vim.list_contains(curl, "%TOKEN") and vim.list_contains(curl, "Authorization: Bearer {{TOKEN}}"))
    equal("/p/repo", runs[1].cwd)
    equal({ query = "query", variables = vim.empty_dict() }, vim.json.decode(runs[1].stdin))

    -- A configured hook gets curl and the credential, and its command is what runs.
    local seen
    piton.setup({ queue = { with_credential = function(command, credential)
        seen = credential
        return vim.list_extend({ "fnox", "exec", "--only", credential.variable, "--" }, command)
    end } })
    post()
    equal({ variable = "TOKEN", source = "/p/repo" }, seen)
    equal(vim.list_extend({ "fnox", "exec", "--only", "TOKEN", "--" }, curl), runs[2].cmd)
    equal("/p/repo", runs[2].cwd)

    -- A hook that doesn't return a command refuses before running anything.
    for _, invalid in ipairs({ {}, "curl", { 1 }, { cmd = "curl" } }) do
        piton.setup({ queue = { with_credential = function() return invalid end } })
        fails("must return a command", post)
    end
    equal(2, #runs)

    -- curl can't import the variable: name it, and point at the option.
    piton.setup()
    result = { code = 2, stderr = "curl: Variable 'TOKEN' import failure" }
    fails("TOKEN isn't set for queue requests in /p/repo. Supply it through piton's queue.with_credential", post)
end)

test("close_tab dispatches close or delete through the public API", function()
    local agent = { path = directory("close worker"), label = "Close" }
    local opts
    fake_picker(function(value) opts = value end)
    piton.close_tab(agent)
    equal("Close: Close", opts.title)
    local deleted
    replace(close, "delete", function(value) deleted = value end)
    local picker = { close = function() end }
    opts.confirm(picker, { action = "delete" })
    equal(agent, deleted)
    vim.cmd("tabnew")
    local count = #vim.api.nvim_list_tabpages()
    opts.confirm(picker, { action = "close-tab" })
    equal(count - 1, #vim.api.nvim_list_tabpages())
end)

test("refused worker deletion uses configured confirmation and doesn't force on no", function()
    local agent = { path = directory("kept worker"), label = "Kept" }
    local forced = {}
    replace(cli, "delete", function(path, force)
        equal(agent.path, path)
        forced[#forced + 1] = force
        return { kind = "refused", refusal = { kind = "leftovers", path = path, lines = { "unpushed commit" } } }
    end)
    local asked = false
    piton.setup({ confirm = function(message)
        asked = true
        assert(message:find("unpushed commit", 1, true))
        return false
    end })
    close.delete(agent)
    assert(asked)
    equal({ false }, forced)
end)

test("approved worker deletion retries with force through the daemon", function()
    local agent = { path = directory("deleted worker"), label = "Delete" }
    local forced = {}
    replace(cli, "delete", function(path, force)
        equal(agent.path, path)
        forced[#forced + 1] = force
        if force then return { kind = "deleted", stopped = 1 } end
        return { kind = "refused", refusal = { kind = "leftovers", path = path, lines = { "dirty" } } }
    end)
    piton.setup({ confirm = function() return true end })
    close.delete(agent)
    equal({ false, true }, forced)
end)

local PROTECTED = {
    kind = "protected_files_update",
    into = { kind = "source", checkout = "/p/repo" },
    upstream = "origin/main",
    target = string.rep("a", 40),
    files = { ".piton/config.toml" },
}

local NEW_WORKER = vim.tbl_extend("force", PROTECTED, {
    into = { kind = "new_worker", source = "/p/repo", worker = "/p/repo.workers/x" },
    files = { ".pi/settings.json" },
})

-- Answers each confirmation in turn, recording the questions.
local function answers(list)
    local asked = {}
    piton.setup({ confirm = function(message)
        asked[#asked + 1] = message
        return table.remove(list, 1)
    end })
    return asked
end

test("a protected source update asks before deleting, and the tab closes only after", function()
    local agent = { path = directory("protected worker"), label = "Protected" }
    vim.cmd("tabnew")
    vim.cmd("tcd " .. vim.fn.fnameescape(agent.path))
    local tabs_before = #vim.api.nvim_list_tabpages()
    local calls = {}
    replace(cli, "delete", function(path, force, update)
        calls[#calls + 1] = { force, update and update.kind or "ask", update and update.target }
        if not update then return { kind = "refused", refusal = PROTECTED } end
        return { kind = "deleted", stopped = 0 }
    end)

    -- No to both: kept, the tab with it.
    local asked = answers({ false, false })
    close.delete(agent)
    equal({ { false, "ask" } }, calls)
    assert(asked[1]:find(".piton/config.toml", 1, true) and asked[1]:find("apply these changes", 1, true))
    assert(not asked[1]:find("outside the sandbox", 1, true))
    assert(asked[2]:find("without updating", 1, true))
    equal(tabs_before, #vim.api.nvim_list_tabpages())

    -- Skip the update.
    calls = {}
    answers({ false, true })
    close.delete(agent)
    equal({ { false, "ask" }, { false, "skip" } }, calls)
    equal(tabs_before - 1, #vim.api.nvim_list_tabpages())

    -- Apply the changes, after leftovers were forced.
    calls = {}
    replace(cli, "delete", function(path, force, update)
        calls[#calls + 1] = { force, update and update.kind or "ask", update and update.target }
        if not force then
            return { kind = "refused", refusal = { kind = "leftovers", path = path, lines = { "dirty" } } }
        end
        if not update then return { kind = "refused", refusal = PROTECTED } end
        return { kind = "deleted", stopped = 0 }
    end)
    answers({ true, true })
    close.delete(agent)
    equal({ { false, "ask" }, { true, "ask" }, { true, "approve", PROTECTED.target } }, calls)
end)

test("a new agent's protected files ask before creating, and retry with the approval", function()
    local source = directory("protected source")
    replace(lookup, "current_source", function() return source, source end)
    replace(tabs, "relative_file", function() return nil end)
    local opened = {}
    replace(tabs, "open", function(agent) opened[#opened + 1] = agent.path end)
    local updates = {}
    replace(cli, "create", function(request)
        updates[#updates + 1] = request.update and request.update.target or "ask"
        if not request.update then return { kind = "refused", refusal = NEW_WORKER } end
        return { kind = "created", worker = { path = source .. ".workers/x", source = source, label = "x" } }
    end)

    local asked = answers({ false })
    create.create({ kind = "named", name = "x" })
    equal({ "ask" }, updates)
    equal({}, opened)
    assert(asked[1]:find("runs in the sandbox", 1, true))
    assert(asked[1]:find("The new agent /p/repo.workers/x", 1, true) and asked[1]:find(".pi/settings.json", 1, true))
    assert(asked[1]:find("create the agent", 1, true))

    updates = {}
    answers({ true })
    create.create({ kind = "named", name = "x" })
    equal({ "ask", NEW_WORKER.target }, updates)
    equal({ source .. ".workers/x" }, opened)
end)

test("cli passes the answers and describes the new refusals", function()
    local commands = {}
    replace(util, "exec", function(cmd)
        commands[#commands + 1] = table.concat(cmd, " ")
        return { code = 0, stdout = vim.json.encode({ type = "worker_deleted", stopped = 0 }) }
    end)
    cli.delete("/w", true, { kind = "approve", target = PROTECTED.target })
    cli.delete("/w", false, { kind = "skip" })
    equal({
        "piton worker delete /w --force --approve-protected-files " .. PROTECTED.target .. " --json",
        "piton worker delete /w --skip-source-update --json",
    }, commands)
    assert(cli.describe(PROTECTED):find("Updating /p/repo to origin/main", 1, true))
    assert(cli.describe(NEW_WORKER):find("differ from /p/repo", 1, true))
    local denied = { kind = "update_denied", into = NEW_WORKER.into, files = { ".pi/x" } }
    assert(cli.describe(denied):find("the new agent /p/repo.workers/x", 1, true))
    equal("no socket", cli.describe({ kind = "fetch", checkout = "/p", message = "no socket" }))

    -- A refusal naming a checkout kind this plugin doesn't know is refused at the boundary.
    replace(util, "exec", function()
        local unknown = vim.tbl_extend("force", PROTECTED, { into = { kind = "elsewhere" } })
        return { code = 4, stdout = vim.json.encode({ type = "worker_refused", refusal = unknown }) }
    end)
    local ok, err = pcall(cli.delete, "/w", false)
    assert(not ok and err.message:find("doesn't know", 1, true), vim.inspect(err))
    -- The daemon's message names the setting; the plugin shows it as is.
    equal(
        "mise is enabled",
        cli.describe({ kind = "integration_unavailable", integration = "mise", program = "mise", message = "mise is enabled" })
    )
end)

test("unsaved buffers require confirmation before any daemon deletion", function()
    local agent = { path = directory("unsaved worker"), label = "Unsaved" }
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, agent.path .. "/unsaved.txt")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved" })
    replace(cli, "delete", function() error("must not call daemon after no") end)
    local asked = false
    piton.setup({ confirm = function(message)
        asked = true
        assert(message:find("unsaved.txt", 1, true))
        return false
    end })
    close.delete(agent)
    assert(asked)
    assert(vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].modified)
    vim.api.nvim_buf_delete(buf, { force = true })
end)

test("piton decides whether a checkout is an agent", function()
    replace(util, "git_root", function(path) return path ~= "/loose" and path or nil end)
    local asked = {}
    replace(util, "exec", function(cmd)
        local path = cmd[4]
        asked[#asked + 1] = table.concat(cmd, " ")
        if path == "/p/repo.workers/fix" then
            local worker = { path = path, source = "/p/repo", label = "Fix", item_id = "github:7" }
            return { code = 0, stdout = vim.json.encode({ type = "worker", worker = worker }) }
        end
        local refusal = { kind = "not_a_worker", path = path }
        return { code = 4, stdout = vim.json.encode({ type = "worker_refused", refusal = refusal }) }
    end)
    equal(
        { path = "/p/repo.workers/fix", source = "/p/repo", label = "Fix", item_id = "github:7" },
        lookup.get("/p/repo.workers/fix")
    )
    -- piton refuses a claim without the layout as `not_a_worker`: no agent, no error.
    equal(nil, lookup.get("/p/repo--fix"))
    equal(nil, lookup.get("/p/repo"))
    -- Outside any checkout nothing is asked.
    equal(nil, lookup.get("/loose"))
    equal({
        "piton worker info /p/repo.workers/fix --json",
        "piton worker info /p/repo--fix --json",
        "piton worker info /p/repo --json",
    }, asked)

    -- Any other refusal is piton failing, not a plain checkout.
    replace(util, "exec", function()
        local refusal = { kind = "failed", message = "git is missing" }
        return { code = 4, stdout = vim.json.encode({ type = "worker_refused", refusal = refusal }) }
    end)
    local ok, err = pcall(lookup.get, "/p/repo")
    assert(not ok and type(err) == "table" and err.message:find("git is missing", 1, true), vim.inspect(err))
end)

test("get delegates lookup and notifications use vim.notify", function()
    replace(lookup, "get", function(path)
        equal("/test/path", path)
        return { path = path, source = "/test", label = "Test" }
    end)
    equal("Test", piton.get("/test/path").label)
    local calls = {}
    replace(vim, "notify", function(message, level, opts)
        calls[#calls + 1] = { message, level, opts.title }
    end)
    require("piton.notify").info("info")
    util.async(function() util.refuse("no") end)
    equal({ { "info", vim.log.levels.INFO, "Piton" }, { "no", vim.log.levels.WARN, "Piton" } }, calls)
end)

local failed = 0
local original_notify = vim.notify
for _, case in ipairs(tests) do
    config.setup()
    -- Unexpected coroutine errors must fail the test, not disappear in a UI notification.
    vim.notify = function(message, level)
        if level == vim.log.levels.ERROR then error(message) end
    end
    local ok, err = xpcall(case.run, debug.traceback)
    for i = #restores, 1, -1 do restores[i]() end
    restores = {}
    vim.notify = original_notify
    vim.cmd("silent! tabonly!")
    if ok then
        print("ok   " .. case.name)
    else
        failed = failed + 1
        print("FAIL " .. case.name .. "\n" .. err)
    end
end
vim.fn.delete(scratch, "rf")
print(("%d tests, %d failed"):format(#tests, failed))
if failed > 0 then vim.cmd("cquit 1") else vim.cmd("qa!") end
