-- One-shot model requests shared by ghost.lua (inline completions) and
-- assist.lua (:ALExplain, :ALWriteProcedure): request building per backend,
-- response parsing, and the curl call. No agent, no tools, no conversation.

local M = {}

-- ── Text helpers ──────────────────────────────────────────────────────────────

-- Blank single-quoted literals, double-quoted identifiers and // comments, so
-- that "Begin Date" or 'end;' never count as block keywords.
function M.mask_code(line)
	local out = line:gsub("'[^']*'", function(s)
		return string.rep(" ", #s)
	end)
	out = out:gsub('"[^"]*"', function(s)
		return string.rep(" ", #s)
	end)
	return (out:gsub("//.*$", ""))
end

-- True when every begin/case in `lines` is closed by an end inside `lines`,
-- and no end closes a block that opened before them.
function M.blocks_balanced(lines)
	local depth = 0
	for _, line in ipairs(lines) do
		for word in M.mask_code(line):lower():gmatch("[%a_][%w_]*") do
			if word == "begin" or word == "case" then
				depth = depth + 1
			elseif word == "end" then
				depth = depth - 1
				if depth < 0 then
					return false
				end
			end
		end
	end
	return depth == 0
end

-- Chat models sometimes wrap code in a Markdown fence or an inline code span
-- despite the prompt. AL has no backticks, so a whole-answer span is markup.
function M.strip_fence(s)
	local inner = s:match("^%s*```[%w_%-]*\n(.-)\n?```%s*$") or s:match("^%s*`([^`\n]*)`%s*$")
	return inner or s
end

-- The host of a non-local endpoint, or nil for this machine.
function M.remote_host(endpoint)
	local rest = (endpoint or ""):match("^%a[%w+.-]*://(.*)$") or ""
	local host = rest:match("^%[([^%]]*)%]") or rest:match("^([^/:]*)") or ""
	if host == "" or host == "localhost" or host:match("%.localhost$") or host:match("^127%.") or host == "::1" then
		return nil
	end
	return host
end

-- ── Backends ──────────────────────────────────────────────────────────────────

-- Default request path per backend; `path` in the config overrides it.
M.PATHS = {
	llamacpp = "/infill",
	ollama = "/api/generate",
	fim = "/v1/fim/completions",
	chat = "/v1/chat/completions",
	anthropic = "/v1/messages",
}

-- Backends that take a system prompt and a user message.
M.CHAT_BACKENDS = { chat = true, anthropic = true }

local CURSOR = "<CURSOR>"

local function fim_system(max_lines)
	return table.concat({
		"You are a code completion engine for Microsoft Dynamics 365 Business Central AL.",
		"The user message is an AL file with the marker " .. CURSOR .. " at the cursor.",
		"Reply with only the text to insert at the marker: no explanation, no Markdown fences,",
		"and no text that is already before or after the marker.",
		("Write at most %d line(s). Reply with nothing when no completion fits."):format(max_lines),
	}, " ")
end

-- Stop strings for the FIM backends: the end of the line for one line, a blank
-- line otherwise. With "\n\n" for one line the model wrote past the line end on
-- nearly every request and nothing was shown.
local function stops(max_lines)
	return max_lines > 1 and { "\n\n" } or { "\n" }
end

-- { url, body, headers } for one request. headers carry the API key and go to
-- curl on stdin, never on the command line (visible to every user in ps).
--   prefix, suffix  text around the cursor (fill-in-the-middle)
--   opts.chat       { system, user }: send this conversation instead of the
--                   fill-in-the-middle prompt. Chat backends only.
--   opts.who        name in error messages (default "ghost")
function M.build_request(c, prefix, suffix, opts)
	opts = opts or {}
	local who = opts.who or "ghost"
	local backend = c.backend or "llamacpp"
	local base = M.PATHS[backend]
	if not base then
		return nil, ("unknown %s backend %q"):format(who, tostring(backend))
	end
	local chat = opts.chat
	if chat and not M.CHAT_BACKENDS[backend] then
		return nil, ('%s: backend %q completes code only; set %s.backend = "chat" or "anthropic"'):format(
			who,
			backend,
			who
		)
	end
	local url = c.endpoint:gsub("/+$", "") .. (c.path or base)
	local n = math.max(1, tonumber(c.max_lines) or 1)
	local headers = {}
	local key = c.api_key_env and vim.env[c.api_key_env]
	if c.api_key_env and (not key or key == "") then
		return nil, ("%s: environment variable %s is not set"):format(who, c.api_key_env)
	end
	local system = chat and chat.system or fim_system(n)
	local user = chat and chat.user or ((prefix or "") .. CURSOR .. (suffix or ""))
	local body
	if backend == "llamacpp" then
		body = {
			input_prefix = prefix,
			input_suffix = suffix,
			n_predict = c.max_tokens,
			temperature = c.temperature,
			stop = stops(n),
			stream = false,
			model = c.model,
		}
	elseif backend == "ollama" then
		body = {
			model = c.model,
			prompt = prefix,
			suffix = suffix,
			stream = false,
			options = { num_predict = c.max_tokens, temperature = c.temperature, stop = stops(n) },
		}
	elseif backend == "fim" then
		body = {
			model = c.model,
			prompt = prefix,
			suffix = suffix,
			max_tokens = c.max_tokens,
			temperature = c.temperature,
			stop = stops(n),
		}
	elseif backend == "chat" then
		body = {
			model = c.model,
			max_tokens = c.max_tokens,
			temperature = c.temperature,
			messages = {
				{ role = "system", content = system },
				{ role = "user", content = user },
			},
		}
	else -- anthropic
		body = {
			model = c.model,
			max_tokens = c.max_tokens,
			temperature = c.temperature,
			system = system,
			messages = { { role = "user", content = user } },
		}
		headers[#headers + 1] = "anthropic-version: 2023-06-01"
		if key then
			headers[#headers + 1] = "x-api-key: " .. key
		end
	end
	-- Server-specific fields, e.g. { chat_template_kwargs = { enable_thinking = false } }
	-- for a llama.cpp reasoning model: it spends max_tokens thinking otherwise.
	if type(c.extra) == "table" then
		body = vim.tbl_deep_extend("force", body, c.extra)
	end
	if key and backend ~= "anthropic" then
		headers[#headers + 1] = "Authorization: Bearer " .. key
	end
	return { url = url, body = body, headers = headers }
end

-- The answer text in a decoded response (or nil), and whether the server
-- stopped at the token limit. opts.raw keeps a whole-answer Markdown fence
-- (prose answers are Markdown; code answers lose it).
function M.parse_response(backend, resp, opts)
	if type(resp) ~= "table" then
		return nil
	end
	backend = backend or "llamacpp"
	local text, truncated
	if backend == "llamacpp" then
		text = resp.content
		truncated = resp.stop_type == "limit" or resp.truncated == true
	elseif backend == "ollama" then
		text = resp.response
		truncated = resp.done_reason == "length"
	elseif backend == "anthropic" then
		local block = type(resp.content) == "table" and resp.content[1]
		text = type(block) == "table" and block.text or nil
		truncated = resp.stop_reason == "max_tokens"
	else -- fim, chat: OpenAI shapes. Mistral FIM answers like chat; DeepSeek FIM like completions.
		local choice = type(resp.choices) == "table" and resp.choices[1]
		if type(choice) == "table" then
			text = type(choice.message) == "table" and choice.message.content or choice.text
			truncated = choice.finish_reason == "length"
		end
	end
	if type(text) ~= "string" then
		return nil
	end
	if (backend == "chat" or backend == "anthropic") and not (opts and opts.raw) then
		text = M.strip_fence(text)
	end
	return text, truncated == true
end

-- The error text of a decoded response that carries one, else nil. OpenAI,
-- llama.cpp and Anthropic all answer { error = { message = … } }; Ollama
-- answers { error = "…" }.
function M.error_message(resp)
	if type(resp) ~= "table" or resp.error == nil or resp.error == vim.NIL then
		return nil
	end
	local e = resp.error
	if type(e) == "table" then
		return type(e.message) == "string" and e.message or vim.inspect(e)
	end
	return tostring(e)
end

-- ── Transport ─────────────────────────────────────────────────────────────────

-- POST req (from build_request) with curl. on_done(code, out) runs scheduled,
-- once, with curl's exit code and the whole response body. Returns the job id
-- (jobstop cancels; on_done still runs, with a non-zero code) or nil.
function M.post(c, req, on_done)
	local args = { "curl", "-s", "-X", "POST" }
	if c.insecure then
		table.insert(args, "-k")
	end -- self-signed/local-CA HTTPS
	vim.list_extend(args, {
		req.url,
		"-H",
		"Content-Type: application/json",
		"-d",
		vim.fn.json_encode(req.body),
		"--max-time",
		tostring(c.timeout_s),
	})
	if #req.headers > 0 then
		vim.list_extend(args, { "-H", "@-" })
	end

	local out = {}
	local job = vim.fn.jobstart(args, {
		stdout_buffered = true,
		on_stdout = function(_, data)
			for _, chunk in ipairs(data) do
				if chunk ~= "" then
					out[#out + 1] = chunk
				end
			end
		end,
		on_exit = function(_, code)
			vim.schedule(function()
				on_done(code, table.concat(out))
			end)
		end,
	})
	if not job or job <= 0 then
		return nil
	end
	if #req.headers > 0 then
		vim.fn.chansend(job, table.concat(req.headers, "\n") .. "\n")
	end
	pcall(vim.fn.chanclose, job, "stdin")
	return job
end

return M
