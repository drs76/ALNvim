-- Pickers and the action list for hosts (docs/catnip-handover.md W6).
--
-- setup({ picker = "select" }) sends the simple pickers to vim.ui.select even
-- when Telescope is installed; actions.list() exports the ALActions table for a
-- host's own command palette.

local T = require("tests.harness")
local describe, it, eq, ok = T.describe, T.it, T.eq, T.ok

if not vim.g.alnvim_loaded then vim.cmd("runtime plugin/al.lua") end

local al      = require("al")
local host    = require("al.host")
local actions = require("al.actions")

local function absent() error("not installed (test)") end

-- A Telescope that records pickers.new and opens nothing.
local TEL_NEW = {}
local FAKE_TEL = {
  ["telescope"]               = {},
  ["telescope.pickers"]       = { new = function(_, o)
    TEL_NEW[#TEL_NEW + 1] = o.prompt_title
    return { find = function() end }
  end },
  ["telescope.finders"]       = { new_table = function(t) return t end },
  ["telescope.config"]        = { values = { generic_sorter = function() return {} end } },
  ["telescope.actions"]       = { select_default = { replace = function() end }, close = function() end },
  ["telescope.actions.state"] = { get_selected_entry = function() end },
}

-- Run fn with Telescope present (the fake) or absent, picker = mode, and
-- vim.ui.select recorded. fn(selects) gets the list of select prompts.
local function with_env(telescope, mode, fn)
  local saved_loaded, saved_pre = {}, {}
  for name, mod in pairs(FAKE_TEL) do
    saved_loaded[name], saved_pre[name] = package.loaded[name], package.preload[name]
    if telescope then package.loaded[name] = mod
    else package.loaded[name] = nil; package.preload[name] = absent end
  end
  local saved_mode, saved_select = al.config.picker, vim.ui.select
  local selects = {}
  al.config.picker = mode
  vim.ui.select = function(_, opts) selects[#selects + 1] = opts.prompt end
  for i = #TEL_NEW, 1, -1 do TEL_NEW[i] = nil end
  local okc, err = xpcall(function() fn(selects) end, debug.traceback)
  for name in pairs(FAKE_TEL) do
    package.loaded[name], package.preload[name] = saved_loaded[name], saved_pre[name]
  end
  al.config.picker, vim.ui.select = saved_mode, saved_select
  if not okc then error(err, 0) end
end

describe("picker option (W6)", function()
  it('picker = "select" uses vim.ui.select even with Telescope installed', function()
    with_env(true, "select", function(selects)
      actions.picker()
      eq({}, TEL_NEW, "Telescope was used")
      eq({ "AL Actions" }, selects)
    end)
  end)

  it('picker = "auto" uses Telescope when it is installed, select when not', function()
    with_env(true, "auto", function(selects)
      actions.picker()
      eq({ "AL Actions" }, TEL_NEW)
      eq({}, selects)
    end)
    with_env(false, "auto", function(selects)
      actions.picker()
      eq({}, TEL_NEW)
      eq({ "AL Actions" }, selects)
    end)
  end)

  it('host.use_telescope follows the option for the other simple pickers', function()
    with_env(true, "select", function() eq(false, host.use_telescope()) end)
    with_env(true, "telescope", function() eq(true, host.use_telescope()) end)
    with_env(false, "telescope", function() eq(false, host.use_telescope()) end)
  end)

  it(':ALSelectCops honours picker = "select"', function()
    local root = vim.fn.tempname() .. "/cops"
    vim.fn.mkdir(root, "p")
    vim.fn.writefile({ '{"name":"c","publisher":"P","version":"1.0.0.0"}' }, root .. "/app.json")
    local lsp = require("al.lsp")
    local saved = lsp.get_root
    lsp.get_root = function() return root end
    local okc, err = pcall(with_env, true, "select", function(selects)
      require("al.cops").picker()
      eq({}, TEL_NEW, "cops used Telescope")
      eq(1, #selects)
    end)
    lsp.get_root = saved
    ok(okc, err)
  end)
end)

describe("actions.list (W6)", function()
  it("exports name, command, key and desc for every action, and the commands exist", function()
    local list = actions.list()
    eq(#actions._test.ACTIONS, #list)
    for _, a in ipairs(list) do
      ok(type(a.name) == "string" and a.name ~= "", vim.inspect(a))
      ok(type(a.command) == "string" and a.command ~= "", vim.inspect(a))
      ok(type(a.key) == "string" and type(a.desc) == "string", vim.inspect(a))
      local name = a.command:match("^(%w+)")
      eq(2, vim.fn.exists(":" .. name), a.name .. " → :" .. name)
    end
  end)

  it("gives every entry the group of its section", function()
    local seen, order = {}, {}
    for _, a in ipairs(actions.list()) do
      ok(type(a.group) == "string" and a.group ~= "", a.name .. " has no group")
      if not seen[a.group] then seen[a.group] = true; order[#order + 1] = a.group end
    end
    eq("Build & Deploy", order[1])
    ok(seen["Debug"] and seen["Help"], vim.inspect(order))
  end)

  it("keeps arguments in the command and returns copies", function()
    local list = actions.list()
    local found
    for _, a in ipairs(list) do if a.command == "ALCodeAction refactor" then found = a end end
    ok(found, "ALCodeAction refactor missing")
    list[1].name = "changed"
    ok(actions.list()[1].name ~= "changed", "list() hands out the internal table")
  end)
end)

-- The explorer, procedures, search and diff pickers under Catnip.
local function with_snacks(catnip, mode, fn)
  local saved, mode0, name0 = rawget(_G, "Snacks"), al.config.picker, host.name
  local picks, greps = {}, {}
  rawset(_G, "Snacks", { picker = {
    pick = function(o) picks[#picks + 1] = o end,
    grep = function(o) greps[#greps + 1] = o end,
  } })
  host.name = function() return catnip and "catnip" or "native" end
  al.config.picker = mode
  local okc, err = xpcall(function() fn(picks, greps) end, debug.traceback)
  rawset(_G, "Snacks", saved)
  host.name, al.config.picker = name0, mode0
  if not okc then error(err, 0) end
end

local function git_repo()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir .. "/src/new", "p")
  vim.fn.system({ "git", "init", "-q", dir })
  vim.fn.writefile({ "codeunit 50100 A { }" }, dir .. "/src/new/A.al")
  return dir
end

describe("Snacks backend for the preview pickers", function()
  it("is used under Catnip only, and not with picker = telescope", function()
    with_snacks(true, "select", function() ok(host.snacks(), "expected Snacks under Catnip") end)
    with_snacks(true, "auto", function() ok(host.snacks(), "expected Snacks under Catnip") end)
    with_snacks(true, "telescope", function() eq(nil, host.snacks()) end)
    with_snacks(false, "select", function() eq(nil, host.snacks(), "native users keep Telescope") end)
  end)

  it("a custom key re-sorts the list and refreshes the title", function()
    with_snacks(true, "select", function(picks)
      local list = { { display = "b", filename = "/b" }, { display = "a", filename = "/a" } }
      require("al.snacks_picker").pick({
        title = function() return "first " .. list[1].display end,
        entries = list,
        keys = { ["<C-s>"] = { "sort", function(_, ctl)
          table.sort(list, function(x, y) return x.display < y.display end)
          ctl.refresh()
        end } },
      })
      local o = picks[1]
      eq("first b", o.title)
      eq({ "b", "a" }, vim.tbl_map(function(i) return i.text end, o.finder()))
      local fake = { find = function(self) self.found = true end }
      o.actions[o.win.input.keys["<C-s>"][1]].action(fake, nil)
      ok(fake.found, "the picker was not refreshed")
      eq("first a", fake.title)
      eq({ "a", "b" }, vim.tbl_map(function(i) return i.text end, o.finder()))
    end)
  end)
end)

describe(":ALDiff with untracked files", function()
  local D = require("al.diff")._test

  it("lists the files of a new folder, not the folder", function()
    -- git status names a wholly untracked folder "src/"; opening it failed.
    local files = vim.tbl_map(function(e) return e.file end, D.get_changed_files(git_repo()))
    eq({ "src/new/A.al" }, files)
  end)

  it("previews a directory entry without an error", function()
    -- A nested git repository is still listed as a folder.
    local dir = git_repo()
    local lines = D.preview_of(dir, { status = "?", file = "src/", abs = dir .. "/src/" })
    eq("table", type(lines))
  end)
end)

describe("opening a URL on Windows", function()
  it("quotes the target, so cmd does not cut it at & or a space", function()
    local cmd = require("al.platform").windows_start_cmd
    eq({ "cmd", "/c", "start", '""', '"http://s/BC/?page=1&tenant=default"' },
      cmd("http://s/BC/?page=1&tenant=default"))
    eq({ "cmd", "/c", "start", '""', '"msedge"', '"C:/a b/c.xlsx"' }, cmd("C:/a b/c.xlsx", "msedge"))
  end)
end)

describe("package cache folder", function()
  it("follows packagecachepath", function()
    local saved = al.config.packagecachepath
    al.config.packagecachepath = "symbols"
    local got = require("al.lsp").package_cache("/p")
    al.config.packagecachepath = saved
    eq("/p/symbols", got)
  end)
end)
