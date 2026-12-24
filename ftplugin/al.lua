-- Buffer-local settings for AL files

-- Skip all setup for background anchor buffers (created by VimEnter auto-start).
-- Those buffers are never shown in a window; running the full ftplugin on them
-- corrupts the active window's statusline and registers redundant autocmds.
do
  local ok, is_bg = pcall(vim.api.nvim_buf_get_var, 0, "_al_background")
  if ok and is_bg then return end
end

-- Apply ALNvim's colorscheme when an AL buffer is first loaded, unless the user
-- already has a bc_* one. Set colorscheme = false in setup() to opt out
-- entirely — otherwise opening an .al file switches you off whatever theme you
-- chose globally.
local _want = require("al").config.colorscheme
if _want then
  local _cs = vim.g.colors_name or ""
  if not _cs:find("^bc_") then
    pcall(vim.cmd, "colorscheme " .. _want)
  end
end

-- Per-buffer augroup: ftplugin re-runs on every :e of the same file; without
-- clear=true each run would stack duplicate buffer-local autocmds (statusline
-- flips, double organize-imports/format/organise on save).
local _ft_grp = vim.api.nvim_create_augroup(
  "ALNvimFt_" .. vim.api.nvim_get_current_buf(), { clear = true })

-- AL statusline: show project name/version, LSP loading state, compile/publish result.
-- Save and restore around focus changes so other buffers get their default statusline back.
--
-- setup({ statusline = false }) sets nothing: a window-local 'statusline'
-- replaces a host's global one (Catnip: laststatus=3, one line for all
-- windows), so in AL buffers the host's line disappeared. A host embeds
-- %{v:lua.require('al.status').get()} in its own line instead.
if require("al").config.statusline ~= false then
  local _AL_STL = " %f %m  │  %{v:lua.require('al.status').get()}  %=  %l:%c  %P "
  local _prev_stl = vim.wo.statusline
  -- Reloading in the same window would capture the AL statusline as "previous";
  -- fall back to empty (= global 'statusline') instead.
  if _prev_stl == _AL_STL then _prev_stl = "" end
  vim.wo.statusline = _AL_STL
  vim.api.nvim_create_autocmd("BufLeave", {
    group    = _ft_grp,
    buffer   = 0,
    callback = function() vim.wo.statusline = _prev_stl end,
  })
  vim.api.nvim_create_autocmd("BufEnter", {
    group    = _ft_grp,
    buffer   = 0,
    callback = function() vim.wo.statusline = _AL_STL end,
  })
end

-- This buffer's project root (bounded upward walk), for per-root status checks.
local function _buf_root()
  return (require("al.lsp").find_root_upward(vim.api.nvim_buf_get_name(0)))
end
-- Add missing `using` statements on save via source.organizeImports.
-- Runs synchronously in BufWritePre (before format) so using lines are also formatted.
--
-- Crash guard: vim.diagnostic uses once_buf_loaded to defer diagnostic rendering for
-- unloaded buffers. If apply_workspace_edit loads a buffer (via vim.fn.bufload), that
-- triggers BufRead → the deferred render fires → nvim_buf_get_lines with stale lnum →
-- "Index out of bounds". Fix: only apply edits when ALL referenced buffers are already
-- loaded. Also reset stale diagnostics for this buffer after modification so any
-- deferred renders use fresh positions from the next publishDiagnostics.
vim.api.nvim_create_autocmd("BufWritePre", {
  group    = _ft_grp,
  buffer   = 0,
  callback = function()
    if require("al").config.organize_imports_on_save == false then return end
    -- Skip when LSP is still indexing; codeAction during indexing can trigger
    -- project-wide re-analysis and send diagnostics with inconsistent positions.
    if not require("al.status").is_ready(_buf_root()) then return end
    local bufnr  = vim.api.nvim_get_current_buf()
    -- Either backend, as long as it offers code actions (the dotnet tool's
    -- launchlspserver does not yet, so this is a no-op there).
    local client = require("al.lsp").client(bufnr)
    if not client or not client.server_capabilities.codeActionProvider then return end
    local clients = { client }
    local params = {
      textDocument = vim.lsp.util.make_text_document_params(bufnr),
      range        = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } },
      context      = { only = { "source.organizeImports" }, diagnostics = {} },
    }
    -- Blocks the save. 5s was long enough to feel like a hang whenever the server
    -- was busy; organizeImports is a convenience, so time out fast and let the
    -- write proceed (<leader>acn applies it manually).
    local timeout = require("al").config.organize_imports_timeout_ms or 1500
    local result = vim.lsp.buf_request_sync(bufnr, "textDocument/codeAction", params, timeout)
    if not result then return end
    local enc = clients[1].offset_encoding or "utf-16"
    local applied = false
    for _, res in pairs(result) do
      for _, action in ipairs(res.result or {}) do
        if action.disabled then goto continue end
        if action.edit then
          -- Verify every buffer referenced in the workspace edit is already loaded.
          -- If any isn't, applying would call bufload → BufRead → stale diagnostic crash.
          local safe = true
          local edit = action.edit
          if edit.documentChanges then
            for _, dc in ipairs(edit.documentChanges) do
              if dc.textDocument then
                local b = vim.fn.bufnr(vim.uri_to_fname(dc.textDocument.uri))
                if b == -1 or not vim.api.nvim_buf_is_loaded(b) then
                  safe = false; break
                end
              end
            end
          elseif edit.changes then
            for uri2 in pairs(edit.changes) do
              local b = vim.fn.bufnr(vim.uri_to_fname(uri2))
              if b == -1 or not vim.api.nvim_buf_is_loaded(b) then
                safe = false; break
              end
            end
          end
          if safe then
            vim.lsp.util.apply_workspace_edit(edit, enc)
            applied = true
          end
        elseif action.command then
          local cmd = type(action.command) == "table" and action.command or action
          clients[1]:request("workspace/executeCommand", cmd, nil, bufnr)
          applied = true
        end
        ::continue::
      end
    end
    -- After modifying buffer content, clear this buffer's diagnostics so any
    -- deferred once_buf_loaded renders don't fire with pre-modification line positions.
    if applied then
      vim.diagnostic.reset(nil, bufnr)
    end
  end,
})
-- Format on save using whichever AL language server is attached.
-- Runs synchronously in BufWritePre so the formatted content is what gets written.
-- This used to look only for the EditorServices client, so switching to the
-- dotnet tool's server (experimental_lsp) silently stopped formatting — though
-- that server formats too.
-- setup({ format_on_save = false }) turns it off (manual :Format / gq only).
vim.api.nvim_create_autocmd("BufWritePre", {
  group    = _ft_grp,
  buffer   = 0,
  callback = function()
    if require("al").config.format_on_save == false then return end
    local bufnr  = vim.api.nvim_get_current_buf()
    local client = require("al.lsp").client(bufnr)
    if not client or not client.server_capabilities.documentFormattingProvider then return end
    vim.lsp.buf.format({ bufnr = bufnr, async = false, timeout_ms = 3000, id = client.id })
  end,
})
-- Auto-organise: on save, move file into src/<objecttype>/ if not already there.
vim.api.nvim_create_autocmd("BufWritePost", {
  group    = _ft_grp,
  buffer   = 0,
  callback = function()
    require("al.wizard").organise_file(vim.api.nvim_get_current_buf())
  end,
})

-- Re-run alc after save to refresh vim.diagnostic (file-tree badges + quickfix).
-- Skips when LSP is still indexing to avoid queuing compiles during startup.
-- Debounced (analyze_soon): this is a full-project compile, so :wa across ten
-- files must schedule one run, not ten.
vim.api.nvim_create_autocmd("BufWritePost", {
  group    = _ft_grp,
  buffer   = 0,
  callback = function()
    -- A save is the only way a new object ID can enter the project, so this is
    -- where the ids.lua used-ID cache is dropped.
    require("al.ids").invalidate()
    require("al.explorer").invalidate()
    if not require("al.status").is_ready(_buf_root()) then return end
    local root = require("al.lsp").get_root()
    if root then require("al.compile").analyze_soon(root) end
  end,
})

vim.bo.commentstring = "// %s"
vim.bo.tabstop       = 4
vim.bo.shiftwidth    = 4
vim.bo.expandtab     = true
vim.bo.smartindent   = true

-- Fold on #region / #endregion markers
vim.wo.foldmethod = "marker"
vim.wo.foldmarker = "#region,#endregion"

-- AL compile / publish shortcuts (buffer-local)
local opts = { buffer = true, silent = true }
-- Build
vim.keymap.set("n", "<leader>ab", "<cmd>ALCompile<CR>",          vim.tbl_extend("force", opts, { desc = "AL: Compile project" }))
vim.keymap.set("n", "<leader>ap", "<cmd>ALPublish<CR>",          vim.tbl_extend("force", opts, { desc = "AL: Compile + Publish to BC" }))
vim.keymap.set("n", "<leader>aP", "<cmd>ALPublishOnly<CR>",      vim.tbl_extend("force", opts, { desc = "AL: Publish existing .app (skip compile)" }))
vim.keymap.set("n", "<leader>as", "<cmd>ALDownloadSymbols<CR>",  vim.tbl_extend("force", opts, { desc = "AL: Download symbols from BC" }))
-- Project files
vim.keymap.set("n", "<leader>ao", "<cmd>ALOpenAppJson<CR>",      vim.tbl_extend("force", opts, { desc = "AL: Open app.json" }))
vim.keymap.set("n", "<leader>al", "<cmd>ALOpenLaunchJson<CR>",   vim.tbl_extend("force", opts, { desc = "AL: Open launch.json" }))
vim.keymap.set("n", "<leader>aq", function() require("al.host").show_quickfix() end,              vim.tbl_extend("force", opts, { desc = "AL: Open quickfix list" }))
vim.keymap.set("n", "<leader>aC", "<cmd>ALSelectCops<CR>",       vim.tbl_extend("force", opts, { desc = "AL: Select active code cops" }))
vim.keymap.set("n", "<leader>aB", "<cmd>ALSelectBrowser<CR>",   vim.tbl_extend("force", opts, { desc = "AL: Select browser for BC launch" }))
vim.keymap.set("n", "<leader>am", "<cmd>ALMcpSetup<CR>",        vim.tbl_extend("force", opts, { desc = "AL: Configure MCP server for Claude Code" }))
vim.keymap.set("n", "<leader>aM", "<cmd>ALMcpStatus<CR>",       vim.tbl_extend("force", opts, { desc = "AL: Show configured AL MCP entries" }))
vim.keymap.set("n", "<leader>ai", "<cmd>ALClaude<CR>",          vim.tbl_extend("force", opts, { desc = "AL: Claude Code agent (terminal, project root)" }))
vim.keymap.set("n", "<leader>ad", function()
  -- Under Catnip: its navigator. Otherwise Telescope or the location list.
  if require("al.host").buffer_diagnostics(0) then return end
  if pcall(require, "telescope.builtin") then
    require("telescope.builtin").diagnostics({ bufnr = 0 })
  else
    vim.diagnostic.setloclist()
  end
end, vim.tbl_extend("force", opts, { desc = "AL: Diagnostics for current buffer" }))
-- Explorer
vim.keymap.set("n", "<leader>ah", "<cmd>ALHelp<CR>",        vim.tbl_extend("force", opts, { desc = "AL: Open AL docs in browser (MS Learn)" }))
vim.keymap.set("n", "<leader>aH", "<cmd>ALHelpTopics<CR>", vim.tbl_extend("force", opts, { desc = "AL: Help topic picker" }))
vim.keymap.set("n", "<leader>aG", "<cmd>ALGuidelines<CR>",  vim.tbl_extend("force", opts, { desc = "AL: Open AL Code Guidelines in browser" }))
vim.keymap.set("n", "<leader>an", "<cmd>ALNewObject<CR>",     vim.tbl_extend("force", opts, { desc = "AL: New object wizard" }))
vim.keymap.set("n", "<leader>aR", "<cmd>ALGeneratePermissionSet<CR>", vim.tbl_extend("force", opts, { desc = "AL: Generate PermissionSet for all project objects" }))
vim.keymap.set("n", "<leader>av", "<cmd>ALPreviewPage<CR>",  vim.tbl_extend("force", opts, { desc = "AL: Preview page layout" }))
vim.keymap.set("n", "<leader>aw", "<cmd>ALReportLayout<CR>", vim.tbl_extend("force", opts, { desc = "AL: Report Layout Wizard (Excel/Word/RDLC)" }))
vim.keymap.set("n", "<leader>aW", "<cmd>ALOpenLayout<CR>",   vim.tbl_extend("force", opts, { desc = "AL: Open existing report layout in default app" }))
vim.keymap.set("n", "<leader>aA", "<cmd>ALAnalyze<CR>",       vim.tbl_extend("force", opts, { desc = "AL: Force re-analysis / refresh diagnostics" }))
-- Code actions — lua/al/codeactions.lua. Lua actions always; the server's own
-- only when the attached client advertises codeActionProvider (the agentic LSP
-- does not, so plain vim.lsp.buf.code_action was a no-op there).
local function ca_pick(only)
  return function() require("al.codeactions").pick({ only = only }) end
end
local function ca_server_only(only, what)
  return function()
    if not require("al.codeactions").server_supported(0) then
      vim.notify("AL: " .. what .. " is not supported by this language server", vim.log.levels.WARN)
      return
    end
    vim.lsp.buf.code_action({ context = { only = { only } } })
  end
end
vim.keymap.set({ "n", "v" }, "<leader>aca", ca_pick(nil),
  vim.tbl_extend("force", opts, { desc = "AL: Code actions (all)" }))
-- VS Code's Ctrl+. — needs a terminal that reports <C-.> (kitty keyboard
-- protocol / CSI u, e.g. WezTerm with enable_kitty_keyboard); elsewhere it
-- never arrives and <leader>aca is the map that works.
-- plugin/al.lua sets it again after LspAttach, so a user's LspAttach map does not win.
require("al.codeactions").map_keys(vim.api.nvim_get_current_buf())
vim.keymap.set("n", "<leader>acf", ca_pick("quickfix"),
  vim.tbl_extend("force", opts, { desc = "AL: Quick fixes for diagnostics on cursor line" }))
vim.keymap.set("n", "<leader>acF", ca_server_only("source.fixAll", "fix all"),
  vim.tbl_extend("force", opts, { desc = "AL: Fix all — apply all source.fixAll actions in file" }))
-- Organise namespaces: the server's organizeImports where it has code actions
-- (EditorServices), else ALNvim's own resolver — the AL tool's server has none.
vim.keymap.set("n", "<leader>acn", function() require("al.namespace").add_usings(0) end,
  vim.tbl_extend("force", opts, { desc = "AL: Add missing using statements" }))
vim.keymap.set("n", "<leader>acx", "<cmd>ALFixCops<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Fix cops — apply all AA0137/AA0206/AA0008 fixes project-wide" }))
vim.keymap.set("n", "<leader>au", "<cmd>ALNewGuid<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Insert a new GUID at the cursor" }))
vim.keymap.set("n", "<leader>acv", "<cmd>ALSortVariables<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Sort variables by type (AA0021)" }))
vim.keymap.set("n", "<leader>acE", "<cmd>ALRefactorToEnum<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Convert Option field to enum" }))
vim.keymap.set("n", "<leader>aF", "<cmd>ALFindRelated<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Find related — publisher / handler / table trigger" }))
vim.keymap.set("n", "<leader>at", "<cmd>ALRunTests<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Run tests — pick codeunit / methods (al runtests)" }))
vim.keymap.set("n", "<leader>aT", "<cmd>ALRunTests!<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Run the [Test] procedure under the cursor" }))
vim.keymap.set("n", "<leader>ar", "<cmd>ALRunObject<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Run object — open this page/report/table in the web client" }))
vim.keymap.set("n", "<leader>ax", "<cmd>ALDoc<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Build reference docs (al doc build → .aldoc)" }))
vim.keymap.set("n", "<leader>acu", "<cmd>ALAddUsings<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Add missing using statements (silent, no picker)" }))
vim.keymap.set({ "n", "v" }, "<leader>acr", ca_pick("refactor"),
  vim.tbl_extend("force", opts, { desc = "AL: Refactor actions (extract, Validate, publishers, promote…)" }))
vim.keymap.set({ "n", "v" }, "<leader>ace", "<cmd>ALExtractProcedure<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Extract selection to new local procedure" }))
vim.keymap.set("n", "<leader>aI", "<cmd>ALGhostToggle<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Toggle inline AI ghost completions" }))
vim.keymap.set("i", "<M-l>", function()
  require("al.ghost").accept()
end, vim.tbl_extend("force", opts, { desc = "AL: Accept ghost text completion" }))
vim.keymap.set("n", "<leader>aE", "<cmd>ALExplain<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Explain the procedure under the cursor (AI)" }))
vim.keymap.set("x", "<leader>aE", ":ALExplain<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Explain the selected lines (AI)" }))
vim.keymap.set("n", "<leader>acw", "<cmd>ALWriteProcedure<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Write a procedure from a description (AI)" }))
vim.keymap.set("n", "grn",        "<cmd>ALRenameObject<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Rename quoted identifier project-wide (falls back to LSP rename)" }))
vim.keymap.set("n", "<leader>rn", "<cmd>ALRenameObject<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Rename quoted identifier project-wide (falls back to LSP rename)" }))
vim.keymap.set("n", "<leader>acl", "<cmd>ALExtractLabel<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Extract string to Label variable" }))
vim.keymap.set("x", "<leader>acs", "<cmd>ALCreateSnippet<CR>",
  vim.tbl_extend("force", opts, { desc = "AL: Create user snippet from selection" }))
vim.keymap.set("n", "<leader>aN", "<cmd>ALAddNamespace<CR>",  vim.tbl_extend("force", opts, { desc = "AL: Add namespace to all source files" }))
vim.keymap.set("n", "<leader>aD", "<cmd>ALDiff<CR>",          vim.tbl_extend("force", opts, { desc = "AL: Git diff explorer — changed files" }))
vim.keymap.set("n", "<leader>ae", "<cmd>ALExplorer<CR>",      vim.tbl_extend("force", opts, { desc = "AL: Explorer — browse objects" }))
vim.keymap.set("n", "<leader>af", "<cmd>ALExplorerProcs<CR>", vim.tbl_extend("force", opts, { desc = "AL: Explorer — procedures in file" }))
vim.keymap.set("n", "<leader>ag", "<cmd>ALSearch<CR>",        vim.tbl_extend("force", opts, { desc = "AL: Explorer — live grep all AL files" }))
-- Object ID completion  (<C-Space> on a line starting with an AL object type)
_G.ALCompleteObjectId = function(findstart, base)
  return require("al.ids").complete(findstart, base)
end
vim.bo.completefunc = "ALCompleteObjectId"
-- With nvim-cmp and the al_ids source in this buffer's sources, IDs appear in
-- the normal menu and <C-Space> stays cmp's (mapping it here too left one of
-- the two dead, by load order). Otherwise — no cmp, or a host config whose AL
-- sources lack al_ids — keep the completefunc map.
require("al.cmp_ids").register()
if not require("al.cmp_ids").in_sources() then
  -- <C-Space> sends NUL (0x00) in most Linux terminals → map both
  vim.keymap.set("i", "<C-Space>", "<C-x><C-u>",
    { buffer = true, silent = true, desc = "AL: Next free object ID" })
  vim.keymap.set("i", "<Nul>", "<C-x><C-u>",
    { buffer = true, silent = true, desc = "AL: Next free object ID" })
end
-- Debugging
vim.keymap.set("n", "<F5>", function()
  local ok, dap = pcall(require, "dap")
  if ok and dap.session() then
    dap.continue()   -- session already running: resume
  else
    vim.cmd("ALLaunch")  -- no session: compile, publish and attach
  end
end, vim.tbl_extend("force", opts, { desc = "AL: Continue debug session or launch" }))
vim.keymap.set("n", "<leader>adl", "<cmd>ALLaunch<CR>",          vim.tbl_extend("force", opts, { desc = "AL: Compile, publish and attach debugger" }))
vim.keymap.set("n", "<leader>adm", "<cmd>ALDebug<CR>",           vim.tbl_extend("force", opts, { desc = "AL: Debugger menu" }))
vim.keymap.set("n", "<leader>ada", "<cmd>ALAttach<CR>",          vim.tbl_extend("force", opts, { desc = "AL: Attach debugger to a running server" }))
vim.keymap.set("n", "<leader>ads", "<cmd>ALSnapshotStart<CR>",   vim.tbl_extend("force", opts, { desc = "AL: Start snapshot debug session" }))
vim.keymap.set("n", "<leader>adf", "<cmd>ALSnapshotFinish<CR>",  vim.tbl_extend("force", opts, { desc = "AL: Finish snapshot and download" }))
vim.keymap.set("n", "<leader>add", "<cmd>ALDebugSetup<CR>",      vim.tbl_extend("force", opts, { desc = "AL: Configure nvim-dap for AL" }))
-- Profiling / snapshot via the tool's MCP proxies. Under the <leader>ad prefix:
-- <leader>ap* would shadow <leader>ap (Publish) with a timeout wait.
vim.keymap.set("n", "<leader>adp", "<cmd>ALProfileCapture<CR>",  vim.tbl_extend("force", opts, { desc = "AL: Arm CPU profiling on a BC session" }))
vim.keymap.set("n", "<leader>adP", "<cmd>ALProfileCollect<CR>",  vim.tbl_extend("force", opts, { desc = "AL: Collect profiles and open viewer" }))
vim.keymap.set("n", "<leader>ado", "<cmd>ALProfileOpen<CR>",     vim.tbl_extend("force", opts, { desc = "AL: Open newest .alcpuprofile viewer" }))
vim.keymap.set("n", "<leader>adS", "<cmd>ALSnapshotCapture<CR>", vim.tbl_extend("force", opts, { desc = "AL: Arm snapshot debugging (MCP proxy)" }))
vim.keymap.set("n", "<leader>adF", "<cmd>ALSnapshotCollect<CR>", vim.tbl_extend("force", opts, { desc = "AL: Collect snapshot archive (MCP proxy)" }))
-- nvim-dap runtime controls (only mapped when nvim-dap is present)
if pcall(require, "dap") then
  local dap = require("dap")
  vim.keymap.set("n", "<F9>",        dap.toggle_breakpoint,                                           vim.tbl_extend("force", opts, { desc = "DAP: Toggle breakpoint" }))
  vim.keymap.set("n", "<leader>adb", dap.toggle_breakpoint,                                           vim.tbl_extend("force", opts, { desc = "DAP: Toggle breakpoint" }))
  vim.keymap.set("n", "<leader>adB", function() require("al.debug").conditional_breakpoint() end,     vim.tbl_extend("force", opts, { desc = "DAP: Conditional breakpoint" }))
  vim.keymap.set("n", "<F10>",       dap.step_over,                                                   vim.tbl_extend("force", opts, { desc = "DAP: Step over" }))
  vim.keymap.set("n", "<F11>",       dap.step_into,                                                   vim.tbl_extend("force", opts, { desc = "DAP: Step into" }))
  vim.keymap.set("n", "<F12>",       dap.step_over,                                                   vim.tbl_extend("force", opts, { desc = "DAP: Step over" }))
  -- Terminals report Shift-F11 as <S-F11> or as <F23>.
  for _, lhs in ipairs({ "<S-F11>", "<F23>" }) do
    vim.keymap.set("n", lhs, dap.step_out, vim.tbl_extend("force", opts, { desc = "DAP: Step out" }))
  end
  vim.keymap.set("n", "<leader>adr", dap.run_to_cursor,                                               vim.tbl_extend("force", opts, { desc = "DAP: Run to cursor" }))
  vim.keymap.set("n", "<leader>adL", function() require("al.debug").list_breakpoints() end,           vim.tbl_extend("force", opts, { desc = "DAP: List breakpoints" }))
  vim.keymap.set("n", "<leader>adC", dap.clear_breakpoints,                                           vim.tbl_extend("force", opts, { desc = "DAP: Clear all breakpoints" }))
  vim.keymap.set("n", "<leader>adc", dap.continue,                                                    vim.tbl_extend("force", opts, { desc = "DAP: Continue" }))
  vim.keymap.set("n", "<leader>adq", dap.terminate,                                                   vim.tbl_extend("force", opts, { desc = "DAP: Terminate session" }))
  vim.keymap.set("n", "<leader>adX", "<cmd>ALDapClose<CR>",                                           vim.tbl_extend("force", opts, { desc = "DAP: Close all debug windows and return to editing" }))
  vim.keymap.set("n", "<leader>adi", function() require("al.debug").inspect() end,                    vim.tbl_extend("force", opts, { desc = "DAP: Inspect variable under cursor" }))
end
-- Text objects
local _to = require("al.textobj")
vim.keymap.set({ "o", "x" }, "af", _to.around_proc,  { buffer = true, silent = true, desc = "AL: around procedure/trigger" })
vim.keymap.set({ "o", "x" }, "if", _to.inside_proc,  { buffer = true, silent = true, desc = "AL: inside procedure/trigger" })
vim.keymap.set({ "o", "x" }, "aF", _to.around_block, { buffer = true, silent = true, desc = "AL: around begin/end block" })
vim.keymap.set({ "o", "x" }, "iF", _to.inside_block, { buffer = true, silent = true, desc = "AL: inside begin/end block" })

-- The AL cmp sources are configured once, in require("al").setup()
-- (completion.configure_cmp) — not here, where every :e re-ran
-- cmp.setup.buffer and overrode the user's own AL config.
