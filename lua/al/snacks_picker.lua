-- Snacks backend for the pickers that need a preview and extra keys: AL
-- Explorer, procedures, search, git diff. Used when host.snacks() says so
-- (Catnip, whose own pickers are Snacks); Telescope stays the default.

local M = {}

-- Object rows are wide: more than the preset's half of the screen.
local LAYOUT = { preset = "vertical", layout = { width = 0.7 } }

local function close_then(picker, fn)
  picker:close()
  if fn then vim.schedule(fn) end
end

-- Jump in the current window. The list may come from an earlier async search,
-- so the file is always named, never assumed to be the current buffer.
local function jump(e)
  if vim.api.nvim_buf_get_name(0) ~= e.filename then
    vim.cmd("edit " .. vim.fn.fnameescape(e.filename))
  end
  pcall(vim.api.nvim_win_set_cursor, 0, { e.lnum or 1, 0 })
  vim.cmd("normal! zz")
end

-- o.title      picker title (string, or function() -> string)
-- o.entries    list of { filename, lnum, display, text }
-- o.format     entry -> Snacks highlight chunks (default: entry.display)
-- o.preview    entry -> lines, filetype (default: the file at lnum)
-- o.on_choice  entry -> run after the picker closed (default: jump)
-- o.keys       { [lhs] = { desc, fn(entry, ctl) } }; ctl.close(fn) closes and
--              then runs fn, ctl.refresh() rebuilds the list from o.entries
function M.pick(o)
  local actions, keys = {}, {}
  local n = 0
  for lhs, k in pairs(o.keys or {}) do
    n = n + 1
    local name = "al_key_" .. n
    actions[name] = {
      desc = k[1],
      action = function(picker, item)
        k[2](item and item.entry, {
          close   = function(fn) close_then(picker, fn) end,
          refresh = function()
            if type(o.title) == "function" then picker.title = o.title() end
            picker:find({ refresh = true })
          end,
        })
      end,
    }
    keys[lhs] = { name, mode = { "n", "i" }, desc = k[1] }
  end
  actions.confirm = function(picker, item)
    if not item then return picker:close() end
    close_then(picker, function() (o.on_choice or jump)(item.entry) end)
  end

  return Snacks.picker.pick({
    source = "alnvim",
    title  = type(o.title) == "function" and o.title() or o.title,
    -- Fresh items on every run: Snacks numbers and scores the item tables.
    finder = function()
      local items = {}
      for i, e in ipairs(o.entries) do
        items[i] = { text = e.text or e.ordinal or e.display, entry = e,
                     file = e.filename, pos = { e.lnum or 1, 0 } }
      end
      return items
    end,
    format = function(item)
      return o.format and o.format(item.entry) or { { item.entry.display } }
    end,
    preview = o.preview and function(ctx)
      local lines, ft = o.preview(ctx.item.entry)
      ctx.preview:reset()
      ctx.preview:set_lines(lines or {})
      if ft then ctx.preview:highlight({ ft = ft }) end
    end or "file",
    -- With no pattern the caller's order stands; equal scores keep it too.
    sort    = { fields = { "score:desc", "idx" } },
    layout  = LAYOUT,
    actions = actions,
    win     = { input = { keys = keys }, list = { keys = keys } },
  })
end

-- Live grep over dirs, *.al only.
function M.grep(title, dirs)
  return Snacks.picker.grep({
    title  = title,
    dirs   = dirs,
    glob   = { "*.al", "*.AL" },
    layout = LAYOUT,
  })
end

return M
