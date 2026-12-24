-- Project-local OpenCode MCP integration for ALNvim.
-- Explicit :ALMcpSetup only; never invoked by auto_mcp/LspAttach.
-- Keeps existing OpenCode providers, agents and unrelated MCP registrations.
--
-- Two layouts:
--   single app   <app>/opencode.json, server "al", rules "al_*" / "al_al_<tool>".
--   several apps (app + test folders under one git repository)
--                <repo>/opencode.json, one server per app named
--                "al-<app folder>", rules "al-*" / "al-*_al_<tool>".
-- OpenCode reads opencode.json upward only, from the opened directory to the
-- filesystem root, so per-app files are invisible to a session opened at the
-- repository root. Same-name servers replace each other, so the per-app "al"
-- cannot simply be repeated at the root either. In the second layout the old
-- per-app entries are removed: the root file also applies to every app folder,
-- and keeping both gave "al" plus every "al-*" when an app folder was opened.
local M = {}

local AL_TOOLS = {
  "al_compile", "al_getdiagnostics", "al_symbolsearch",
  "al_getpackagedependencies", "al_getnextobjectid", "al_build",
  "al_downloadsymbols",
}
local TOOL_ACTIONS = {}
for _, tool in ipairs(AL_TOOLS) do
  TOOL_ACTIONS[tool] = true
  TOOL_ACTIONS["al_" .. tool] = true
end
local ROOT_ACTIONS = { ["al-*"] = true }
for _, tool in ipairs(AL_TOOLS) do ROOT_ACTIONS["al-*_" .. tool] = true end

-- Directories never searched for app.json. Dot-directories (.git, .alpackages,
-- .vscode) are skipped too.
local SKIP_DIRS = { node_modules = true, bin = true, obj = true }
local MAX_DEPTH = 6

-- The OpenCode agent written when the file names none: "work-al" is the Windows
-- counterpart of "larry", which does not exist there. Read at call time.
local function default_agent()
  return require("al.platform").is_windows and "work-al" or "larry"
end
-- Every value ALNvim has written itself. Older versions wrote "larry" on
-- Windows too, so both count as ALNvim's own default on every platform.
local OWN_AGENTS = { larry = true, ["work-al"] = true }

local function read(path)
  if vim.fn.filereadable(path) == 0 then return {} end
  local success, lines = pcall(vim.fn.readfile, path)
  if not success then return nil, "cannot read file" end
  local parsed, value = pcall(vim.fn.json_decode, table.concat(lines, "\n"))
  if not parsed or type(value) ~= "table" or vim.islist(value) then
    return nil, "not a JSON object"
  end
  return value
end

local function fail(message)
  vim.notify("AL MCP OpenCode: " .. message, vim.log.levels.ERROR)
  return false
end

local function norm(path)
  return (vim.fs.normalize(vim.fn.fnamemodify(path, ":p")):gsub("/+$", ""))
end

local function owned_server(server, root)
  if type(server) ~= "table" or server.type ~= "local"
      or type(server.command) ~= "table" or #server.command < 3 then
    return false
  end
  local cmd = server.command
  -- A configured AL server for another checkout, or a custom command, is not
  -- ALNvim's to replace. Accept both AL CLI positional-root conventions.
  if cmd[2] ~= "launchmcpserver" then return false end
  for _, part in ipairs(cmd) do
    if part == root then return true end
  end
  return false
end

-- The app folder an AL MCP server in the root file serves, when the server is
-- ALNvim's: a local `<al> launchmcpserver … <app>` whose project path (the
-- last argument) is a folder inside the workspace.
local function owned_root_app(server, ws)
  if type(server) ~= "table" or server.type ~= "local"
      or type(server.command) ~= "table" or #server.command < 3
      or server.command[2] ~= "launchmcpserver" then
    return nil
  end
  local app = server.command[#server.command]
  if type(app) ~= "string" or app:sub(1, #ws + 1) ~= ws .. "/" then return nil end
  return app
end

local function check_shape(cfg)
  if type(cfg.mcp) ~= "nil" and type(cfg.mcp) ~= "table" then
    return "mcp is not an object"
  end
  local mcp = cfg.mcp or {}
  if type(mcp.servers) ~= "nil" and type(mcp.servers) ~= "table" then
    return "mcp.servers is not an object"
  end
  if cfg.permissions ~= nil and (type(cfg.permissions) ~= "table" or not vim.islist(cfg.permissions)) then
    return "permissions is not an array"
  end
  for _, rule in ipairs(cfg.permissions or {}) do
    if type(rule) ~= "table" then return "permissions includes an invalid rule" end
  end
end

-- Keep every rule whose action is not in `drop`, then append the AL rules:
-- `<deny>` first, then one allow per tool.
local function rules(existing, drop, deny, allow_prefix)
  local permissions = {}
  for _, rule in ipairs(existing or {}) do
    if not drop[rule.action] then permissions[#permissions + 1] = rule end
  end
  permissions[#permissions + 1] = { action = deny, resource = "*", effect = "deny" }
  for _, tool in ipairs(AL_TOOLS) do
    permissions[#permissions + 1] = {
      action = allow_prefix .. tool, resource = "*", effect = "allow",
    }
  end
  return permissions
end

local function merge(root, cfg, binary, args)
  -- Return a changed copy, or nil and an explanation of a conflict.
  local bad = check_shape(cfg)
  if bad then return nil, bad end
  local servers = (cfg.mcp or {}).servers or {}
  if servers.al and not owned_server(servers.al, root) then
    return nil, "existing mcp.servers.al is custom or belongs to another project; refusing to overwrite"
  end

  local result = vim.deepcopy(cfg)
  result["$schema"] = result["$schema"] or "https://opencode.ai/config.json"
  result.mcp = result.mcp or {}
  result.mcp.servers = result.mcp.servers or {}
  result.mcp.servers.al = {
    type = "local",
    command = vim.list_extend({ binary }, vim.deepcopy(args)),
    cwd = root,
    codemode = false,
  }
  if result.default_agent == nil then result.default_agent = default_agent() end
  -- Replace only the AL-specific rules, retaining unrelated policy verbatim.
  local drop = vim.tbl_extend("force", { ["al_*"] = true }, TOOL_ACTIONS)
  result.permissions = rules(result.permissions, drop, "al_*", "al_")
  return result
end

-- ── Several apps in one repository ─────────────────────────────────────────

-- Every folder with an app.json under `ws`, sorted.
local function find_apps(ws)
  local apps = {}
  if vim.fn.filereadable(ws .. "/app.json") == 1 then apps[1] = ws end
  for name, kind in vim.fs.dir(ws, {
    depth = MAX_DEPTH,
    skip = function(dir)
      local base = vim.fs.basename(dir)
      return not (base:sub(1, 1) == "." or SKIP_DIRS[base])
    end,
  }) do
    if kind == "file" and vim.fs.basename(name) == "app.json" then
      local dir = vim.fs.dirname(name)
      local base = vim.fs.basename(dir)
      if dir ~= "." and base:sub(1, 1) ~= "." then apps[#apps + 1] = ws .. "/" .. dir end
    end
  end
  table.sort(apps)
  return apps
end

-- The repository root and its apps, when `root` is one of several apps in a
-- git repository. nil for a single app (the per-app layout applies).
function M.workspace(root)
  root = norm(root)
  local ws = vim.fs.root(root, ".git")
  if not ws then return nil end
  ws = norm(ws)
  if ws == root then return nil end
  local apps = find_apps(ws)
  if not vim.tbl_contains(apps, root) then apps[#apps + 1] = root end
  if #apps < 2 then return nil end
  table.sort(apps)
  return ws, apps
end

local function slug(s)
  return (s:lower():gsub("[^%w%-]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""))
end

-- Folder name for a server name: "al-tests" gives "tests", so the server is
-- "al-tests", not "al-al-tests".
local function folder_slug(app)
  local base = slug(vim.fs.basename(app))
  local short = base:gsub("^al%-", "")
  return short ~= "" and short or base
end

-- Server name per app: "al-<folder name, lower case>" (a leading "al-" in the
-- folder name is dropped). Two apps with the same
-- folder name both take their path below the workspace instead
-- (tests/a/core → "al-tests-a-core").
local function server_names(ws, apps)
  local count, names = {}, {}
  for _, app in ipairs(apps) do
    local base = folder_slug(app)
    count[base] = (count[base] or 0) + 1
  end
  for _, app in ipairs(apps) do
    local base = folder_slug(app)
    if app == ws then
      names[app] = "al-" .. base
    elseif count[base] > 1 then
      names[app] = "al-" .. slug(app:sub(#ws + 2))
    else
      names[app] = "al-" .. base
    end
  end
  return names
end

-- Root file for `ws`: the apps in `requested`, plus every app the file serves
-- already (regenerated in the current shape). A server for an app whose
-- app.json is gone is removed. `args_for(app)` gives the launchmcpserver
-- arguments. Return a changed copy and the list of server names, or nil and a
-- conflict.
local function merge_root(ws, cfg, apps, requested, binary, args_for)
  local bad = check_shape(cfg)
  if bad then return nil, bad end
  local names = server_names(ws, apps)
  local exists = {}
  for _, app in ipairs(apps) do exists[app] = true end

  local result = vim.deepcopy(cfg)
  result["$schema"] = result["$schema"] or "https://opencode.ai/config.json"
  result.mcp = result.mcp or {}
  local servers = result.mcp.servers or {}
  local targets = {}
  for _, app in ipairs(requested) do targets[app] = true end
  for key, server in pairs(vim.deepcopy(servers)) do
    local app = owned_root_app(server, ws)
    if app then
      servers[key] = nil
      if exists[app] then targets[app] = true end
    end
  end
  local out = {}
  for _, app in ipairs(apps) do
    if targets[app] then
      local name = names[app]
      if servers[name] ~= nil then
        return nil, "existing mcp.servers[\"" .. name .. "\"] is custom; refusing to overwrite"
      end
      -- pool has no effect while the AL MCP server speaks 2025-11-25 at most
      -- (pooling needs 2026-07-28); it costs nothing and starts to work when
      -- a tool version speaks the new revision.
      servers[name] = {
        type = "local",
        command = vim.list_extend({ binary }, vim.deepcopy(args_for(app))),
        cwd = app,
        codemode = false,
        pool = true,
      }
      out[#out + 1] = name
    end
  end
  result.mcp.servers = servers
  if result.default_agent == nil then result.default_agent = default_agent() end
  result.permissions = rules(result.permissions, ROOT_ACTIONS, "al-*", "al-*_")
  return result, out
end

-- Remove the per-app "al" server and its rules from an app's opencode.json.
-- Return the changed copy (equal to `cfg` when there was nothing to remove)
-- and true when only ALNvim's own defaults are left (the file can go).
local function strip_app(app, cfg)
  local result = vim.deepcopy(cfg)
  local mcp = type(result.mcp) == "table" and result.mcp or nil
  local servers = mcp and type(mcp.servers) == "table" and mcp.servers or nil
  if servers and owned_server(servers.al, app) then
    servers.al = nil
    if next(servers) == nil then mcp.servers = nil end
    if next(mcp) == nil then result.mcp = nil end
  end
  if type(result.permissions) == "table" and vim.islist(result.permissions) then
    local kept = {}
    for _, rule in ipairs(result.permissions) do
      local action = type(rule) == "table" and rule.action
      if not (action == "al_*" or TOOL_ACTIONS[action]) then kept[#kept + 1] = rule end
    end
    result.permissions = #kept > 0 and kept or nil
  end
  local leftover = false
  for key, value in pairs(result) do
    if not ((key == "$schema" and value == "https://opencode.ai/config.json")
        or (key == "default_agent" and OWN_AGENTS[value])) then
      leftover = true
    end
  end
  return result, not leftover
end

-- Warning text when the inotify instances left are too few for `n` AL apps:
-- OpenCode starts every server once per opened directory (three folders
-- assumed), and Neovim runs one AL language server per app. Each process
-- holds 2 instances. nil when there is room, or no inotify.
local function inotify_warning(info, n)
  if not info or n == 0 then return nil end
  local need = 2 * n * (3 + 1)
  local free = info.max - info.used
  if free >= need then return nil end
  return ("%d AL servers start per folder opened in OpenCode, 2 inotify instances each. "
    .. "About %d of %d instances are free; 3 folders plus the language servers need %d. "
    .. "Raise the limit: sudo sysctl fs.inotify.max_user_instances=1024 "
    .. "(keep it in /etc/sysctl.d/)"):format(n, math.max(free, 0), info.max, need)
end

-- ── Writing ────────────────────────────────────────────────────────────────

-- Back up before updating an existing file. Do not clobber an earlier backup:
-- every changed run takes a fresh uniquely named backup.
local function backup(path)
  if vim.fn.filereadable(path) ~= 1 then return true end
  local name = path .. ".alnvim-backup-" .. os.date("%Y%m%d-%H%M%S")
  local n = 1
  while vim.fn.filereadable(name) == 1 do
    name = path .. ".alnvim-backup-" .. os.date("%Y%m%d-%H%M%S") .. "-" .. n
    n = n + 1
  end
  return vim.fn.writefile(vim.fn.readfile(path, "b"), name, "b") == 0
end

-- Write `updated` to `path` (backup first). "same" when unchanged.
local function save(path, existing, updated)
  if vim.deep_equal(updated, existing) then return "same" end
  if not backup(path) then return nil, "cannot create backup of " .. path end
  local ok, why = require("al.json").write(path, updated)
  if not ok then return nil, "cannot write " .. path .. ": " .. tostring(why) end
  return "written"
end

local function configure_app(root, binary, args)
  local path = root .. "/opencode.json"
  local existing, err = read(path)
  if not existing then return fail(path .. " " .. err .. "; left unchanged") end
  local updated, conflict = merge(root, existing, binary, args)
  if not updated then return fail(conflict .. "; left unchanged") end
  local state, why = save(path, existing, updated)
  if not state then return fail(why .. "; left unchanged") end
  if state == "same" then
    vim.notify("AL MCP OpenCode: already up to date", vim.log.levels.INFO)
  else
    vim.notify("AL MCP OpenCode: configured " .. path .. " (restart OpenCode)", vim.log.levels.INFO)
  end
  return true
end

-- Remove the old per-app entries of `app`. Returns a message or nil.
local function clean_app(app)
  local path = app .. "/opencode.json"
  if vim.fn.filereadable(path) ~= 1 then return nil end
  local existing, err = read(path)
  if not existing then return path .. " " .. err .. "; left unchanged" end
  local updated, empty = strip_app(app, existing)
  if vim.deep_equal(updated, existing) then return nil end
  if not backup(path) then return "cannot create backup of " .. path end
  if empty then
    if vim.fn.delete(path) ~= 0 then return "cannot delete " .. path end
    return "removed " .. path .. " (backup kept)"
  end
  local ok, why = require("al.json").write(path, updated)
  if not ok then return "cannot write " .. path .. ": " .. tostring(why) end
  return "removed the per-app AL server from " .. path
end

-- `args`: the launchmcpserver arguments for `root`, or a function
-- `args(app)` for any app (needed for the root file).
-- opts.all: in a workspace with several apps, add every app, not only `root`.
function M.configure(root, binary, args, opts)
  opts = opts or {}
  if not root then return fail("no project root") end
  root = norm(root)
  if vim.fn.filereadable(root .. "/app.json") ~= 1 then
    return fail("app.json missing from " .. root)
  end
  local args_for = type(args) == "function" and args or function() return args end

  local ws, apps = M.workspace(root)
  if not ws then return configure_app(root, binary, args_for(root)) end

  local path = ws .. "/opencode.json"
  local existing, err = read(path)
  if not existing then return fail(path .. " " .. err .. "; left unchanged") end
  local requested = opts.all and apps or { root }
  local updated, names = merge_root(ws, existing, apps, requested, binary, args_for)
  if not updated then return fail(names .. "; left unchanged") end
  local state, why = save(path, existing, updated)
  if not state then return fail(why .. "; left unchanged") end

  local lines = {}
  lines[1] = (state == "same" and "already up to date: " or "configured ")
    .. path .. " — " .. table.concat(names, ", ")
    .. (state == "same" and "" or " (restart OpenCode)")
  for _, app in ipairs(requested) do
    lines[#lines + 1] = clean_app(app)
  end
  vim.notify("AL MCP OpenCode: " .. table.concat(lines, "\n"), vim.log.levels.INFO)
  local warn = inotify_warning(require("al.platform").inotify(), #names)
  if warn then vim.notify("AL MCP OpenCode: " .. warn, vim.log.levels.WARN) end
  return true
end

M._test = {
  merge = merge, owned_server = owned_server, tools = AL_TOOLS,
  merge_root = merge_root, strip_app = strip_app, server_names = server_names,
  find_apps = find_apps, inotify_warning = inotify_warning,
  default_agent = default_agent,
}
return M
