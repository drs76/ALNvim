-- GUIDs: the one generator (app.json ids, template {{guidK}}, :ALNewGuid).
local M = {}

-- Seed once per session, not per call. Reseeding from the clock on every call
-- makes the sequence a function of the time the call happened: two processes
-- started in the same second with comparable CPU time draw the same numbers.
-- This is the app.json `id`, and BC rejects two extensions claiming one ID.
math.randomseed(os.time())

-- One random nibble. Prefers libuv's CSPRNG; math.random is the fallback for a
-- build where uv.random is missing or fails (it needs entropy from the OS).
local function nibble()
  local ok, bytes = pcall(vim.uv.random, 1)
  if ok and type(bytes) == "string" and #bytes == 1 then
    return bytes:byte() % 16
  end
  return math.random(0, 15)
end

-- A random (version 4) GUID, lowercase, no braces — the app.json form.
function M.new()
  -- Parenthesised: gsub returns (string, count), and an unparenthesised call
  -- in the last argument position would pass the count on to string.format.
  return (("xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"):gsub("[xy]", function(c)
    -- y is the RFC 4122 variant nibble: one of 8, 9, a, b.
    local v = c == "x" and nibble() or (8 + nibble() % 4)
    return ("%x"):format(v)
  end))
end

-- `braced`: the form Format(CreateGuid()) prints and Evaluate reads in AL code,
-- uppercase in braces: {6F9619FF-8B86-4011-B42D-00C04FC964FF}.
function M.format(g, braced)
  return braced and ("{" .. g:upper() .. "}") or g
end

-- :ALNewGuid[!] — a new GUID at the cursor (after it in normal mode, at it in
-- insert mode), also in the unnamed register and the clipboard when there is
-- one, so it can be pasted elsewhere. Returns the inserted text.
function M.insert(opts)
  opts = opts or {}
  local g = M.format(M.new(), opts.braced)
  -- From an insert-mode <Cmd> map the cursor sits between characters: put at it.
  local insert = opts.insert
  if insert == nil then insert = vim.api.nvim_get_mode().mode:sub(1, 1) == "i" end
  if vim.bo.modifiable and not vim.bo.readonly then
    vim.api.nvim_put({ g }, "c", not insert, true)
  end
  vim.fn.setreg('"', g)
  if vim.fn.has("clipboard") == 1 then pcall(vim.fn.setreg, "+", g) end
  if not opts.quiet then vim.notify("AL: " .. g, vim.log.levels.INFO) end
  return g
end

return M
