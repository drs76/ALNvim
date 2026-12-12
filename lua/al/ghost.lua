-- Inline AI ghost-text completions: llama.cpp FIM (/infill) by default; also
-- Ollama, OpenAI-style FIM, OpenAI-compatible chat and Anthropic (see DEFAULTS).
-- Toggle: :ALGhostToggle / <leader>aI
-- Accept: <M-l> (insert mode, buffer-local in AL files)

local M = {}

-- Lines sent as the FIM prefix, the cursor line included.
M.PREFIX_LINES = 150

local api = vim.api
local ai = require("al.ai")

local _ns = api.nvim_create_namespace("al_ghost")
local _enabled = false
local _last = nil -- { text, row, col, bufnr } of visible ghost

-- ── Defaults (override via require("al").setup({ ghost = { ... } })) ─────────

-- Override via require("al").setup({ ghost = { ... } }).
local DEFAULTS = {
	-- Which API the request uses (default path in parentheses):
	--   llamacpp   llama.cpp llama-server FIM (/infill)
	--   ollama     Ollama /api/generate with suffix; needs a FIM model (/api/generate)
	--   fim        OpenAI-style FIM, e.g. Mistral Codestral (/v1/fim/completions);
	--              DeepSeek: path = "/beta/completions"
	--   chat       any OpenAI-compatible chat API (/v1/chat/completions)
	--   anthropic  Anthropic Messages API (/v1/messages)
	backend = "llamacpp",
	-- Server base URL. llama-server's default port is 8080. The old default was
	-- Ollama's port 11434, which has no /infill, so it could never answer.
	endpoint = "http://localhost:8080",
	path = nil, -- overrides the backend's path
	-- Sent as "model" when set. llamacpp: optional (a router picks by it);
	-- every other backend needs it.
	model = nil,
	-- Name of the environment variable that holds the API key. The key goes to
	-- curl on stdin, never on the command line.
	api_key_env = nil,
	extra = nil, -- table merged into the request body (server-specific fields)
	max_lines = 1, -- most lines in one suggestion
	debounce_ms = 600,
	max_tokens = 80,
	temperature = 0.1,
	timeout_s = 8, -- curl --max-time
	insecure = false, -- set true if endpoint is HTTPS with a self-signed/local-CA cert
}

local function cfg()
	return vim.tbl_extend("force", DEFAULTS, (require("al").config.ghost or {}))
end

-- The ghost settings with their defaults: assist.lua falls back to them.
M.config = cfg

-- ── Ghost text display ────────────────────────────────────────────────────────

local function clear()
	if _last and api.nvim_buf_is_valid(_last.bufnr) then
		api.nvim_buf_clear_namespace(_last.bufnr, _ns, 0, -1)
	end
	_last = nil
end

local function show(bufnr, row, col, text)
	clear()
	if text == "" then
		return
	end
	local parts = vim.split(text, "\n", { plain = true })
	local virt_lines = {}
	for i = 2, #parts do
		virt_lines[#virt_lines + 1] = { { parts[i], "Comment" } }
	end
	api.nvim_buf_set_extmark(bufnr, _ns, row, col, {
		virt_text = { { parts[1], "Comment" } },
		virt_text_pos = "inline",
		virt_lines = #virt_lines > 0 and virt_lines or nil,
		hl_mode = "combine",
	})
	_last = { text = text, row = row, col = col, bufnr = bufnr }
end

-- ── Accept ────────────────────────────────────────────────────────────────────

function M.accept()
	if not _last then
		return false
	end
	local g = _last
	local bufnr = api.nvim_get_current_buf()
	if bufnr ~= g.bufnr then
		return false
	end
	local cur_row, cur_col = unpack(api.nvim_win_get_cursor(0))
	if (cur_row - 1) ~= g.row or cur_col ~= g.col then
		return false
	end

	clear()

	local lines = vim.split(g.text, "\n", { plain = true })
	local cur_line = (api.nvim_buf_get_lines(bufnr, g.row, g.row + 1, false))[1] or ""
	local new_first = cur_line:sub(1, g.col) .. lines[1] .. cur_line:sub(g.col + 1)
	local new_lines = { new_first }
	for i = 2, #lines do
		new_lines[#new_lines + 1] = lines[i]
	end

	api.nvim_buf_set_lines(bufnr, g.row, g.row + 1, false, new_lines)

	local new_row = g.row + #lines - 1
	local new_col = (#lines == 1) and (g.col + #lines[1]) or #lines[#lines]
	api.nvim_win_set_cursor(0, { new_row + 1, new_col })
	return true
end

-- ── Completion filter ─────────────────────────────────────────────────────────

local mask_code = ai.mask_code
local blocks_balanced = ai.blocks_balanced

-- Clean a model answer into the text to show, or nil.
--   max_lines  most lines to keep (default 1). Lines past it are dropped: a
--              kept line is complete, because a newline followed it.
--   before     text on the cursor line before the cursor. The first line's
--              leading blanks are dropped after blank or whitespace-ended text
--              (the line is already indented). After other text one space is
--              kept (`X :=` + ` 5;`) and a longer run is dropped: llama.cpp
--              answers `Customer.` with a full line indent.
--   truncated  the server stopped at max_tokens: the last line of several
--              may be cut, so it is dropped.
-- Refused: a new member (procedure/trigger) and any begin/case/end that the
-- completion does not open and close itself.
local function safe_completion(content, max_lines, before, truncated)
	if type(content) ~= "string" then
		return nil
	end
	max_lines = math.max(1, tonumber(max_lines) or 1)
	before = before or ""
	local lines = vim.split(content:gsub("\r\n", "\n"):gsub("\r", "\n"), "\n", { plain = true })
	if truncated and #lines > 1 then
		table.remove(lines)
	end
	while #lines > max_lines do
		table.remove(lines)
	end
	if before:match("^%s*$") or before:match("%s$") or not lines[1]:match("^ [^%s]") then
		lines[1] = lines[1]:gsub("^%s+", "")
	end
	for i = 1, #lines do
		lines[i] = lines[i]:gsub("%s+$", "")
	end
	while #lines > 1 and lines[#lines] == "" do
		table.remove(lines)
	end
	if #lines == 1 and vim.trim(lines[1]) == "" then
		return nil
	end
	for _, line in ipairs(lines) do
		local lower = mask_code(line):lower()
		if lower:find("%f[%a]procedure%f[%A]") or lower:find("%f[%a]trigger%f[%A]") then
			return nil
		end
	end
	if not blocks_balanced(lines) then
		return nil
	end
	return table.concat(lines, "\n")
end

-- ── Backends ──────────────────────────────────────────────────────────────────

-- Request building, response parsing and the curl call live in lua/al/ai.lua,
-- shared with :ALExplain and :ALWriteProcedure (lua/al/assist.lua).
local build_request = ai.build_request
local parse_response = ai.parse_response
local remote_host = ai.remote_host

-- ── Completion request ────────────────────────────────────────────────────────

local _pending = nil

local function request(bufnr)
	if not _enabled or vim.fn.mode() ~= "i" then
		return
	end

	local row, col = unpack(api.nvim_win_get_cursor(0))
	row = row - 1 -- 0-based for extmarks

	local all = api.nvim_buf_get_lines(bufnr, 0, -1, false)

	-- Build prefix: at most PREFIX_LINES lines, ending at the cursor. The whole
	-- file was sent, and the model server's prompt time grows with it.
	local pre = {}
	for i = math.max(1, row - M.PREFIX_LINES + 2), row do
		pre[#pre + 1] = all[i]
	end
	local before = (all[row + 1] or ""):sub(1, col)
	pre[#pre + 1] = before

	-- Build suffix: rest of cursor line + next 5 lines
	local suf = { (all[row + 1] or ""):sub(col + 1) }
	for i = row + 2, math.min(#all, row + 6) do
		suf[#suf + 1] = all[i]
	end

	local prefix = table.concat(pre, "\n")
	local suffix = table.concat(suf, "\n")
	if #prefix < 10 then
		return
	end

	if _pending then
		pcall(vim.fn.jobstop, _pending)
		_pending = nil
	end

	local c = cfg()
	local req, err = build_request(c, prefix, suffix)
	if not req then
		vim.notify(err, vim.log.levels.WARN)
		return
	end

	local job
	job = ai.post(c, req, function(code, out)
		-- A cancelled request ends after its replacement started: leave that one.
		if _pending == job then
			_pending = nil
		end
		if code ~= 0 or out == "" then
			return
		end
		if not _enabled or vim.fn.mode() ~= "i" then
			return
		end
		if api.nvim_get_current_buf() ~= bufnr then
			return
		end
		-- Cursor must not have moved since we fired
		local r2, c2 = unpack(api.nvim_win_get_cursor(0))
		if (r2 - 1) ~= row or c2 ~= col then
			return
		end
		local ok, resp = pcall(vim.fn.json_decode, out)
		if not ok then
			return
		end
		local content, truncated = parse_response(c.backend, resp)
		local text = safe_completion(content, c.max_lines, before, truncated)
		if not text then
			return
		end
		-- Don't clash with nvim-cmp popup
		local ok_cmp, cmp = pcall(require, "cmp")
		if ok_cmp and cmp.visible() then
			return
		end
		show(bufnr, row, col, text)
	end)
	_pending = job
end

-- ── Debounce ──────────────────────────────────────────────────────────────────

local _timer = nil

local function trigger(bufnr)
	if not _enabled or api.nvim_get_current_buf() ~= bufnr or vim.fn.mode() ~= "i" then
		return
	end
	clear()
	if _timer then
		_timer:stop()
		_timer:close()
		_timer = nil
	end
	local c = cfg()
	local t = vim.uv.new_timer()
	_timer = t
	t:start(
		c.debounce_ms,
		0,
		vim.schedule_wrap(function()
			-- Identity check, not `if _timer then`. A newer trigger() may have replaced
			-- (and closed) this timer between the uv callback firing and this scheduled
			-- function running; the nil check would then close the *replacement*,
			-- silently killing the new debounce so no completion ever arrived.
			if _timer ~= t then
				return
			end
			_timer = nil
			if not t:is_closing() then
				t:close()
			end
			request(bufnr)
		end)
	)
end

local function cancel()
	clear()
	if _timer then
		_timer:stop()
		_timer:close()
		_timer = nil
	end
	if _pending then
		pcall(vim.fn.jobstop, _pending)
		_pending = nil
	end
end

-- ── Autocmds ─────────────────────────────────────────────────────────────────

-- nvim-cmp: clear the ghost when the menu opens. Checking cmp.visible() only
-- when a suggestion arrived left both on screen when the menu opened later.
local _cmp_hooked = false
local function hook_cmp()
	if _cmp_hooked then
		return
	end
	local ok, cmp = pcall(require, "cmp")
	if not ok or not cmp.event or type(cmp.event.on) ~= "function" then
		return
	end
	cmp.event:on("menu_opened", function()
		clear()
	end)
	_cmp_hooked = true
end

-- Track one on_lines listener per loaded AL buffer while enabled. A generation
-- invalidates old callbacks across rapid OFF/ON toggles; stale listeners detach
-- themselves on their next buffer change rather than triggering a request.
local _attached = {}
local _generation = 0

local function attach_buffer(bufnr)
	if not _enabled or _attached[bufnr] or not api.nvim_buf_is_valid(bufnr) then
		return
	end
	if not api.nvim_buf_get_name(bufnr):lower():match("%.al$") then
		return
	end

	local generation = _generation
	local attached = api.nvim_buf_attach(bufnr, false, {
		on_lines = function(_, changed_bufnr)
			if not _enabled or generation ~= _generation then
				return true -- detach this obsolete callback
			end
			-- on_lines is a fast callback: do not call vim.fn or manipulate UI here.
			vim.schedule(function()
				if _enabled and generation == _generation and api.nvim_buf_is_valid(changed_bufnr) then
					trigger(changed_bufnr)
				end
			end)
		end,
		on_detach = function(_, detached_bufnr)
			if generation == _generation then
				_attached[detached_bufnr] = nil
			end
		end,
	})
	if attached then
		_attached[bufnr] = true
	end
end

local function setup_autocmds()
	hook_cmp()
	local grp = api.nvim_create_augroup("ALGhost", { clear = true })
	api.nvim_create_autocmd("BufEnter", {
		group = grp,
		callback = function(e)
			attach_buffer(e.buf)
		end,
	})
	api.nvim_create_autocmd({ "InsertLeave", "BufLeave" }, {
		group = grp,
		pattern = "*.al",
		callback = function()
			cancel()
		end,
	})
	attach_buffer(api.nvim_get_current_buf())
end

local function teardown_autocmds()
	api.nvim_create_augroup("ALGhost", { clear = true })
	_generation = _generation + 1
	_attached = {}
end

-- ── Public API ────────────────────────────────────────────────────────────────

function M.toggle()
	_enabled = not _enabled
	if _enabled then
		setup_autocmds()
		local c = cfg()
		vim.notify("AL Ghost: ON  [" .. (c.model or c.endpoint) .. "]", vim.log.levels.INFO)
		local host = remote_host(c.endpoint)
		if host then
			vim.notify(
				("AL Ghost: sends up to %d lines of the buffer to %s on each pause"):format(M.PREFIX_LINES + 5, host),
				vim.log.levels.WARN
			)
		end
	else
		cancel()
		teardown_autocmds()
		vim.notify("AL Ghost: OFF", vim.log.levels.INFO)
	end
end

function M.is_enabled()
	return _enabled
end

-- Tests only.
M._test = {
	request = request,
	show = show,
	hook_cmp = hook_cmp,
	visible = function()
		return _last ~= nil
	end,
	reset = function()
		_cmp_hooked = false
	end,
	set_enabled = function(v)
		_enabled = v
	end,
	safe_completion = safe_completion,
	build_request = build_request,
	parse_response = parse_response,
	remote_host = remote_host,
	timer_active = function()
		return _timer ~= nil
	end,
}

return M
