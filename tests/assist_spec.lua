-- One-shot AI commands: lua/al/ai.lua (shared with ghost) and lua/al/assist.lua.

local api = vim.api
local ai = require("al.ai")
local assist = require("al.assist")
local A = assist._test

local FILE = {
	"namespace Demo.Sales;",
	"",
	"using Microsoft.Sales.Customer;",
	"",
	'codeunit 50100 "Credit Check"',
	"{",
	"    [EventSubscriber(ObjectType::Table, Database::Customer, 'OnAfterInsertEvent', '', false, false)]",
	"    local procedure OnAfterInsertCustomer(var Rec: Record Customer)",
	"    var",
	"        Limit: Decimal;",
	"    begin",
	"        Limit := GetLimit(Rec);",
	"        if Limit = 0 then",
	"            exit;",
	"        Setup.Get();",
	"    end;",
	"",
	"    procedure GetLimit(Customer: Record Customer): Decimal",
	"    begin",
	'        exit(Customer."Credit Limit (LCY)");',
	"    end;",
	"",
	"    var",
	'        Setup: Record "Sales & Receivables Setup";',
	"        Counter: Integer;",
	"}",
}

local function row_of(text)
	for i, l in ipairs(FILE) do
		if l:find(text, 1, true) then
			return i
		end
	end
	error("fixture has no line with " .. text)
end

-- Fake curl: `answer(body, args)` returns the decoded response to send, or a
-- number for a curl exit code. Records every call.
local function with_curl(answer, fn)
	local saved = { js = vim.fn.jobstart, send = vim.fn.chansend, close = vim.fn.chanclose }
	local calls = {}
	vim.fn.jobstart = function(args, opts)
		local body
		for i, a in ipairs(args) do
			if a == "-d" then
				body = vim.fn.json_decode(args[i + 1])
			end
		end
		local call = { args = args, body = body, stdin = {} }
		calls[#calls + 1] = call
		local r = answer(body, args)
		if type(r) == "number" then
			opts.on_exit(nil, r)
		else
			opts.on_stdout(nil, { type(r) == "string" and r or vim.fn.json_encode(r) })
			opts.on_exit(nil, 0)
		end
		return 7000 + #calls
	end
	vim.fn.chansend = function(job, data)
		table.insert(calls[job - 7000].stdin, data)
		return #data
	end
	vim.fn.chanclose = function()
		return 0
	end
	local ok, err = xpcall(fn, debug.traceback, calls)
	vim.fn.jobstart, vim.fn.chansend, vim.fn.chanclose = saved.js, saved.send, saved.close
	if not ok then
		error(err, 0)
	end
end

local function with_config(t, fn)
	local al = require("al")
	local saved = al.config
	al.config = vim.tbl_deep_extend("force", vim.deepcopy(al.defaults), t)
	local ok, err = xpcall(fn, debug.traceback)
	al.config = saved
	if not ok then
		error(err, 0)
	end
end

local function chat_answer(text, finish)
	return { choices = { { message = { content = text }, finish_reason = finish or "stop" } } }
end

describe("ai: shared request builder", function()
	local base = { endpoint = "http://localhost:8081", max_tokens = 500, temperature = 0.2, model = "m" }

	it("sends the given system and user text on the chat backend", function()
		local r = ai.build_request(vim.tbl_extend("force", base, { backend = "chat" }), nil, nil, {
			chat = { system = "SYS", user = "USER" },
		})
		eq("http://localhost:8081/v1/chat/completions", r.url)
		eq({ { role = "system", content = "SYS" }, { role = "user", content = "USER" } }, r.body.messages)
		eq(500, r.body.max_tokens)
	end)

	it("sends the given system and user text on the anthropic backend", function()
		local r = ai.build_request(vim.tbl_extend("force", base, { backend = "anthropic" }), nil, nil, {
			chat = { system = "SYS", user = "USER" },
		})
		eq("SYS", r.body.system)
		eq({ { role = "user", content = "USER" } }, r.body.messages)
	end)

	it("keeps the cursor prompt when no conversation is given", function()
		local r = ai.build_request(vim.tbl_extend("force", base, { backend = "chat" }), "PRE", "SUF")
		eq("PRE<CURSOR>SUF", r.body.messages[2].content)
		ok(r.body.messages[1].content:find("code completion engine", 1, true))
	end)

	it("refuses a conversation on a completion-only backend", function()
		for _, b in ipairs({ "llamacpp", "ollama", "fim" }) do
			local r, err = ai.build_request(vim.tbl_extend("force", base, { backend = b }), nil, nil, {
				chat = { system = "S", user = "U" },
				who = "assist",
			})
			eq(nil, r, b)
			ok(err:find('assist.backend = "chat"', 1, true), err)
		end
	end)

	it("merges extra into a conversation request", function()
		local r = ai.build_request(
			vim.tbl_extend("force", base, { backend = "chat", extra = { chat_template_kwargs = { enable_thinking = false } } }),
			nil,
			nil,
			{ chat = { system = "S", user = "U" } }
		)
		eq(false, r.body.chat_template_kwargs.enable_thinking)
	end)

	it("keeps a Markdown fence in a prose answer, drops it from a code answer", function()
		local resp = chat_answer("```al\nX := 1;\n```")
		eq("X := 1;", (ai.parse_response("chat", resp)))
		eq("```al\nX := 1;\n```", (ai.parse_response("chat", resp, { raw = true })))
	end)

	it("reads the error text of each server shape", function()
		eq("model not found", ai.error_message({ error = { message = "model not found", type = "x" } }))
		eq("no such model", ai.error_message({ error = "no such model" }))
		eq(nil, ai.error_message(chat_answer("hi")))
		eq(nil, ai.error_message({ error = vim.NIL, content = "x" }))
	end)
end)

describe("assist: config", function()
	local ghost = {
		backend = "llamacpp",
		endpoint = "http://127.0.0.1:8081",
		path = "/infill",
		model = "qwen",
		max_tokens = 80,
		timeout_s = 8,
		temperature = 0.1,
		extra = { chat_template_kwargs = { enable_thinking = false } },
	}

	it("uses the ghost server through its chat route", function()
		local c = A.resolve_config(ghost, {})
		eq("chat", c.backend)
		eq("http://127.0.0.1:8081", c.endpoint)
		eq("qwen", c.model)
		eq(nil, c.path, "ghost's /infill path was inherited for the chat route")
		eq(false, c.extra.chat_template_kwargs.enable_thinking)
		local r = ai.build_request(c, nil, nil, { chat = { system = "S", user = "U" } })
		eq("http://127.0.0.1:8081/v1/chat/completions", r.url)
	end)

	it("does not inherit ghost's token limit and timeout", function()
		local c = A.resolve_config(ghost, {})
		eq(1024, c.max_tokens)
		eq(90, c.timeout_s)
		eq(300, A.resolve_config(ghost, { max_tokens = 300 }).max_tokens)
	end)

	it("lets assist name another model and server", function()
		local c = A.resolve_config(ghost, {
			backend = "anthropic",
			endpoint = "https://api.anthropic.com",
			model = "claude-sonnet-5-5",
			api_key_env = "ANTHROPIC_API_KEY",
		})
		eq({ "anthropic", "https://api.anthropic.com", "claude-sonnet-5-5", "ANTHROPIC_API_KEY" }, { c.backend, c.endpoint, c.model, c.api_key_env })
	end)

	it("keeps an inherited path when the ghost backend is already chat", function()
		local c = A.resolve_config({ backend = "chat", endpoint = "https://x.example", path = "/api/chat" }, {})
		eq("/api/chat", c.path)
	end)

	it("refuses a completion-only backend with the setting to change", function()
		local c, err = A.resolve_config({ backend = "fim", endpoint = "https://codestral.mistral.ai" }, {})
		eq(nil, c)
		ok(err:find('backend = "chat"', 1, true), err)
		c, err = A.resolve_config(ghost, { backend = "llamacpp" })
		eq(nil, c)
		ok(err:find("completes code only", 1, true), err)
		c, err = A.resolve_config(ghost, { backend = "nope" })
		eq(nil, c)
		ok(err:find("unknown backend", 1, true), err)
	end)
end)

describe("assist: context", function()
	it("finds the object header below namespace and using lines", function()
		eq('codeunit 50100 "Credit Check"', (A.object_header(FILE)))
		eq(nil, (A.object_header({ "namespace X;", "", "using Y;" })))
	end)

	it("takes the object's globals, not a procedure's locals", function()
		eq({ "    var", '        Setup: Record "Sales & Receivables Setup";', "        Counter: Integer;" }, A.global_vars(FILE))
	end)

	it("takes globals declared above the first procedure", function()
		local lines = {
			"codeunit 1 X",
			"{",
			"    var",
			"        G: Integer;",
			"",
			"    procedure P()",
			"    var",
			"        L: Integer;",
			"    begin",
			"    end;",
			"}",
		}
		eq({ "    var", "        G: Integer;" }, A.global_vars(lines))
	end)

	it("lists every procedure header", function()
		eq({
			"local procedure OnAfterInsertCustomer(var Rec: Record Customer)",
			"procedure GetLimit(Customer: Record Customer): Decimal",
		}, A.signatures(FILE))
	end)

	it("explains the procedure under the cursor with its attribute", function()
		local ctx = A.explain_context(FILE, row_of("Limit := GetLimit"))
		eq(FILE[row_of("[EventSubscriber")], ctx.code[1])
		eq("    end;", ctx.code[#ctx.code])
		eq(10, #ctx.code)
		eq("local procedure OnAfterInsertCustomer(var Rec: Record Customer)", ctx.what)
		eq(nil, ctx.proc)
	end)

	it("gives a selection inside a procedure that procedure's header and locals", function()
		local s, e = row_of("if Limit = 0"), row_of("exit;")
		local ctx = A.explain_context(FILE, 1, s, e)
		eq({ FILE[s], FILE[e] }, ctx.code)
		eq({
			"    local procedure OnAfterInsertCustomer(var Rec: Record Customer)",
			"    var",
			"        Limit: Decimal;",
		}, ctx.proc)
		-- A selection of the whole procedure carries its own header.
		ctx = A.explain_context(FILE, 1, row_of("procedure GetLimit"), row_of("procedure GetLimit") + 3)
		eq(nil, ctx.proc)
	end)

	it("refuses a cursor outside every procedure", function()
		local ctx, err = A.explain_context(FILE, row_of("Counter: Integer"))
		eq(nil, ctx)
		ok(err:find("not in a procedure", 1, true), err)
		ctx = A.explain_context(FILE, row_of("codeunit 50100"))
		eq(nil, ctx)
	end)

	it("puts header, globals and code into the explain prompt", function()
		local m = A.explain_messages(A.explain_context(FILE, row_of("exit(Customer")))
		ok(m.user:find('codeunit 50100 "Credit Check"', 1, true))
		ok(m.user:find("Counter: Integer;", 1, true))
		ok(m.user:find('exit(Customer."Credit Limit (LCY)");', 1, true))
		ok(not m.user:find("OnAfterInsertCustomer", 1, true), "another procedure's code was sent")
		ok(m.system:find("Markdown", 1, true))
	end)

	it("puts signatures and the description into the write prompt, no bodies", function()
		local m = A.write_messages(A.procedure_context(FILE), "  count the customers  ")
		ok(m.user:find("procedure GetLimit(Customer: Record Customer): Decimal", 1, true))
		ok(m.user:find("Setup: Record", 1, true))
		ok(m.user:find("count the customers$"))
		ok(not m.user:find("Limit := GetLimit", 1, true), "a procedure body was sent")
		ok(m.system:find("exactly one AL procedure", 1, true))
	end)
end)

describe("assist: generated procedure", function()
	local good = "local procedure CountCustomers(): Integer\nvar\n    Customer: Record Customer;\nbegin\n    exit(Customer.Count());\nend;"

	it("accepts one procedure and indents it as a member", function()
		eq({
			"    local procedure CountCustomers(): Integer",
			"    var",
			"        Customer: Record Customer;",
			"    begin",
			"        exit(Customer.Count());",
			"    end;",
		}, A.clean_procedure(good, "    "))
	end)

	it("removes a Markdown fence, also with prose around it", function()
		local want = A.clean_procedure(good, "    ")
		eq(want, A.clean_procedure("```al\n" .. good .. "\n```", "    "))
		eq(want, A.clean_procedure("Here it is:\n\n```al\n" .. good .. "\n```\nIt counts.", "    "))
		eq(want, A.clean_procedure(good:gsub("\n", "\r\n"), "    "))
	end)

	it("re-indents an answer that came indented", function()
		local indented = ("\n" .. good):gsub("\n", "\n        "):sub(2)
		eq(A.clean_procedure(good, "    "), A.clean_procedure(indented, "    "))
	end)

	it("keeps an attribute line and quoted names that hold keywords", function()
		local p = A.clean_procedure(
			'[TryFunction]\nprocedure Check(var Rec: Record "Begin End Setup")\nbegin\n    Rec.TestField("End Date");\n    Message(\'procedure end;\');\nend;',
			"  "
		)
		eq("  [TryFunction]", p[1])
		eq(6, #p)
	end)

	it("refuses anything that is not exactly one closed procedure", function()
		local function why(text, truncated)
			local p, reason = A.clean_procedure(text, "    ", truncated)
			eq(nil, p)
			return reason
		end
		ok(why("Sure! Use Customer.Count()."):find("does not start with a procedure header", 1, true))
		ok(why(good .. "\n\n" .. good):find("2 procedures", 1, true))
		ok(why("trigger OnRun()\nbegin\nend;"):find("procedure header", 1, true))
		ok(why("procedure A()\nbegin\n    if X then begin\n        Y();\nend;"):find("not balanced", 1, true))
		ok(why("procedure A()\nbegin\n    Y();\nend;\nend;"):find("not balanced", 1, true))
		ok(why("procedure A()\nbegin\n    Y();"):find("does not end with", 1, true))
		ok(why(good, true):find("max_tokens", 1, true))
		ok(why(""):find("no answer", 1, true))
		ok(why(nil):find("no answer", 1, true))
	end)
end)

describe("assist: insert point", function()
	it("is the end of the procedure at the cursor", function()
		local at, indent = A.insert_point(FILE, row_of("Limit := GetLimit"))
		eq(row_of("Setup.Get();") + 1, at)
		eq("    ", indent)
	end)

	it("is before the trailing global var block when no procedure is above", function()
		local lines = {
			"codeunit 1 X",
			"{",
			"",
			"    var",
			"        G: Integer;",
			"}",
		}
		eq(2, (A.insert_point(lines, 1)))
		eq({ "", "    procedure P()", "" }, A.insertion(lines, 3, { "    procedure P()" }))
	end)

	it("is before the closing brace of an object without members", function()
		local lines = { "codeunit 1 X", "{", "    Access = Internal;", "}" }
		local at, indent = A.insert_point(lines, 2)
		eq(3, at)
		eq("    ", indent)
		eq({ "", "P" }, A.insertion(lines, at, { "P" }))
	end)
end)

describe("assist: preview", function()
	local function buffer()
		vim.cmd("enew!")
		api.nvim_buf_set_lines(0, 0, -1, false, FILE)
		vim.bo.modified = false
		return api.nvim_get_current_buf()
	end
	local INS = { "", "    procedure New()", "    begin", "    end;" }

	it("shows the procedure without changing the buffer, and discards", function()
		local buf = buffer()
		local at = row_of("Setup.Get();") + 1
		A.preview(buf, at, INS, nil, false)
		eq(true, A.previewing())
		eq(FILE, api.nvim_buf_get_lines(buf, 0, -1, false))
		eq(false, vim.bo[buf].modified)
		local marks = api.nvim_buf_get_extmarks(buf, api.nvim_create_namespace("al_assist"), 0, -1, { details = true })
		eq(at - 1, marks[1][2])
		eq("    procedure New()", marks[1][4].virt_lines[2][1][1])
		ok(vim.fn.maparg("<M-l>", "n") ~= "", "no accept key while the preview is up")

		eq(true, assist.discard())
		eq(false, A.previewing())
		eq(FILE, api.nvim_buf_get_lines(buf, 0, -1, false))
		eq("", vim.fn.maparg("<M-l>", "n"), "the accept key outlived the preview")
		eq(0, #api.nvim_buf_get_extmarks(buf, api.nvim_create_namespace("al_assist"), 0, -1, {}))
		eq(false, assist.accept(), "accept inserted after a discard")
	end)

	it("inserts after the enclosing procedure on accept", function()
		local buf = buffer()
		local at = row_of("Setup.Get();") + 1
		A.preview(buf, at, INS, nil, false)
		eq(true, assist.accept())
		local now = api.nvim_buf_get_lines(buf, 0, -1, false)
		eq(#FILE + 4, #now)
		eq({ "    end;", "", "    procedure New()", "    begin", "    end;", "" }, vim.list_slice(now, at, at + 5))
		eq("    procedure GetLimit(Customer: Record Customer): Decimal", now[at + 6])
		eq(false, A.previewing())
		eq(at + 2, api.nvim_win_get_cursor(0)[1])
	end)

	it("gives a user's own buffer map of the accept key back", function()
		local buf = buffer()
		vim.keymap.set("n", "<M-l>", "<cmd>echo 'mine'<CR>", { buffer = buf })
		A.preview(buf, 10, INS, nil, false)
		assist.discard()
		ok(vim.fn.maparg("<M-l>", "n"):find("mine", 1, true), "the user's <M-l> map was lost")
	end)

	it("discards when the text changes under the preview", function()
		local buf = buffer()
		A.preview(buf, 10, INS, nil, false)
		api.nvim_buf_set_lines(buf, 0, 1, false, { "namespace Other;" })
		api.nvim_exec_autocmds("TextChanged", { buffer = buf })
		eq(false, A.previewing())
	end)
end)

describe("assist: request", function()
	local CHAT = { backend = "chat", endpoint = "http://127.0.0.1:8081", model = "m", max_tokens = 100, timeout_s = 5 }

	local function run(c, answer)
		local got
		with_curl(answer, function(calls)
			A.ask(c, { system = "S", user = "U" }, nil, function(text, why)
				got = { text = text, why = why, calls = calls }
			end)
			vim.wait(500, function()
				return got ~= nil
			end, 5)
		end)
		return got
	end

	it("returns the answer text", function()
		local got = run(CHAT, function()
			return chat_answer("procedure A()\nbegin\nend;")
		end)
		eq("procedure A()\nbegin\nend;", got.text)
		eq(false, got.why)
	end)

	it("reports the server's error text", function()
		local got = run(CHAT, function()
			return { error = { message = "model 'm' not found" } }
		end)
		eq(nil, got.text)
		ok(got.why:find("model 'm' not found", 1, true), got.why)
	end)

	it("reports a timeout, a curl failure and a non-JSON answer", function()
		ok(run(CHAT, function()
			return 28
		end).why:find("in 5 s", 1, true))
		ok(run(CHAT, function()
			return 7
		end).why:find("exit 7", 1, true))
		ok(run(CHAT, function()
			return "<html>502</html>"
		end).why:find("not JSON", 1, true))
	end)

	it("names the cause when a reasoning model spends every token", function()
		local got = run(CHAT, function()
			return chat_answer("", "length")
		end)
		eq(nil, got.text)
		ok(got.why:find("assist.extra", 1, true), got.why)
	end)

	it("sends the API key on stdin, never in the arguments", function()
		vim.env.ALNVIM_TEST_KEY = "sk-secret-123"
		local got = run(vim.tbl_extend("force", CHAT, { api_key_env = "ALNVIM_TEST_KEY" }), function()
			return chat_answer("ok")
		end)
		vim.env.ALNVIM_TEST_KEY = nil
		local call = got.calls[1]
		ok(not table.concat(call.args, " "):find("sk-secret-123", 1, true), "the key is on the command line")
		eq("Authorization: Bearer sk-secret-123\n", call.stdin[1])
	end)
end)

describe("assist: commands", function()
	local function buffer()
		vim.cmd("enew!")
		api.nvim_buf_set_lines(0, 0, -1, false, FILE)
		vim.bo.modified = false
		return api.nvim_get_current_buf(), api.nvim_get_current_win()
	end
	local GHOST = { ghost = { backend = "llamacpp", endpoint = "http://127.0.0.1:8081", model = "m" } }

	local function view_text()
		local sink = require("al.host").output({ id = "alnvim.explain" })
		return table.concat(api.nvim_buf_get_lines(sink.buf, 0, -1, false), "\n"), sink
	end

	it(":ALExplain fills the view and leaves the buffer alone", function()
		with_config(GHOST, function()
			local buf, win = buffer()
			api.nvim_win_set_cursor(win, { row_of("exit(Customer"), 0 })
			local sink
			with_curl(function(body)
				ok(body.messages[2].content:find("procedure GetLimit", 1, true), "the procedure was not sent")
				return chat_answer("Returns the customer's **credit limit**.\n\n```al\nexit(X);\n```")
			end, function(calls)
				assist.explain()
				local text
				ok(vim.wait(500, function()
					text, sink = view_text()
					return text:find("credit limit", 1, true) ~= nil
				end, 5), "the answer did not reach the view: " .. tostring(text))
				eq(1, #calls)
				ok(calls[1].args[5]:find("/v1/chat/completions", 1, true), calls[1].args[5])
				ok(text:find("# procedure GetLimit", 1, true), text)
				ok(text:find("```al", 1, true), "the Markdown fence of the explanation was stripped")
			end)
			eq(FILE, api.nvim_buf_get_lines(buf, 0, -1, false))
			eq(false, vim.bo[buf].modified)
			sink:close()
			api.nvim_set_current_win(win)
		end)
	end)

	it(":ALExplain with a range sends only those lines as the code", function()
		with_config(GHOST, function()
			local _, win = buffer()
			local s, e = row_of("if Limit = 0"), row_of("exit;")
			local sent
			with_curl(function(body)
				sent = body.messages[2].content
				-- An answer that is one fenced block: a code answer loses the fence,
				-- an explanation is Markdown and keeps it.
				return chat_answer("```text\nStops when no limit is set.\n```")
			end, function()
				assist.explain({ range = { s, e } })
				vim.wait(500, function()
					return (view_text()):find("Stops when", 1, true) ~= nil
				end, 5)
			end)
			ok(sent:find("Explain this code:\n```al\n        if Limit = 0 then\n            exit;\n```", 1, true), sent)
			ok(not sent:find("Setup.Get", 1, true), "lines outside the selection were sent")
			ok((view_text()):find("```text", 1, true), "the fence of an explanation was stripped")
			local _, sink = view_text()
			sink:close()
			api.nvim_set_current_win(win)
		end)
	end)

	it(":ALExplain refuses a completion-only backend without a request", function()
		with_config({ ghost = { backend = "fim", endpoint = "https://codestral.mistral.ai", model = "c" } }, function()
			buffer()
			local saved, msgs = vim.notify, {}
			vim.notify = function(m)
				msgs[#msgs + 1] = m
			end
			with_curl(function()
				return chat_answer("x")
			end, function(calls)
				assist.explain()
				eq(0, #calls)
			end)
			vim.notify = saved
			ok(msgs[1] and msgs[1]:find('backend = "chat"', 1, true), vim.inspect(msgs))
		end)
	end)

	it(":ALWriteProcedure previews a valid answer and refuses a bad one", function()
		with_config(vim.tbl_deep_extend("force", GHOST, { assist = { check = false } }), function()
			local buf, win = buffer()
			api.nvim_win_set_cursor(win, { row_of("Limit := GetLimit"), 0 })
			local saved, msgs = vim.notify, {}
			vim.notify = function(m)
				msgs[#msgs + 1] = m
			end
			local ok_run, err = pcall(function()
				with_curl(function(body)
					ok(body.messages[2].content:find("count customers$"), body.messages[2].content)
					return chat_answer("```al\nlocal procedure CountCustomers(): Integer\nbegin\n    exit(1);\nend;\n```")
				end, function()
					assist.write_procedure("count customers")
					ok(vim.wait(500, A.previewing, 5), "no preview for a valid procedure: " .. vim.inspect(msgs))
				end)
				eq(FILE, api.nvim_buf_get_lines(buf, 0, -1, false), "the buffer changed before accept")
				eq(true, assist.accept())
				local now = api.nvim_buf_get_lines(buf, 0, -1, false)
				local at = row_of("Setup.Get();") + 1
				eq("    local procedure CountCustomers(): Integer", now[at + 2])
				eq("    end;", now[at + 5])

				api.nvim_buf_set_lines(buf, 0, -1, false, FILE)
				msgs = {}
				with_curl(function()
					return chat_answer("You can call Customer.Count() directly.")
				end, function()
					assist.write_procedure("count customers")
					vim.wait(300, function()
						return #msgs >= 2
					end, 5)
				end)
				eq(false, A.previewing(), "prose was offered as a procedure")
				ok(msgs[#msgs]:find("answer refused", 1, true), vim.inspect(msgs))
			end)
			vim.notify = saved
			ok(ok_run, err)
		end)
	end)

	it("warns once per host when the code leaves the machine", function()
		with_config({ ghost = { backend = "chat", endpoint = "https://api.example.com", model = "m" } }, function()
			local _, win = buffer()
			api.nvim_win_set_cursor(win, { row_of("exit(Customer"), 0 })
			A.reset_warned()
			local saved, warns = vim.notify, 0
			vim.notify = function(m)
				if m:find("is sent to api.example.com", 1, true) then
					warns = warns + 1
				end
			end
			local ok_run, err = pcall(with_curl, function()
				return chat_answer("x")
			end, function()
				assist.explain()
				api.nvim_set_current_win(win)
				assist.explain()
			end)
			vim.notify = saved
			ok(ok_run, err)
			eq(1, warns)
			local _, sink = view_text()
			sink:close()
			api.nvim_set_current_win(win)
		end)
	end)
end)

describe("compile: analyze_soon callback", function()
	it("hands on_done to the pass it starts", function()
		local compile = require("al.compile")
		local saved = compile.analyze_diagnostics
		local seen = {}
		compile.analyze_diagnostics = function(root, on_done)
			seen[#seen + 1] = { root = root, on_done = on_done }
		end
		local cb = function() end
		compile.analyze_soon("/tmp/AI-TEMP/assist-root", 5, cb)
		vim.wait(300, function()
			return #seen > 0
		end, 5)
		compile.analyze_diagnostics = saved
		eq(1, #seen)
		eq("/tmp/AI-TEMP/assist-root", seen[1].root)
		eq(cb, seen[1].on_done)
	end)

	it("counts the errors in the file and in the project", function()
		local f = vim.fs.normalize(vim.fn.fnamemodify("/tmp/AI-TEMP/a/X.al", ":p"))
		eq({ 1, 2 }, { A.errors_in({
			{ type = "E", filename = f },
			{ type = "W", filename = f },
			{ type = "E", filename = "/tmp/AI-TEMP/a/Y.al" },
		}, f) })
	end)
end)
