-- One-shot AI commands on the ghost backends (lua/al/ai.lua). No agent, no
-- tools: one request, one answer.
--   :ALExplain              explain the procedure under the cursor / the selection
--   :ALWriteProcedure [..]  write one procedure from a description, preview, insert
-- Config: require("al").setup({ assist = { ... } }); a key that is not set
-- there comes from `ghost`, except max_tokens and timeout_s (see DEFAULTS).

local M = {}

local api = vim.api
local ai = require("al.ai")
local H = require("al.refactor").helpers

-- Assist's own defaults. Ghost's max_tokens (80) and timeout (8 s) fit one
-- line of code, not an explanation or a procedure, so these two never fall
-- back to the ghost values.
local DEFAULTS = {
	max_tokens = 1024,
	timeout_s = 90,
	-- :ALWriteProcedure: write the buffer after the insert and compile once.
	check = true,
}

-- Keys an unset assist value takes from the ghost config.
local FROM_GHOST = { "backend", "endpoint", "path", "model", "api_key_env", "extra", "temperature", "insecure" }

-- Servers behind these completion backends also serve the OpenAI chat API.
local CHAT_CAPABLE = { llamacpp = true, ollama = true }

-- ── Config ────────────────────────────────────────────────────────────────────

-- The assist request settings from the ghost settings (defaults applied) and
-- the user's `assist` table. Returns nil and a reason when no chat API results.
--   * backend not set in assist and ghost uses llamacpp / ollama → "chat" on
--     the same endpoint (/v1/chat/completions); ghost's `path` is then not
--     inherited, because it names the completion route.
--   * a completion-only backend otherwise (fim, or set in assist) → refused.
local function resolve_config(ghost, assist)
	ghost, assist = ghost or {}, assist or {}
	local c = vim.deepcopy(DEFAULTS)
	for _, k in ipairs(FROM_GHOST) do
		c[k] = ghost[k]
	end
	for k, v in pairs(assist) do
		c[k] = v
	end
	if assist.backend == nil and CHAT_CAPABLE[c.backend or "llamacpp"] then
		c.backend = "chat"
		c.path = assist.path
	end
	if not ai.PATHS[c.backend] then
		return nil, ("AL assist: unknown backend %q"):format(tostring(c.backend))
	end
	if not ai.CHAT_BACKENDS[c.backend] then
		return nil,
			('AL assist: backend %q completes code only. Set assist = { backend = "chat" } '):format(c.backend)
				.. "(llama-server and Ollama serve /v1/chat/completions) or \"anthropic\"."
	end
	if type(c.endpoint) ~= "string" or c.endpoint == "" then
		return nil, "AL assist: no endpoint. Set assist.endpoint or ghost.endpoint."
	end
	return c
end

local function config()
	return resolve_config(require("al.ghost").config(), require("al").config.assist)
end

-- ── Context from the buffer ───────────────────────────────────────────────────

local MAX_VAR_LINES = 80
local MAX_SIGNATURES = 80
local MAX_CODE_LINES = 400

-- The object declaration line: the first line in column 1 that starts with a
-- word and is not `namespace` / `using`.
local function object_header(lines)
	for i, line in ipairs(lines) do
		local word = line:match("^(%a+)%f[^%w_]")
		if word and word:lower() ~= "namespace" and word:lower() ~= "using" then
			return vim.trim(line), i
		end
	end
end

-- Line numbers of the `var` keywords that belong to the object, not to a
-- procedure. Globals often sit at the end of an AL object.
local function global_var_lines(lines)
	local out = {}
	for i, line in ipairs(lines) do
		if vim.trim(line):lower() == "var" then
			local b = H.find_proc_bounds(lines, i)
			if not b or i > b.fin then
				out[#out + 1] = i
			end
		end
	end
	return out
end

-- The object's global variable declarations (with their `var` lines).
local function global_vars(lines)
	local out = {}
	for _, v in ipairs(global_var_lines(lines)) do
		local block = { lines[v] }
		for i = v + 1, #lines do
			local t = vim.trim(lines[i])
			if H.is_proc_line(lines[i]) or t:sub(1, 1) == "[" or lines[i]:match("^}") or t:lower() == "var" then
				break
			end
			block[#block + 1] = lines[i]
		end
		while #block > 1 and vim.trim(block[#block]) == "" do
			table.remove(block)
		end
		vim.list_extend(out, block)
	end
	while #out > MAX_VAR_LINES do
		table.remove(out)
	end
	return out
end

-- Header line of every procedure and trigger in the file.
local function signatures(lines)
	local out = {}
	for _, line in ipairs(lines) do
		if H.is_proc_line(line) and #out < MAX_SIGNATURES then
			out[#out + 1] = vim.trim(line)
		end
	end
	return out
end

-- What :ALExplain sends. s, e: 1-based line range of a selection; without
-- them the procedure or trigger that contains `row`. Returns nil and a reason
-- when there is nothing to explain.
local function explain_context(lines, row, s, e)
	local ctx = { header = object_header(lines), vars = global_vars(lines) }
	if s and e then
		if s > e then
			s, e = e, s
		end
		ctx.what = ("lines %d-%d"):format(s, e)
		local b = H.find_proc_bounds(lines, s)
		-- A selection inside a procedure: its header and var block give the types.
		if b and s > b.hdr and e <= b.fin then
			ctx.proc = {}
			for i = b.hdr, math.min(b.beg - 1, s - 1) do
				ctx.proc[#ctx.proc + 1] = lines[i]
			end
		end
	else
		local b = H.find_proc_bounds(lines, row)
		if not b or row > b.fin then
			return nil, "AL: the cursor is not in a procedure or trigger (select lines to explain them)"
		end
		s, e = b.hdr, b.fin
		-- Attributes above the header ([EventSubscriber(…)]) are part of the meaning.
		while s > 1 and vim.trim(lines[s - 1]):sub(1, 1) == "[" do
			s = s - 1
		end
		ctx.what = vim.trim(lines[b.hdr])
	end
	ctx.code = {}
	for i = s, math.min(e, s + MAX_CODE_LINES - 1) do
		ctx.code[#ctx.code + 1] = lines[i]
	end
	if vim.trim(table.concat(ctx.code)) == "" then
		return nil, "AL: nothing to explain"
	end
	return ctx
end

local function section(out, title, body)
	if body and #body > 0 then
		out[#out + 1] = title
		out[#out + 1] = "```al"
		vim.list_extend(out, type(body) == "table" and body or { body })
		out[#out + 1] = "```"
		out[#out + 1] = ""
	end
end

-- { system, user } for :ALExplain.
local function explain_messages(ctx)
	local system = table.concat({
		"You explain Microsoft Dynamics 365 Business Central AL code to a developer.",
		"Answer in Markdown: first one or two sentences that say what the code does,",
		"then the steps in order, then side effects (database writes, commits, events, errors)",
		"and anything that looks wrong. Be short and specific. Do not repeat the code.",
		"Do not invent behaviour of objects whose source you cannot see: say what you assume.",
	}, " ")
	local user = {}
	section(user, "Object:", ctx.header and { ctx.header } or nil)
	section(user, "Global variables of the object:", ctx.vars)
	section(user, "The code is inside this procedure:", ctx.proc)
	section(user, "Explain this code:", ctx.code)
	return { system = system, user = table.concat(user, "\n") }
end

-- What :ALWriteProcedure sends about the file.
local function procedure_context(lines)
	return { header = object_header(lines), vars = global_vars(lines), signatures = signatures(lines) }
end

-- { system, user } for :ALWriteProcedure.
local function write_messages(ctx, description)
	local system = table.concat({
		"You write Microsoft Dynamics 365 Business Central AL code.",
		"Reply with exactly one AL procedure and nothing else: no explanation, no Markdown fences.",
		"Start with `procedure` or `local procedure` and end with `end;`.",
		"Declare every local variable in a `var` section before `begin`.",
		"Use the object's global variables and existing procedures where they fit;",
		"do not redeclare them and do not write a second procedure.",
		"Use `local procedure` unless the description asks for a public one.",
	}, " ")
	local user = {}
	section(user, "The procedure goes into this object:", ctx.header and { ctx.header } or nil)
	section(user, "Global variables of the object:", ctx.vars)
	section(user, "Procedures and triggers already in the object:", ctx.signatures)
	user[#user + 1] = "Write this procedure:"
	user[#user + 1] = vim.trim(description)
	return { system = system, user = table.concat(user, "\n") }
end

-- ── The generated procedure ───────────────────────────────────────────────────

local MODIFIERS = { ["local"] = true, internal = true, protected = true }

-- True for `procedure X(`, `local procedure X(`, `internal procedure …`.
local function is_proc_header(line)
	local words = {}
	for w in ai.mask_code(line):lower():gmatch("[%a_][%w_]*") do
		words[#words + 1] = w
		if #words == 2 then
			break
		end
	end
	return words[1] == "procedure" or (MODIFIERS[words[1]] and words[2] == "procedure") or false
end

-- A model answer → the lines of one procedure, indented with `indent`, or nil
-- and the reason. Checked: Markdown fence removed; starts with a procedure
-- header (attribute and comment lines may come first); exactly one procedure
-- and no trigger; ends with `end;`; begin/case/end balanced; not cut at the
-- token limit.
local function clean_procedure(text, indent, truncated)
	if type(text) ~= "string" or vim.trim(text) == "" then
		return nil, "the model gave no answer"
	end
	if truncated then
		return nil, "the answer was cut at max_tokens (raise assist.max_tokens)"
	end
	text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
	-- A fence with prose around it: keep the first fenced block.
	text = text:match("```[%w_%-]*\n(.-)\n?```") or ai.strip_fence(text)
	local lines = vim.split(text, "\n", { plain = true })
	for i = 1, #lines do
		lines[i] = lines[i]:gsub("%s+$", ""):gsub("\t", "    ")
	end
	while #lines > 0 and lines[1] == "" do
		table.remove(lines, 1)
	end
	while #lines > 0 and lines[#lines] == "" do
		table.remove(lines)
	end
	if #lines == 0 then
		return nil, "the model gave no answer"
	end

	local first
	for _, line in ipairs(lines) do
		local t = vim.trim(line)
		if t ~= "" and t:sub(1, 1) ~= "[" and t:sub(1, 2) ~= "//" then
			first = line
			break
		end
	end
	if not first or not is_proc_header(first) then
		return nil, "the answer does not start with a procedure header"
	end
	local procs = 0
	for _, line in ipairs(lines) do
		local masked = ai.mask_code(line):lower()
		if masked:find("%f[%a_]trigger%f[^%w_]") then
			return nil, "the answer contains a trigger"
		end
		for _ in masked:gmatch("%f[%a_]procedure%f[^%w_]") do
			procs = procs + 1
		end
	end
	if procs ~= 1 then
		return nil, ("the answer contains %d procedures, not one"):format(procs)
	end
	if not ai.mask_code(lines[#lines]):lower():match("^%s*end%s*;%s*$") then
		return nil, "the answer does not end with `end;`"
	end
	if not ai.blocks_balanced(lines) then
		return nil, "begin / end are not balanced in the answer"
	end

	local common
	for _, line in ipairs(lines) do
		if line ~= "" then
			local n = #line:match("^ *")
			common = common and math.min(common, n) or n
		end
	end
	indent = indent or "    "
	for i, line in ipairs(lines) do
		lines[i] = line == "" and "" or (indent .. line:sub((common or 0) + 1))
	end
	return lines
end

-- Where a new procedure goes, as fixes.lua "Create procedure" places it:
-- after the procedure at or above `row`; with none above, before the object's
-- trailing global var block, else before its closing brace. Returns the
-- 1-based line to insert after, and the member indent.
local function insert_point(lines, row)
	local b = H.find_proc_bounds(lines, math.max(1, math.min(row, #lines)))
	if b then
		return b.fin, lines[b.hdr]:match("^(%s*)")
	end
	local indent = "    "
	for _, line in ipairs(lines) do
		if H.is_proc_line(line) then
			indent = line:match("^(%s*)")
			break
		end
	end
	local at = #lines
	while at > 1 and not lines[at]:match("^}") do
		at = at - 1
	end
	at = at - 1
	local last_proc = 0
	for i, line in ipairs(lines) do
		if H.is_proc_line(line) then
			last_proc = i
		end
	end
	local gv = global_var_lines(lines)
	local v = gv[#gv]
	if v and v > last_proc and v > row then
		indent = lines[v]:match("^(%s*)")
		at = v - 1
	end
	while at > 1 and vim.trim(lines[at]) == "" do
		at = at - 1
	end
	return math.max(1, at), indent
end

-- The lines to put after line `at`: a blank line, the procedure, and a blank
-- line when code follows directly.
local function insertion(lines, at, proc)
	local ins = { "" }
	vim.list_extend(ins, proc)
	local nxt = lines[at + 1]
	if nxt and vim.trim(nxt) ~= "" and not nxt:match("^}") then
		ins[#ins + 1] = ""
	end
	return ins
end

-- ── Request ───────────────────────────────────────────────────────────────────

-- Hosts already named in a warning. One warning per endpoint per session
-- would hide a later change of `assist.endpoint`, so the key is the host.
local _warned = {}

local function warn_remote(c, what)
	local host = ai.remote_host(c.endpoint)
	if host and not _warned[host] then
		_warned[host] = true
		vim.notify(("AL assist: %s is sent to %s"):format(what, host), vim.log.levels.WARN)
	end
	return host
end

local _job = nil

-- One chat request. cb(text, truncated) on an answer, cb(nil, reason) else.
local function ask(c, messages, opts, cb)
	local req, err = ai.build_request(c, nil, nil, { chat = messages, who = "assist" })
	if not req then
		return cb(nil, err)
	end
	if _job then
		pcall(vim.fn.jobstop, _job)
		_job = nil
	end
	local job
	job = ai.post(c, req, function(code, out)
		if _job ~= job then
			return -- replaced by a newer request
		end
		_job = nil
		if code ~= 0 then
			return cb(
				nil,
				code == 28 and ("no answer from %s in %d s (assist.timeout_s)"):format(c.endpoint, c.timeout_s)
					or ("curl failed (exit %d) for %s"):format(code, req.url)
			)
		end
		local ok, resp = pcall(vim.fn.json_decode, out)
		if not ok or type(resp) ~= "table" then
			return cb(nil, "the server answer is not JSON: " .. out:sub(1, 200))
		end
		local msg = ai.error_message(resp)
		if msg then
			return cb(nil, "the server refused the request: " .. msg)
		end
		local text, truncated = ai.parse_response(c.backend, resp, opts)
		if not text or vim.trim(text) == "" then
			return cb(
				nil,
				truncated and "the model used all of max_tokens and gave no answer (a reasoning model? see assist.extra)"
					or "the model gave no answer"
			)
		end
		cb(text, truncated)
	end)
	if not job then
		return cb(nil, "curl did not start")
	end
	_job = job
end

-- ── :ALExplain ────────────────────────────────────────────────────────────────

local function explain_sink()
	return require("al.host").output({ id = "alnvim.explain", title = "AL Explain" })
end

-- Replace the view's text and show it from the first line.
local function fill(sink, lines)
	sink:clear()
	sink:append(lines)
	if sink.buf and api.nvim_buf_is_valid(sink.buf) then
		pcall(function()
			vim.bo[sink.buf].filetype = "markdown"
		end)
		for _, w in ipairs(vim.fn.win_findbuf(sink.buf)) do
			pcall(api.nvim_win_set_cursor, w, { 1, 0 })
		end
	end
end

-- opts.range = { s, e } (1-based) explains those lines; else the procedure
-- under the cursor. The buffer is never changed.
function M.explain(opts)
	opts = opts or {}
	local c, cerr = config()
	if not c then
		return vim.notify(cerr, vim.log.levels.WARN)
	end
	local bufnr = api.nvim_get_current_buf()
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local row = api.nvim_win_get_cursor(0)[1]
	local r = opts.range
	local ctx, err = explain_context(lines, row, r and r[1], r and r[2])
	if not ctx then
		return vim.notify(err, vim.log.levels.WARN)
	end
	warn_remote(c, "the code and the object's global variables")

	local sink = explain_sink()
	local head = { "# " .. ctx.what, "" }
	fill(sink, vim.list_extend(vim.deepcopy(head), { ("_Waiting for %s …_"):format(c.model or c.endpoint) }))
	sink:open()
	fill(sink, vim.list_extend(vim.deepcopy(head), { ("_Waiting for %s …_"):format(c.model or c.endpoint) }))

	ask(c, explain_messages(ctx), { raw = true }, function(text, why)
		local body
		if text then
			body = vim.split(vim.trim(text:gsub("\r\n", "\n")), "\n", { plain = true })
			if why == true then
				vim.list_extend(body, { "", "_The answer was cut at max_tokens (assist.max_tokens)._" })
			end
		else
			body = { "**No explanation:** " .. tostring(why) }
			vim.notify("AL assist: " .. tostring(why), vim.log.levels.WARN)
		end
		fill(sink, vim.list_extend(vim.deepcopy(head), body))
	end)
end

-- ── :ALWriteProcedure ─────────────────────────────────────────────────────────

local _ns = api.nvim_create_namespace("al_assist")
local _preview = nil -- { bufnr, mark, lines, at, group, saved, root }

local ACCEPT_KEY, DISCARD_KEY = "<M-l>", "<Esc>"

local function restore_map(bufnr, lhs, saved)
	pcall(vim.keymap.del, "n", lhs, { buffer = bufnr })
	if saved and saved.buffer == 1 then
		pcall(vim.fn.mapset, "n", false, saved)
	end
end

-- Remove the preview and its keys. Does not touch the buffer text.
function M.discard()
	local p = _preview
	if not p then
		return false
	end
	_preview = nil
	pcall(api.nvim_del_augroup_by_id, p.group)
	if api.nvim_buf_is_valid(p.bufnr) then
		api.nvim_buf_clear_namespace(p.bufnr, _ns, 0, -1)
		restore_map(p.bufnr, ACCEPT_KEY, p.saved[ACCEPT_KEY])
		restore_map(p.bufnr, DISCARD_KEY, p.saved[DISCARD_KEY])
	end
	return true
end

-- Errors of the compile pass that sit in `file`, and all of them.
local function errors_in(qf, file)
	local mine, all = 0, 0
	file = vim.fs.normalize(file)
	for _, e in ipairs(qf or {}) do
		if e.type == "E" then
			all = all + 1
			if e.filename and vim.fs.normalize(vim.fn.fnamemodify(e.filename, ":p")) == file then
				mine = mine + 1
			end
		end
	end
	return mine, all
end

local function check_after_insert(bufnr, root)
	local name = api.nvim_buf_get_name(bufnr)
	if name == "" or vim.bo[bufnr].buftype ~= "" then
		return
	end
	-- The compiler reads the file, not the buffer.
	local ok, werr = pcall(api.nvim_buf_call, bufnr, function()
		vim.cmd("silent update")
	end)
	if not ok then
		return vim.notify("AL assist: procedure inserted, buffer not written: " .. tostring(werr), vim.log.levels.WARN)
	end
	-- analyze_soon, not analyze_diagnostics: the write's own BufWritePost armed
	-- the debounced pass, which would cancel a run started here and drop its
	-- callback. This call replaces that timer and carries the callback.
	require("al.compile").analyze_soon(root, 50, function(qf)
		local mine, all = errors_in(qf, name)
		if all == 0 then
			return vim.notify("AL assist: the project compiles with the new procedure", vim.log.levels.INFO)
		end
		local errs = vim.tbl_filter(function(e)
			return e.type == "E"
		end, qf)
		vim.notify(
			("AL assist: %d compile error(s), %d in this file — see the quickfix list"):format(all, mine),
			vim.log.levels.WARN
		)
		require("al.host").locations({
			id = "alnvim.assist.errors",
			title = "AL assist: errors after insert",
			qf_title = "AL assist: errors after insert",
			items = errs,
		})
	end)
end

-- Insert the previewed procedure. Returns true when something was inserted.
function M.accept()
	local p = _preview
	if not p or api.nvim_get_current_buf() ~= p.bufnr then
		return false
	end
	-- The extmark follows edits made elsewhere while the preview was up.
	local pos = api.nvim_buf_get_extmark_by_id(p.bufnr, _ns, p.mark, {})
	local at = (pos and pos[1] or (p.at - 1)) + 1
	M.discard()
	api.nvim_buf_set_lines(p.bufnr, at, at, false, p.lines)
	pcall(api.nvim_win_set_cursor, 0, { at + 2, #(p.lines[2] or ""):match("^%s*") })
	if p.check and p.root then
		check_after_insert(p.bufnr, p.root)
	end
	return true
end

-- Show `ins` (lines) as virtual lines below line `at`; <M-l> inserts, <Esc>
-- or an edit discards.
local function preview(bufnr, at, ins, root, check)
	M.discard()
	local virt = {}
	for _, l in ipairs(ins) do
		virt[#virt + 1] = { { l, "Comment" } }
	end
	local mark = api.nvim_buf_set_extmark(bufnr, _ns, at - 1, 0, { virt_lines = virt })
	local saved = {}
	for _, lhs in ipairs({ ACCEPT_KEY, DISCARD_KEY }) do
		local m = vim.fn.maparg(lhs, "n", false, true)
		saved[lhs] = (type(m) == "table" and next(m)) and m or nil
	end
	local group = api.nvim_create_augroup("ALAssistPreview", { clear = true })
	_preview = { bufnr = bufnr, mark = mark, lines = ins, at = at, group = group, saved = saved, root = root, check = check }
	vim.keymap.set("n", ACCEPT_KEY, M.accept, { buffer = bufnr, nowait = true, desc = "AL: Insert the previewed procedure" })
	vim.keymap.set("n", DISCARD_KEY, M.discard, { buffer = bufnr, nowait = true, desc = "AL: Discard the previewed procedure" })
	api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "InsertEnter", "BufLeave", "BufUnload" }, {
		group = group,
		buffer = bufnr,
		callback = function()
			M.discard()
		end,
	})
	-- Put the insert line at the top so the preview below it is on screen.
	if api.nvim_get_current_buf() == bufnr then
		vim.cmd("normal! m'")
		pcall(api.nvim_win_set_cursor, 0, { at, 0 })
		vim.cmd("normal! zt")
		if at > 3 then
			vim.cmd("normal! 3\25") -- <C-y>: three lines of context above
		end
	end
	vim.notify(("AL assist: %s inserts the procedure, %s discards it"):format(ACCEPT_KEY, DISCARD_KEY), vim.log.levels.INFO)
end

local function write_procedure(bufnr, row, description)
	local c, cerr = config()
	if not c then
		return vim.notify(cerr, vim.log.levels.WARN)
	end
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	if not object_header(lines) then
		return vim.notify("AL: no AL object in this buffer", vim.log.levels.WARN)
	end
	warn_remote(c, "the object header, its global variables and procedure signatures")
	local tick = api.nvim_buf_get_changedtick(bufnr)
	vim.notify(("AL assist: asking %s for the procedure …"):format(c.model or c.endpoint), vim.log.levels.INFO)

	ask(c, write_messages(procedure_context(lines), description), nil, function(text, why)
		if not text then
			return vim.notify("AL assist: " .. tostring(why), vim.log.levels.WARN)
		end
		if not api.nvim_buf_is_valid(bufnr) or api.nvim_get_current_buf() ~= bufnr then
			return vim.notify("AL assist: the buffer changed; the procedure was not shown", vim.log.levels.WARN)
		end
		local now = api.nvim_buf_get_lines(bufnr, 0, -1, false)
		if api.nvim_buf_get_changedtick(bufnr) ~= tick then
			row = api.nvim_win_get_cursor(0)[1]
		end
		local at, indent = insert_point(now, row)
		local proc, reason = clean_procedure(text, indent, why == true)
		if not proc then
			return vim.notify("AL assist: answer refused — " .. reason, vim.log.levels.WARN)
		end
		local root = require("al.lsp").find_root_upward(api.nvim_buf_get_name(bufnr))
		preview(bufnr, at, insertion(now, at, proc), root, c.check ~= false)
	end)
end

-- description: what the procedure does; prompted for when nil or empty.
function M.write_procedure(description)
	local bufnr = api.nvim_get_current_buf()
	local row = api.nvim_win_get_cursor(0)[1]
	if description and vim.trim(description) ~= "" then
		return write_procedure(bufnr, row, description)
	end
	vim.ui.input({ prompt = "Procedure to write: " }, function(input)
		if input and vim.trim(input) ~= "" then
			write_procedure(bufnr, row, input)
		end
	end)
end

-- Tests only.
M._test = {
	resolve_config = resolve_config,
	object_header = object_header,
	global_vars = global_vars,
	signatures = signatures,
	explain_context = explain_context,
	explain_messages = explain_messages,
	procedure_context = procedure_context,
	write_messages = write_messages,
	clean_procedure = clean_procedure,
	insert_point = insert_point,
	insertion = insertion,
	errors_in = errors_in,
	preview = preview,
	ask = ask,
	previewing = function()
		return _preview ~= nil
	end,
	reset_warned = function()
		_warned = {}
	end,
}

return M
