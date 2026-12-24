-- AL Explorer: pickers for AL objects and procedures (Telescope; Snacks under Catnip).
--
-- M.objects(root)    – all AL object declarations across project + symbol packages
-- M.procedures()     – procedures/triggers in the current file
-- M.search(root)     – live grep across all AL files (project + symbol packages)
--
-- Inside the objects picker:
--   <C-s>  cycle sort mode: type → id → publisher → name
--   <C-f>  jump to live grep across all AL files

local M        = {}
local lsp      = require("al.lsp")
local platform = require("al.platform")

-- Check once at load time; warn clearly rather than hanging on missing rg.
local function check_rg()
  if vim.fn.executable("rg") == 0 then
    vim.notify(
      "AL Explorer: ripgrep (rg) not found on PATH.\n"
      .. "Install from https://github.com/BurntSushi/ripgrep/releases",
      vim.log.levels.ERROR)
    return false
  end
  return true
end

local CACHE = vim.fn.stdpath("cache") .. "/alnvim/symbols"

local OBJ_PAT = table.concat({
  "^\\s*(",
  "table|tableextension|page|pageextension|pagecustomization|",
  "codeunit|report|reportextension|query|xmlport|",
  "enum|enumextension|interface|permissionset|permissionsetextension|",
  "profile|profileextension|controladdin",
  ")\\s+[0-9]+",
}, "")

local PROC_PAT =
  "^\\s*(procedure|trigger|local procedure|internal procedure|" ..
  "protected procedure|public procedure)\\s+[A-Za-z_]"

-- ── Helpers ───────────────────────────────────────────────────────────────────

-- Extract publisher from a .app filename.
-- Format: "Publisher_Name_Major.Minor.Build.Rev.app"
-- e.g.  "Continia Software_Continia Document Capture_10.0.1.55527.app" → "Continia Software"
local function publisher_from_app(app_path)
  local base = vim.fn.fnamemodify(app_path, ":t:r")
  -- Strip trailing version segment  _N.N.N.N
  local without_ver = base:gsub("_%d+%.%d+%.%d+%.%d+$", "")
  -- Publisher is everything before the first underscore
  return without_ver:match("^([^_]+)") or "Unknown"
end

-- ── Symbol package cache ──────────────────────────────────────────────────────

-- Where app_path's sources go, and whether that copy is current.
local function extract_target(app_path)
  local key   = vim.fn.fnamemodify(app_path, ":t:r"):gsub("%s+", "_")
  local dir   = CACHE .. "/" .. key
  local stamp = dir .. "/.ok"
  local app_mtime   = (vim.uv.fs_stat(app_path) or {}).mtime
  local stamp_mtime = (vim.uv.fs_stat(stamp)    or {}).mtime
  local fresh = app_mtime and stamp_mtime and stamp_mtime.sec >= app_mtime.sec
  return dir, stamp, fresh and true or false
end

-- A replaced package (same file name, new build) must not keep the old
-- build's stubs: a renamed object would otherwise be found under both names.
local function prepare_extract(dir)
  vim.fn.delete(dir .. "/src", "rf")
  vim.fn.mkdir(dir, "p")
end

-- Check whether src/ was actually created rather than relying on exit code
-- (unzip returns 1 as a warning when one glob matches nothing — not a failure;
--  tar on Windows extracts fully so src/ will be present if the app has AL sources)
local function stamp_extract(dir, stamp)
  if vim.fn.isdirectory(dir .. "/src") == 0 then
    vim.fn.writefile({ "0" }, stamp)  -- stamp to skip future retries
    return nil
  end
  vim.fn.writefile({ tostring(os.time()) }, stamp)
  return dir
end

local EXTRACT_GLOBS = { "src/*.al", "src/*.AL" }

local function ensure_extracted(app_path)
  local dir, stamp, fresh = extract_target(app_path)
  if fresh then
    return vim.fn.isdirectory(dir .. "/src") == 1 and dir or nil
  end
  prepare_extract(dir)
  platform.extract_zip(app_path, dir, EXTRACT_GLOBS)
  return stamp_extract(dir, stamp)
end

-- ── Entry builder ─────────────────────────────────────────────────────────────

local function make_entry(e)
  return {
    value    = e,
    display  = e.display,
    ordinal  = e.ordinal,
    filename = e.filename,
    lnum     = e.lnum,
    col      = 1,
  }
end

-- ── Sort ─────────────────────────────────────────────────────────────────────

local SORT_MODES = { "type", "id", "publisher", "name" }

local sort_fns = {
  type = function(a, b)
    if a.obj_type ~= b.obj_type then return a.obj_type < b.obj_type end
    return a.obj_name < b.obj_name
  end,
  id = function(a, b)
    return (a.obj_id or 0) < (b.obj_id or 0)
  end,
  publisher = function(a, b)
    if a.publisher ~= b.publisher then return a.publisher < b.publisher end
    return a.obj_name < b.obj_name
  end,
  name = function(a, b)
    return a.obj_name < b.obj_name
  end,
}

-- ── Shared: build search dirs from project root + symbol caches ───────────────

-- Returns: search_dirs (list), sym_map (dir→publisher), sym_count (int)
-- The project's package cache: setup({ packagecachepath }), default .alpackages.
-- Compile and the language server honoured the option; this module did not, so
-- with a custom cache the explorer and gd saw no symbol packages at all.
local function package_cache(root)
  local al = package.loaded["al"]
  return root .. "/" .. ((al and al.config and al.config.packagecachepath) or ".alpackages")
end

local function build_search_dirs(root)
  local search_dirs = { root }
  local sym_map     = {}
  local sym_count   = 0
  local apps        = vim.fn.glob(package_cache(root) .. "/*.app", false, true)
  for _, app in ipairs(apps) do
    local d = ensure_extracted(app)
    if d then
      table.insert(search_dirs, d)
      sym_map[d]  = publisher_from_app(app)
      sym_count   = sym_count + 1
    end
  end
  return search_dirs, sym_map, sym_count
end

-- Expose so wizard.lua can reuse the same search-dir logic.
M.build_search_dirs = build_search_dirs

-- build_search_dirs without the freeze: packages whose sources are not
-- extracted yet are unzipped by jobs, all at once, and cb(search_dirs,
-- sym_map, sym_count) runs when the last one has ended. The synchronous
-- version held the editor for the whole unzip — about 8s for Base Application
-- — on the first gd, explorer or search after a symbol download.
-- Concurrent calls for one root share one extraction.
local _extracting = {}   -- [root] = list of waiting callbacks

function M.with_search_dirs(root, cb)
  local pending = {}
  for _, app in ipairs(vim.fn.glob(package_cache(root) .. "/*.app", false, true)) do
    local dir, stamp, fresh = extract_target(app)
    if not fresh then pending[#pending + 1] = { app = app, dir = dir, stamp = stamp } end
  end
  if #pending == 0 then return cb(build_search_dirs(root)) end

  if _extracting[root] then
    table.insert(_extracting[root], cb)
    return
  end
  _extracting[root] = { cb }
  vim.notify(("AL: extracting sources of %d symbol package(s) (first time only)…"):format(#pending),
    vim.log.levels.INFO)

  local left = #pending
  local function one_done(p)
    stamp_extract(p.dir, p.stamp)
    left = left - 1
    if left > 0 then return end
    local waiting = _extracting[root]
    _extracting[root] = nil
    local dirs, sym_map, sym_count = build_search_dirs(root)
    for _, f in ipairs(waiting) do f(dirs, sym_map, sym_count) end
  end
  for _, p in ipairs(pending) do
    prepare_extract(p.dir)
    local job = vim.fn.jobstart(platform.extract_zip_cmd(p.app, p.dir, EXTRACT_GLOBS), {
      on_exit = function() vim.schedule(function() one_done(p) end) end,
    })
    if job <= 0 then vim.schedule(function() one_done(p) end) end
  end
end

-- How many of root's symbol packages build_search_dirs would still have to
-- extract (no stamp, or the .app is newer than it). Cheap: two stats per app.
function M.pending_extracts(root)
  local n = 0
  for _, app in ipairs(vim.fn.glob(package_cache(root) .. "/*.app", false, true)) do
    local key   = vim.fn.fnamemodify(app, ":t:r"):gsub("%s+", "_")
    local stamp = (vim.uv.fs_stat(CACHE .. "/" .. key .. "/.ok") or {}).mtime
    local mt    = (vim.uv.fs_stat(app) or {}).mtime
    if not (stamp and mt and stamp.sec >= mt.sec) then n = n + 1 end
  end
  return n
end

-- Run rg asynchronously and hand the output lines to cb on the main loop.
--
-- These searches cover the project root *plus every extracted symbol package* —
-- Base Application alone is around ten thousand .al stubs — so the previous
-- vim.fn.systemlist() call froze the UI for the whole search. rg exits 1 when
-- nothing matched, which is not an error, so the exit code is ignored.
--
-- Going async removed the only signal that the editor was working: the blocking
-- call froze the UI, which at least looked like something was happening. A slow
-- search now returns instantly and shows nothing, which is indistinguishable
-- from a dead keypress. Say so once the wait becomes noticeable; `label` names
-- what is being searched.
--
-- 750ms, not a few hundred: a healthy project with Base Application extracted
-- lands around 350-450ms, and notifying on every <leader>ae would be noise. This
-- should fire only when something is actually wrong — a mis-resolved root
-- scanning a whole share, or a cold network mount.
local SLOW_MS = 750

local function rg_async(cmd, cb, label)
  local out  = {}
  local done = false

  local slow = vim.uv.new_timer()
  slow:start(SLOW_MS, 0, vim.schedule_wrap(function()
    if not done then
      vim.notify("AL: searching " .. (label or "AL sources") .. "…", vim.log.levels.INFO)
    end
  end))

  local function finish(lines)
    done = true
    if not slow:is_closing() then slow:stop(); slow:close() end
    vim.schedule(function() cb(lines) end)
  end

  local job = vim.fn.jobstart(cmd, {
    stdout_buffered = true,
    on_stdout = function(_, data)
      for _, l in ipairs(data) do
        if l ~= "" then out[#out + 1] = l end
      end
    end,
    on_exit = function() finish(out) end,
  })
  if job <= 0 then finish({}) end
end

M.rg_async = rg_async

-- ── Reopening ────────────────────────────────────────────────────────────────
--
-- The picker closes when you select something — that is how Telescope works,
-- and it cannot host an open file behind it. To make the explorer behave like a
-- list you step in and out of, the built entry list is cached so the picker can
-- be rebuilt instantly (no second rg), and the file opened from it is watched so
-- closing it brings the list back.
local _last      = nil   -- { root, entries, sym_count, sort_idx }
local _return_au = nil   -- autocmd watching the file opened from the picker

-- Forward declaration: M.objects calls this, and it is defined after M.objects.
-- Declaring it local up here keeps it out of _G — without this the definition
-- below would silently create a global.
local show_objects_picker

-- Stop watching for a return. Called before arming a new watcher and on every
-- reopen, so only the most recently opened file can trigger one.
local function disarm_return()
  if _return_au then
    pcall(vim.api.nvim_del_autocmd, _return_au)
    _return_au = nil
  end
end

-- Reopen the explorer when `bufnr` is closed.
--
-- BufDelete covers :bdelete (what <leader>q is bound to here); BufWipeout
-- covers buffers with bufhidden=wipe. Quitting Neovim also deletes buffers, so
-- v:exiting is checked — without it, :qa would try to build a Telescope window
-- on the way out.
local function arm_return(bufnr)
  disarm_return()
  if not require("al").config.explorer_return then return end
  _return_au = vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    buffer = bufnr,
    once   = true,
    callback = function()
      _return_au = nil
      if vim.v.exiting ~= vim.NIL then return end
      vim.schedule(function() M.reopen() end)
    end,
  })
end

-- ── Public API ────────────────────────────────────────────────────────────────

-- True when a picker backend loads: Snacks under Catnip, else Telescope.
local function has_picker()
  if require("al.host").snacks() or pcall(require, "telescope") then return true end
  vim.notify("AL Explorer: telescope.nvim not installed", vim.log.levels.ERROR)
  return false
end

-- Open the AL objects picker.
--
-- `cached` (optional) is a previously built { entries, sym_count, sort_idx }
-- from _last. When given, rg is skipped entirely and the picker is rebuilt from
-- that list — which is what makes reopening instant.
function M.objects(root, cached)
  if not check_rg() then return end
  root = root or lsp.get_root()
  if not root then
    vim.notify("AL: No project root", vim.log.levels.ERROR)
    return
  end

  if not has_picker() then return end

  if cached then
    show_objects_picker(root, cached.entries, cached.sym_count, cached.sort_idx or 1)
    return
  end

  -- Build search dirs: project root + extracted symbol caches
  M.with_search_dirs(root, function(search_dirs, sym_map, sym_count)

  -- Project publisher from app.json
  local app_json         = lsp.read_app_json(root)
  local project_publisher = (app_json and app_json.publisher) or "Project"

  -- Run rg across all dirs
  local cmd = {
    "rg", "--line-number", "--no-heading", "--color=never",
    "--glob", "*.al", "--glob", "*.AL",
    "-e", OBJ_PAT,
  }
  vim.list_extend(cmd, search_dirs)

  rg_async(cmd, function(raw)
  local entries = {}

  for _, line in ipairs(raw) do
    local file, lnum, text = line:match("^(.-)%:(%d+)%:(.+)$")
    if file and lnum then
      local typ, id, rest = text:match("^%s*([%a][%a%s]-[%a])%s+(%d+)%s*(.*)")
      if typ then
        local name = rest:match('^"([^"]+)"') or rest:match("^'([^']+)'") or rest:gsub("%s+$","")
        local obj_id = tonumber(id) or 0

        -- Determine publisher: check if file is under any sym cache dir
        local publisher = project_publisher
        local is_sym    = false
        for sym_dir, pub in pairs(sym_map) do
          if file:sub(1, #sym_dir) == sym_dir then
            publisher = pub
            is_sym    = true
            break
          end
        end

        local src_tag  = is_sym and "[sym]" or "[src]"
        local fname    = vim.fn.fnamemodify(file, ":t")
        local typ_norm = typ:lower():gsub("%s+", "")

        table.insert(entries, {
          filename  = file,
          lnum      = tonumber(lnum),
          publisher = publisher,
          is_sym    = is_sym,
          obj_type  = typ_norm,
          obj_id    = obj_id,
          obj_name  = name,
          ordinal   = string.format("%s %s %d %s", publisher:lower(), typ_norm, obj_id, name:lower()),
          text      = string.format("%s %s %d %s", publisher, typ_norm, obj_id, name),
          display   = string.format("%s %-20s %-18s %6d  %-45s %s",
            src_tag, publisher, typ_norm, obj_id, name, fname),
        })
      end
    end
  end

  if #entries == 0 then
    vim.notify("AL Explorer: no objects found", vim.log.levels.WARN)
    return
  end

  _last = { root = root, entries = entries, sym_count = sym_count, sort_idx = 1 }
  show_objects_picker(root, entries, sym_count, 1)
  end, string.format("%d symbol package(s)", sym_count))
  end)
end

-- Build and open the objects picker. Top level, with its own requires, so it can
-- be called both from the rg callback and from M.reopen() without depending on
-- locals held inside M.objects.
show_objects_picker = function(root, entries, sym_count, sort_idx)
  table.sort(entries, sort_fns[SORT_MODES[sort_idx]] or sort_fns.type)

  local snacks = require("al.host").snacks()
  if snacks then
    snacks.pick({
      title = function()
        return string.format("🦆 AL Objects (%d) · %d symbol pkg(s) · by %s · C-s sort · C-f search",
          #entries, sym_count, SORT_MODES[sort_idx])
      end,
      entries = entries,
      format  = function(e)
        return {
          { e.is_sym and "[sym] " or "[src] ", e.is_sym and "Comment" or "String" },
          { string.format("%-18s ", e.obj_type), "Type" },
          { string.format("%6d  ", e.obj_id), "Number" },
          { string.format("%-40s ", e.obj_name) },
          { e.publisher .. "  " .. vim.fn.fnamemodify(e.filename, ":t"), "Comment" },
        }
      end,
      on_choice = function(e)
        if vim.api.nvim_buf_get_name(0) ~= e.filename then
          vim.cmd("edit " .. vim.fn.fnameescape(e.filename))
        end
        pcall(vim.api.nvim_win_set_cursor, 0, { e.lnum, 0 })
        vim.cmd("normal! zz")
        arm_return(vim.api.nvim_get_current_buf())
      end,
      keys = {
        ["<C-s>"] = { "Cycle sort", function(_, ctl)
          sort_idx = (sort_idx % #SORT_MODES) + 1
          table.sort(entries, sort_fns[SORT_MODES[sort_idx]])
          if _last then _last.sort_idx = sort_idx end
          ctl.refresh()
        end },
        ["<C-f>"] = { "Search all AL files", function(_, ctl)
          ctl.close(function() M.search(root) end)
        end },
      },
    })
    return
  end

  local pickers      = require("telescope.pickers")
  local finders      = require("telescope.finders")
  local conf         = require("telescope.config").values
  local actions      = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  local function make_finder()
    return finders.new_table({ results = entries, entry_maker = make_entry })
  end

  pickers.new({}, {
    prompt_title  = string.format("AL Objects (%d) — %d symbol pkg(s)  [<C-s> sort]", #entries, sym_count),
    finder        = make_finder(),
    sorter        = conf.generic_sorter({}),
    previewer     = conf.grep_previewer({}),
    layout_strategy = "vertical",
    layout_config   = { mirror = true, preview_height = 0.5 },
    attach_mappings = function(prompt_bufnr, map)
      actions.select_default:replace(function()
        local sel = action_state.get_selected_entry()
        actions.close(prompt_bufnr)
        if sel then
          if vim.api.nvim_buf_get_name(0) ~= sel.filename then
            vim.cmd("edit " .. vim.fn.fnameescape(sel.filename))
          end
          vim.api.nvim_win_set_cursor(0, { sel.lnum, 0 })
          vim.cmd("normal! zz")
          -- Watch this buffer so closing it brings the list back.
          arm_return(vim.api.nvim_get_current_buf())
        end
      end)

      -- <C-s>: cycle sort mode and refresh picker
      map({ "i", "n" }, "<C-s>", function()
        sort_idx = (sort_idx % #SORT_MODES) + 1
        local mode = SORT_MODES[sort_idx]
        table.sort(entries, sort_fns[mode])
        -- Remember it, so a reopen comes back sorted the way you left it.
        if _last then _last.sort_idx = sort_idx end
        local picker = action_state.get_current_picker(prompt_bufnr)
        picker:refresh(make_finder(), { reset_prompt = false })
        vim.notify("AL Explorer: sort by " .. mode, vim.log.levels.INFO)
      end)

      -- <C-f>: jump to live grep across all AL files (search within objects)
      map({ "i", "n" }, "<C-f>", function()
        actions.close(prompt_bufnr)
        M.search(root)
      end)

      -- Horizontal scroll: <S-Left>/<S-Right> scroll the results list;
      -- <A-Left>/<A-Right> scroll the preview pane.
      map({ "i", "n" }, "<S-Left>",  actions.results_scrolling_left)
      map({ "i", "n" }, "<S-Right>", actions.results_scrolling_right)
      map({ "i", "n" }, "<A-Left>",  actions.preview_scrolling_left)
      map({ "i", "n" }, "<A-Right>", actions.preview_scrolling_right)

      return true
    end,
  }):find()
end

-- Reopen the last objects picker from cache — no second rg pass.
-- Exposed as :ALExplorerReopen, and used by the return-on-close watcher.
function M.reopen()
  disarm_return()
  if not _last then
    vim.notify("AL Explorer: nothing to reopen — run :ALExplorer first", vim.log.levels.WARN)
    return
  end
  M.objects(_last.root, _last)
end

-- Telescope picker: procedures and triggers in the current file.
function M.procedures()
  if not check_rg() then return end
  if not has_picker() then return end

  local file = vim.api.nvim_buf_get_name(0)
  if file == "" then
    vim.notify("AL: Buffer has no file", vim.log.levels.ERROR)
    return
  end

  rg_async({ "rg", "--line-number", "--no-heading",
             "--color=never", "-e", PROC_PAT, file }, function(raw)
  local entries = {}

  for _, line in ipairs(raw) do
    local lnum, text = line:match("^(%d+)%:(.+)$")
    if lnum then
      local kind, name = text:match("^%s*(.-)%s+([%w_]+)%(")
      if name then
        table.insert(entries, {
          filename = file,
          lnum     = tonumber(lnum),
          ordinal  = name:lower(),
          text     = name,
          name     = name,
          kind     = (kind or ""):gsub("%s+", " "),
          display  = string.format("%-40s  %s", name, (kind or ""):gsub("%s+", " ")),
        })
      end
    end
  end

  if #entries == 0 then
    vim.notify("AL Explorer: no procedures found in this file", vim.log.levels.WARN)
    return
  end

  local snacks = require("al.host").snacks()
  if snacks then
    snacks.pick({
      title   = "🦆 AL Procedures · " .. vim.fn.fnamemodify(file, ":t"),
      entries = entries,
      format  = function(e)
        return { { string.format("%-44s ", e.name), "Function" }, { e.kind, "Comment" } }
      end,
    })
    return
  end

  local pickers      = require("telescope.pickers")
  local finders      = require("telescope.finders")
  local conf         = require("telescope.config").values
  local actions      = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  pickers.new({}, {
    prompt_title = "AL Procedures — " .. vim.fn.fnamemodify(file, ":t"),
    finder = finders.new_table({ results = entries, entry_maker = make_entry }),
    sorter          = conf.generic_sorter({}),
    previewer       = conf.grep_previewer({}),
    layout_strategy = "vertical",
    layout_config   = { mirror = true, preview_height = 0.5 },
    attach_mappings = function(prompt_bufnr)
      actions.select_default:replace(function()
        local sel = action_state.get_selected_entry()
        actions.close(prompt_bufnr)
        if sel then
          -- Open the file the list was built from. The rg pass is async now, so
          -- the user may have changed buffers while it ran; jumping to a line
          -- number in whatever happens to be current lands in the wrong file.
          if vim.api.nvim_buf_get_name(0) ~= sel.filename then
            vim.cmd("edit " .. vim.fn.fnameescape(sel.filename))
          end
          pcall(vim.api.nvim_win_set_cursor, 0, { sel.lnum, 0 })
          vim.cmd("normal! zz")
        end
      end)
      return true
    end,
  }):find()
  end, "this file")
end

-- Telescope live-grep across all AL files (project + symbol packages).
function M.search(root)
  if not check_rg() then return end
  root = root or lsp.get_root()
  if not root then
    vim.notify("AL: No project root", vim.log.levels.ERROR)
    return
  end

  if not has_picker() then return end

  M.with_search_dirs(root, function(search_dirs)
    local snacks = require("al.host").snacks()
    if snacks then
      snacks.grep("🦆 AL Search", search_dirs)
      return
    end
    local builtin = require("telescope.builtin")
    builtin.live_grep({
      prompt_title    = "AL Search",
      search_dirs     = search_dirs,
      glob_pattern    = { "*.al", "*.AL" },
      additional_args = { "--smart-case" },
      layout_strategy = "vertical",
      layout_config   = { mirror = true, preview_height = 0.5 },
    })
  end)
end

-- Drop the cached object list. Called from the ftplugin BufWritePost hook: a
-- save can add, remove or move an object declaration, and reopening from a
-- stale list shows the wrong set and sends <CR> to the wrong line.
function M.invalidate()
  _last = nil
end

-- Pure internals exposed for tests/ only. Not API.
M._test = { arm_return = arm_return, disarm_return = disarm_return,
            last = function() return _last end,
            set_last = function(v) _last = v end }

return M
