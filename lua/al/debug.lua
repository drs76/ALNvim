-- AL debugging support.
--
-- Two modes are available:
--
--   1. Snapshot debugging (no extra tools required)
--      BC captures a full execution trace server-side. You start a session,
--      perform actions in the BC client, then download the snapshot file.
--      Commands: :ALSnapshotStart / :ALSnapshotFinish
--
--   2. Live attach (requires nvim-dap)
--      Attaches the AL debug adapter to a running BC session.
--      The adapter is the same EditorServices.Host binary used for LSP.
--      Command: :ALAttach  (:ALDebugSetup only configures nvim-dap)
--
-- :ALDebug opens a menu with what applies now: start, stopped or running.

local M    = {}

-- Set when launch/setup_adapter is called; used by global DAP listeners to
-- open URLs in the project-configured browser rather than the system default.
local _current_root = nil
-- Buffer that was active when ALLaunch was invoked — restored by M.close_debug().
local _pre_debug_buf = nil

-- Whether the user wants a browser for this session (launch.json launchBrowser,
-- default true), and whether the adapter has already handed us the web client
-- URL with its debugging context. ALNvim always sends launchBrowser=false to
-- the adapter on Linux/macOS (its own xdg-open crashes it), so these carry the
-- user's intent instead.
--
-- Declared up here, above every function that uses them. register_al_dap_events
-- comes earlier in the file than the code that sets these; a `local` declared
-- after a function is not in scope inside it, so the names there silently
-- became globals — the al/openUri URL (with the debugging context) was never
-- opened, and the wrong-port fallback always was.
local _want_browser = true
local _uri_opened   = false

-- The DAP adapter (16.x+) deserialises breakOnError / breakOnRecordWrite as
-- strict booleans even though the VSCode schema accepts string enum values.
-- "All" → true, anything else ("None", false, nil) → false.
local function to_break_bool(v, default_true)
  if v == nil then return default_true or false end
  if type(v) == "boolean" then return v end
  return v == "All" or v == "ExcludeTry" or v == "ExcludeTemporary"
end
local conn  = require("al.connection")
local lsp   = require("al.lsp")

-- Returns (command, prefix_args) for the adapter, or nil (with a notify) when
-- no usable MS AL extension is installed. The extension is optional for
-- LSP/compile (agentic backend / al compile), but the DAP adapter has no
-- substitute.
--
-- On the native layout that is just the host binary and no prefix. On the
-- dotnet layout (extension 18.0.2668733+) the host is a framework-dependent
-- dll, so the command is the dotnet muxer and the dll becomes the first
-- argument — every adapter flag must follow it.
local function editor_services_host()
  local cmd = require("al.ext").host_cmd()
  if not cmd then
    vim.notify(
      "AL: no usable MS AL extension found — debug adapter (EditorServices.Host) unavailable.\n"
      .. "Run :ALInstallExtension to install it.",
      vim.log.levels.ERROR)
    return nil
  end
  return cmd[1], vim.list_slice(cmd, 2)
end

-- Save UserPassword credentials to the AL LSP credential store before launching.
-- VSCode calls al/saveUsernamePassword on the LSP server before starting the debug
-- adapter; the adapter reads credentials from the store (Windows Credential Manager)
-- rather than from the DAP launch request. Without this call the credential store
-- is empty and the adapter cannot authenticate with BC.
-- Calls cb() immediately if UserPassword auth is not in use or no LSP client exists.
local function save_creds_to_lsp(cfg, user, pass, cb)
  if not user or user == "" then cb(); return end
  local auth = cfg.authentication or ""
  if auth ~= "UserPassword" and auth ~= "NavUserPassword" then cb(); return end
  local clients = vim.lsp.get_clients({ name = "al_language_server" })
  if #clients == 0 then cb(); return end
  local client = clients[1]
  local attached = vim.lsp.get_buffers_by_client_id(client.id)
  local bufnr = (attached and #attached > 0) and attached[1] or 0
  client:request("al/saveUsernamePassword", {
    configuration = cfg,
    credentials   = { username = user, password = pass },
  }, function(err)
    if err then
      vim.notify("AL: Warning — could not save credentials to LSP: " .. tostring(err.message or err),
        vim.log.levels.WARN)
    else
      vim.notify("AL: Credentials saved to LSP credential store (user: " .. (user or "") .. ")",
        vim.log.levels.INFO)
    end
    cb()
  end, bufnr)
end

-- ── Snapshot debugging ────────────────────────────────────────────────────────

-- BC dev snapshot API endpoints (on-prem):
--   POST   <base>/dev/debugging/snapshots           – initialise session
--   GET    <base>/dev/debugging/snapshots/<id>      – download snapshot file
--   DELETE <base>/dev/debugging/snapshots/<id>      – clean up

local function snapshot_base_url(base, tenant)
  return string.format("%s/dev/debugging/snapshots?tenant=%s",
    base, conn.urlencode(tenant or "default"))
end

local function snapshot_id_url(base, sid, tenant)
  return string.format("%s/dev/debugging/snapshots/%s?tenant=%s",
    base, conn.urlencode(tostring(sid)), conn.urlencode(tenant or "default"))
end

-- Initialise a snapshot session on BC.
-- Stores the returned session ID in vim.g.al_snapshot_session.
function M.snapshot_start(root)
  root = root or lsp.get_root()
  if not root then
    vim.notify("AL: No project root found", vim.log.levels.ERROR)
    return
  end

  local cfg = conn.read_launch(root)
  if not cfg then
    vim.notify("AL: No AL launch config found in .vscode/launch.json", vim.log.levels.ERROR)
    return
  end

  local base   = conn.base_url(cfg)
  local tenant = cfg.tenant or "default"

  conn.get_auth(cfg, function(auth)
    local body = vim.fn.json_encode({
      breakOnNext      = cfg.breakOnNext or "WebClient",
      executionContext = cfg.executionContext or "DebugAndProfile",
    })

    local cmd = {
      "curl", "-sL", "--fail", "-X", "POST",
      "-H", "Content-Type: application/json",
      "-d", body,
    }
    vim.list_extend(cmd, auth)
    table.insert(cmd, snapshot_base_url(base, tenant))

    local output = {}
    vim.fn.jobstart(cmd, {
      stdout_buffered = true,
      on_stdout = function(_, data) vim.list_extend(output, data) end,
      on_exit = vim.schedule_wrap(function(_, code)
        if code == 0 then
          local raw = table.concat(output, "")
          local ok, resp = pcall(vim.fn.json_decode, raw)
          local sid = (ok and type(resp) == "table" and resp.sessionId) or "unknown"
          vim.g.al_snapshot_session = tostring(sid)
          vim.g.al_snapshot_root    = root
          vim.notify(
            "AL: Snapshot session started  (id: " .. sid .. ")\n"
            .. "Perform actions in the BC client, then run :ALSnapshotFinish",
            vim.log.levels.INFO)
        else
          vim.notify(
            "AL: Failed to start snapshot session (curl exit " .. code .. ")\n"
            .. "Check server/credentials in .vscode/launch.json",
            vim.log.levels.ERROR)
        end
      end),
    })
  end)
end

-- Download the snapshot file from BC and open it in a new buffer.
function M.snapshot_finish(root)
  local sid = vim.g.al_snapshot_session
  if not sid then
    vim.notify("AL: No active snapshot session. Run :ALSnapshotStart first.", vim.log.levels.WARN)
    return
  end

  root = root or vim.g.al_snapshot_root or lsp.get_root()
  if not root then
    vim.notify("AL: No project root found", vim.log.levels.ERROR)
    return
  end

  local cfg = conn.read_launch(root)
  if not cfg then
    vim.notify("AL: No AL launch config found", vim.log.levels.ERROR)
    return
  end

  local base    = conn.base_url(cfg)
  local tenant  = cfg.tenant or "default"
  local outdir  = root .. "/.snapshots"
  vim.fn.mkdir(outdir, "p")
  local outfile = outdir .. "/snapshot_" .. sid .. ".snapshots"

  conn.get_auth(cfg, function(auth)
    local cmd = { "curl", "-sL", "--fail" }
    vim.list_extend(cmd, auth)
    vim.list_extend(cmd, { "-o", outfile, snapshot_id_url(base, sid, tenant) })

    vim.fn.jobstart(cmd, {
      on_exit = vim.schedule_wrap(function(_, code)
        if code == 0 then
          vim.g.al_snapshot_session = nil
          vim.g.al_snapshot_root    = nil
          vim.notify("AL: Snapshot saved to " .. outfile, vim.log.levels.INFO)
          vim.cmd("edit " .. vim.fn.fnameescape(outfile))
        else
          vim.notify(
            "AL: Failed to download snapshot (exit " .. code .. ")",
            vim.log.levels.ERROR)
        end
      end),
    })
  end)
end

-- ── launch.json patching ─────────────────────────────────────────────────────
--
-- The adapter reads .vscode/launch.json directly via /projectRoot: and
-- deserialises breakOnError as a strict bool — sending the string "All" throws
-- ArgumentException. We patch the file before launching and restore afterwards.
-- Uses JSON parse+encode so the patch works regardless of whitespace/formatting.

-- If a previous session left a backup of launch.json, restore it now.
-- This is a one-time recovery for the no-longer-used patching approach.
local function restore_bak_if_exists(root)
  local bak  = root .. "/.vscode/launch.json.alnvim.bak"
  local path = root .. "/.vscode/launch.json"
  local fb = io.open(bak, "r")
  if not fb then return end
  local content = fb:read("*a")
  fb:close()
  local fw = io.open(path, "w")
  if fw then
    fw:write(content)
    fw:close()
    os.remove(bak)
    vim.notify("AL: Restored launch.json from backup (previous patching removed)", vim.log.levels.INFO)
  end
end

-- ── Launch (F5 equivalent) ────────────────────────────────────────────────────
--
-- Mirrors the VSCode F5 flow: compile → DAP launch request.
-- The DAP adapter (EditorServices.Host) handles publishing to BC when it
-- receives a "launch" request — VSCode never does a direct HTTP POST to
-- /dev/apps. We compile (al compile), then hand a launch config to dap.run().

-- Create a no-op xdg-open stub in the ALNvim cache dir (Linux/macOS only).
-- On Windows the adapter inherits Neovim's environment (plus any on-prem
-- credentials, see adapter_creds), and never invokes xdg-open.
-- Returns the stub directory path (empty string on Windows — unused by adapter_env).
local _xdg_stub_dir = nil
local function ensure_xdg_stub()
  if require("al.platform").is_windows then return "" end
  if _xdg_stub_dir then return _xdg_stub_dir end
  local dir  = vim.fn.stdpath("cache") .. "/alnvim"
  local stub = dir .. "/xdg-open"
  vim.fn.mkdir(dir, "p")
  local content
  if vim.fn.has("wsl") == 1 then
    -- WSL: open URLs in the Windows browser so MSAL's OAuth callback
    -- (localhost:37405) can complete. WSL2 localhost forwarding makes the
    -- redirect reachable from the Windows browser back into WSL.
    local browser = (vim.fn.executable("wslview") == 1 and "wslview")
                 or os.getenv("BROWSER")
                 or "/mnt/c/Windows/explorer.exe"
    content = "#!/bin/sh\nexec \"" .. browser .. "\" \"$@\"\n"
  else
    content = "#!/bin/sh\n# no-op stub — ALNvim handles browser open from Lua\nexit 0\n"
  end
  local f = io.open(stub, "w")
  if f then
    f:write(content)
    f:close()
    vim.uv.fs_chmod(stub, 493)   -- 0755 decimal
  end
  _xdg_stub_dir = dir
  return dir
end

-- ── Adapter output floating window ───────────────────────────────────────────
-- Shows all DAP "output" events from the adapter in a non-focused float.
-- Useful for diagnosing publish failures ("An internal error has occurred" etc).
-- The buffer is kept alive across window closes (bufhidden=hide) so previous
-- output is always visible when the window is reopened (manually or on new output).
local _out_buf     = nil   -- persists for the lifetime of the Neovim session
local _out_win     = nil   -- nil when closed; recreated by ensure_output_win()
local _out_win_auid = nil  -- autocmd id watching for WinClosed

-- Under Catnip the output is a host view, not the corner float: opened without
-- focus while the adapter publishes, closed when the session is up (it would
-- cover the code), left open when the launch fails. :ALDapOutput reopens it.
local _sink, _sink_used = nil, false -- the view host.output returned last
local function host_sink()
  local host = require("al.host")
  if host.name() ~= "catnip" then return nil end
  -- host.output keeps one sink per id, so asking again is cheap.
  _sink = host.output({ id = "alnvim.debug", title = "AL Debugger output" })
  return _sink
end

local function hide_sink()
  if _sink and _sink:is_open() then _sink:close() end
end

local function reset_output_win()
  local sink = host_sink()
  if sink then sink:clear(); _sink_used = false; return end
  -- Clear content for the new launch; keep the buffer alive for reuse.
  if _out_buf and vim.api.nvim_buf_is_valid(_out_buf) then
    vim.api.nvim_buf_set_lines(_out_buf, 0, -1, false, {})
    return  -- window (if still open) is reused as-is
  end
  _out_buf = nil  -- buffer was deleted externally; will be re-created on demand
end

local function open_output_win(buf)
  local w   = 60
  local h   = math.min(14, math.floor(vim.o.lines * 0.35))
  local row = 1
  local col = vim.o.columns - w - 2
  local win = vim.api.nvim_open_win(buf, false, {
    relative  = "editor",
    width     = w,
    height    = h,
    row       = row,
    col       = col,
    style     = "minimal",
    border    = "rounded",
    title     = " AL: Adapter Output (q = close) ",
    title_pos = "center",
    noautocmd = true,
  })
  vim.wo[win].wrap = true
  vim.keymap.set("n", "q", function()
    pcall(vim.api.nvim_win_close, win, true)
  end, { buffer = buf, nowait = true, silent = true })
  _out_win = win
  -- Watch for the window being closed by anything (DapLog, :q, etc.) and
  -- update _out_win so the next ensure_output_win() recreates it correctly.
  if _out_win_auid then pcall(vim.api.nvim_del_autocmd, _out_win_auid) end
  _out_win_auid = vim.api.nvim_create_autocmd("WinClosed", {
    pattern  = tostring(win),
    once     = true,
    callback = function()
      _out_win     = nil
      _out_win_auid = nil
    end,
  })
  return win
end

local function ensure_output_win()
  -- Fast path: both buffer and window are still alive.
  if _out_buf and vim.api.nvim_buf_is_valid(_out_buf)
     and _out_win and vim.api.nvim_win_is_valid(_out_win) then
    return _out_buf, _out_win
  end
  -- Reuse the existing buffer (content preserved) or create a fresh one.
  local buf
  if _out_buf and vim.api.nvim_buf_is_valid(_out_buf) then
    buf = _out_buf
  else
    buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "hide"
    _out_buf = buf
  end
  local win = open_output_win(buf)
  return buf, win
end

-- Show (or reopen) the adapter output window. Exported as M.show_output().
local function show_output_win()
  local sink = host_sink()
  if sink then
    if not _sink_used then
      vim.notify("AL: No adapter output yet (run :ALLaunch first)", vim.log.levels.WARN)
      return
    end
    sink:open()
    return
  end
  if not (_out_buf and vim.api.nvim_buf_is_valid(_out_buf))
     or vim.api.nvim_buf_line_count(_out_buf) == 0 then
    vim.notify("AL: No adapter output yet (run :ALLaunch first)", vim.log.levels.WARN)
    return
  end
  if _out_win and vim.api.nvim_win_is_valid(_out_win) then
    vim.api.nvim_set_current_win(_out_win)
    return
  end
  open_output_win(_out_buf)
  pcall(vim.api.nvim_win_set_cursor, _out_win,
    { vim.api.nvim_buf_line_count(_out_buf), 0 })
end

-- Show the adapter's output while it publishes (Catnip; the native float opens
-- by itself on the first line).
local function show_progress()
  local sink = host_sink()
  if sink then sink:open({ focus = false }) end
end

-- Register listeners for custom AL DAP events the adapter fires.
-- al/openUri              — real BC web client URL after publish (cloud / on-prem)
-- al/deviceLogin          — OAuth2 device code flow
-- al/launchDeviceLoginWindow — reverse request to open browser for device login
-- al/refreshExplorerObjects — fired after a successful publish; used as the
--                             publish-complete signal for the publish-only path
local _al_dap_events_registered = false
local function register_al_dap_events(dap)
  if _al_dap_events_registered then return end
  _al_dap_events_registered = true

  -- Show all adapter output events in the floating window.
  dap.listeners.before["event_output"]["alnvim_output"] = function(_, body)
    if not (body and body.output) then return end
    local text = (body.output:gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("\n$", ""))
    if text == "" then return end
    vim.schedule(function()
      local sink = host_sink()
      if sink then
        _sink_used = true
        sink:append(vim.split(text, "\n", { plain = true }))
        return
      end
      local buf, win = ensure_output_win()
      vim.api.nvim_buf_set_lines(buf, -1, -1, false, vim.split(text, "\n", { plain = true }))
      pcall(vim.api.nvim_win_set_cursor, win, { vim.api.nvim_buf_line_count(buf), 0 })
    end)
  end

  -- Published, or stopped at a breakpoint: the output view has done its job.
  dap.listeners.before["event_stopped"]["alnvim_output"] = vim.schedule_wrap(hide_sink)

  -- The AL adapter's setBreakpoints handler does an indexed lookup of the source
  -- file in the project. It can throw ArgumentOutOfRangeException when:
  --   1. The source path contains a trailing slash or mismatched separators.
  --   2. The path isn't under projectRoot (e.g. a symbol-package stub file).
  -- Strip trailing slashes and ensure Unix separators before the request is sent.
  dap.listeners.before.setBreakpoints["alnvim"] = function(session, body)
    if not (body and body.source and body.source.path) then return end
    local p = body.source.path
    p = p:gsub("\\", "/")          -- Windows → Unix separators
    p = p:gsub("/+$", "")          -- strip trailing slash
    body.source.path = p
    -- Also normalise each breakpoint's column: the AL adapter ignores column
    -- but some versions throw on non-nil values — send nil explicitly.
    if type(body.breakpoints) == "table" then
      for _, bp in ipairs(body.breakpoints) do
        bp.column = nil
      end
    end
  end

  dap.listeners.before["event_al/openUri"]["alnvim"] = function(_, body)
    if not (body and body.uri) then return end
    _uri_opened = true
    if _want_browser then
      local browser = require("al.cops").get_browser(_current_root)
      require("al.platform").open_url(body.uri, browser)
    end
    vim.notify("AL: BC web client — " .. body.uri, vim.log.levels.INFO)
  end

  -- Fired by the adapter after a successful publish on all environment types
  -- (the publish step of :ALLaunch); here we just update the status.
  dap.listeners.before["event_al/refreshExplorerObjects"]["alnvim"] = function()
    require("al.status").set_publish_result(true, _current_root)
    vim.schedule(hide_sink)
  end

  dap.listeners.before["event_al/deviceLogin"]["alnvim"] = function(_, body)
    if not body then return end
    local token = body.token or ""
    local uri   = body.uri   or ""
    -- Copy device code to clipboard and open the login page.
    vim.fn.setreg("+", token)
    require("al.platform").open_url(uri, require("al.cops").get_browser(_current_root))
    vim.notify(
      string.format("AL: Device login — code %s copied to clipboard\n%s\n%s",
        token, body.message or "", uri),
      vim.log.levels.WARN)
  end
end

-- Clear the self-removing launch listener before starting a new run. It
-- normally deletes itself when it fires, but an adapter that dies before
-- emitting al/refreshExplorerObjects would leave it armed to trip on the *next*
-- session. (Publishing without debugging goes through `al publishapp` in
-- publish.lua, never the adapter.)
local function clear_oneshot_listeners(dap)
  dap.listeners.before["event_al/refreshExplorerObjects"]["alnvim_launch_browser"] = nil
end

-- The AL adapter responds to configurationDone with {"command":null,...}.
-- nvim-dap's listener dispatch does listeners.before[decoded.command] without
-- a nil guard, so rawset(tbl, nil, {}) crashes with "table index is nil".
-- Patch both listener metatables to return {} for nil keys so the callback
-- that sets adapter_responded=true can still run.
local _dap_listeners_patched = false
local function patch_dap_nil_command(dap)
  if _dap_listeners_patched then return end
  _dap_listeners_patched = true
  for _, name in ipairs({ "before", "after" }) do
    local tbl = dap.listeners[name]
    local mt  = getmetatable(tbl)
    if mt and type(mt.__index) == "function" then
      local orig = mt.__index
      mt.__index = function(t, k)
        if k == nil then return {} end
        return orig(t, k)
      end
    end
  end
end

-- On-prem UserPassword credentials for the adapter's environment.
--
-- This is what makes on-prem debugging work at all. The adapter used to get
-- credentials only through save_creds_to_lsp → al/saveUsernamePassword on the
-- EditorServices language server — and on-prem :ALLaunch failed with "Could
-- not publish the package to the server" (after "An internal error has
-- occurred") on Linux and Windows alike. The adapter's deployment code reads
-- BC_SERVER_USERNAME / BC_SERVER_PASSWORD, the same variables `al publishapp`
-- uses ("Using credentials from environment variables" in its output). Verified
-- against a BC 27 on-prem server: publish, then a live debug session.
-- Extensions older than the dotnet layout do not read them; those still rely
-- on save_creds_to_lsp, which runs as before.
local function uses_userpass(cfg)
  local auth = cfg and cfg.authentication or ""
  return auth == "UserPassword" or auth == "NavUserPassword"
end

local function adapter_creds(cfg, user, pass)
  if not uses_userpass(cfg) or not user or user == "" then return nil end
  return { BC_SERVER_USERNAME = user, BC_SERVER_PASSWORD = pass or "" }
end

-- Build a minimal string-array environment for the DAP adapter process.
-- uv.spawn expects env as {"KEY=value", ...} (integer-keyed array).
-- Passing nil inherits Neovim's full env, which causes the adapter to SIGABRT
-- (likely due to NVIM/LD_* vars). Passing a Lua dict (non-integer keys) is
-- silently treated as an empty array by luv — adapter gets no env and works,
-- but then xdg-open cannot be found. A minimal string-array env gives the
-- adapter just enough context while keeping our stub dir at the front of PATH.
local function make_adapter_env(creds)
  return require("al.platform").adapter_env(ensure_xdg_stub(), creds)
end


-- ── Live attach via nvim-dap ──────────────────────────────────────────────────
--
-- The AL debug adapter is the EditorServices.Host binary.
-- It speaks DAP over stdio when launched in adapter mode.
-- NOTE: The exact launch arguments for debug-adapter mode are not publicly
-- documented by Microsoft. This configuration may need adjustment – start with
-- :ALDebugSetup, then :DapContinue, and inspect :DapLog if it does not connect.

-- on_ready(configs) runs once nvim-dap is configured; without it the user is
-- told how to go on.
function M.setup_dap(root, on_ready)
  _current_root = root or require("al.lsp").get_root() or _current_root
  local ok, dap = pcall(require, "dap")
  if not ok then
    vim.notify(
      "AL: nvim-dap not installed.\n"
      .. "Add { src = 'https://github.com/mfussenegger/nvim-dap' } to vim.pack.add",
      vim.log.levels.WARN)
    return
  end

  root = root or lsp.get_root()
  if not root then
    vim.notify("AL: No project root found (missing app.json)", vim.log.levels.ERROR)
    return
  end
  conn.pick_launch(root, function(cfg)
    patch_dap_nil_command(dap)
    register_al_dap_events(dap)

    local host, host_args = editor_services_host()
    if not host then return end
    local p    = require("al.platform")
    -- Resolved only for UserPassword: user_password may prompt.
    local creds = uses_userpass(cfg) and adapter_creds(cfg, conn.user_password(cfg)) or nil

    dap.adapters.al = {
      type    = "executable",
      command = host,
      -- host_args carries the .dll on the dotnet layout; adapter flags follow it.
      args    = vim.list_extend(vim.list_slice(host_args), {
                  "/startDebugging", "/projectRoot:" .. require("al.platform").native_path(root) }),
      options = {
        env      = make_adapter_env(creds),
        detached = not p.is_windows,
        initialize_timeout_sec = 30,
      },
    }

    local base   = conn.base_url(cfg)
    local tenant = cfg.tenant or "default"
    local user, pass = conn.user_password(cfg)

    dap.configurations.al = {
      {
        type                          = "al",
        request                       = "attach",
        name                          = "AL: Attach to " .. (cfg.serverInstance or "BC"),
        server                        = cfg.server or "http://localhost",
        serverInstance                = cfg.serverInstance or "BC",
        authentication                = cfg.authentication or "Windows",
        userName                      = user,
        password                      = pass,
        tenant                        = tenant,
        breakOnError                  = to_break_bool(cfg.breakOnError, true),
        breakOnRecordWrite            = to_break_bool(cfg.breakOnRecordWrite, false),
        breakOnNext                   = cfg.breakOnNext or "WebClient",
        enableSqlInformationDebugger  = cfg.enableSqlInformationDebugger  ~= false,
        enableLongRunningSqlStatements = cfg.enableLongRunningSqlStatements ~= false,
        longRunningSqlStatementsThreshold = cfg.longRunningSqlStatementsThreshold or 500,
        numberOfSqlStatements         = cfg.numberOfSqlStatements or 10,
      },
      {
        type           = "al",
        request        = "attach",
        name           = "AL: Attach to Web Service client",
        server         = cfg.server or "http://localhost",
        serverInstance = cfg.serverInstance or "BC",
        authentication = cfg.authentication or "Windows",
        userName       = user,
        password       = pass,
        tenant         = tenant,
        breakOnError   = to_break_bool(cfg.breakOnError, true),
        breakOnNext    = "WebServiceClient",
      },
    }

    if on_ready then return on_ready(dap.configurations.al) end
    vim.notify(
      "AL: nvim-dap configured for " .. base .. "\nRun :ALAttach to attach.",
      vim.log.levels.INFO)
  end)
end

-- Apply the fields that VSCode computes and adds to every DAP launch request.
-- These are NOT in launch.json; VSCode derives them from launch.json values or
-- global settings. The 18.x adapter requires them — missing fields cause
-- "An internal error has occurred" before any HTTP call is made.
--
-- @param cfg        the launch config table to mutate in place
-- @param root       project root path (native separators on Windows)
-- @param boe        breakOnError boolean (already converted from string)
-- @param borw       breakOnRecordWrite boolean (already converted from string)
-- @param root   project root (native path) — used to set directory field
local function apply_vscode_defaults(cfg, root, boe, borw)
  -- Boolean conversions — C# deserialiser rejects string enum values ("All", "None").
  cfg.breakOnError                = boe
  cfg.breakOnRecordWrite          = borw
  -- VSCode always computes and sends these as ValueAsNotBoolean(...).
  cfg.breakOnErrorBehaviour       = not boe
  cfg.breakOnRecordWriteBehaviour = not borw
  -- VSCode always sends these three; adapter may require them to know session type.
  cfg.publishOnly = cfg.publishOnly or false
  cfg.isRad       = cfg.isRad       or false
  cfg.justDebug   = cfg.justDebug   or false
  -- Port: VSCode sends r.port || DefaultDevEndpointPort (7049).
  if cfg.port == nil then cfg.port = 7049 end
  -- validateServerCertificate: VSCode sends r.validateServerCertificate ?? true.
  if cfg.validateServerCertificate == nil then cfg.validateServerCertificate = true end
  -- usePublicURLFromServer: VSCode sends (r.usePublicURLFromServer ?? true) — defaults to true
  -- when absent. For on-prem containers this resolves the public URL via a local BC OData call
  -- (not Azure AAD), so true is safe and matches VSCode's behaviour exactly.
  if cfg.usePublicURLFromServer == nil then cfg.usePublicURLFromServer = true end
  -- useMcpServerForDebugging / mcpServerPort: NOT defaulted here.
  -- VSCode does NOT send these fields — the adapter decides internally whether to use
  -- BC Management Services (port 7047) vs the dev endpoint (port 7049) based on server
  -- version detection. Forcing useMcpServerForDebugging=true caused "An internal error"
  -- on on-prem servers. Pass these through from launch.json only if the user sets them.
  -- directory: VSCode sets this to compilationOptions.outFolder from VS Code settings,
  -- which is undefined/omitted when not configured. Do NOT default to projectRoot —
  -- the adapter finds the .app via /projectRoot: arg when directory is absent.
  -- schemaUpdateMode: VSCode only sends this if explicitly set in launch.json.
  -- Do NOT default it — absence lets the adapter use its own default.
  -- startupObjectType / startupObjectId: paired defaults (Page 22 = Customer List).
  -- VSCode defaults to "Page" / 22. Missing startupObjectId causes a NullReferenceException
  -- in the adapter's on-prem WebClient URL builder (cloud uses al/openUri instead and
  -- never hits this code path, which is why cloud works when on-prem does not).
  if cfg.startupObjectType == nil then cfg.startupObjectType = "Page" end
  if cfg.startupObjectId   == nil then cfg.startupObjectId   = 22    end
  -- dependencyPublishingOption: controls how dependent apps are published.
  -- VSCode defaults to "default". Absence may cause adapter null-ref.
  if cfg.dependencyPublishingOption == nil then cfg.dependencyPublishingOption = "default" end
  -- projectReferenceDefinitions: list of workspace project references (computed by VSCode
  -- from getProjectReferences()). For a single-project workspace this is []. Sending nil
  -- (absent) instead of [] can cause NullReferenceException in the adapter's C# code.
  if cfg.projectReferenceDefinitions == nil then cfg.projectReferenceDefinitions = {} end
end

function M.launch(root)
  local ok, dap = pcall(require, "dap")
  if not ok then
    vim.notify(
      "AL: nvim-dap not installed.\n"
      .. "Add { src = 'https://github.com/mfussenegger/nvim-dap' } to vim.pack.add",
      vim.log.levels.WARN)
    return
  end

  _pre_debug_buf = vim.api.nvim_get_current_buf()
  root = root or lsp.get_root()
  _current_root = root or _current_root
  if not root then
    vim.notify("AL: No project root found (missing app.json)", vim.log.levels.ERROR)
    return
  end

  restore_bak_if_exists(root)
  reset_output_win()

  conn.pick_launch(root, function(cfg)
    patch_dap_nil_command(dap)
    register_al_dap_events(dap)
    clear_oneshot_listeners(dap)

    local host, host_args = editor_services_host()
    if not host then return end
    local p    = require("al.platform")
    local user, pass = conn.user_password(cfg)
    _want_browser = cfg.launchBrowser ~= false
    _uri_opened   = false

    local function register_adapter()
      dap.adapters.al = {
        type    = "executable",
        id      = "al",     -- nvim-dap sends this as adapterID in DAP initialize
        command = host,
        args    = vim.list_extend(vim.list_slice(host_args), {
                    "/startDebugging", "/logLevel:Verbose",
                    "/projectRoot:" .. require("al.platform").native_path(root) }),
        options = {
          env      = make_adapter_env(adapter_creds(cfg, user, pass)),
          cwd      = root,   -- adapter must run from project root to find the .app
          detached = not p.is_windows,
          initialize_timeout_sec = 30,
        },
        reverse_request_handlers = {
          ["al/launchDeviceLoginWindow"] = function(session, request)
            local uri = ((request.arguments or {}).Uri or "")
            if uri ~= "" then
              require("al.platform").open_url(uri)
              vim.notify("AL: Opening device login — " .. uri, vim.log.levels.INFO)
            end
            session:response(request, {})
          end,
        },
      }
    end

    -- ── On-prem ───────────────────────────────────────────────────────────────
    local is_cloud = conn.is_cloud(cfg)
    if not is_cloud then
      -- Deepcopy launch.json fields, then apply only VSCode's transforms.
      -- userName/password are NOT injected — VSCode doesn't include them in the DAP
      -- launch request; credentials are passed via save_creds_to_lsp instead.
      local launch_cfg = vim.deepcopy(cfg)
      launch_cfg.type    = "al"
      launch_cfg.request = "launch"
      -- On Linux/macOS: prevent the adapter calling xdg-open; open from Lua instead
      -- via the al/openUri event (which carries the full debuggingcontext URL).
      -- On Windows: leave launchBrowser as-is (true from launch.json) — the adapter
      -- opens the browser natively with the full debuggingcontext URL. Sending
      -- launchBrowser=false for on-prem on Windows causes "An internal error" because
      -- the adapter only supports al/openUri for cloud configs, not on-prem.
      if not p.is_windows then
        launch_cfg.launchBrowser = false
      end
      -- Do NOT override environmentType or usePublicURLFromServer — VSCode passes them
      -- through unchanged from launch.json, and the adapter (18.x) requires these to be
      -- their native launch.json values to select the correct debug registration path.
      apply_vscode_defaults(launch_cfg, root,
        to_break_bool(cfg.breakOnError, true),
        to_break_bool(cfg.breakOnRecordWrite, false))
      -- Do NOT inject userName/password into the launch request — VSCode never
      -- sends credentials there. They reach the adapter through its environment
      -- (adapter_creds → BC_SERVER_USERNAME/PASSWORD); save_creds_to_lsp below
      -- additionally stores them in the EditorServices language server for
      -- extensions too old to read the environment.
      dap.configurations.al = { launch_cfg }

      -- On Linux/macOS: adapter calls xdg-open (our no-op stub). Open from Lua instead.
      -- On Windows: adapter opens the browser natively via launchBrowser — skip here.
      -- Armed only after a clean compile, for the same reason as the publish-only
      -- listener: a failed build would otherwise leave it registered to fire on
      -- the next session.
      local function arm_launch_browser_listener()
        dap.listeners.before["event_al/refreshExplorerObjects"]["alnvim_launch_browser"] = function()
          dap.listeners.before["event_al/refreshExplorerObjects"]["alnvim_launch_browser"] = nil
          if p.is_windows or not _want_browser then return end
          -- A fallback only. The adapter normally follows the publish with
          -- al/openUri carrying the real web client URL *with* the debugging
          -- context (and the right web port). Opening webclient_url here as
          -- well put two tabs up on every launch, one of them on the wrong
          -- port with no debug context attached.
          vim.defer_fn(function()
            if _uri_opened then return end
            local url = conn.webclient_url(cfg)
            local browser = require("al.cops").get_browser(_current_root)
            require("al.platform").open_url(url, browser)
            vim.notify("AL: BC web client — " .. url, vim.log.levels.INFO)
          end, 5000)
        end
      end

      require("al.compile").compile(root, nil, function()
        local app_json = require("al.lsp").read_app_json(root)
        local app_file = app_json and require("al.publish").find_app(root, app_json)
        if not app_file then
          vim.notify(
            "AL: Compile succeeded but no .app found in " .. root
            .. "\nCheck that alc is producing output to the project root.",
            vim.log.levels.ERROR)
          return
        end
        vim.notify(
          "AL: Compile succeeded — publishing " .. vim.fn.fnamemodify(app_file, ":t") .. " …",
          vim.log.levels.INFO)
        arm_launch_browser_listener()
        -- Save credentials to LSP store before starting the adapter.
        -- Pass launch_cfg (resolved config) so the LSP stores under the same key
        -- the adapter will look up (environmentType=OnPrem instead of Sandbox, etc.).
        save_creds_to_lsp(launch_cfg, user, pass, function()
          register_adapter()
          show_progress()
          dap.run(launch_cfg)
        end)
      end)
      return
    end

    -- ── Cloud ─────────────────────────────────────────────────────────────────
    -- Pass through ALL fields; only fix types. launchBrowser=false because the
    -- debug-context URL comes from the al/openUri DAP event (handled below).
    local launch_cfg = vim.deepcopy(cfg)
    launch_cfg.type          = "al"
    launch_cfg.request       = "launch"
    launch_cfg.launchBrowser = false  -- browser opened from Lua via al/openUri event
    apply_vscode_defaults(launch_cfg, root,
      to_break_bool(cfg.breakOnError, true),
      to_break_bool(cfg.breakOnRecordWrite, false))
    dap.configurations.al = { launch_cfg }

    require("al.compile").compile(root, nil, function()
      vim.notify("AL: Compile succeeded — adapter is publishing and attaching…", vim.log.levels.INFO)
      register_adapter()
      show_progress()
      dap.run(launch_cfg)
      -- Browser opened by al/openUri event (includes the debug-context URL).
    end)
  end)
end

-- Attach to a running server in one step: configure, pick what to attach to, run.
function M.attach(root)
  if not pcall(require, "dap") then return M.setup_dap(root) end -- says what is missing
  _pre_debug_buf = vim.api.nvim_get_current_buf()
  reset_output_win()
  M.setup_dap(root, function(configs)
    vim.ui.select(configs, {
      prompt = "AL: Attach to",
      format_item = function(c) return (c.name:gsub("^AL: Attach to ", "")) end,
    }, function(c)
      if c then require("dap").run(c) end
    end)
  end)
end

-- Conditional breakpoint on the cursor line. An empty or cancelled prompt sets
-- nothing (it used to set a breakpoint with an empty condition).
function M.conditional_breakpoint()
  local win = vim.api.nvim_get_current_win()
  vim.ui.input({ prompt = "Break when: " }, function(cond)
    if not cond or vim.trim(cond) == "" or not vim.api.nvim_win_is_valid(win) then return end
    vim.api.nvim_win_call(win, function() require("dap").set_breakpoint(vim.trim(cond)) end)
  end)
end

-- Every breakpoint, in the host's location view.
function M.list_breakpoints()
  -- Asked first: list_breakpoints would leave an empty quickfix list behind.
  if not next(require("dap.breakpoints").get()) then
    vim.notify("AL: No breakpoints set", vim.log.levels.INFO)
    return
  end
  require("dap").list_breakpoints(false)
  require("al.host").show_quickfix()
end

-- The value under the cursor: nvim-dap-ui's float when it is there.
function M.inspect()
  local ok, dapui = pcall(require, "dapui")
  if ok then dapui.eval() else require("dap.ui.widgets").hover() end
end

-- What :ALDebug offers, by state: "idle" (no session), "stopped", "running".
local function menu_items(state)
  local function dap(fn) return function() require("dap")[fn]() end end
  local function ex(cmd) return function() vim.cmd(cmd) end end
  local stop = { "Stop debugging, close the debug windows", "<leader>adX", M.close_debug }
  local out  = { "Show the adapter output", ":ALDapOutput", show_output_win }
  local bps  = {
    { "Toggle breakpoint on this line", "F9", dap("toggle_breakpoint") },
    { "Conditional breakpoint…", "<leader>adB", M.conditional_breakpoint },
    { "List breakpoints", "<leader>adL", M.list_breakpoints },
    { "Clear all breakpoints", "<leader>adC", dap("clear_breakpoints") },
  }
  if state == "stopped" then
    return vim.list_extend({
      { "Continue", "F5", dap("continue") },
      { "Step over", "F10", dap("step_over") },
      { "Step into", "F11", dap("step_into") },
      { "Step out", "Shift-F11", dap("step_out") },
      { "Run to the cursor", "<leader>adr", dap("run_to_cursor") },
      { "Inspect the value under the cursor", "<leader>adi", M.inspect },
      stop, out,
    }, bps)
  elseif state == "running" then
    return vim.list_extend({ stop, out }, bps)
  end
  return vim.list_extend({
    { "Launch: compile, publish, debug", "F5", ex("ALLaunch") },
    { "Attach to a running server", "<leader>ada", M.attach },
  }, vim.list_extend(bps, {
    { "Snapshot: start", "<leader>ads", ex("ALSnapshotStart") },
    { "Snapshot: finish and download", "<leader>adf", ex("ALSnapshotFinish") },
    { "Profile: arm on a session", "<leader>adp", ex("ALProfileCapture") },
    { "Profile: collect and open", "<leader>adP", ex("ALProfileCollect") },
    out,
  }))
end

-- One menu for the whole debugger.
function M.menu()
  local ok, dap = pcall(require, "dap")
  if not ok then return M.setup_dap() end -- says what is missing
  local s = dap.session()
  local state = not s and "idle" or s.stopped_thread_id and "stopped" or "running"
  vim.ui.select(menu_items(state), {
    prompt = "AL Debugger (" .. (state == "idle" and "not running" or state) .. ")",
    format_item = function(it) return string.format("%-42s %s", it[1], it[2]) end,
  }, function(it)
    if it then it[3]() end
  end)
end

M.show_output = show_output_win

-- Internals reached by tests only — never call from plugin code.
M._test = { adapter_creds = adapter_creds, make_adapter_env = make_adapter_env,
            menu_items = menu_items }

function M.close_debug()
  local ok, dap = pcall(require, "dap")
  if ok and dap.session() then
    pcall(dap.terminate)
  end
  if _out_win and vim.api.nvim_win_is_valid(_out_win) then
    pcall(vim.api.nvim_win_close, _out_win, true)
    _out_win = nil
  end
  hide_sink()
  pcall(function() require("dapui").close() end)
  vim.schedule(function()
    if _pre_debug_buf and vim.api.nvim_buf_is_valid(_pre_debug_buf) then
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(win) == _pre_debug_buf then
          vim.api.nvim_set_current_win(win)
          return
        end
      end
      pcall(vim.api.nvim_set_current_buf, _pre_debug_buf)
    end
  end)
end

return M
