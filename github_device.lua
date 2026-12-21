-------------------------------------------------
-- GitHub Device Login (⌃⌥⌘L)
-- Copy a device code (e.g. from `gh auth login`), press the hotkey:
-- github_device/login.mjs (Playwright) opens github.com/login/device in
-- Brave with its own profile, types the code, clicks Continue and Authorize.
-- The first run asks you to sign in to GitHub once in that window.
-------------------------------------------------
local M = {}

local DIR = hs.configdir .. "/github_device"
local NODE = hs.fs.attributes("/opt/homebrew/bin/node") and "/opt/homebrew/bin/node" or "/usr/local/bin/node"

-- "abcd-1234" / "ABCD1234" -> "ABCD1234"; nil if it is not a device code.
function M.parseCode(text)
    local a, b = (text or ""):upper():match("^%s*(%w%w%w%w)%-?(%w%w%w%w)%s*$")
    return a and (a .. b) or nil
end

local task
function M.run()
    local code = M.parseCode(hs.pasteboard.getContents())
    if not code then
        hs.alert.show("Copy a GitHub device code (XXXX-XXXX) first")
        return
    end
    if not hs.fs.attributes(DIR .. "/node_modules") then
        hs.alert.show("Device login: run `npm install` in " .. DIR, 5)
        return
    end
    if task and task:isRunning() then task:terminate() end
    task = hs.task.new(NODE, function(rc, out, err)
        print("[github_device] rc=" .. rc .. " " .. out .. err)
        local msg = { [0] = "GitHub device authorized ✓", [2] = "GitHub rejected the code " .. code,
                      [3] = "Device login: sign-in timed out" }
        hs.alert.show(msg[rc] or "Device login failed — see Console", 4)
    end, function(_, out)
        if out:find("SIGNIN") then hs.alert.show("Sign in to GitHub in the new window (one time)", 5) end
        return true
    end, { DIR .. "/login.mjs", code })
    task:setWorkingDirectory(DIR)
    task:start()
end

assert(M.parseCode(" abcd-1234\n") == "ABCD1234" and M.parseCode("ABCD1234") == "ABCD1234")
assert(not M.parseCode("hello world") and not M.parseCode(nil))

hs.hotkey.bind({"ctrl", "alt", "cmd"}, "L", M.run)

-- Command Palette + Menubar Hub registration (same pattern as xerj.lua)
local env = require("env_loader")
if env.getBool("ENABLE_COMMAND_PALETTE", true) then
    local ok, palette = pcall(require, "command_palette")
    if ok and palette and palette.registerCommand then
        palette.registerCommand({
            id = "github_device_login", title = "GitHub Device Login (⌃⌥⌘L)", category = "Code", icon = "🔑",
            keywords = "github device code login gh auth authorize activate",
            fn = M.run,
        })
    end
end

M.title = "GitHub Device Login"
M.icon = function() return "🔑" end
M.buildMenu = function()
    return { { title = "Enter Copied Code  (⌃⌥⌘L)", fn = M.run } }
end
if env.getBool("ENABLE_MENUBAR_HUB", true) then
    local ok, hub = pcall(require, "menubar_hub")
    if ok and hub and hub.registerTool then hub.registerTool(M) end
end

return M
