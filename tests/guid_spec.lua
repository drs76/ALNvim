-- guid.lua — the one GUID generator and :ALNewGuid.

local T = require("tests.harness")
local describe, it, eq, ok = T.describe, T.it, T.eq, T.ok
local G = require("al.guid")

local V4 = "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"

describe("guid.new", function()
  it("returns a lowercase version-4 GUID, distinct on every call", function()
    local seen = {}
    for _ = 1, 500 do
      local g = G.new()
      ok(g:match(V4), g)
      eq(g, g:lower())
      ok(not seen[g], "duplicate " .. g)
      seen[g] = true
    end
  end)

  it("is the generator project.lua uses for app.json ids", function()
    eq(require("al.project")._test.gen_uuid, G.new)
  end)
end)

describe("guid.format", function()
  it("braced = uppercase in braces, the form AL code reads", function()
    local g = "6f9619ff-8b86-4011-b42d-00c04fc964ff"
    eq(G.format(g, false), g)
    eq(G.format(g, true), "{6F9619FF-8B86-4011-B42D-00C04FC964FF}")
  end)
end)

describe(":ALNewGuid", function()
  if not vim.g.alnvim_loaded then vim.cmd("runtime plugin/al.lua") end

  local function scratch(line, col)
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
    vim.api.nvim_win_set_cursor(0, { 1, col })
    return buf
  end

  it("puts the GUID after the cursor and in the unnamed register", function()
    local line = "    MyGuid := '';"
    local buf = scratch(line, line:find("'") - 1)  -- on the opening quote
    local on = vim.notify; vim.notify = function() end
    vim.cmd("ALNewGuid")
    vim.notify = on
    local got = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
    local g = got:match("'(.-)'")
    ok(g and g:match(V4), got)
    eq(vim.fn.getreg('"'), g)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("! inserts the braced uppercase form", function()
    local buf = scratch("x", 0)
    local on = vim.notify; vim.notify = function() end
    vim.cmd("ALNewGuid!")
    vim.notify = on
    local got = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
    ok(got:match("^x{%x+%-%x+%-4%x+%-[89AB]%x+%-%x+}$"), got)
    eq(got, got:upper():gsub("^X", "x"))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("puts at the cursor when called in insert mode", function()
    local buf = scratch("ab", 1)
    local g = G.insert({ insert = true, quiet = true })
    eq(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], "a" .. g .. "b")
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)
