local M = {}

M.defaults = {
  -- NOTE: there is deliberately no `ext_path` here. It used to be seeded with
  -- require("al.ext").path at module load, which (a) froze the value so a
  -- mid-session :ALInstallExtension was never picked up, and (b) created a
  -- require cycle once ext.lua started reading this config: al -> al.ext ->
  -- al -> "loop or previous error loading module 'al'", which took the whole
  -- plugin down. Ask require("al.ext") directly instead; it is cached and
  -- re-resolvable via ext.reload().

  -- Extra arguments passed to alc on every compile
  -- e.g. { "/warnaserror+", "/analyzer:/path/to/analyzer.dll" }
  alc_extra_args = {},

  -- Path to a `dotnet` muxer used to run the newer MS AL extension layout
  -- (18.0.2668733+ ships EditorServices.Host and alc as framework-dependent
  -- .NET assemblies rather than native per-platform binaries, so they are
  -- launched as `dotnet <dll>`). Needs the .NET 10 runtime — both
  -- Microsoft.NETCore.App and Microsoft.AspNetCore.App.
  --
  -- Leave nil to auto-detect: DOTNET_ROOT, then `dotnet` on PATH, then the
  -- runtime VS Code's .NET Install Tool downloads for the extension.
  dotnet_path = nil,

  -- Path to a ruleset JSON file passed to alc via /ruleset:<file>.
  -- Set to an absolute path, e.g. "/home/user/Documents/AL/codeanalyzer.json"
  ruleset_path = nil,

  -- Global fallback for the object name affix (suffix or prefix) used by
  -- CRS naming conventions. Prefer setting CRS.ObjectNameSuffix in
  -- .vscode/settings.json — that is read automatically and takes priority.
  -- e.g. object_name_suffix = "PTE"
  object_name_suffix = nil,

  -- Directories (relative to the project root) whose AL files the organiser
  -- may move into src/<type>/ and re-suffix on save. Files at the root itself
  -- are always organised. Anything else is left where it is — MS's own
  -- templates lay code out under app/ and test/ by feature.
  organise_dirs = { "src" },

  -- Colorscheme applied when the first AL buffer loads. ALNvim ships bc_dark
  -- and bc_yellow, tuned to match the VS Code AL palette.
  --
  -- Set to false to leave your colorscheme alone. The override only fires when
  -- the current scheme is not already a bc_* one, but that still means opening
  -- an .al file switches you off any other theme — which is wrong if you chose
  -- that theme deliberately.
  colorscheme = "bc_dark",

  -- Relative path inside the project root where symbol packages are cached
  packagecachepath = ".alpackages",

  -- Directories searched for .NET assemblies referenced by `dotnet` blocks, for
  -- machines without VS Code settings. al.assemblyProbingPaths in the project's
  -- .vscode/settings.json or .code-workspace wins; this beats VS Code's user
  -- settings. See lsp.assembly_probing_paths.
  assembly_probing_paths = nil,

  -- Reopen the AL Explorer when the file you opened from it is closed, so the
  -- object list behaves like something you step in and out of rather than a
  -- one-shot jump. The list is rebuilt from cache, so reopening costs no rg
  -- pass. Set false to keep the old open-once behaviour; :ALExplorerReopen
  -- brings it back by hand either way.
  explorer_return = true,

  -- Set ALNvim's window-local statusline in AL windows. false sets nothing, for
  -- a host with its own global line (laststatus=3): embed
  -- %{v:lua.require('al.status').get()} there instead.
  statusline = true,

  -- Format AL buffers with the language server on :w. false: format by hand.
  format_on_save = true,

  -- nvim-cmp: configure_cmp sets the AL sources once, at setup — LSP, free
  -- object IDs (al_ids), snippets; no buffer words. Set false to keep your own
  -- cmp.setup.filetype("al", …); add { name = "al_ids" } there for IDs.
  completion = { configure_cmp = true },

  -- LSP client capabilities for both AL servers. nil: cmp_nvim_lsp's when it
  -- loads, else blink.cmp's, else Neovim's defaults.
  capabilities = nil,

  -- Simple pickers (actions, wizard fields, cops, test methods, layout types):
  -- "auto" = Telescope when installed, "telescope", or "select" for
  -- vim.ui.select (one look with a host's own select UI). Explorer, grep and
  -- diff need a preview: Telescope, or Snacks inside Catnip ("telescope" keeps
  -- Telescope there too).
  picker = "auto",

  -- Front end ALNvim draws its output views in: "auto" | "catnip" | "native".
  -- "auto" uses Catnip's owned views when Catnip is loaded and the native
  -- windows otherwise, without a word. "catnip" warns once at setup when it is
  -- not there. Only lua/al/host.lua acts on this.
  ui = "auto",

  -- Side the compile results panel opens on: "left" or "right"
  compile_side = "left",

  -- Automatically configure the AL MCP server in <project>/.claude/settings.json
  -- whenever the AL LSP attaches to a project. Set to false to manage manually
  -- via :ALMcpSetup / :ALMcpRemove.
  auto_mcp = true,

  -- Extra MCP servers written beside the project server (tool 30+). Each is
  -- another process per Claude Code session, so both default off.
  --   profiling — `al launchprofilingmcpproxy`: CPU profiles (.alcpuprofile)
  --               of a slow BC session, saved under <root>/.profiles
  --   snapshot  — `al launchsnapshotmcpproxy`: snapshot debugging archives
  -- Connection flags come from the first AL launch configuration, on the BC
  -- API/OData port (launch.json `mcpServicePort`, default 7047) — not the dev
  -- port. UserPassword credentials are referenced as ${AL_BC_USERNAME} /
  -- ${AL_BC_PASSWORD} in the entry's env, never written as values.
  --   servers   — other MCP servers to run in AL projects only, written by
  --               :ALMcpSetup (never by auto_mcp), removed by :ALMcpRemove:
  --               servers = { fff = { command = "~/.local/bin/fff-mcp" } }
  --               Entry: { command, args?, env? }; the key is the server name.
  mcp = { profiling = false, snapshot = false, servers = {} },

  -- Automatically start the AL LSP when Neovim opens inside an AL project root
  -- (i.e. app.json exists in the current working directory). Enables diagnostics
  -- in the file explorer without needing to open an AL file first.
  auto_start = true,

  -- EXPERIMENTAL: use the standard `al launchlspserver` language server (from the
  -- Microsoft.Dynamics.BusinessCentral.Development.Tools dotnet tool, BC 2026 wave 1+)
  -- instead of the VSCode extension's EditorServices.Host binary.
  --
  -- The agentic server speaks *standard* LSP over stdio — native textDocument/definition,
  -- find-references (cross-project), rename, completion, hover, inlay hints — so none of
  -- the EditorServices custom-protocol workarounds (al/setActiveWorkspace, gd override,
  -- completion-label patch, al-preview://) apply. Runs as a distinct client
  -- (al_agentic_lsp) and coexists with the AL MCP server (both are the same `al` binary).
  --
  -- Requires: dotnet tool install/update Microsoft.Dynamics.BusinessCentral.Development.Tools
  --           --prerelease --global   (must expose `al launchlspserver`).
  -- Known gaps vs EditorServices: no server-driven progress/loaded events (statusline goes
  -- straight to ready), symbol download still uses the EditorServices global-sources method,
  -- al-preview:// base-object browsing not available.
  experimental_lsp = false,

  -- Enable LSP inlay hints on the agentic LSP when the server advertises
  -- inlayHintProvider. `al launchlspserver` 30.0.42 does not (probed
  -- 2026-11-15), so this is a no-op until a tool version adds them.
  -- :ALInlayHints toggles per buffer.
  inlay_hints = true,

  -- Automatically add missing `using` statements on save via source.organizeImports.
  -- Runs synchronously in BufWritePre, before the formatter, so the formatter also
  -- cleans up the newly added using lines. Set to false to manage manually via <leader>acn.
  organize_imports_on_save = true,

  -- How long the on-save organizeImports request may block the write before it
  -- is abandoned. The save always completes; only the using-statement fix-up is
  -- skipped on timeout.
  organize_imports_timeout_ms = 1500,

  -- Idle delay before the post-save alc pass that refreshes vim.diagnostic
  -- (file-tree badges). This is a full-project compile, so saves are coalesced
  -- rather than run one build per written file.
  analyze_debounce_ms = 1500,

  -- Diagnostic rule IDs to suppress in both alc output and LSP publishDiagnostics.
  -- AA0215 (object name must be suffixed) is suppressed by default because the
  -- file-organiser adds the suffix during save, causing a transient false positive.
  suppressed_diagnostics = { "AA0215" },

  -- Global browser override — used when no per-project browser is set in alnvim.json.
  -- Set to an executable path for your machine, e.g. on WSL:
  --   browser = "/mnt/c/Program Files/Mozilla Firefox/firefox.exe"
  -- Leave nil to use the system default (xdg-open / open).
  browser = nil,

  -- In-editor AI agents opened in a terminal split at the project root
  -- (:ALClaude, <leader>ai).
  -- OpenCode is integrated separately through Catnip.
  agent = {
    -- Claude Code (claude CLI must be installed + logged in).
    claude_cmd  = { "claude" },
  },

  -- One-shot AI commands (:ALExplain, :ALWriteProcedure; lua/al/assist.lua).
  -- Same keys as `ghost`: backend, endpoint, path, model, api_key_env, extra,
  -- temperature, insecure — a key not set here comes from `ghost`, so one model
  -- setup serves both. Own defaults: max_tokens = 1024, timeout_s = 90,
  -- check = true (:ALWriteProcedure writes the buffer and compiles once).
  -- These commands need a chat API: a ghost backend of "llamacpp" or "ollama"
  -- becomes "chat" on the same endpoint (/v1/chat/completions).
  assist = {},

  -- Lua code actions (lua/al/codeactions.lua) — :ALAddPublishers options.
  codeactions = {
    publisher_var_params  = true,   -- pass every parameter to the publishers as `var`
    initialize_is_handled = true,   -- emit `IsHandled := false;` before OnBefore…
  },

  -- Optional callback: function(client, bufnr) – called when the AL LSP attaches
  on_attach = nil,
}

-- Start from the defaults so the plugin behaves as documented even when the
-- user never calls setup() (e.g. config.agent.claude_cmd, auto_mcp).
M.config = vim.deepcopy(M.defaults)

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.defaults, opts or {})
  require("al.host").setup(M.config.ui)

  -- nvim-cmp: register al_ids, and set the AL sources once (never per buffer).
  if require("al.cmp_ids").register() and (M.config.completion or {}).configure_cmp ~= false then
    local cmp = require("cmp")
    cmp.setup.filetype("al", {
      sources = cmp.config.sources({
        { name = "nvim_lsp" },
        { name = "al_ids" },
        { name = "luasnip" },
      }),
    })
  end

  -- ext.lua resolves the extension (and its layout) at require time, which is
  -- before this runs. A configured dotnet_path can make a previously unusable
  -- dotnet-layout install usable, so re-resolve once the config is known.
  if M.config.dotnet_path and M.config.dotnet_path ~= "" then
    pcall(function() require("al.ext").reload() end)
  end

  -- Wire up snippet loading after LuaSnip is initialised.
  local ok, _ = pcall(require, "luasnip")
  if ok then
    require("al.snippets").load()
  else
    -- LuaSnip may reach the runtimepath after setup() runs, depending on
    -- vim.pack ordering. Retry at VimEnter, by which point every pack is loaded.
    --
    -- The old trigger was "User LuasnipInsertNodeEnter", which only fires from
    -- inside an already-expanded snippet — it could never fire before the
    -- snippets it was meant to load existed, so this path never ran and AL
    -- snippets were simply missing for the whole session.
    vim.api.nvim_create_autocmd("VimEnter", {
      once     = true,
      callback = function()
        if pcall(require, "luasnip") then require("al.snippets").load() end
      end,
    })
  end
end

return M
