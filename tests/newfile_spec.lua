-- The tool's server reads the project's .al file list once, at startup. A file
-- created later gets null for textDocument/formatting even after it is saved
-- (conform: "No result returned from LSP formatter"). The first save of such a
-- file restarts the server; a null format answer becomes [] plus a message.

local T = require("tests.harness")
local describe, it, eq, ok = T.describe, T.it, T.eq, T.ok

local A = require("al.agentic_lsp")

local function with_clients(clients, fn)
  local orig = vim.lsp.get_clients
  vim.lsp.get_clients = function() return clients end
  local okk, err = pcall(fn)
  vim.lsp.get_clients = orig
  if not okk then error(err, 0) end
end

describe("agentic_lsp.on_write", function()
  it("schedules one restart on the first save of a file the server did not see", function()
    local root = vim.fs.normalize(vim.fn.tempname())
    local known = root .. "/src/Old.Codeunit.al"
    local new = root .. "/src/New.Codeunit.al"
    A.known[root] = { [known] = true }
    local buf = vim.api.nvim_create_buf(true, false)
    with_clients({ { root_dir = root } }, function()
      vim.api.nvim_buf_set_name(buf, known)
      eq(A.on_write(buf), false)
      vim.api.nvim_buf_set_name(buf, new)
      eq(A.on_write(buf), true)
      local t = A.debounces[root]
      ok(t and t:get_due_in() > 0, "debounce timer armed")
      eq(A.on_write(buf), false)  -- second save: already counted
    end)
    A.debounces[root]:stop(); A.debounces[root]:close(); A.debounces[root] = nil
    A.known[root] = nil
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("does nothing without an agentic client or a snapshot", function()
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. "/X.al")
    with_clients({}, function() eq(A.on_write(buf), false) end)
    with_clients({ { root_dir = "/nowhere" } }, function() eq(A.on_write(buf), false) end)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)

describe("agentic_lsp.patch_formatting", function()
  it("turns a null format answer into [] with a message, leaves real answers alone", function()
    local answer
    local client = { request = function(_, _, _, handler, bufnr)
      handler(nil, answer, { bufnr = bufnr }, {})
      return true, 1
    end }
    A.patch_formatting(client)
    A.patch_formatting(client)  -- idempotent
    local msgs, on = {}, vim.notify
    vim.notify = function(m) msgs[#msgs + 1] = m end
    local buf = vim.api.nvim_create_buf(true, false)
    local got
    answer = nil
    client:request("textDocument/formatting", {}, function(_, r) got = r end, buf)
    eq(got, {})
    ok(msgs[1] and msgs[1]:find("save the file first"), vim.inspect(msgs))
    answer = vim.NIL
    client:request("textDocument/rangeFormatting", {}, function(_, r) got = r end, buf)
    eq(got, {})
    local edits = { { newText = "x" } }
    answer = edits
    client:request("textDocument/formatting", {}, function(_, r) got = r end, buf)
    eq(got, edits)
    answer = nil
    client:request("textDocument/hover", {}, function(_, r) got = r end, buf)
    eq(got, nil)
    eq(#msgs, 2)
    vim.notify = on
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)
