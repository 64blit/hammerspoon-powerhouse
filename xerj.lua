-------------------------------------------------
-- XERJ Code Search
-- Local code search over indexed folders, backed by a XERJ node
-- (https://github.com/xerj-org/xerj). Runs on 127.0.0.1 with API-key auth.
--
-- .env options:
--   ENABLE_XERJ=1
--   XERJ_BIN=~/.local/bin/xerj
--   XERJ_DATA_DIR=~/.xerj/data
--   XERJ_PORT=9200
--   XERJ_EDITOR_CMD=cursor -g      (called as: <cmd> <path>:<line>)
-------------------------------------------------

local env = require("env_loader")

local M = {}

local BIN = env.getPath("XERJ_BIN", "~/.local/bin/xerj")
local DATA_DIR = env.getPath("XERJ_DATA_DIR", "~/.xerj/data")
local PORT = tostring(env.get("XERJ_PORT", "9200"))
local URL = "http://127.0.0.1:" .. PORT
local MAX_HITS = 40
-- When `xerj service install` wrote this launchd agent, launchd owns the node.
local SERVICE_LABEL = "org.xerj.node"
local SERVICE_PLIST = (os.getenv("HOME") or "") .. "/Library/LaunchAgents/" .. SERVICE_LABEL .. ".plist"
local GUI_DOMAIN = "gui/" .. ((hs.execute("/usr/bin/id -u") or ""):match("%d+") or "501")
local DEBOUNCE_SEC = 0.35

if not hs.fs.attributes(BIN) then
    print("[xerj] Binary not found at " .. BIN .. "; module disabled")
    return M
end

-------------------------------------------------
-- Helpers
-------------------------------------------------

-- The node writes its API key to <data-dir>/admin.key. Read it at run time only.
local function readKey()
    local f = io.open(DATA_DIR .. "/admin.key", "r")
    if not f then return nil end
    local key = f:read("*a") or ""
    f:close()
    key = key:gsub("%s+", "")
    return key ~= "" and key or nil
end

local function authHeaders()
    local key = readKey()
    local headers = { ["Content-Type"] = "application/json" }
    if key then headers["Authorization"] = "ApiKey " .. key end
    return headers
end

local function taskEnv()
    return {
        HOME = os.getenv("HOME") or "",
        PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
        XERJ_URL = URL,
        XERJ_API_KEY = readKey() or "",
        XERJ_DISABLE_FEEDBACK = "1", -- never send field reports
    }
end

local function runXerj(args, onDone)
    local task = hs.task.new(BIN, function(code, out, err)
        if onDone then onDone(code, out or "", err or "") end
    end, args)
    if not task then
        if onDone then onDone(-1, "", "could not start " .. BIN) end
        return nil
    end
    task:setEnvironment(taskEnv())
    task:start()
    return task
end

-------------------------------------------------
-- Node lifecycle
-------------------------------------------------

function M.isRunning(callback)
    hs.http.asyncGet(URL .. "/_cluster/health", authHeaders(), function(status)
        callback(status == 200)
    end)
end

local function hasService()
    return hs.fs.attributes(SERVICE_PLIST) ~= nil
end

-- Start the node if it does not answer. With the launchd agent, load the agent.
-- Without it, `--detach` returns when the node serves.
function M.ensureNode(callback)
    M.isRunning(function(up)
        if up then callback(true) return end
        if hasService() then
            hs.task.new("/bin/launchctl", function()
                hs.timer.doAfter(3, function() M.isRunning(callback) end)
            end, { "bootstrap", GUI_DOMAIN, SERVICE_PLIST }):start()
            return
        end
        runXerj({ "--data-dir", DATA_DIR, "--bind", "127.0.0.1", "--port", PORT, "--detach" },
            function(code, _, err)
                if code ~= 0 then print("[xerj] Node start failed: " .. err) end
                M.isRunning(callback)
            end)
    end)
end

-- With the launchd agent, unload it (it starts again at the next login or "Start Node").
function M.stopNode()
    local function report(code)
        hs.alert.show(code == 0 and "XERJ node stopped" or "XERJ node was not running")
    end
    if hasService() then
        hs.task.new("/bin/launchctl", report, { "bootout", GUI_DOMAIN .. "/" .. SERVICE_LABEL }):start()
    else
        hs.task.new("/usr/bin/pkill", report, { "-f", BIN .. " .*--data-dir " .. DATA_DIR }):start()
    end
end

-- Indexed folders, from the autoindex catalog: { prefix = root folder }
local function fetchRoots(callback)
    local body = hs.json.encode({ size = 500, query = { term = { doc_kind = "run" } } })
    hs.http.asyncPost(URL .. "/autoindex-catalog/_search", body, authHeaders(), function(status, resp)
        local roots = {}
        if status == 200 then
            local data = hs.json.decode(resp or "") or {}
            for _, hit in ipairs((data.hits or {}).hits or {}) do
                local src = hit._source or {}
                if src.prefix and src.root then roots[src.prefix] = src.root end
            end
        end
        callback(roots)
    end)
end

function M.status()
    M.isRunning(function(up)
        if not up then
            hs.alert.show("XERJ: node is not running (" .. URL .. ")", 3)
            return
        end
        fetchRoots(function(roots)
            local names = {}
            for prefix in pairs(roots) do table.insert(names, prefix) end
            table.sort(names)
            local list = #names <= 8 and (": " .. table.concat(names, ", ")) or ""
            hs.alert.show(string.format("XERJ: running on %s\n%d indexed folder(s)%s",
                URL, #names, list), 4)
        end)
    end)
end

-------------------------------------------------
-- Search
-------------------------------------------------

local function firstLine(text)
    for line in (text or ""):gmatch("[^\r\n]+") do
        local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
        if trimmed ~= "" then return trimmed end
    end
    return ""
end

local function hitToChoice(hit, prefix, root)
    local src = hit._source or {}
    local path = src.ax_path or src.path
    if not path then return nil end
    local line = src.line or hit.match_line or src.start_line
    local passage = ((hit.fields or {})._passage or {})[1] or {}
    local snippet = firstLine(src.code or passage.text)
    if snippet == "" then snippet = src.name or src.title or "" end
    local kind = src.kind and ("[" .. src.kind .. "] ") or ""
    return {
        text = path .. (line and (":" .. tostring(math.floor(line))) or ""),
        subText = prefix .. "  ·  " .. kind .. snippet,
        fullPath = root .. "/" .. path,
        line = line and math.floor(line) or nil,
        score = hit._score or 0,
    }
end

-- An index is named "<prefix>-<dataset>". Find the prefix that owns an index name.
local function prefixOfIndex(index, roots)
    local best = nil
    for prefix in pairs(roots) do
        if index:sub(1, #prefix + 1) == prefix .. "-" and (not best or #prefix > #best) then
            best = prefix
        end
    end
    return best
end

-- Search every indexed folder with one request to the node, best hits first.
function M.search(query, callback)
    fetchRoots(function(roots)
        local patterns = {}
        for prefix in pairs(roots) do table.insert(patterns, prefix .. "-*") end
        if #patterns == 0 then callback({}) return end

        local body = hs.json.encode({
            size = MAX_HITS,
            _source = { "ax_path", "path", "line", "start_line", "kind", "name", "title" },
            query = { simple_query_string = { query = query, default_operator = "or" } },
        })
        local url = URL .. "/" .. table.concat(patterns, ",") .. "/_search"
        hs.http.asyncPost(url, body, authHeaders(), function(status, resp)
            local choices = {}
            if status == 200 then
                local data = hs.json.decode(resp or "") or {}
                for _, hit in ipairs((data.hits or {}).hits or {}) do
                    local prefix = prefixOfIndex(hit._index or "", roots)
                    local choice = prefix and hitToChoice(hit, prefix, roots[prefix])
                    if choice then table.insert(choices, choice) end
                end
            else
                print("[xerj] search failed, HTTP " .. tostring(status))
            end
            callback(choices)
        end)
    end)
end

local function openHit(choice)
    if not choice or not choice.fullPath then return end
    local target = choice.fullPath .. (choice.line and (":" .. choice.line) or "")
    local editor = env.get("XERJ_EDITOR_CMD")
    if not editor then
        for _, candidate in ipairs({ "/opt/homebrew/bin/cursor", "/opt/homebrew/bin/code", "/usr/local/bin/code" }) do
            if hs.fs.attributes(candidate) then editor = candidate .. " -g" break end
        end
    end
    if editor then
        local parts = hs.fnutils.split(editor, " ")
        local bin = table.remove(parts, 1)
        table.insert(parts, target)
        local task = hs.task.new(bin, nil, parts)
        if task then task:start() return end
    end
    hs.task.new("/usr/bin/open", nil, { choice.fullPath }):start()
end

local chooser, debounce, lastQuery = nil, nil, ""

function M.showSearch()
    M.ensureNode(function(up)
        if not up then
            hs.alert.show("XERJ: could not start the node. See the Hammerspoon Console.", 4)
            return
        end
        if not chooser then
            chooser = hs.chooser.new(openHit)
            chooser:placeholderText("Code Search (XERJ): type words or a symbol name")
            chooser:searchSubText(false)
            chooser:queryChangedCallback(function(query)
                if debounce then debounce:stop() end
                lastQuery = query
                if query == "" then chooser:choices({}) return end
                debounce = hs.timer.doAfter(DEBOUNCE_SEC, function()
                    M.search(query, function(choices)
                        if query == lastQuery then chooser:choices(choices) end
                    end)
                end)
            end)
        end
        chooser:choices({})
        chooser:query("")
        chooser:show()
    end)
end

-------------------------------------------------
-- Index a folder
-------------------------------------------------

-- XERJ keeps only [a-z0-9] runs joined by "-" in a prefix.
local function defaultPrefix(folder)
    local name = folder:match("([^/]+)/*$") or "project"
    return (name:lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""))
end

function M.indexFolder()
    local picked = hs.dialog.chooseFileOrFolder("Select a folder to index with XERJ",
        os.getenv("HOME"), false, true, false)
    local folder = picked and (picked["1"] or picked[1])
    if not folder then return end

    hs.focus()
    local button, prefix = hs.dialog.textPrompt("XERJ index prefix",
        "Use one prefix for one folder. A prefix must not be the start of another prefix.",
        defaultPrefix(folder), "Index", "Cancel")
    if button ~= "Index" or not prefix or prefix == "" then return end

    M.ensureNode(function(up)
        if not up then hs.alert.show("XERJ: node is not running", 3) return end
        hs.alert.show("XERJ: indexing " .. folder .. " …", 3)
        -- Same mode as the background refresh job (~/.local/bin/xerj-reindex), so a later
        -- refresh of this folder adds, changes and removes files without a rebuild.
        runXerj({ "autoindex", folder, "--prefix", prefix, "--url", URL,
                  "--no-graph", "--code-analyzer", "code", "--yes" }, function(code, out, err)
            local all = out .. "\n" .. err
            -- Exit 3 means "completed, some files skipped" and is a success.
            if all:find("xerj%-done ok=true") then
                hs.alert.show(string.format("XERJ: indexed %s (%s records)",
                    prefix, all:match("records=(%d+)") or "?"), 4)
            else
                print("[xerj] autoindex failed (exit " .. tostring(code) .. "):\n" .. all:sub(-1500))
                hs.alert.show("XERJ: index failed. See the Hammerspoon Console.", 4)
            end
        end)
    end)
end

-------------------------------------------------
-- Command Palette + Menubar Hub registration
-------------------------------------------------

local okPalette, palette = false, nil
if env.getBool("ENABLE_COMMAND_PALETTE", true) then
    okPalette, palette = pcall(require, "command_palette")
end
if okPalette and palette and palette.registerCommand then
    palette.registerCommand({
        id = "xerj_search", title = "Code Search (XERJ)", category = "Code", icon = "🔎",
        keywords = "xerj code search symbol definition find grep repo index",
        fn = M.showSearch,
    })
    palette.registerCommand({
        id = "xerj_index", title = "XERJ: Index a Folder", category = "Code", icon = "🗂️",
        keywords = "xerj index autoindex folder repo add",
        fn = M.indexFolder,
    })
    palette.registerCommand({
        id = "xerj_status", title = "XERJ: Node Status", category = "Code", icon = "📡",
        keywords = "xerj status node health running indexed",
        fn = M.status,
    })
end

-- Menubar Hub tool interface (see menubar_hub.lua)
M.title = "Code Search (XERJ)"
M.icon = function() return "🔎" end
M.buildMenu = function()
    return {
        { title = "Search Code…", fn = M.showSearch },
        { title = "Index a Folder…", fn = M.indexFolder },
        { title = "-" },
        { title = "Node Status", fn = M.status },
        { title = "Start Node", fn = function() M.ensureNode(function() M.status() end) end },
        { title = "Stop Node", fn = M.stopNode },
    }
end

if env.getBool("ENABLE_MENUBAR_HUB", true) then
    local okHub, hub = pcall(require, "menubar_hub")
    if okHub and hub and hub.registerTool then hub.registerTool(M) end
end

return M
