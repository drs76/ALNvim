-- `al launchmcpserver` arguments. Tool 30.0.42 lowercases option tokens, so
-- --disableTelemetry is never recognised and loaded as a project; several
-- options take many values and swallowed the project path; --ruleset without
-- --codeanalyzers runs no analyzer.
local T = require("tests.harness")
local describe, it, eq, ok = T.describe, T.it, T.eq, T.ok

local al       = require("al")
local altool   = require("al.altool")
local platform = require("al.platform")

local function project(cops)
  local root = vim.fn.tempname()
  vim.fn.mkdir(root .. "/.vscode", "p")
  vim.fn.writefile({ "{}" }, root .. "/app.json")
  if cops then
    require("al.json").write(root .. "/.vscode/alnvim.json", { codeAnalyzers = cops })
  end
  return root
end

-- Run fn with a ruleset configured, the tool's option probe answered by
-- `has`, and no VS Code user settings from the machine.
local function with(has, fn)
  local saved = { al.config.ruleset_path, altool.has_option, platform.vscode_user_settings }
  al.config.ruleset_path = "/rules/codeanalyzer.json"
  altool.has_option = function() return has end
  platform.vscode_user_settings = function() return {} end
  local okc, err = pcall(fn)
  al.config.ruleset_path, altool.has_option, platform.vscode_user_settings =
    saved[1], saved[2], saved[3]
  if not okc then error(err, 0) end
end

local function index(list, value)
  for i, v in ipairs(list) do if v == value then return i end end
end

local build_args = require("al.mcp")._test.build_args

describe("launchmcpserver arguments", function()
  it("never sends --disableTelemetry (the tool loads it as a project)", function()
    with(true, function()
      local args = build_args(project())
      eq(nil, index(args, "--disableTelemetry"))
      eq(nil, index(args, "--telemetryLevel"))
    end)
  end)

  it("ends with -- and the project, so no list option swallows the path", function()
    with(true, function()
      local root = project()
      local args = build_args(root)
      eq(root, args[#args])
      eq("--", args[#args - 1])
    end)
  end)

  it("enables the project's cops with --codeanalyzers, then the ruleset", function()
    with(true, function()
      local root = project({ "${CodeCop}", "${UICop}" })
      local args = build_args(root)
      local i = index(args, "--codeanalyzers")
      ok(i, "--codeanalyzers missing")
      eq({ "${CodeCop}", "${UICop}" }, { args[i + 1], args[i + 2] })
      eq("/rules/codeanalyzer.json", args[index(args, "--ruleset") + 1])
    end)
  end)

  it("uses the default cops when the project has no alnvim.json", function()
    with(true, function()
      local args = build_args(project())
      local i = index(args, "--codeanalyzers")
      ok(i, "--codeanalyzers missing")
      eq("${CodeCop}", args[i + 1])
    end)
  end)

  it("sends no --ruleset when no analyzer is enabled", function()
    with(true, function()
      local args = build_args(project({}))
      eq(nil, index(args, "--codeanalyzers"))
      eq(nil, index(args, "--ruleset"))
    end)
  end)

  it("sends neither to a tool whose help has no --codeanalyzers", function()
    with(false, function()
      local args = build_args(project({ "${CodeCop}" }))
      eq(nil, index(args, "--codeanalyzers"))
      eq(nil, index(args, "--ruleset"))
    end)
  end)

  it("altool.mcp_server_args has no telemetry flag and ends with -- root", function()
    local args = altool.mcp_server_args("/p")
    eq(nil, index(args, "--disableTelemetry"))
    eq({ "--", "/p" }, { args[#args - 1], args[#args] })
  end)

  it("the agentic language server gets no --disableTelemetry", function()
    local agentic = require("al.agentic_lsp")
    local root = project()
    local saved_bin, saved_start, saved_exec = agentic.binary, vim.lsp.start, vim.fn.executable
    local got
    agentic.binary = function() return "/fake/al" end
    vim.fn.executable = function() return 1 end
    vim.lsp.start = function(c) got = c.cmd end
    local okc, err = pcall(agentic.start, 0, root)
    agentic.binary, vim.lsp.start, vim.fn.executable = saved_bin, saved_start, saved_exec
    if not okc then error(err, 0) end
    ok(got, "server not started")
    eq(nil, index(got, "--disableTelemetry"))
  end)
end)
