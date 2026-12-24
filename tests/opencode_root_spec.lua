-- OpenCode AL MCP in a repository with several apps: one root opencode.json,
-- one "al-<app>" server per app, old per-app entries replaced.
local T = require("tests.harness")
local describe, it, eq, ok = T.describe, T.it, T.eq, T.ok
local oc = require("al.opencode_mcp")
local t = oc._test

local BIN = "/home/u/.dotnet/tools/al"

local function args(app)
  return { "launchmcpserver", "--transport", "stdio",
    "--packagecachepath", app .. "/.alpackages",
    "--codeanalyzers", "${CodeCop}", "--ruleset", "/home/u/AL/codeanalyzer.json", "--", app }
end

local function write_json(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  require("al.json").write(path, data)
end

local function read_json(path)
  return vim.fn.json_decode(table.concat(vim.fn.readfile(path), "\n"))
end

-- A repository like bc-dashboard: four apps under src/al, one test app.
local APPS = { "src/al/Core", "src/al/Sales", "src/al/Location",
  "src/al/ExternalLocation", "tests/al-tests" }

local function repo(apps)
  local ws = vim.fs.normalize(vim.fn.fnamemodify(vim.fn.tempname(), ":p"))
  vim.fn.mkdir(ws .. "/.git", "p")
  for _, rel in ipairs(apps or APPS) do
    vim.fn.mkdir(ws .. "/" .. rel, "p")
    vim.fn.writefile({ "{}" }, ws .. "/" .. rel .. "/app.json")
  end
  return ws
end

local function quiet(fn)
  local notify = vim.notify
  local seen = {}
  vim.notify = function(msg, level) seen[#seen + 1] = { msg = msg, level = level } end
  local okk, a, b = pcall(fn)
  vim.notify = notify
  assert(okk, a)
  return a, seen, b
end

-- The root file the user made by hand on 2026-12-19 from five per-app files.
local function handmade(ws)
  local servers = {}
  for name, rel in pairs({
    ["al-core"] = "src/al/Core", ["al-sales"] = "src/al/Sales",
    ["al-location"] = "src/al/Location",
    ["al-externallocation"] = "src/al/ExternalLocation",
    ["al-tests"] = "tests/al-tests",
  }) do
    local app = ws .. "/" .. rel
    servers[name] = {
      codemode = false, cwd = app, type = "local", pool = true,
      command = vim.list_extend({ BIN }, args(app)),
    }
  end
  local permissions = { { action = "al-*", resource = "*", effect = "deny" } }
  for _, tool in ipairs({ "al_compile", "al_getdiagnostics", "al_symbolsearch",
    "al_getpackagedependencies", "al_getnextobjectid", "al_build", "al_downloadsymbols" }) do
    permissions[#permissions + 1] = { action = "al-*_" .. tool, resource = "*", effect = "allow" }
  end
  return {
    ["$schema"] = "https://opencode.ai/config.json",
    default_agent = t.default_agent(),
    mcp = { servers = servers },
    permissions = permissions,
  }
end

describe("OpenCode root file: workspace detection", function()
  it("finds every app below the repository root, skipping dot and package dirs", function()
    local ws = repo()
    vim.fn.mkdir(ws .. "/src/al/Core/.alpackages/x", "p")
    vim.fn.writefile({ "{}" }, ws .. "/src/al/Core/.alpackages/x/app.json")
    vim.fn.mkdir(ws .. "/node_modules/pkg", "p")
    vim.fn.writefile({ "{}" }, ws .. "/node_modules/pkg/app.json")
    local root, apps = oc.workspace(ws .. "/src/al/Core")
    eq(ws, root)
    local want = {}
    for _, rel in ipairs(APPS) do want[#want + 1] = ws .. "/" .. rel end
    table.sort(want)
    eq(want, apps)
  end)

  it("is a single app when the app is the repository root or alone in it", function()
    local ws = repo({})
    vim.fn.writefile({ "{}" }, ws .. "/app.json")
    eq(nil, oc.workspace(ws))
    local one = repo({ "app" })
    eq(nil, oc.workspace(one .. "/app"))
  end)

  it("names servers after the app folder, without a doubled al- prefix", function()
    local ws = "/w"
    local names = t.server_names(ws, { "/w/src/al/Core", "/w/tests/al-tests",
      "/w/src/My App", "/w/a/core2", "/w/b/x/Dup", "/w/c/dup" })
    eq("al-core", names["/w/src/al/Core"])
    eq("al-tests", names["/w/tests/al-tests"])
    eq("al-my-app", names["/w/src/My App"])
    eq("al-b-x-dup", names["/w/b/x/Dup"])   -- same folder name: path below ws
    eq("al-c-dup", names["/w/c/dup"])
  end)
end)

describe("OpenCode root file: merge", function()
  it("builds the same file as the hand-made one from all five apps", function()
    local ws = "/home/u/al/bc-dashboard"
    local apps = {}
    for _, rel in ipairs(APPS) do apps[#apps + 1] = ws .. "/" .. rel end
    local result, names = t.merge_root(ws, {}, apps, apps, BIN, args)
    eq(handmade(ws), result)
    eq(5, #names)
    eq(result, (t.merge_root(ws, result, apps, {}, BIN, args)))  -- idempotent
  end)

  it("keeps apps configured before, drops servers of removed apps, keeps user entries", function()
    local ws = "/w"
    local apps = { "/w/a", "/w/b" }
    local existing = {
      default_agent = "mine",
      provider = { x = { name = "x" } },
      mcp = { servers = {
        ["al-a"] = { type = "local", command = { "old-al", "launchmcpserver", "/w/a" }, pool = true },
        ["al-gone"] = { type = "local", command = { BIN, "launchmcpserver", "/w/gone" } },
        other = { type = "remote", url = "https://example.invalid" },
      } },
      permissions = {
        { action = "bash", resource = "*", effect = "ask" },
        { action = "al-*_al_compile", resource = "*", effect = "allow" },
      },
    }
    local result = t.merge_root(ws, existing, apps, { "/w/b" }, BIN, args)
    eq("mine", result.default_agent)
    eq(existing.provider, result.provider)
    eq(existing.mcp.servers.other, result.mcp.servers.other)
    eq(nil, result.mcp.servers["al-gone"])
    eq(vim.list_extend({ BIN }, args("/w/a")), result.mcp.servers["al-a"].command)
    ok(result.mcp.servers["al-b"])
    eq(existing.permissions[1], result.permissions[1])
    eq(9, #result.permissions)
    eq("al-*", result.permissions[2].action)
  end)

  it("refuses to replace a custom server that has the generated name", function()
    local result, err = t.merge_root("/w", { mcp = { servers = {
      ["al-a"] = { type = "local", command = { "my-mcp", "--x" } } } } },
      { "/w/a", "/w/b" }, { "/w/a" }, BIN, args)
    eq(nil, result)
    ok(err:find("refusing to overwrite", 1, true))
  end)
end)

describe("OpenCode root file: per-app entries", function()
  it("strips the per-app server and rules and reports an empty leftover", function()
    local app = "/w/a"
    local cfg = {
      ["$schema"] = "https://opencode.ai/config.json", default_agent = "larry",
      mcp = { servers = { al = { type = "local", command = { BIN, "launchmcpserver", app } } } },
      permissions = { { action = "al_*", resource = "*", effect = "deny" },
        { action = "al_al_compile", resource = "*", effect = "allow" } },
    }
    local result, empty = t.strip_app(app, cfg)
    eq(true, empty)
    eq(nil, result.mcp)
    eq(nil, result.permissions)
    cfg.default_agent = "work-al"
    eq(true, select(2, t.strip_app(app, cfg)))
    cfg.default_agent = "mine"
    eq(false, select(2, t.strip_app(app, cfg)))
    cfg.default_agent = "larry"
    cfg.provider = { x = {} }
    local kept, empty2 = t.strip_app(app, cfg)
    eq(false, empty2)
    eq(cfg.provider, kept.provider)
  end)

  it("leaves a custom per-app al server alone", function()
    local cfg = { mcp = { servers = { al = { type = "local", command = { "mine", "x", "y" } } } } }
    local result = t.strip_app("/w/a", cfg)
    eq(cfg, result)
  end)
end)

describe("OpenCode root file: configure", function()
  it("writes the root file, adds apps one run at a time, writes no per-app file", function()
    local ws = repo()
    quiet(function() return oc.configure(ws .. "/src/al/Core", BIN, args) end)
    local root = read_json(ws .. "/opencode.json")
    eq({ "al-core" }, vim.tbl_keys(root.mcp.servers))
    eq(0, vim.fn.filereadable(ws .. "/src/al/Core/opencode.json"))
    quiet(function() return oc.configure(ws .. "/tests/al-tests", BIN, args) end)
    root = read_json(ws .. "/opencode.json")
    local keys = vim.tbl_keys(root.mcp.servers)
    table.sort(keys)
    eq({ "al-core", "al-tests" }, keys)
    eq(ws .. "/tests/al-tests", root.mcp.servers["al-tests"].cwd)
    eq(1, #vim.fn.glob(ws .. "/opencode.json.alnvim-backup-*", false, true))
  end)

  it("with all = true writes every app, equal to the hand-made file", function()
    local ws = repo()
    quiet(function() return oc.configure(ws .. "/src/al/Sales", BIN, args, { all = true }) end)
    eq(handmade(ws), read_json(ws .. "/opencode.json"))
  end)

  it("replaces the old per-app setup when run again in that app", function()
    local ws = repo()
    local core, tests = ws .. "/src/al/Core", ws .. "/tests/al-tests"
    local old = function(app, extra)
      local cfg = {
        ["$schema"] = "https://opencode.ai/config.json", default_agent = "larry",
        mcp = { servers = { al = { type = "local", cwd = app, codemode = false,
          command = vim.list_extend({ BIN }, args(app)) } } },
        permissions = { { action = "al_*", resource = "*", effect = "deny" },
          { action = "al_al_build", resource = "*", effect = "allow" } },
      }
      return vim.tbl_extend("force", cfg, extra or {})
    end
    write_json(core .. "/opencode.json", old(core))
    write_json(tests .. "/opencode.json", old(tests, { provider = { x = { name = "x" } } }))
    quiet(function() return oc.configure(core, BIN, args, { all = true }) end)
    eq(0, vim.fn.filereadable(core .. "/opencode.json"))
    eq(1, #vim.fn.glob(core .. "/opencode.json.alnvim-backup-*", false, true))
    local left = read_json(tests .. "/opencode.json")
    eq({ x = { name = "x" } }, left.provider)
    eq(nil, left.mcp)
    eq(nil, left.permissions)
    -- a second run changes nothing and takes no new backup
    local function backups()
      return #vim.fn.glob(ws .. "/**/opencode.json.alnvim-backup-*", false, true)
    end
    local before = backups()
    local text = vim.fn.readfile(ws .. "/opencode.json")
    quiet(function() return oc.configure(core, BIN, args, { all = true }) end)
    eq(before, backups())
    eq(text, vim.fn.readfile(ws .. "/opencode.json"))
  end)

  it("does not rewrite a malformed root file", function()
    local ws = repo()
    local bad = '{ "mcp": , }'
    vim.fn.writefile({ bad }, ws .. "/opencode.json")
    local r = quiet(function() return oc.configure(ws .. "/src/al/Core", BIN, args) end)
    eq(false, r)
    eq({ bad }, vim.fn.readfile(ws .. "/opencode.json"))
  end)

  it("keeps the per-app layout for a single app", function()
    local ws = repo({})
    vim.fn.writefile({ "{}" }, ws .. "/app.json")
    quiet(function() return oc.configure(ws, BIN, args(ws)) end)
    ok(read_json(ws .. "/opencode.json").mcp.servers.al)
  end)
end)

describe("OpenCode root file: inotify", function()
  local function fake_proc(max, owned, other)
    local p = vim.fn.tempname()
    vim.fn.mkdir(p .. "/sys/fs/inotify", "p")
    vim.fn.writefile({ tostring(max) }, p .. "/sys/fs/inotify/max_user_instances")
    local function proc(pid, n, uid)
      vim.fn.mkdir(p .. "/" .. pid .. "/fd", "p")
      for i = 1, n do vim.uv.fs_symlink("anon_inode:inotify", p .. "/" .. pid .. "/fd/" .. i) end
      vim.uv.fs_symlink("/dev/null", p .. "/" .. pid .. "/fd/99")
      return uid
    end
    proc(10, owned, 0)
    proc(11, other, 0)
    return p
  end

  -- Linux only: the fake /proc needs symlinks to files that do not exist.
  if not require("al.platform").is_windows then it("counts the inotify descriptors of this user's processes", function()
    local p = fake_proc(128, 3, 2)
    local uid = vim.uv.fs_stat(p .. "/10").uid
    eq({ max = 128, used = 5 }, require("al.platform").inotify({ proc = p, uid = uid }))
    eq({ max = 128, used = 0 }, require("al.platform").inotify({ proc = p, uid = uid + 1 }))
    local full = fake_proc(4, 3, 3)
    eq({ max = 4, used = 4 }, require("al.platform").inotify({ proc = full, uid = uid }))
  end) end

  it("warns when the free instances cannot hold the servers of three folders", function()
    eq(nil, t.inotify_warning(nil, 5))
    eq(nil, t.inotify_warning({ max = 1024, used = 90 }, 5))
    local msg = t.inotify_warning({ max = 128, used = 90 }, 5)
    ok(msg:find("About 38 of 128", 1, true))
    ok(msg:find("max_user_instances", 1, true))
  end)
end)
