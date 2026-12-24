local M = {}

-- How far up to keep looking for app.json when the buffer is not inside a git
-- repository. Enough for src/<type>/<file>.al plus a few container folders.
local MAX_UP = 8

-- Walk up from `start` looking for app.json, bounded so a stray file far above
-- cannot claim the buffer.
--
-- vim.fs.root() walks to the filesystem root, which is how a single stray
-- /mnt/rojaws/app.json made every project on a 3.6TB NFS share resolve to the
-- mount point: AL Explorer then indexed the entire share (77k objects, 14s)
-- instead of the 9.5k in the actual project. An AL project is essentially
-- always inside a repository, so the enclosing .git directory is the natural
-- boundary — past it, we are no longer in this project by any reading.
--
-- Returns (dir, nil) on success, or (nil, reason) describing why it stopped, so
-- callers can tell "no project" apart from "found one, but outside the repo".
local function find_root_upward(start)
  if not start or start == "" then return nil, "buffer has no file name" end

  local boundary = vim.fs.root(start, { ".git" })   -- may be nil
  -- Start at the file's own directory (or `start` itself when it is one).
  local st   = vim.uv.fs_stat(start)
  local from = (st and st.type == "directory") and start or vim.fs.dirname(start)

  local levels = 0
  for _, dir in ipairs(vim.list_extend({ from }, vim.iter(vim.fs.parents(from)):totable())) do
    if vim.uv.fs_stat(dir .. "/app.json") then
      return dir
    end
    if boundary and dir == boundary then
      return nil, ("no app.json between the file and its repository root (" .. boundary .. ")")
    end
    levels = levels + 1
    if not boundary and levels >= MAX_UP then
      return nil, ("no app.json within " .. MAX_UP .. " directories of the file")
    end
  end
  return nil, "no app.json above the file"
end

-- Exposed so :ALInfo and tests can explain a failed resolution.
M.find_root_upward = find_root_upward

-- Both AL language-server backends: the dotnet tool's (al launchlspserver) and
-- the VS Code extension's EditorServices.
M.CLIENT_NAMES = { "al_agentic_lsp", "al_language_server" }

-- The AL language-server client attached to `bufnr`, whichever backend it is.
-- Features that only need standard LSP (formatting, diagnostics) go through
-- this; keying them to "al_language_server" made them silently stop working
-- the moment experimental_lsp switched the backend.
function M.client(bufnr)
  for _, name in ipairs(M.CLIENT_NAMES) do
    local c = vim.lsp.get_clients({ name = name, bufnr = bufnr })[1]
    if c then return c end
  end
  return nil
end

-- Client capabilities for both AL servers: setup({ capabilities }) when set,
-- else the completion plugin's (cmp_nvim_lsp, then blink.cmp), else Neovim's.
function M.capabilities()
  local al = package.loaded["al"]
  local set = al and al.config and al.config.capabilities
  if set then return set end
  local ok, cmp_lsp = pcall(require, "cmp_nvim_lsp")
  if ok and type(cmp_lsp.default_capabilities) == "function" then
    return cmp_lsp.default_capabilities()
  end
  local okb, blink = pcall(require, "blink.cmp")
  if okb and type(blink.get_lsp_capabilities) == "function" then
    return blink.get_lsp_capabilities()
  end
  return vim.lsp.protocol.make_client_capabilities()
end

-- The project picked per working directory when several were found (D8).
M._picked = {}

-- Return the AL project root for the given buffer (directory containing app.json).
-- Falls back to scanning downward from cwd when the buffer is outside a project
-- (e.g. a workspace root buffer). Prompts to pick if multiple projects are found.
function M.get_root(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local fname = vim.api.nvim_buf_get_name(bufnr)

  -- Fast path: buffer is inside an AL project
  local from_buf, why = find_root_upward(fname)
  if from_buf then
    M.last_root_reason = nil
    return from_buf
  end
  -- Kept rather than notified: get_root runs on every save, so a warning here
  -- would be constant noise. :ALInfo reports it when the user comes looking.
  M.last_root_reason = why

  -- Fallback: scan downward from cwd for app.json, max 3 levels deep.
  -- vim.fs.find has no depth limit and will traverse entire drives on Windows.
  local cwd  = vim.fn.getcwd()
  local hits = {}
  for _, pat in ipairs({ "/app.json", "/*/app.json", "/*/*/app.json" }) do
    for _, f in ipairs(vim.fn.glob(cwd .. pat, false, true)) do
      table.insert(hits, f)
    end
  end
  if #hits == 0 then return nil end
  if #hits == 1 then return vim.fs.dirname(hits[1]) end

  -- Multiple projects: ask once per working directory. getcwd() is tab-aware
  -- (:tcd), so under a workspace-per-tab host this is once per workspace —
  -- not once per command, as it was.
  local memo = M._picked[cwd]
  if memo and vim.fn.filereadable(memo .. "/app.json") == 1 then return memo end

  -- Never prompt before the UI is up or without one: inputlist() blocks on the
  -- message area, and a headless start waited on it forever.
  if vim.v.vim_did_enter == 0 or #vim.api.nvim_list_uis() == 0 then return nil end

  local choices = {}
  for _, h in ipairs(hits) do
    table.insert(choices, vim.fs.dirname(h))
  end
  local items = { "Select AL project:" }
  for i, v in ipairs(choices) do
    table.insert(items, i .. ". " .. v)
  end
  local choice = choices[vim.fn.inputlist(items)]
  if choice then M._picked[cwd] = choice end
  return choice
end

-- Return the path of the first *.code-workspace file in dir, or nil.
function M.find_workspace_file(dir)
  local hits = vim.fn.glob(dir .. "/*.code-workspace", false, true)
  return hits[1]
end

-- Parse a *.code-workspace file and return absolute paths of folders that
-- contain app.json. Paths in the file are relative to the workspace file dir.
function M.workspace_roots(ws_file)
  local f = io.open(ws_file, "r")
  if not f then return {} end
  local content = f:read("*a")
  f:close()
  local ok, decoded = pcall(vim.fn.json_decode, content)
  if not ok or type(decoded) ~= "table" then return {} end
  local base = vim.fs.dirname(ws_file)
  local roots = {}
  for _, folder in ipairs(decoded.folders or {}) do
    local rel = folder.path or folder.name
    if rel then
      local abs = base .. "/" .. rel
      if vim.fn.filereadable(abs .. "/app.json") == 1 then
        table.insert(roots, abs)
      end
    end
  end
  return roots
end

local function read_jsonc(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local content = f:read("*a")
  f:close()
  local data = require("al.json").decode_jsonc(content)
  return type(data) == "table" and data or nil
end

-- VS Code's relative paths mean the project folder; it expands these variables.
local function resolve_probing_path(root, path)
  path = path:gsub("%${workspaceFolder}", function() return root end)
             :gsub("%${workspaceRoot}", function() return root end)
             :gsub("%${userHome}", function() return vim.fn.expand("~") end)
             :gsub("%${env:([%w_]+)}", function(name) return vim.env[name] or "" end)
  if path == "~" or path:match("^~[/\\]") then
    return vim.fn.expand("~") .. path:sub(2)
  end
  if path:match("^[/\\]") or path:match("^%a:[/\\]") then return path end
  return root .. "/" .. path:gsub("^%.[/\\]", "")
end

-- Directories alc and the language servers search for .NET assemblies, in VS
-- Code's precedence: the project's .vscode/settings.json, then a .code-workspace
-- beside or above the project, then setup({ assembly_probing_paths }), then VS
-- Code's user settings. The first that sets it wins outright, [] included;
-- VS Code replaces arrays between scopes rather than merging them.
--
-- Unset falls back to VS Code's default ./.netpackages, only when it exists.
-- Passing it blind is what hung on network mounts.
function M.assembly_probing_paths(root)
  local key = "al.assemblyProbingPaths"
  local parent = vim.fn.fnamemodify(root, ":h")
  local configured
  local function consider(value)
    if configured == nil and type(value) == "table" then configured = value end
  end

  consider((read_jsonc(root .. "/.vscode/settings.json") or {})[key])
  for _, dir in ipairs({ root, parent }) do
    local ws = M.find_workspace_file(dir)
    local data = ws and read_jsonc(ws)
    consider(data and type(data.settings) == "table" and data.settings[key] or nil)
  end
  consider(require("al").config.assembly_probing_paths)
  for _, path in ipairs(require("al.platform").vscode_user_settings()) do
    consider((read_jsonc(path) or {})[key])
  end

  if configured == nil then
    return vim.fn.isdirectory(root .. "/.netpackages") == 1 and { root .. "/.netpackages" } or {}
  end
  local paths, seen = {}, {}
  for _, p in ipairs(configured) do
    if type(p) == "string" and p ~= "" then
      local abs = resolve_probing_path(root, p)
      if not seen[abs] then
        seen[abs] = true
        paths[#paths + 1] = abs
      end
    end
  end
  return paths
end

-- Implicit Microsoft base packages: always required for full type resolution.
-- The appIds are stable Microsoft-assigned GUIDs that do not change across BC versions.
-- Versions come from app.json platform/application fields.
local BASE_PKG_IDS = {
  { id = "63ca2fa4-4f03-4f2b-a480-172fef340d3f", name = "System",              publisher = "Microsoft", ver_field = "platform"    },
  { id = "e3d1b010-7f32-4370-9d80-0cb7e304b6f6", name = "System Application",  publisher = "Microsoft", ver_field = "application" },
  { id = "407dec77-aba4-4b99-a6d7-fd3fd7fc9a91", name = "Business Foundation", publisher = "Microsoft", ver_field = "application" },
  { id = "437dbf0e-84ff-417a-965d-ed2bb9650972", name = "Base Application",    publisher = "Microsoft", ver_field = "application" },
  { id = "c1335042-3002-4257-bf8a-75c898ccb1b3", name = "Application",         publisher = "Microsoft", ver_field = "application" },
}

-- The symbol package folder of a project (setup({ packagecachepath })).
function M.package_cache(root)
  local al = package.loaded["al"]
  local dir = al and al.config and al.config.packagecachepath
  return root .. "/" .. ((dir and dir ~= "") and dir or ".alpackages")
end

-- Build expectedProjectReferenceDefinitions for al/setActiveWorkspace:
-- implicit Microsoft base packages first, then explicit app.json dependencies,
-- duplicates skipped. Every sender of al/setActiveWorkspace must use this —
-- omitting the base packages means the server never loads the standard symbol
-- tables (table references in report dataitems, page source tables, etc.).
function M.build_project_refs(root)
  local app_json = M.read_app_json(root)
  local refs     = {}
  local explicit = {}
  for _, dep in ipairs((app_json and app_json.dependencies) or {}) do
    if dep.id then explicit[dep.id:lower()] = true end
  end
  for _, bp in ipairs(BASE_PKG_IDS) do
    if not explicit[bp.id:lower()] then
      refs[#refs + 1] = {
        appId     = bp.id,
        name      = bp.name,
        publisher = bp.publisher,
        version   = (app_json and app_json[bp.ver_field]) or "0.0.0.0",
      }
    end
  end
  for _, dep in ipairs((app_json and app_json.dependencies) or {}) do
    if dep.id then
      refs[#refs + 1] = {
        appId     = dep.id,
        name      = dep.name or "",
        publisher = dep.publisher or "",
        version   = dep.version or "0.0.0.0",
      }
    end
  end
  return refs
end

-- Read and decode app.json from a project root, or nil on failure
function M.read_app_json(root)
  root = root or M.get_root()
  if not root then return nil end
  local path = root .. "/app.json"
  local f = io.open(path, "r")
  if not f then return nil end
  local content = f:read("*a")
  f:close()
  -- VS Code keeps a UTF-8 byte-order mark when the file has one, and
  -- json_decode rejects it ("E474: Unidentified byte") — the project then
  -- read as "Cannot read app.json" with a perfectly good file.
  content = content:gsub("^\239\187\191", "")
  local ok, decoded = pcall(vim.fn.json_decode, content)
  return ok and decoded or nil
end

-- ── Completion response patch ─────────────────────────────────────────────
--
-- Both AL servers (EditorServices and `al launchlspserver`) send `label` as an
-- object, { label = "begin" }, instead of a string; nvim-cmp's matcher crashes
-- on it ("bad argument to 'byte'"). nvim-cmp calls client:request directly,
-- so vim.lsp.handlers never sees the response: the wrapper has to sit on
-- client.request itself.
--
-- The tool's server also quotes every filterText, bare names included (label
-- `Abs`, filterText `"Abs"`). cmp matches the typed text against filterText,
-- so `Ab` scored 13.2 against `"Abs"` and 21.6 against `Abs`, and bare names
-- sank below fuzzy hits. The quotes are dropped when the label is bare; a
-- quoted label (`"Sales Header"`) keeps its filterText, because typing `"`
-- there is how the user starts the name.

-- Normalise one completion result in place: a CompletionItem[] or a
-- CompletionList ({ items = ... }). Returns the result.
function M.normalise_completion(result)
  if type(result) ~= "table" then return result end
  local items = result.items or result
  if type(items) ~= "table" then return result end
  for _, item in ipairs(items) do
    if type(item) == "table" then
      if type(item.label) == "table" then item.label = item.label.label or "" end
      local label, ft = item.label, item.filterText
      -- A quoted label ("Sales Header") never equals its filterText with one
      -- more pair of quotes, so it is left alone by this same test.
      if type(label) == "string" and type(ft) == "string"
         and ft == '"' .. label .. '"' then
        item.filterText = label
      end
    end
  end
  return result
end

-- Wrap client.request once so every textDocument/completion callback receives
-- a normalised result. Safe to call repeatedly (guarded per client).
function M.patch_completion(client)
  if not client or client._al_completion_patched then return end
  client._al_completion_patched = true
  local orig = client.request
  client.request = function(self, method, params, callback, bufnr)
    if method == "textDocument/completion" and type(callback) == "function" then
      local cb = callback
      callback = function(err, result, ...)
        if not err and result then M.normalise_completion(result) end
        return cb(err, result, ...)
      end
    end
    return orig(self, method, params, callback, bufnr)
  end
end

return M
