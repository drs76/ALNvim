-- OpenCode AL MCP: project-local, idempotent, and safe updates.
local T = require("tests.harness")
local describe, it, eq, ok = T.describe, T.it, T.eq, T.ok
local module = require("al.opencode_mcp")
local merge = module._test.merge

local function args(root)
  return { "launchmcpserver", "--transport", "stdio", "--packagecachepath",
    root .. "/.alpackages", "--", root }
end

local function changed(root, cfg)
  return merge(root, cfg, "/home/dav/.dotnet/tools/al", args(root))
end

local function project()
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  vim.fn.writefile({ "{}" }, root .. "/app.json")
  return root
end

local function read(root)
  return vim.fn.json_decode(table.concat(vim.fn.readfile(root .. "/opencode.json"), "\n"))
end

describe("OpenCode MCP merge", function()
  it("creates a project-local MCP and exactly seven prefixed allow rules", function()
    local root = "/tmp/al-test"
    local config = changed(root, {})
    eq("local", config.mcp.servers.al.type)
    eq(root, config.mcp.servers.al.cwd)
    eq(false, config.mcp.servers.al.codemode)
    eq(8, #config.permissions)
    eq("al_*", config.permissions[1].action)
    eq("deny", config.permissions[1].effect)
    for i, tool in ipairs(module._test.tools) do
      eq("al_" .. tool, config.permissions[i + 1].action)
      eq("allow", config.permissions[i + 1].effect)
    end
	eq("al_al_downloadsymbols", config.permissions[8].action)
    eq("allow", config.permissions[8].effect)
  end)

  it("defaults to the agent of the platform and never replaces a chosen one", function()
    local platform = require("al.platform")
    local saved = platform.is_windows
    local got = {}
    for _, windows in ipairs({ true, false }) do
      platform.is_windows = windows
      got[#got + 1] = changed("/tmp/al-test", {}).default_agent
      got[#got + 1] = changed("/tmp/al-test", { default_agent = "mine" }).default_agent
    end
    platform.is_windows = saved
    eq({ "work-al", "mine", "larry", "mine" }, got)
  end)

  it("upgrades legacy permissions and preserves unrelated configuration", function()
    local root = "/tmp/al-test"
    local existing = {
      default_agent = "custom-agent",
      providers = { custom = { name = "custom" } },
      mcp = { servers = {
        other = { type = "remote", url = "https://example.invalid" },
        al = { type = "local", command = { "al", "launchmcpserver", root }, cwd = root },
      } },
      permissions = {
        { action = "shell", resource = "*", effect = "deny" },
        { action = "al_compile", resource = "*", effect = "allow" },
      },
    }
    local updated = changed(root, existing)
    eq("custom-agent", updated.default_agent)
    eq(existing.providers, updated.providers)
    eq(existing.mcp.servers.other, updated.mcp.servers.other)
    eq(existing.permissions[1], updated.permissions[1])
    eq(9, #updated.permissions)
    eq("al_*", updated.permissions[2].action)
    eq("al_al_compile", updated.permissions[3].action)
    eq("al_compile", existing.permissions[2].action) -- input not mutated
    eq(updated, changed(root, updated)) -- merge is idempotent
  end)

  it("refuses to replace a custom AL MCP server or an invalid permissions object", function()
    local root = "/tmp/al-test"
    local result, err = changed(root, { mcp = { servers = {
      al = { type = "local", command = { "my-custom-mcp", "--special" } },
    } } })
    eq(nil, result)
    ok(err:find("refusing to overwrite", 1, true))
    local other = changed(root, { permissions = "invalid" })
    eq(nil, other)
  end)
end)

describe("OpenCode MCP configure", function()
  it("creates file, upgrades existing permissions, then makes no changes on repeat", function()
    local root = project()
    local binary = "al"
    local a = args(root)
    ok(module.configure(root, binary, a))
    local p = root .. "/opencode.json"
    local first = vim.fn.readfile(p)
    eq("al_al_getpackagedependencies", read(root).permissions[5].action)
    ok(module.configure(root, binary, a))
    eq(first, vim.fn.readfile(p))
    local cfg = read(root)
    cfg.permissions[3].action = "al_compile"
    require("al.json").write(p, cfg)
    ok(module.configure(root, binary, a))
    eq("al_al_compile", read(root).permissions[2].action)
    eq(1, #vim.fn.glob(p .. ".alnvim-backup-*", false, true))
  end)

  it("does not rewrite malformed JSON", function()
    local root = project()
    local p = root .. "/opencode.json"
    local invalid = '{ "mcp": , }'
    vim.fn.writefile({ invalid }, p)
    eq(false, module.configure(root, "al", args(root)))
    eq({ invalid }, vim.fn.readfile(p))
  end)
end)
