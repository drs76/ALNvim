-- Project-local OpenCode MCP integration for ALNvim.
-- Explicit :ALMcpSetup only; never invoked by auto_mcp/LspAttach.
-- Keeps existing OpenCode providers, agents and unrelated MCP registrations.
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

local function merge(root, cfg, binary, args)
  -- Return a changed copy, or nil and an explanation of a conflict.
  if type(cfg.mcp) ~= "nil" and type(cfg.mcp) ~= "table" then
    return nil, "mcp is not an object"
  end
  local mcp = cfg.mcp or {}
  if type(mcp.servers) ~= "nil" and type(mcp.servers) ~= "table" then
    return nil, "mcp.servers is not an object"
  end
  local servers = mcp.servers or {}
  if servers.al and not owned_server(servers.al, root) then
    return nil, "existing mcp.servers.al is custom or belongs to another project; refusing to overwrite"
  end
  if cfg.permissions ~= nil and (type(cfg.permissions) ~= "table" or not vim.islist(cfg.permissions)) then
    return nil, "permissions is not an array"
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
  if result.default_agent == nil then result.default_agent = "larry" end

  local permissions = {}
  for _, rule in ipairs(result.permissions or {}) do
    if type(rule) ~= "table" then
      return nil, "permissions includes an invalid rule"
    end
    -- Replace only the AL-specific rules, retaining unrelated policy verbatim.
    if rule.action ~= "al_*" and not TOOL_ACTIONS[rule.action] then
      permissions[#permissions + 1] = rule
    end
  end
  permissions[#permissions + 1] = { action = "al_*", resource = "*", effect = "deny" }
  for _, tool in ipairs(AL_TOOLS) do
    permissions[#permissions + 1] = {
      action = "al_" .. tool, resource = "*", effect = "allow",
    }
  end
  result.permissions = permissions
  return result
end

function M.configure(root, binary, args)
  if not root then return fail("no project root") end
  if vim.fn.filereadable(root .. "/app.json") ~= 1 then
    return fail("app.json missing from " .. root)
  end
  local path = root .. "/opencode.json"
  local existing, err = read(path)
  if not existing then return fail(path .. " " .. err .. "; left unchanged") end
  local updated, conflict = merge(root, existing, binary, args)
  if not updated then return fail(conflict .. "; left unchanged") end
  if vim.deep_equal(updated, existing) then
    vim.notify("AL MCP OpenCode: already up to date", vim.log.levels.INFO)
    return true
  end

  -- Back up before updating an existing project. Do not clobber an earlier
  -- backup: every changed run takes a fresh uniquely named backup.
  if vim.fn.filereadable(path) == 1 then
    local backup = path .. ".alnvim-backup-" .. os.date("%Y%m%d-%H%M%S")
    local n = 1
    while vim.fn.filereadable(backup) == 1 do
      backup = path .. ".alnvim-backup-" .. os.date("%Y%m%d-%H%M%S") .. "-" .. n
      n = n + 1
    end
    if vim.fn.writefile(vim.fn.readfile(path, "b"), backup, "b") ~= 0 then
      return fail("cannot create backup; left unchanged")
    end
  end
  local ok, why = require("al.json").write(path, updated)
  if not ok then return fail("cannot write " .. path .. ": " .. tostring(why)) end
  vim.notify("AL MCP OpenCode: configured " .. path .. " (restart OpenCode)", vim.log.levels.INFO)
  return true
end

M._test = { merge = merge, owned_server = owned_server, tools = AL_TOOLS }
return M
