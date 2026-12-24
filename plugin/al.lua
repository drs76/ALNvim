-- ALNvim – auto-loaded plugin entry point
-- Runs once per Neovim session when the plugin is on the packpath.
if vim.g.vscode or vim.g.alnvim_loaded then return end
vim.g.alnvim_loaded = true

-- ── Colorscheme-specific syntax overrides ────────────────────────────────────
-- 'highlight default link' in syntax/al.vim wins if the group has no direct
-- definition yet. A ColorScheme autocmd fires after the full colorscheme runs,
-- so setting colours here always beats the default link regardless of ordering.
local function _al_apply_hl_overrides(cs)
  cs = cs or vim.g.colors_name or ""
  if cs == "bc_yellow" then
    vim.api.nvim_set_hl(0, "alTypeSubtype",  { fg = "#9CDCFE" })
    vim.api.nvim_set_hl(0, "alTypeSubtypeQ", { fg = "#9CDCFE" })
  end
end
vim.api.nvim_create_autocmd("ColorScheme", {
  group    = vim.api.nvim_create_augroup("ALNvimColors", { clear = true }),
  callback = function(ev) _al_apply_hl_overrides(ev.match) end,
})
-- Also apply immediately in case bc_yellow was set before this plugin loaded.
_al_apply_hl_overrides()


-- ── ALInstallExtension / ALUpdateExtension / ALInstallDotnetTool ─────────────
-- Always available — even before extension is installed.
vim.api.nvim_create_user_command("ALInstallExtension", function()
  require("al.install").install()
end, { desc = "Download and install the MS AL VSCode extension (no VS Code required)" })

vim.api.nvim_create_user_command("ALUpdateExtension", function()
  require("al.install").update()
end, { desc = "Check for a newer MS AL extension and install it if available" })

vim.api.nvim_create_user_command("ALInstallDotnetTool", function()
  require("al.install").install_dotnet_tool()
end, { desc = "Install or update the dotnet AL MCP tool (Microsoft.Dynamics.Nav.Al)" })

-- ── ALUpdate — pull latest ALNvim from GitHub ─────────────────────────────────
-- Fast-forwards the checkout this file was loaded from. Never switches branch:
-- refuses on a dirty tree, a non-master/main branch, or when ALNVIM_DEV is set
-- (a development checkout is updated by hand). See lua/al/update.lua.
vim.api.nvim_create_user_command("ALUpdate", function()
  local dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
  require("al.update").run_command(dir)
end, { desc = "Fast-forward this ALNvim checkout from origin (master/main, clean tree only)" })

-- ── AL Language Server (Microsoft.Dynamics.Nav.EditorServices.Host) ──────────
-- The binary communicates via standard LSP over stdio.
-- On Linux/macOS the extension ships the binaries without the exec bit set;
-- platform.ensure_executable fixes that. No-op on Windows.
local platform  = require("al.platform")
local ext_path  = require("al.ext").path
-- ext_path is the MS AL VSCode extension dir (may be installed by :ALInstallExtension
-- without VS Code itself). It provides the EditorServices.Host LSP and alc compiler.
-- It is OPTIONAL: the experimental agentic backend (al launchlspserver) needs none of
-- it, so we no longer abort the whole plugin when it is missing — only the
-- EditorServices-specific setup is skipped. ext.lua has already warned the user.
-- Command that launches the EditorServices host, or nil when no usable install
-- exists. ext.host_cmd() owns the layout difference: older extensions ship a
-- native bin/<platform>/ binary, 18.0.2668733+ ship a framework-dependent
-- bin/*.dll launched as `dotnet <dll>`. Never assemble that path here.
-- Resolved per FileType, not once at load: :ALInstallExtension calls
-- ext.reload() and then re-fires this autocmd specifically to bring the server
-- up. A value captured here would still be the pre-install nil, so installing
-- the extension could never take effect without restarting Neovim.
local function lsp_command()
  return require("al.ext").host_cmd()
end

-- Track PIDs of AL server processes started in this session so VimLeavePre
-- can kill them and their .NET child processes (which survive plain SIGTERM).
local _al_server_pids = {}

-- vim.lsp.config/enable does not support on_new_config (nvim-lspconfig concept only),
-- so init_options cannot be set dynamically that way. Use a FileType autocmd with
-- vim.lsp.start instead, where root_dir is resolved before the client is created.
-- Re-apply colour overrides each time an AL buffer is opened: the syntax file
-- runs 'highlight default link alTypeSubtype Typedef' which would win if the
-- group was cleared between the ColorScheme event and this FileType firing.
vim.api.nvim_create_autocmd("FileType", {
  pattern = "al",
  group   = vim.api.nvim_create_augroup("ALNvimHL", { clear = true }),
  callback = function() _al_apply_hl_overrides() end,
})

vim.api.nvim_create_autocmd("FileType", {
  pattern  = "al",
  group    = vim.api.nvim_create_augroup("ALNvimLsp", { clear = true }),
  callback = function(args)
    -- Bounded search, not vim.fs.root(): that walks to the filesystem root, so a
    -- stray app.json above the project (one at an NFS mount point, once) claims
    -- every file below it. The root becomes the language server's workspace —
    -- for al launchlspserver, the tree it indexes.
    local root = require("al.lsp").find_root_upward(vim.api.nvim_buf_get_name(args.buf))
    if not root then return end

    -- EXPERIMENTAL: standard `al launchlspserver` backend. Runs as a distinct
    -- client (al_agentic_lsp) so none of the EditorServices custom-protocol
    -- code below (all guarded on the "al_language_server" name) applies.
    if require("al").config.experimental_lsp then
      require("al.agentic_lsp").start(args.buf, root)
      return
    end

    -- EditorServices path needs the VSCode extension binary. Without it, point the
    -- user at the two ways forward instead of crashing on a nil cmd.
    local lsp_cmd = lsp_command()
    if not lsp_cmd then
      vim.notify(
        "ALNvim: MS AL extension not found — EditorServices LSP unavailable.\n"
        .. "Run :ALInstallExtension, or set experimental_lsp=true to use the "
        .. "dotnet-tool LSP (al launchlspserver).",
        vim.log.levels.WARN)
      return
    end

    -- assemblyProbingPaths must be a non-null array; omitting it crashes the server.
    -- See lsp.assembly_probing_paths for where the paths come from.
    local res_cfg = {
      packageCachePaths      = { require("al.lsp").package_cache(root) },
      assemblyProbingPaths   = require("al.lsp").assembly_probing_paths(root),
      codeAnalyzers          = require("al.cops").get_active(root),
      enableCodeAnalysis     = true,
      backgroundCodeAnalysis = "Project",
      enableCodeActions      = true,
      incrementalBuild       = true,
    }

    vim.lsp.start({
      name     = "al_language_server",
      cmd      = lsp_cmd,
      root_dir = root,
      capabilities = require("al.lsp").capabilities(),
      init_options = {
        workspacePath = root,
        alResourceConfigurationSettings = res_cfg,
      },
      -- Disable semantic tokens immediately after initialize response, before
      -- Neovim can issue textDocument/semanticTokens/full requests.
      -- LspAttach also sets this but fires after the first attach requests,
      -- so on_init is the only reliable interception point.
      on_init = function(client)
        client.server_capabilities.semanticTokensProvider = nil
        -- Record PID so VimLeavePre can kill the whole process tree on exit.
        pcall(function()
          local pid = client.rpc.handle:get_pid()
          if pid and pid > 0 then _al_server_pids[pid] = true end
        end)
      end,
      -- AL server sends publishDiagnostics for all project files during background
      -- analysis, including files the user has never opened. For unloaded buffers,
      -- vim.diagnostic uses once_buf_loaded → BufReadPost autocmd whose closure
      -- captures diagnostic positions. If those positions are inconsistent (e.g.
      -- during or just after re-analysis triggered by codeAction), opening the file
      -- crashes at nvim_buf_get_lines strict_indexing=true. Skip diagnostics for
      -- unloaded buffers entirely; they are re-published once the user opens the file.
      handlers = {
        ["textDocument/publishDiagnostics"] = function(err, result, ctx, config)
          if result and result.uri then
            local fname = vim.uri_to_fname(result.uri)
            local bufnr = vim.fn.bufnr(fname)
            if bufnr == -1 or not vim.api.nvim_buf_is_loaded(bufnr) then
              return
            end
          end
          local suppressed = require("al").config.suppressed_diagnostics or {}
          if result and result.diagnostics and #suppressed > 0 then
            local suppress_set = {}
            for _, id in ipairs(suppressed) do suppress_set[id] = true end
            result.diagnostics = vim.tbl_filter(function(d)
              return not suppress_set[d.code]
            end, result.diagnostics)
          end
          vim.lsp.diagnostic.on_publish_diagnostics(err, result, ctx, config)
        end,
      },
    }, { bufnr = args.buf })
  end,
})

-- The server sends al/activeProjectLoaded as a REQUEST (not notification) when it has
-- finished loading the active project. Without a handler Neovim responds with an error
-- and the server stays in a broken state. Respond with null and notify the user.
-- Prevent the server from triggering semantic token refreshes mid-session.
-- After the second al/setActiveWorkspace (second indexing cycle) the server
-- sends $/semanticTokens/refresh; Neovim's default handler would re-request
-- tokens and override vim syntax. Return null to satisfy the request silently.
vim.lsp.handlers["$/semanticTokens/refresh"] = function(_, _, ctx)
  local client = vim.lsp.get_client_by_id(ctx.client_id)
  if client and client.name == "al_language_server" then
    return vim.NIL
  end
end

vim.lsp.handlers["al/activeProjectLoaded"] = function(err, result, ctx)
  if not err then
    local client = vim.lsp.get_client_by_id(ctx.client_id)
    if client then client._al_last_active = vim.uv.now() end
    require("al.status").set_lsp_ready(client and client.root_dir)
  end
  return vim.NIL  -- server-initiated request: must respond with null
end

-- Track loading progress in the statusline.
-- al/progressNotification is a server notification: { owner=string, percent=number, cancel=bool }
vim.lsp.handlers["al/progressNotification"] = function(err, result, ctx)
  if result and result.percent then
    local client = vim.lsp.get_client_by_id(ctx.client_id)
    if client then
      client._al_last_active = vim.uv.now()
      -- Track that a real loading cycle has started (percent > 0).
      if result.percent > 0 then client._al_seen_loading = true end
    end
    local status = require("al.status")
    local proot  = client and client.root_dir
    status.set_lsp_loading(result.percent, proot)
    if result.percent >= 100 then
      -- Some server versions don't send al/activeProjectLoaded after reaching 100%.
      -- Fall back: if still in "loading" state 3 seconds after hitting 100%, mark ready.
      vim.defer_fn(function()
        if status.is_loading(proot) then status.set_lsp_ready(proot) end
      end, 3000)
      -- The AL server only fully activates language features (including the formatter)
      -- after a second al/setActiveWorkspace following the initial load cycle.
      -- Send it once automatically so the user does not have to run :ALAnalyze.
      if client and client._al_seen_loading and not client._al_second_init_done then
        client._al_second_init_done = true
        vim.defer_fn(function()
          local root = client.root_dir
          if root then
            local cops_mod = require("al.cops")
            cops_mod.apply(root, cops_mod.get_active(root), true)  -- silent
          end
        end, 1500)
      end
    end
  end
end

-- <C-.> must win over a user's generic LspAttach map (often
-- vim.lsp.buf.code_action, which fails on the agentic LSP). Any client on an AL
-- buffer; scheduled so it runs after every LspAttach handler.
vim.api.nvim_create_autocmd("LspAttach", {
  group = vim.api.nvim_create_augroup("ALNvimCtrlDot", { clear = true }),
  callback = function(args)
    if vim.bo[args.buf].filetype ~= "al" then return end
    vim.schedule(function() require("al.codeactions").map_keys(args.buf) end)
  end,
})

-- After the AL language server attaches we need to:
--  1. Send al/setActiveWorkspace — without this the server never loads the project/symbols.
--  2. Override gd — the server uses al/gotodefinition instead of textDocument/definition
--     (definitionProvider = false in capabilities is intentional).
vim.api.nvim_create_autocmd("LspAttach", {
  group = vim.api.nvim_create_augroup("ALNvimLspAttach", { clear = true }),
  callback = function(args)
    local client = vim.lsp.get_client_by_id(args.data.client_id)
    if not client or client.name ~= "al_language_server" then return end

    local root = client.root_dir
    if not root then return end

    -- Disable LSP semantic tokens: the AL server delivers them progressively as
    -- it indexes, which overrides vim syntax highlights (e.g. alTypeSubtype turns
    -- yellow because the server classifies subtype names as @lsp.type.type).
    -- Our vim syntax file provides all the highlighting we need.
    client.server_capabilities.semanticTokensProvider = nil

    -- Start the idle countdown from attach time so the watchdog has a baseline.
    if not client._al_last_active then
      client._al_last_active = vim.uv.now()
    end

    -- Completion labels arrive as { label = "..." } objects and filterText is
    -- quoted on bare names; lsp.patch_completion (shared with the agentic
    -- client) wraps client.request once to normalise both.
    require("al.lsp").patch_completion(client)

    -- Rename interception: wrap client.request once more (own guard).
    if not client._al_rename_patched then
      client._al_rename_patched = true
      local _orig = client.request
      client.request = function(self, method, params, callback, bufnr_)
        if method == "textDocument/rename" and type(callback) == "function" then
          -- Intercept rename to fix cross-file application.
          -- The AL server returns a valid WorkspaceEdit but may not include all files,
          -- or Neovim may not open+edit files that aren't loaded yet.
          local _cb = callback
          callback = function(err, result, ...)
            if err then
              vim.schedule(function()
                vim.notify("AL rename error: " .. vim.inspect(err), vim.log.levels.WARN)
              end)
              return _cb(err, result, ...)
            end
            if not result then
              vim.schedule(function()
                vim.notify("AL rename: no result (cursor may not be on a renameable symbol)", vim.log.levels.WARN)
              end)
              return _cb(err, result, ...)
            end
            -- Collect all (uri, edits) pairs from either changes or documentChanges format.
            local all_changes = {}  -- { uri = string, edits = TextEdit[] }
            if type(result.documentChanges) == "table" then
              for _, dc in ipairs(result.documentChanges) do
                if dc.textDocument and dc.edits then
                  table.insert(all_changes, { uri = dc.textDocument.uri, edits = dc.edits })
                end
              end
            elseif type(result.changes) == "table" then
              for uri, edits in pairs(result.changes) do
                table.insert(all_changes, { uri = uri, edits = edits })
              end
            end
            if #all_changes == 0 then
              vim.schedule(function()
                vim.notify("AL rename: server returned empty WorkspaceEdit", vim.log.levels.WARN)
              end)
              return _cb(err, result, ...)
            end
            -- Apply changes ourselves to guarantee all files are opened and modified,
            -- even if they aren't currently loaded as buffers.
            -- Neovim's default apply_workspace_edit can miss files that have a version
            -- mismatch because they aren't open yet.
            local enc = client.offset_encoding or "utf-16"
            vim.schedule(function()
              local changed = 0
              for _, change in ipairs(all_changes) do
                local fname = vim.uri_to_fname(change.uri)
                local bufnr2 = vim.fn.bufadd(fname)
                vim.fn.bufload(bufnr2)
                vim.lsp.util.apply_text_edits(change.edits, bufnr2, enc)
                changed = changed + 1
              end
              if changed > 0 then
                vim.notify(
                  string.format("AL rename: %d file(s) modified — :wa to save all", changed),
                  vim.log.levels.INFO)
              end
            end)
            -- Pass nil so Neovim's internal handler doesn't double-apply.
            return _cb(err, nil, ...)
          end
        end
        return _orig(self, method, params, callback, bufnr_)
      end
    end

    -- Watchdog: if the server has been silent for > 10 min, re-send al/setActiveWorkspace
    -- to wake it up. The AL server can idle/suspend after inactivity; this mirrors the
    -- "AL: Reload" command in VSCode. Checks every 2 min via a uv timer.
    if not client._al_keepalive then
      local IDLE_MS  = 10 * 60 * 1000  -- treat as idle after 10 min of silence
      local CHECK_MS =  2 * 60 * 1000  -- poll every 2 min
      client._al_keepalive = vim.uv.new_timer()
      client._al_keepalive:start(CHECK_MS, CHECK_MS, vim.schedule_wrap(function()
        if not client._al_last_active then return end
        if require("al.status").is_loading(client.root_dir) then return end
        if vim.uv.now() - client._al_last_active < IDLE_MS then return end
        -- Reset timestamp before waking so we don't retry every 2 min if truly dead.
        client._al_last_active = vim.uv.now()
        local r = client.root_dir
        if r then
          local cops = require("al.cops")
          cops.apply(r, cops.get_active(r))
        end
      end))
    end

    -- Surface project identity and LSP state in the statusline.
    -- Only reset to "starting" on the first attach for this client; subsequent buffer
    -- attachments should not clobber the "ready" state that was already reached.
    local status = require("al.status")
    if not client._al_workspace_set then
      status.set_lsp_starting(root)
    end
    local _app = require("al.lsp").read_app_json(root)
    if _app then status.set_project(_app.name, _app.version, root) end
    status.set_cops(require("al.cops").get_active(root), root)

    -- assemblyProbingPaths must be a non-null JSON array (omitting it crashes the server).
    local al_cfg = require("al").config
    local ws_cfg = {
      packageCachePaths      = { require("al.lsp").package_cache(root) },
      assemblyProbingPaths   = require("al.lsp").assembly_probing_paths(root),
      codeAnalyzers          = require("al.cops").get_active(root),
      enableCodeAnalysis     = true,
      backgroundCodeAnalysis = "Project",
      enableCodeActions      = true,
      incrementalBuild       = true,
      ruleSetPath            = (al_cfg.ruleset_path and al_cfg.ruleset_path ~= "") and al_cfg.ruleset_path or vim.NIL,
    }

    -- Tell the server which workspace is active and what its settings are.
    -- This is the trigger for the server to start indexing packages and source files.
    -- Structure mirrors what the VSCode AL extension sends: workspacePath at top level,
    -- settings nested under alResourceConfigurationSettings, setActiveWorkspace = true.
    -- expectedProjectReferenceDefinitions must include the implicit Microsoft base
    -- packages — lsp.build_project_refs() is the single shared builder (also used by
    -- cops.apply for every re-send of al/setActiveWorkspace).
    local proj_refs = require("al.lsp").build_project_refs(root)

    -- VSCode extension sends: { currentWorkspaceFolderPath: <WorkspaceFolder>, settings: { ... } }
    -- Sending settings at the top level causes silent deserialization failure in the server.
    -- Auto-configure the AL MCP server in <project>/.claude/settings.json (once per client).
    if not client._al_mcp_configured then
      client._al_mcp_configured = true
      local al_cfg = require("al").config
      if al_cfg.auto_mcp then
        require("al.mcp").configure(root)
      end
    end

    -- Guard: only send al/setActiveWorkspace once per client lifetime.
    -- The server restarts full project indexing on every send — sending it for each buffer
    -- (one per file open) causes perpetual reloads that prevent hover and gd from working.
    -- cops.apply() and :ALAnalyze bypass this guard intentionally.
    if not client._al_workspace_set then
      client._al_workspace_set = true

      -- vim.uri_from_fname handles spaces and Windows drive letters
      -- ("file://" .. root produces invalid URIs for both).
      local root_uri = vim.uri_from_fname(root)
      client:request("al/setActiveWorkspace", {
        currentWorkspaceFolderPath = {
          uri   = root_uri,
          name  = vim.fn.fnamemodify(root, ":t"),
          index = 0,
        },
        settings = {
          workspacePath                       = root,
          alResourceConfigurationSettings     = ws_cfg,
          setActiveWorkspace                  = true,
          dependencyParentWorkspacePath       = vim.NIL,
          expectedProjectReferenceDefinitions = proj_refs,
          activeWorkspaceClosure              = {},
        },
      }, function(err, result)
        if err then
          vim.notify("AL: setActiveWorkspace error: " .. vim.inspect(err), vim.log.levels.WARN)
        elseif result and result.success == false then
          vim.notify("AL: setActiveWorkspace returned success=false: " .. vim.inspect(result), vim.log.levels.WARN)
        end
      end, args.buf)
    end

    -- gd: use the server's custom al/gotodefinition instead of textDocument/definition.
    -- Set for every buffer — vim.schedule defers until after all LspAttach handlers have
    -- run so this overrides the generic gd set by the user's init.lua LspAttach callback.
    vim.schedule(function()
      vim.keymap.set("n", "gd", function()
        local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
        client:request("al/gotodefinition", {
          configuration             = vim.NIL,  -- required by server; null for runtime >= 5.2
          textDocumentPositionParams = params,
        }, function(err, result)
          if err then
            vim.notify("AL gd error: " .. vim.inspect(err), vim.log.levels.WARN)
            return
          end
          if not result then
            vim.notify("AL: no definition found", vim.log.levels.INFO)
            return
          end
          local uri   = result.uri or result.targetUri
          local range = result.range or result.targetSelectionRange or result.targetRange
          if not uri or not range then
            vim.notify("AL gd: unexpected result: " .. vim.inspect(result), vim.log.levels.WARN)
            return
          end
          local function jump_to(bufnr)
            vim.api.nvim_set_current_buf(bufnr)
            local line = math.min((range.start.line or 0) + 1,
                                  vim.api.nvim_buf_line_count(bufnr))
            pcall(vim.api.nvim_win_set_cursor, 0, { line, range.start.character or 0 })
          end

          if uri:match("^al%-preview://") then
            -- Virtual document — ask the server for the source text.
            client:request("al/previewDocument", { Uri = uri },
              function(perr, presult)
                if perr or not presult or not presult.content then return end
                vim.schedule(function()
                  -- Reuse an existing scratch buffer for this URI, or create one.
                  local bname = "al-preview://" .. uri:match("al%-preview://(.+)$")
                  local bufnr = vim.fn.bufnr(bname)
                  if bufnr == -1 then
                    bufnr = vim.api.nvim_create_buf(false, true)
                    vim.api.nvim_buf_set_name(bufnr, bname)
                    vim.bo[bufnr].filetype = "al"
                    vim.bo[bufnr].buftype  = "nofile"
                    vim.bo[bufnr].modifiable = false
                  end
                  vim.bo[bufnr].modifiable = true
                  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false,
                    vim.split(presult.content:gsub("\r\n", "\n"):gsub("\r", "\n"), "\n", { plain = true }))
                  vim.bo[bufnr].modifiable = false
                  jump_to(bufnr)
                end)
              end, args.buf)
          else
            vim.schedule(function()
              local fname = vim.uri_to_fname(uri)
              if vim.fn.filereadable(fname) == 0 then
                vim.notify("AL gd: file not readable: " .. fname, vim.log.levels.WARN)
                return
              end
              vim.cmd("edit " .. vim.fn.fnameescape(fname))
              jump_to(vim.api.nvim_get_current_buf())
            end)
          end
        end, args.buf)
      end, { buffer = args.buf, desc = "AL: Go to definition" })
    end)
  end,
})

-- Clear statusline state when the AL server detaches.
vim.api.nvim_create_autocmd("LspDetach", {
  group = vim.api.nvim_create_augroup("ALNvimLspDetach", { clear = true }),
  callback = function(args)
    local client = vim.lsp.get_client_by_id(args.data.client_id)
    if not client then return end
    if client.name ~= "al_agentic_lsp" and client.name ~= "al_language_server" then return end
    -- LspDetach fires once per buffer, not on client shutdown. Skip teardown
    -- while any other buffer is still attached (e.g. :bdelete of one AL file);
    -- when the client stops, the last buffer's detach passes this guard.
    for buf in pairs(client.attached_buffers or {}) do
      if buf ~= args.buf and vim.api.nvim_buf_is_loaded(buf) then return end
    end
    require("al.status").set_lsp_off(client.root_dir)
    if client._al_keepalive then
      client._al_keepalive:stop()
      client._al_keepalive:close()
      client._al_keepalive = nil
    end
  end,
})

-- ── User commands ─────────────────────────────────────────────────────────────

-- The build view comes from the host adapter (lua/al/host.lua): Catnip's owned
-- view when Catnip is loaded, the bottom split otherwise. One view per project.
vim.api.nvim_create_user_command("ALCompile", function(opts)
  require("al.compile").compile(opts.args ~= "" and opts.args or nil)
end, {
  nargs = "?",
  complete = "dir",
  desc = "Compile the AL project (output view + quickfix)",
})

vim.api.nvim_create_user_command("ALBuildOutput", function()
  require("al.compile").open_build_output()
end, { desc = "Reopen this project's last build output" })

vim.api.nvim_create_user_command("ALToolOutput", function()
  require("al.altool").open_output()
end, { desc = "Reopen this project's last AL tool output (publish, symbols, tests, doc)" })

vim.api.nvim_create_user_command("ALCatnipDiagnostics", function()
  require("al.compile").open_build_diagnostics()
end, { desc = "Browse the last build's diagnostics (navigator under Catnip, else quickfix)" })

vim.api.nvim_create_user_command("ALPublish", function(opts)
  -- `al publishapp` (AL dotnet tool) only — no extension fallback.
  require("al.publish").publish(opts.args ~= "" and opts.args or nil)
end, {
  nargs = "?",
  complete = "dir",
  desc  = "Compile then publish the AL app to Business Central (all BC versions)",
})

vim.api.nvim_create_user_command("ALPublishOnly", function(opts)
  require("al.publish").publish(opts.args ~= "" and opts.args or nil, true)
end, {
  nargs = "?",
  complete = "dir",
  desc  = "Publish existing .app to Business Central (skip compile)",
})

vim.api.nvim_create_user_command("ALDownloadSymbols", function(opts)
  require("al.symbols").download(opts.args ~= "" and opts.args or nil)
end, {
  nargs = "?",
  complete = "dir",
  desc  = "Download AL symbol packages — prompts for Server or Global (NuGet/AppSource)",
})

vim.api.nvim_create_user_command("ALDownloadSymbolsGlobal", function(opts)
  require("al.symbols").download_global(opts.args ~= "" and opts.args or nil)
end, {
  nargs = "?",
  complete = "dir",
  desc  = "Download AL symbols from global sources (NuGet/AppSource) — no server required",
})

vim.api.nvim_create_user_command("ALSetNuGetFeeds", function(opts)
  require("al.symbols").set_nuget_feeds(opts.args ~= "" and opts.args or nil)
end, {
  nargs = "?",
  complete = "dir",
  desc = "AL: Set custom NuGet feed URLs for global symbol download (saved to alnvim.json)",
})

vim.api.nvim_create_user_command("ALSnapshotStart", function()
  require("al.debug").snapshot_start()
end, { desc = "Start a BC snapshot debugging session" })

vim.api.nvim_create_user_command("ALSnapshotFinish", function()
  require("al.debug").snapshot_finish()
end, { desc = "Finish snapshot session and download the snapshot file" })

-- Profiling / snapshot through the tool's MCP proxies (tool 30+). Both are
-- two-phase: arm, reproduce in the BC client, collect.
local function opt_dir(o) return o.args ~= "" and vim.fn.fnamemodify(o.args, ":p:h") or nil end
vim.api.nvim_create_user_command("ALProfileCapture", function(o)
  require("al.profile").capture(opt_dir(o))
end, { nargs = "?", complete = "dir",
       desc = "AL: Arm a CPU profiling schedule on a BC session (al launchprofilingmcpproxy)" })
vim.api.nvim_create_user_command("ALProfileCollect", function(o)
  require("al.profile").collect(opt_dir(o))
end, { nargs = "?", complete = "dir",
       desc = "AL: Stop the armed profiling schedule, save .alcpuprofile under .profiles, open viewer" })
vim.api.nvim_create_user_command("ALProfileOpen", function(o)
  require("al.profile").open(o.args ~= "" and vim.fn.fnamemodify(o.args, ":p") or nil)
end, { nargs = "?", complete = "file",
       desc = "AL: Hot-function viewer for a .alcpuprofile (default: newest under .profiles)" })
vim.api.nvim_create_user_command("ALSnapshotCapture", function(o)
  require("al.profile").snapshot_capture(opt_dir(o))
end, { nargs = "?", complete = "dir",
       desc = "AL: Arm snapshot debugging through al launchsnapshotmcpproxy" })
vim.api.nvim_create_user_command("ALSnapshotCollect", function(o)
  require("al.profile").snapshot_collect(opt_dir(o))
end, { nargs = "?", complete = "dir",
       desc = "AL: Stop snapshot debugging, save the archive + summary under .snapshots" })

vim.api.nvim_create_user_command("ALDebugSetup", function()
  require("al.debug").setup_dap()
end, { desc = "Configure nvim-dap for AL live attach debugging" })

vim.api.nvim_create_user_command("ALDebug", function()
  require("al.debug").menu()
end, { desc = "Debugger menu: what applies now (start, stopped or running)" })

vim.api.nvim_create_user_command("ALAttach", function()
  require("al.debug").attach()
end, { desc = "Attach the debugger to a running server" })

vim.api.nvim_create_user_command("ALLaunch", function(opts)
  require("al.debug").launch(opts.args ~= "" and opts.args or nil)
end, {
  nargs = "?",
  complete = "dir",
  desc  = "Compile, publish and attach debugger (F5 equivalent)",
})

vim.api.nvim_create_user_command("ALDapOutput", function()
  require("al.debug").show_output()
end, { desc = "Show (or reopen) the AL adapter output floating window" })

vim.api.nvim_create_user_command("ALDapClose", function()
  require("al.debug").close_debug()
end, { desc = "Terminate DAP session and close all debug windows" })

vim.api.nvim_create_user_command("ALOpenAppJson", function()
  require("al.compile").open_app_json()
end, { desc = "Open the project's app.json" })

vim.api.nvim_create_user_command("ALOpenLaunchJson", function()
  require("al.compile").open_launch_json()
end, { desc = "Open .vscode/launch.json for the AL project" })

vim.api.nvim_create_user_command("ALClaude", function()
  require("al.agent").claude()
end, { desc = "Open Claude Code in a terminal split at the AL project root" })

vim.api.nvim_create_user_command("ALReloadSnippets", function()
  require("al.snippets").reload()
end, { desc = "Reload AL LuaSnip snippets" })

vim.api.nvim_create_user_command("ALClearCredentials", function()
  require("al.connection").clear_credentials()
end, { desc = "Clear cached BC credentials (username/password or Entra token)" })

vim.api.nvim_create_user_command("ALNextId", function()
  require("al.ids").show_next()
end, { desc = "Show next free object ID for the AL object type on the current line" })

vim.api.nvim_create_user_command("ALRenumberObjects", function(o)
  require("al.renumber").renumber(nil, { all = o.bang })
end, { bang = true,
       desc = "AL: Move object IDs into app.json idRanges (! renumbers every object from the range start)" })

vim.api.nvim_create_user_command("ALExplorer", function(opts)
  require("al.explorer").objects(opts.args ~= "" and opts.args or nil)
end, {
  nargs    = "?",
  complete = "dir",
  desc     = "AL Explorer: browse all AL objects across project and symbol packages",
})

vim.api.nvim_create_user_command("ALExplorerReopen", function()
  require("al.explorer").reopen()
end, { desc = "AL Explorer: reopen the last object list (from cache, no re-scan)" })

vim.api.nvim_create_user_command("ALExplorerProcs", function()
  require("al.explorer").procedures()
end, { desc = "AL Explorer: browse procedures/triggers in the current file" })

vim.api.nvim_create_user_command("ALNewProject", function()
  require("al.project").new_project()
end, { desc = "AL Go! — create a new AL project from scratch (app.json, HelloWorld.al, .alpackages)" })

vim.api.nvim_create_user_command("ALNewObject", function(opts)
  require("al.wizard").new_object(opts.args ~= "" and opts.args or nil)
end, {
  nargs    = "?",
  complete = "dir",
  desc     = "AL Object Wizard: create a new AL object file",
})

vim.api.nvim_create_user_command("ALGeneratePermissionSet", function(opts)
  require("al.wizard").generate_permissionset(opts.args ~= "" and opts.args or nil)
end, {
  nargs    = "?",
  complete = "dir",
  desc     = "Generate a PermissionSet file covering all project objects",
})

vim.api.nvim_create_user_command("ALPreviewPage", function()
  require("al.preview").preview(vim.api.nvim_get_current_buf(), require("al.lsp").get_root())
end, { desc = "Preview AL page / pageextension layout in a floating window" })

vim.api.nvim_create_user_command("ALReportLayout", function()
  require("al.layout").generate()
end, { desc = "Generate Word (.docx) or Excel (.xlsx) layout from AL report dataset" })

vim.api.nvim_create_user_command("ALOpenLayout", function()
  require("al.layout").open_layout()
end, { desc = "Open an existing report layout (.docx/.xlsx) in the system default app" })

vim.api.nvim_create_user_command("ALSearch", function(opts)
  require("al.explorer").search(opts.args ~= "" and opts.args or nil)
end, {
  nargs    = "?",
  complete = "dir",
  desc     = "AL Explorer: live grep across all AL files (project + symbol packages)",
})

vim.api.nvim_create_user_command("ALHelp", function(opts)
  local url = opts.args ~= "" and opts.args or nil
  require("al.help").open(url)
end, {
  nargs = "?",
  desc  = "Open AL Help in browser (MS Learn AL docs)",
})

vim.api.nvim_create_user_command("ALHelpTopics", function()
  require("al.help").topics()
end, { desc = "AL Help: pick a topic from the curated list" })

vim.api.nvim_create_user_command("ALGuidelines", function()
  require("al.help").guidelines()
end, { desc = "Open AL Code Guidelines in browser" })

vim.api.nvim_create_user_command("ALInfo", function()
  local lsp  = require("al.lsp")
  local conn = require("al.connection")
  local root = lsp.get_root()
  local app  = lsp.read_app_json(root)
  local agentic = require("al").config.experimental_lsp
  local lines = {
    "ALNvim info",
    "──────────────────────────────────",
    "Extension : " .. (ext_path or "(not installed)"),
    "  layout  : " .. (require("al.ext").layout
      and (require("al.ext").layout == "dotnet"
           and ("dotnet (" .. tostring(require("al.ext").dotnet()) .. ")")
           or "native bin/" .. platform.bin_subdir())
      or "(none usable)"),
    "LSP mode  : " .. (agentic and "agentic (al launchlspserver) [experimental]" or "editorservices"),
    "LSP binary: " .. (agentic and require("al.agentic_lsp").binary()
      or (function()
            local c = lsp_command()
            return c and table.concat(c, " ") or "(none — install extension)"
          end)()),
    "Inlay hints: " .. (function()
        local c = lsp.client(vim.api.nvim_get_current_buf())
        if not c then return "(no AL client attached)" end
        return c.server_capabilities.inlayHintProvider and "supported" or "not advertised by this server"
      end)(),
    "Project   : " .. (root or "(not found)"),
  }
  if not root and lsp.last_root_reason then
    table.insert(lines, "  why     : " .. lsp.last_root_reason)
  end
  if agentic and not require("al.agentic_lsp").available() then
    table.insert(lines, "  ⚠ al launchlspserver not available — update the dotnet tool (--prerelease)")
  end
  if app then
    table.insert(lines, string.format("App       : %s – %s (v%s)",
      app.publisher or "?", app.name or "?", app.version or "?"))
  end

  if root then
    local probing = lsp.assembly_probing_paths(root)
    table.insert(lines, "  .NET    : " .. (#probing > 0 and table.concat(probing, ", ")
      or "(no assembly probing paths)"))
  end

  -- Every AL operation except formatting (EditorServices) and interactive
  -- debugging (DAP) runs through the dotnet tool, with no extension fallback —
  -- so this block is the first thing to check when compile/publish misbehave.
  local altool = require("al.altool")
  vim.list_extend(lines, { "──────────────────────────────────", "AL dotnet tool:" })
  if altool.available() then
    local ver = vim.trim(vim.fn.system({ altool.binary(), "--version" }))
    local function route(cmd, label)
      return altool.has(cmd) and label or ("✗ missing — update: :ALInstallDotnetTool")
    end
    vim.list_extend(lines, {
      "  binary  : " .. altool.binary(),
      "  version : " .. (ver ~= "" and ver or "?"),
      "  compile : al compile",
      "  publish : " .. route("publishapp", "al publishapp"),
      "  symbols : " .. (altool.has("downloadsymbols") and "al downloadsymbols (CLI)"
                         or route("launchmcpserver", "al_downloadsymbols (MCP)")),
      "  MCP     : " .. route("launchmcpserver", "al launchmcpserver"),
      "  tests   : " .. route("runtests", "al runtests / al listtests (tool 30+)"),
      "  docs    : " .. route("doc", "al doc build (tool 30+)"),
      "  profile : " .. route("launchprofilingmcpproxy", "al launchprofilingmcpproxy (tool 30+)"),
      "  snapshot: " .. route("launchsnapshotmcpproxy", "al launchsnapshotmcpproxy (tool 30+)"),
    })
    local mcp_opt = require("al").config.mcp or {}
    table.insert(lines, "  MCP extras: profiling=" .. tostring(mcp_opt.profiling == true)
      .. " snapshot=" .. tostring(mcp_opt.snapshot == true) .. "  (setup({ mcp = { … } }))")
  else
    vim.list_extend(lines, vim.split(altool.missing_msg("Compile, publish and symbols"), "\n"))
  end
  table.insert(lines, agentic and "Extension used only for: debugging (DAP)"
    or "Extension used only for: language server (EditorServices), debugging (DAP)")
  -- Show launch.json connection details for diagnosing URL issues
  local cfg = root and conn.read_launch(root)
  if cfg then
    table.insert(lines, "──────────────────────────────────")
    table.insert(lines, "launch.json:")
    table.insert(lines, "  server         : " .. (cfg.server or "(not set)"))
    table.insert(lines, "  serverInstance : " .. (cfg.serverInstance or "(not set)"))
    table.insert(lines, "  port           : " .. tostring(cfg.port or "(not set)"))
    table.insert(lines, "  environmentType: " .. (cfg.environmentType or "(not set)"))
    table.insert(lines, "  authentication : " .. (cfg.authentication or "(not set)"))
    table.insert(lines, "  → dev base URL : " .. conn.base_url(cfg))
    local mp = require("al.altool").mcp_port(cfg)
    table.insert(lines, "  → MCP port     : " .. (mp and tostring(mp) .. (cfg.mcpServicePort and "" or " (default; set mcpServicePort to override)")
      or "(cloud — none)"))
  end
  -- Under Catnip an owned view; otherwise the message area, as before.
  local host = require("al.host")
  if host.name() == "catnip" then
    local sink = host.output({ id = "alnvim.info", title = "ALNvim info" })
    sink:clear():append(lines):open({ focus = true })
    pcall(vim.api.nvim_win_set_cursor, 0, { 1, 0 })
    return
  end
  print(table.concat(lines, "\n"))
end, { desc = "Show ALNvim / project information" })

vim.api.nvim_create_user_command("ALSelectCops", function()
  require("al.cops").picker()
end, { desc = "Select active AL Code Cops for this project" })

vim.api.nvim_create_user_command("ALSelectBrowser", function()
  require("al.cops").select_browser()
end, { desc = "Select browser used when launching BC after publish/debug" })

vim.api.nvim_create_user_command("ALMcpSetup", function(opts)
  local root = (opts.args ~= "" and opts.args) or require("al.lsp").get_root()
  if not root then
    vim.notify("AL MCP: no project root found (missing app.json)", vim.log.levels.ERROR)
    return
  end
  local mcp = require("al.mcp")
  if not mcp.configure(root, { extras = true }) then return end
  local binary = require("al.altool").binary()
  -- Several apps in one repository: one root opencode.json; ! adds every app.
  require("al.opencode_mcp").configure(root, binary, mcp.server_args, { all = opts.bang })
end, { nargs = "?", bang = true, complete = "dir",
       desc = "Configure AL MCP for Claude Code and OpenCode (! = every app of the repository)" })

vim.api.nvim_create_user_command("ALMcpRemove", function(opts)
  local root = (opts.args ~= "" and opts.args) or require("al.lsp").get_root()
  if not root then
    vim.notify("AL MCP: no project root found (missing app.json)", vim.log.levels.ERROR)
    return
  end
  require("al.mcp").deconfigure(root)
end, { nargs = "?", complete = "dir", desc = "Remove AL MCP server config for current project" })


vim.api.nvim_create_user_command("ALMcpStatus", function()
  local root = require("al.lsp").get_root()
  local project, global = require("al.mcp").status(root)

  local lines = {}
  if #project > 0 then
    lines[#lines + 1] = "AL MCP — this project (" .. vim.fn.fnamemodify(root, ":~:.") .. "):"
    for _, e in ipairs(project) do
      lines[#lines + 1] = "  " .. e.key .. "  →  " .. table.concat(e.args, " ")
    end
  elseif root then
    lines[#lines + 1] = "AL MCP: nothing configured for " .. vim.fn.fnamemodify(root, ":~:.")
      .. "  (run :ALMcpSetup)"
  else
    lines[#lines + 1] = "AL MCP: no project root found"
  end

  -- Older versions wrote here, and each leftover entry still starts an AL
  -- language server rooted at that path in every Claude Code session — for
  -- projects that may no longer exist. Surface them; removing is the user's
  -- call, since the file holds their own configuration too.
  if #global > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = ("%d stale al:* entr%s in the GLOBAL ~/.claude/settings.json:")
      :format(#global, #global == 1 and "y" or "ies")
    for _, e in ipairs(global) do
      lines[#lines + 1] = "  " .. e.key .. "  →  " .. (e.args and e.args[#e.args] or "?")
    end
    lines[#lines + 1] = "These load in every Claude Code session regardless of project."
    lines[#lines + 1] = "ALNvim now writes <project>/.claude/settings.json; remove them by hand."
  end

  vim.notify(table.concat(lines, "\n"), #global > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
end, { desc = "Show configured AL MCP server entries (project + stale global)" })

-- ── Auto-start LSP when Neovim opens inside an AL project root ───────────────
-- Fires once at startup. If app.json is in cwd and auto_start is enabled,
-- we fire the existing FileType autocmd on a background buffer so the LSP
-- begins indexing before the user opens their first AL file. This lets
-- diagnostics appear in the file explorer immediately.
vim.api.nvim_create_autocmd("VimEnter", {
  once  = true,
  group = vim.api.nvim_create_augroup("ALNvimAutoStart", { clear = true }),
  callback = function()
    -- Respect opt-out (only skip if explicitly set to false; nil = default on).
    if require("al").config.auto_start == false then return end

    local cwd    = vim.fn.getcwd()
    local lsp_m  = require("al.lsp")

    -- Collect project roots: either the cwd itself (has app.json) or folders
    -- declared in a *.code-workspace file (VS Code multi-root workspace).
    local roots = {}
    if vim.fn.filereadable(cwd .. "/app.json") == 1 then
      roots = { cwd }
    else
      local ws = lsp_m.find_workspace_file(cwd)
      if ws then roots = lsp_m.workspace_roots(ws) end
    end
    if #roots == 0 then return end

    -- Skip if Neovim was opened with AL file arguments — FileType fires naturally.
    for i = 0, vim.fn.argc() - 1 do
      if tostring(vim.fn.argv(i)):match("%.[Aa][Ll]$") then return end
    end

    -- Client name depends on backend: agentic (al launchlspserver) vs EditorServices.
    local lsp_name = require("al").config.experimental_lsp and "al_agentic_lsp" or "al_language_server"

    -- For each project root: create a scratch anchor buffer so the FileType
    -- autocmd fires and vim.lsp.start() starts a client with the correct root_dir.
    local existing = {}
    for _, c in ipairs(vim.lsp.get_clients({ name = lsp_name })) do
      existing[c.root_dir] = true
    end
    for _, root in ipairs(roots) do
      if not existing[root] then
        local buf = vim.api.nvim_create_buf(false, false)
        vim.api.nvim_buf_set_name(buf, root .. "/_al_startup_.al")
        vim.api.nvim_buf_set_var(buf, "_al_background", true)
        vim.api.nvim_buf_call(buf, function() vim.cmd("setfiletype al") end)
      end
    end

    -- Poll until all expected clients are ready, then run silent alc compile for
    -- each root so vim.diagnostic is populated and file-tree badges appear.
    -- cops.apply() is NOT called here — _al_second_init_done in the
    -- al/progressNotification handler already sends the second setActiveWorkspace.
    -- Calling it again here causes a third reindex cycle that the user sees as
    -- "LSP settling multiple times".
    -- The poll lives in al.startup: a blocked main loop queues several
    -- scheduled ticks that then all see "ready" and all close the timer, so
    -- completion is claimed once there and the compile pass runs only on the
    -- successful claim.
    local status = require("al.status")
    require("al.startup").poll({
      ready = function()
        return status.is_ready() and #vim.lsp.get_clients({ name = lsp_name }) >= #roots
      end,
      on_ready = function()
        local compile = require("al.compile")
        for _, client in ipairs(vim.lsp.get_clients({ name = lsp_name })) do
          local root = client.root_dir or client.config.root_dir
          if root then compile.analyze_diagnostics(root) end
        end
      end,
    })
  end,
})

vim.api.nvim_create_user_command("ALAnalyze", function()
  local root = require("al.lsp").get_root()
  if not root then
    vim.notify("AL: No project root found (missing app.json)", vim.log.levels.ERROR)
    return
  end
  require("al.compile").analyze_diagnostics(root)
end, { desc = "AL: Run silent alc pass to refresh vim.diagnostic entries (file-tree badges)" })

-- Kill AL server processes (and their .NET child workers) on exit.
-- EditorServices.Host forks a second .NET process that ignores plain SIGTERM
-- from Neovim's job cleanup, leaving orphaned pairs accumulating across sessions.
vim.api.nvim_create_autocmd("VimLeavePre", {
  once = false,
  callback = function()
    -- Include agentic-LSP (al launchlspserver) PIDs in the cleanup set.
    local agentic_pids = require("al.agentic_lsp").pids
    if platform.is_windows then
      for pid in pairs(_al_server_pids) do
        vim.fn.system(string.format("taskkill /F /PID %d /T 2>nul", pid))
      end
      for pid in pairs(agentic_pids) do
        vim.fn.system(string.format("taskkill /F /PID %d /T 2>nul", pid))
      end
      return
    end
    -- Kill any tracked PIDs and their process groups.
    for pid in pairs(_al_server_pids) do
      vim.fn.system(string.format(
        "kill -9 -%d 2>/dev/null; kill -9 %d 2>/dev/null", pid, pid))
    end
    for pid in pairs(agentic_pids) do
      vim.fn.system(string.format(
        "kill -9 -%d 2>/dev/null; kill -9 %d 2>/dev/null", pid, pid))
    end
    -- Fallback: kill all EditorServices.Host children of this Neovim PID.
    -- Covers the case where handle:get_pid() failed and _al_server_pids is empty.
    local nvim_pid = vim.fn.getpid()
    vim.fn.system(string.format(
      "pkill -9 -P %d -f EditorServices.Host 2>/dev/null", nvim_pid))
  end,
})

vim.api.nvim_create_user_command("ALReindex", function()
  local root = require("al.lsp").get_root()
  if not root then
    vim.notify("AL: No project root found (missing app.json)", vim.log.levels.ERROR)
    return
  end
  -- The tool's server has no re-index request: restart it (re-reads .alpackages).
  if require("al.agentic_lsp").restart(root, "re-index") then return end
  local cops = require("al.cops")
  require("al.status").set_lsp_loading(0, root)
  cops.apply(root, cops.get_active(root))
  vim.notify("AL: Re-indexing project…", vim.log.levels.INFO)
end, { desc = "AL: Re-index — restart the tool's language server, or al/setActiveWorkspace on EditorServices (use after adding deps/changing symbols)" })

vim.api.nvim_create_user_command("ALDiff", function(opts)
  require("al.diff").explore(opts.args ~= "" and opts.args or nil)
end, {
  nargs    = "?",
  complete = "dir",
  desc     = "AL: Git diff explorer — list changed files with vimdiff",
})

vim.api.nvim_create_user_command("ALAddNamespace", function(opts)
  require("al.namespace").wizard(opts.args ~= "" and opts.args or nil)
end, {
  nargs    = "?",
  complete = "dir",
  desc     = "AL: Add namespace declaration to all source files and fix using statements",
})

vim.api.nvim_create_user_command("ALChangeNamespace", function(opts)
  local a = opts.fargs
  require("al.namespace").change(nil, a[1], a[2])
end, {
  nargs = "*",
  desc  = "AL: Move the project's namespaces from one prefix to another (namespace, using, qualified references)",
})

vim.api.nvim_create_user_command("ALAddUsings", function()
  require("al.namespace").add_usings()
end, {
  desc = "AL: Add missing using statements to the current buffer",
})

vim.api.nvim_create_user_command("ALRenameObject", function()
  require("al.refactor").rename_object()
end, {
  desc = "AL: Rename quoted identifier (object/field name) project-wide",
})

vim.api.nvim_create_user_command("ALExtractLabel", function()
  require("al.refactor").extract_label()
end, {
  desc = "AL: Extract single-quoted string under cursor to a Label variable",
})

vim.api.nvim_create_user_command("ALExtractProcedure", function()
  require("al.refactor").extract_to_procedure()
end, {
  desc = "AL: Extract visual selection into a new local procedure",
})

vim.api.nvim_create_user_command("ALExtractLockedLabel", function()
  require("al.refactor").extract_label({ locked = true })
end, {
  desc = "AL: Extract single-quoted string under cursor to a locked Label variable",
})

vim.api.nvim_create_user_command("ALCodeAction", function(o)
  local only = o.args ~= "" and o.args or nil
  local range = o.range > 0 and { o.line1, o.line2 } or nil
  require("al.codeactions").pick({ only = only, range = range })
end, {
  nargs = "?", range = true,
  complete = function() return { "refactor", "quickfix", "source", "navigate" } end,
  desc = "AL: Code actions (Lua actions + server actions when supported)",
})

vim.api.nvim_create_user_command("ALRefactorValidate", function(o)
  require("al.refactor").convert_to_validate(o.line1, o.line2)
end, { range = true, desc = "AL: Convert `X := Y;` to `Validate(X, Y);`" })

vim.api.nvim_create_user_command("ALRefactorEvaluate", function(o)
  require("al.refactor").convert_to_evaluate(o.line1, o.line2)
end, { range = true, desc = "AL: Convert `X := Y;` to `Evaluate(X, Y);`" })

vim.api.nvim_create_user_command("ALMakeVarGlobal", function()
  require("al.refactor").make_var_global_at_cursor()
end, { desc = "AL: Move local variable under cursor to the global var block" })

vim.api.nvim_create_user_command("ALAddPublishers", function()
  require("al.refactor").add_publishers_at_cursor()
end, { desc = "AL: Add OnBefore/OnAfter IntegrationEvent publishers to the current procedure" })

vim.api.nvim_create_user_command("ALPromoteAction", function()
  require("al.refactor").promote_action_at_cursor()
end, { desc = "AL: Add actionref for the action under cursor to area(Promoted)" })

vim.api.nvim_create_user_command("ALCreateHandler", function()
  require("al.refactor").create_handler()
end, { desc = "AL: Create a missing handler function from [HandlerFunctions]" })

vim.api.nvim_create_user_command("ALFixCops", function(o)
  require("al.fixes").fix_cops(o.args ~= "" and vim.fn.fnamemodify(o.args, ":p:h") or nil)
end, { nargs = "?", complete = "dir",
       desc = "AL: Analyze, then apply every AA0137/AA0206/AA0008/AA0021 fix (unused var/assignment, missing (), var order)" })

vim.api.nvim_create_user_command("ALSortVariables", function()
  require("al.fixes").sort_variables(0)
end, { desc = "AL: Sort every var block in the buffer by type (AA0021 order)" })

-- A new GUID at the cursor, also in the unnamed register and the clipboard.
-- ! = the braced uppercase form AL code uses ({…}, as Format(CreateGuid())).
vim.api.nvim_create_user_command("ALNewGuid", function(o)
  require("al.guid").insert({ braced = o.bang })
end, { bang = true, desc = "AL: Insert a new GUID at the cursor (! = {UPPERCASE} braced form)" })

vim.api.nvim_create_user_command("ALRefactorToEnum", function(o)
  require("al.fixes").refactor_to_enum({ extensible = o.args:lower() == "extensible" })
end, { nargs = "?", complete = function() return { "extensible" } end,
       desc = "AL: Convert the Option field under cursor to a new enum object" })

vim.api.nvim_create_user_command("ALFindRelated", function()
  require("al.codeactions").run_only("navigate")
end, { desc = "AL: Go to related code — event publisher, handler function, table trigger" })

vim.api.nvim_create_user_command("ALRunTests", function(o)
  require("al.tests").run(o.args ~= "" and vim.fn.fnamemodify(o.args, ":p:h") or nil,
    { cursor = o.bang })
end, { nargs = "?", bang = true, complete = "dir",
       desc = "AL: Run tests via `al runtests` (! = the [Test] procedure under the cursor)" })

vim.api.nvim_create_user_command("ALListTests", function(o)
  require("al.tests").list(o.args ~= "" and vim.fn.fnamemodify(o.args, ":p:h") or nil,
    function(list)
      local lines = {}
      for _, cu in ipairs(list) do
        lines[#lines + 1] = ("%d %s: %s"):format(cu.codeunitId, cu.name, table.concat(cu.methods, ", "))
      end
      vim.notify(#lines > 0 and table.concat(lines, "\n") or "no test codeunits", vim.log.levels.INFO)
    end)
end, { nargs = "?", complete = "dir", desc = "AL: List test codeunits in the built .app (`al listtests`)" })

vim.api.nvim_create_user_command("ALDoc", function(o)
  require("al.tests").doc(o.args ~= "" and vim.fn.fnamemodify(o.args, ":p:h") or nil)
end, { nargs = "?", complete = "dir", desc = "AL: Build reference docs into .aldoc (`al doc build`)" })

vim.api.nvim_create_user_command("ALRunObject", function()
  require("al.tests").run_object()
end, { desc = "AL: Open the object declared in this buffer in the BC web client" })

vim.api.nvim_create_user_command("ALCreateSnippet", function()
  require("al.snippets").create_from_selection()
end, {
  desc = "AL: Create user snippet from visual selection",
})

vim.api.nvim_create_user_command("ALInlayHints", function()
  local buf = vim.api.nvim_get_current_buf()
  local client = require("al.lsp").client(buf)
  if not client or not client.server_capabilities.inlayHintProvider then
    vim.notify("AL: inlay hints not supported by this language server", vim.log.levels.WARN)
    return
  end
  local on = not vim.lsp.inlay_hint.is_enabled({ bufnr = buf })
  vim.lsp.inlay_hint.enable(on, { bufnr = buf })
  vim.notify("AL: inlay hints " .. (on and "on" or "off"), vim.log.levels.INFO)
end, { desc = "AL: Toggle LSP inlay hints for this buffer" })

vim.api.nvim_create_user_command("ALGhostToggle", function()
  require("al.ghost").toggle()
end, {
  desc = "AL: Toggle inline AI ghost completions (llama.cpp FIM)",
})

-- One-shot AI commands on the ghost backends (lua/al/assist.lua).
vim.api.nvim_create_user_command("ALExplain", function(o)
  require("al.assist").explain({ range = o.range > 0 and { o.line1, o.line2 } or nil })
end, {
  range = true,
  desc = "AL: Explain the procedure under the cursor or the selected lines (AI, read-only)",
})

vim.api.nvim_create_user_command("ALWriteProcedure", function(o)
  require("al.assist").write_procedure(o.args)
end, {
  nargs = "*",
  desc = "AL: Write one procedure from a description (AI); preview, <M-l> inserts",
})

vim.api.nvim_create_user_command("ALActions", function()
  require("al.actions").picker()
end, {
  desc = "AL: Actions picker — browse and run all AL commands",
})

vim.keymap.set("n", "<leader>aa", "<cmd>ALActions<CR>", { desc = "AL: Actions picker", silent = true })
