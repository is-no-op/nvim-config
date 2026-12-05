-- Deterministic tests for tool output sizing (report item 3): measured chars/token ratios and the server's
-- own counts (lib/tokens.lua, Context Guard), the token cap on one tool result (codecompanion_guardrails.lua),
-- read_file's 150-line windows and grep_search's capped path:line: text (lib/file_tools.lua, tools/), and
-- stale tool output masking in the request only (lib/mask.lua). Requests go to tests/fake_llama.py, so no
-- model is needed. Run via tests/run.sh, which starts this in a throwaway git repo.
local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra and vim.inspect(extra) or '') end
end
local notes = {}
vim.notify = function(msg, level) table.insert(notes, { msg = tostring(msg), level = level }) end
local function rd(p) local f = io.open(p, 'rb'); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function wf(p, s) vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p'); local f = io.open(p, 'wb'); f:write(s); f:close() end
local root = vim.fn.getcwd()
local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
vim.env.NVIM_LOCAL_TOKEN_LOG = dir .. '/token-calibration.jsonl' -- never the user's own log

-- Fake server.
local port_file, reply_file, log_file = dir .. '/port', dir .. '/reply', dir .. '/requests.log'
wf(reply_file, 'OK')
local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
local port = rd(port_file)
local function requests()
  local out = {}
  for line in (rd(log_file) or ''):gmatch('[^\n]+') do
    local ok, b = pcall(vim.json.decode, line)
    if ok then table.insert(out, b) end
  end
  return out
end

vim.cmd('CodeCompanionChat Toggle')
vim.wait(5000, function() return package.loaded['local_ai.lib.context_guard'] ~= nil and require('codecompanion').last_chat() ~= nil end)
local cc = require('codecompanion')
local tk = require('local_ai.lib.tokens')
local ft = require('local_ai.lib.file_tools')
local mask = require('local_ai.lib.mask')
local cg = require('local_ai.lib.context_guard')
local ps = require('local_ai.lib.plan_store')
local guard = require('config.codecompanion_guardrails')

local ok, err = xpcall(function()
  -- ===========================================================================================
  -- 1. Token-accurate sizing
  check('byte ratios (for byte caps only): HCL 2.46, everything else 1.9 chars/token', tk.RATIO.hcl == 2.46 and tk.RATIO.unknown == 1.9)
  local hcl = 'resource "aws_s3_bucket" "logs" {\n  bucket = "x"\n}\n\nvariable "name" {\n  type = string\n}\n'

  -- The estimate against exact counts. Fixtures: features + real counts of the live check-A samples and
  -- the /review prompts; inline texts below: counted with Gemma 4's vocabulary (equal to /tokenize).
  local fixtures = dofile(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h') .. '/token_fixtures.lua')
  local FKEYS = { 'word', 'long_letter', 'upper', 'digit', 'punct_run', 'space_run', 'newline_run', 'tab', 'non_ascii', 'astral', 'control', 'space_wrap', 'blob_char', 'hex_char', 'tab_extra' }
  local under, over, by_kind = {}, {}, {}
  for _, fx in ipairs(fixtures) do
    local f = {}
    for i, k in ipairs(FKEYS) do f[k] = fx[5][i] end
    local est, real = tk.from_features(f), fx[3]
    if est < real then table.insert(under, { fx[1], est, real }) end
    if real >= 40 and est > 1.25 * real then table.insert(over, { fx[1], est, real }) end
    local b = by_kind[fx[2]] or { est = 0, real = 0 }
    b.est, b.real = b.est + est, b.real + real
    by_kind[fx[2]] = b
  end
  check(('fixtures: no measured sample is underestimated (%d samples)'):format(#fixtures), #fixtures >= 85 and #under == 0, under)
  check('fixtures: none of 40+ tokens is overestimated by more than 1.25x', #over == 0, over)
  local kinds_off = {}
  for k, b in pairs(by_kind) do
    if b.est / b.real < 1.0 or b.est / b.real > 1.15 then kinds_off[k] = b.est / b.real end
  end
  check('fixtures: every kind lands at 1.0-1.15x overall', next(kinds_off) == nil, kinds_off)
  local exact = {
    prose = { ('Review the diff below against the standards. Report only real problems: each finding must quote the line it is about, name the rule, and say why it matters. If nothing is wrong, answer with exactly: No findings.\n'):rep(3), 138 },
    hcl = { hcl:rep(10), 360 },
    diff = { ('diff --git a/main.tf b/main.tf\n--- a/main.tf\n+++ b/main.tf\n@@ -1,6 +1,6 @@\n resource "aws_instance" "web" {\n-  instance_type = "t3.micro"\n+  instance_type = "t3.small"\n   ami           = "ami-0b1a2c3d"\n }\n'):rep(8), 760 },
    lua = { ('local function step(opts)\n  local r = vim.system({ "true" }, { timeout = 5000 }):wait()\n  return r.code == 0 and opts.n + 1 or nil\nend\n'):rep(10), 520 },
    json = { ('{"feature_flags":{"opt_1":{"enabled":true,"rollout":37},"opt_2":{"enabled":false,"rollout":5}}}'):rep(8), 256 },
    crlf_emoji = { ('✅ step one done\r\n🚀 shipped to staging\r\n'):rep(12), 144 },
    dashes = { ('-x\n'):rep(10923), 32769 },
  }
  local lines = {}
  for i = 1, 40 do lines[i] = ('%d\t  tag_%03d = "value-%03d"\n'):format(i, i, i) end
  exact.numbered = { table.concat(lines), 711 }
  local bad = {}
  for name, c in pairs(exact) do
    local q = tk.estimate(c[1]) / c[2]
    if q < 1.0 or q > 1.25 then bad[name] = q end
  end
  check('estimate: prose, HCL, diff, Lua, JSON, CRLF+emoji, numbered lines, a 32 KB diff: 1.0-1.25x the exact count', next(bad) == nil, bad)
  -- Base64 and sha sums are counted as blobs (~1.4 and ~1.1 chars/token), not as words.
  local b64 = 'jOm3p6nWPnRwh0u9yRBRhVEuqGKmL3DQkcJWs2aKBvTg1uI2Ffq8FV2ERw6rBLqcwXJ7fUmV1Yh0eXuFwWq5pzZ8sPc0'
  check('estimate: a base64 blob counts ~1 token per 1.35 chars', tk.estimate(b64) == math.ceil(#b64 * 0.74), tk.estimate(b64))
  local sha = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'
  check('estimate: a sha256 counts ~1 token per 1.1 chars', tk.estimate(sha) == math.ceil(#sha * 0.92), tk.estimate(sha))
  check('estimate: snake_case words with digits are not blobs', tk.features('aws_s3_bucket_versioning_configuration_2026').blob_char == 0)
  check('estimate: = features weighed by WEIGHTS', tk.estimate(hcl) == tk.from_features(tk.features(hcl)))
  check('estimate: kind no longer matters', tk.estimate(hcl, 'hcl') == tk.estimate(hcl, 'unknown') and tk.estimate(hcl) == tk.estimate(hcl, 'hcl'))
  check('estimate: one token per digit (line numbers)', tk.estimate('12345\tx') - tk.estimate('\tx') == 5)
  check('kind: HCL by its top-level blocks', tk.kind(hcl) == 'hcl')
  check('kind: HCL by path even for one line', tk.kind('x = 1', 'envs/prod.tfvars') == 'hcl' and tk.kind('x', 'a/main.tf') == 'hcl')
  check('kind: HCL by its code fence', tk.kind('`main.tf` lines 1-3 of 3:\n```hcl\n1\tlocals {}\n```') == 'hcl')
  check('kind: a diff of .tf files is a diff, not HCL', tk.kind('diff --git a/main.tf b/main.tf\n@@ -1,3 +1,3 @@\n-resource "a" "b" {\n+resource "a" "c" {\n') == 'unknown')
  check('kind: a non-HCL fence is unknown', tk.kind('```json\n{"resource": 1}\n```') == 'unknown')
  check('kind: one HCL-looking line in prose is not enough', tk.kind('the module "x" is fine\nresource "a" is mentioned') == 'unknown')
  check('kind: empty and nil are unknown', tk.kind('') == 'unknown' and tk.kind(nil) == 'unknown')
  check('estimate: 0 for empty/nil', tk.estimate('') == 0 and tk.estimate(nil) == 0)
  check('chars_for: 8,000 tokens = 15,200 bytes unknown, 19,680 HCL', tk.chars_for(8000) == 15200 and tk.chars_for(8000, 'hcl') == 19680)
  check('message: tool call arguments count too', tk.message({ role = 'assistant', content = '', tool_calls = { { id = 'a', ['function'] = { name = 'read_file', arguments = vim.json.encode({ filepath = 'modules/storage/main.tf', start_line = 151, end_line = 300 }) } } } }) >= 20)

  -- Server counts: usage first, llama-server timings when usage is missing.
  local u = tk.server_usage('data: {"choices":[],"usage":{"prompt_tokens":1200,"completion_tokens":34,"total_tokens":1234}}')
  check('server count: usage', u and u.prompt == 1200 and u.completion == 34 and u.total == 1234 and u.source == 'usage', u)
  u = tk.server_usage({ usage = { prompt_tokens = 10, completion_tokens = 5 } })
  check('server count: usage without total_tokens adds them up', u and u.total == 15, u)
  u = tk.server_usage('data: {"choices":[{"delta":{}}],"timings":{"cache_n":30000,"prompt_n":512,"predicted_n":88}}')
  check('server count: timings = cache_n + prompt_n (+ predicted_n for the total)', u and u.prompt == 30512 and u.total == 30600 and u.source == 'timings', u)
  check('server count: nothing for [DONE], empty, garbage or a plain chunk',
    tk.server_usage('data: [DONE]') == nil and tk.server_usage('') == nil and tk.server_usage('data: {nope') == nil
      and tk.server_usage('data: {"choices":[{"delta":{"content":"hi"}}]}') == nil)

  local chat = cc.last_chat()
  local adapters = require('codecompanion.adapters')
  -- Through the plugin's own dispatch (what chat:submit calls for every streamed chunk), not the
  -- handler table: openai_compatible is a flat adapter, so "parse_tokens" maps to the legacy `tokens`.
  local function parse(a, data) return adapters.call_handler(a, 'parse_tokens', { data = data }) end
  check('token count: the llama adapter has the count feature on', chat.adapter.features.tokens == true)
  check('token count: registered under the name call_handler dispatches to', adapters.get_handler(chat.adapter, 'parse_tokens') == chat.adapter.handlers.tokens
    and chat.adapter.handlers.tokens ~= nil)
  chat.adapter._local_ai_usage, chat.adapter._local_ai_sent = nil, { tokens = 900, chars = 1710, messages = 3, masked = 0 }
  local total = parse(chat.adapter, 'data: {"choices":[],"timings":{"cache_n":0,"prompt_n":1100,"predicted_n":20}}')
  check('parse_tokens: falls back to timings (usage missing) and returns the total', total == 1120, total)
  check('parse_tokens: keeps the server count on the adapter', chat.adapter._local_ai_usage and chat.adapter._local_ai_usage.prompt == 1100)
  local logline = vim.json.decode(vim.split(vim.trim(rd(vim.env.NVIM_LOCAL_TOKEN_LOG) or '{}'), '\n')[1])
  check('token log: one line with our estimate and the server prompt count', logline.est_tokens == 900 and logline.server_prompt == 1100 and logline.source == 'timings', logline)
  check('token log: the line names the model, the chat\'s share of the context and the nvim pid (daily chat sizes)',
    type(logline.model) == 'string' and logline.model ~= '' and type(logline.chat_ctx) == 'number' and logline.chat_ctx > 0
    and logline.pid == vim.uv.os_getpid(), logline)
  check('token log: written once per request', parse(chat.adapter, 'data: {"usage":{"prompt_tokens":1100,"completion_tokens":20,"total_tokens":1120}}') == 1120
    and #vim.split(vim.trim(rd(vim.env.NVIM_LOCAL_TOKEN_LOG)), '\n') == 1)
  check('parse_tokens: a content chunk is not a count', parse(chat.adapter, 'data: {"choices":[{"delta":{"content":"x"}}]}') == nil)
  check('parse_tokens: nil and empty data are not a count', parse(chat.adapter, nil) == nil and parse(chat.adapter, '') == nil)

  -- If codecompanion moves openai_compatible to nested handlers (request/response tables), the same
  -- overrides must be registered there. Simulate it: re-resolve the llama adapter while extend() hands
  -- back openai_compatible converted to the nested shape.
  do
    local http = require('codecompanion.adapters.http')
    local real_extend = http.extend
    local to_nested = {
      form_parameters = { 'request', 'build_parameters', { 'params', 'messages' } },
      form_messages = { 'request', 'build_messages', { 'messages' } },
      tokens = { 'response', 'parse_tokens', { 'data' } },
      chat_output = { 'response', 'parse_chat', { 'data', 'tools' } },
      form_tools = { 'request', 'build_tools', { 'tools' } },
      on_exit = { 'lifecycle', 'on_exit', { 'data' } },
    }
    http.extend = function(name, opts)
      if name ~= 'openai_compatible' then return real_extend(name, opts) end
      local a = real_extend(name)
      do
        local h = { lifecycle = {}, request = {}, response = {}, tools = a.handlers.tools }
        for old, new in pairs(to_nested) do
          local fn = a.handlers[old]
          if fn then
            h[new[1]][new[2]] = function(self, args)
              local pos = {}
              for i, k in ipairs(new[3]) do pos[i] = (args or {})[k] end
              return fn(self, unpack(pos, 1, #new[3]))
            end
          end
        end
        a.handlers = h
      end
      return real_extend(a, opts) -- opts deep-merged into the nested base, as a future plugin would do
    end
    local okn, nested = pcall(function()
      local fn = require('codecompanion.config').adapters.http.llama
      return http.resolve(fn)
    end)
    http.extend = real_extend
    check('nested handlers: the llama adapter resolves', okn and nested and nested.handlers, nested)
    if okn and nested then
      check('nested handlers: overrides sit in request/response (no flat leftovers)', type(nested.handlers.response) == 'table' and nested.handlers.response.parse_tokens ~= nil
        and nested.handlers.request.build_messages ~= nil and nested.handlers.tokens == nil and nested.handlers.form_messages == nil)
      nested._local_ai_sent = nil
      check('nested handlers: parse_tokens counts through call_handler', parse(nested, 'data: {"choices":[],"usage":{"prompt_tokens":70,"completion_tokens":5}}') == 75
        and nested._local_ai_usage and nested._local_ai_usage.prompt == 70, nested._local_ai_usage)
      local msgs = adapters.call_handler(nested, 'build_messages', { messages = {
        { role = 'system', content = 'a' }, { role = 'user', content = 'hi' }, { role = 'system', content = 'b' } } })
      check('nested handlers: build_messages still normalizes (one leading system message)', msgs and msgs.messages and msgs.messages[1].role == 'system'
        and #vim.tbl_filter(function(m) return m.role == 'system' end, msgs.messages) == 1 and nested._local_ai_sent ~= nil, msgs)
      local params = adapters.call_handler(nested, 'build_parameters', { params = { model = 'x' }, messages = {} })
      check('nested handlers: build_parameters still pins the chat slot', type(params) == 'table' and params.id_slot == require('local_ai.lib.slots').id('chat'), params)
    end
  end
  vim.env.NVIM_LOCAL_TOKEN_LOG = 'off'
  check('token log: off writes nothing', tk.log_path() == nil)
  vim.env.NVIM_LOCAL_TOKEN_LOG = dir .. '/token-calibration.jsonl'

  -- Context Guard: server count + the estimate for what was added since.
  _G.codecompanion_chat_metadata[chat.bufnr] = vim.tbl_extend('force', _G.codecompanion_chat_metadata[chat.bufnr] or {}, { tokens = 1000 })
  local base_n = #chat.messages
  table.insert(chat.messages, { role = 'llm', content = 'calling a tool' })
  table.insert(chat.messages, { role = 'tool', content = exact.lua[1] })
  check('guard estimate: tool output since the last reply adds its estimate (520 real tokens)', cg.estimate_tokens(chat.bufnr) == 1000 + tk.estimate(exact.lua[1])
    and cg.estimate_tokens(chat.bufnr) >= 1520, cg.estimate_tokens(chat.bufnr))
  chat.messages[#chat.messages].content = hcl:rep(10)
  check('guard estimate: HCL tool output (360 real tokens)', cg.estimate_tokens(chat.bufnr) == 1000 + tk.estimate(hcl:rep(10)) and cg.estimate_tokens(chat.bufnr) >= 1360, cg.estimate_tokens(chat.bufnr))
  chat.messages[#chat.messages].content = string.rep('y', 400000)
  check('guard estimate: one tool result counts at most the 8,000 tokens it is cut to', cg.estimate_tokens(chat.bufnr) == 9000, cg.estimate_tokens(chat.bufnr))
  table.insert(chat.messages, { role = 'user', content = exact.prose[1] })
  check('guard estimate: user text after it adds its estimate', cg.estimate_tokens(chat.bufnr) == 9000 + tk.estimate(exact.prose[1]), cg.estimate_tokens(chat.bufnr))
  table.insert(chat.messages, { role = 'llm', content = 'reply' })
  check('guard estimate: nothing added after the last reply = the server count', cg.estimate_tokens(chat.bufnr) == 1000)
  while #chat.messages > base_n do table.remove(chat.messages) end

  -- Token cap on one tool result (guardrails): 8,000 tokens at the content's ratio, never above 32 KB.
  local cut = guard.sanitize_messages({ { role = 'tool', content = string.rep('d', 40000) } })[1].content
  check('cap: 40 KB of unknown text is cut to 15,200 bytes (8k tokens at 1.9)', cut:sub(1, 15200) == string.rep('d', 15200) and cut:find('truncated: 24800 bytes omitted', 1, true) ~= nil, #cut)
  local hcl_big = hcl:rep(math.ceil(40000 / #hcl))
  cut = guard.sanitize_messages({ { role = 'tool', content = hcl_big } })[1].content
  check('cap: HCL is cut at 19,680 bytes (8k tokens at 2.46)', cut:find('truncated: ' .. (#hcl_big - 19680) .. ' bytes omitted', 1, true) ~= nil, cut:sub(-120))
  local small = string.rep('s', 15000)
  check('cap: a result under the cap is untouched', guard.sanitize_messages({ { role = 'tool', content = small } })[1].content == small)
  local user_big = string.rep('u', 40000)
  check('cap: user messages keep the 64 KB limit', guard.sanitize_messages({ { role = 'user', content = user_big } })[1].content == user_big)
  cut = guard.sanitize_text(string.rep('a', 15199) .. string.rep('é', 9000), 15200) -- byte 15,200 starts an é
  check('cap: never splits a UTF-8 character (backs off to the character boundary)', cut:sub(1, 15200) == string.rep('a', 15199) .. '\n' and cut:find('truncated: 18000 bytes omitted', 1, true) ~= nil, cut:sub(15190, 15260))

  -- ===========================================================================================
  -- 2. read_file windows
  local cfg = require('codecompanion.config').interactions.chat.tools
  check('read_file and grep_search point at nvim-local\'s tools', cfg.read_file.path == 'local_ai.tools.read_file' and cfg.grep_search.path == 'local_ai.tools.grep_search', { cfg.read_file.path, cfg.grep_search.path })
  local rf = require('codecompanion.interactions.chat.tools').resolve(cfg.read_file)
  check('the resolved read_file is the windowed one (1-based, 150 lines)', rf and rf.schema['function'].description:find('1-based', 1, true) ~= nil and rf.schema['function'].description:find('150', 1, true) ~= nil)
  check('CodeCompanion\'s own context editing is off (it would rewrite chat.messages)', require('codecompanion.config').interactions.chat.opts.context_management.enabled == false)

  local function read(args) return ft.read_window(args) end
  local lines = {}
  for i = 1, 412 do lines[i] = ('  attr_%03d = "v%d"'):format(i, i) end
  wf(root .. '/main.tf', table.concat(lines, '\n') .. '\n')
  local r = read({ filepath = 'main.tf' })
  check('default window: lines 1-150 of 412, relative path, hcl fence', r.status == 'success' and r.data:find('^`main.tf` lines 1%-150 of 412:\n```hcl\n1\t  attr_001') ~= nil, r.data:sub(1, 120))
  check('default window: ends with the exact next window', r.data:find('[262 more lines after line 150. Next window: read_file with filepath "main.tf", start_line 151, end_line 300]', 1, true) ~= nil, r.data:sub(-200))
  check('default window: 150 numbered lines, nothing after line 150', select(2, r.data:gsub('\n%d+\t', '')) == 150 and not r.data:find('\n151\t'))
  check('this 150-line HCL window (2,551 tokens exactly, digit-heavy) is estimated at 1.0-1.2x', tk.estimate(r.data) >= 2551 and tk.estimate(r.data) <= 3060, tk.estimate(r.data))
  r = read({ filepath = 'main.tf', start_line = 151, end_line = 300 })
  check('window 151-300', r.data:find('lines 151%-300 of 412') ~= nil and r.data:find('\n151\t  attr_151', 1, true) ~= nil and r.data:find('start_line 301, end_line 412', 1, true) ~= nil, r.data:sub(-160))
  r = read({ filepath = 'main.tf', start_line = 301, end_line = 9999 })
  check('last window: end_line past EOF is clamped and says End of file', r.data:find('lines 301%-412 of 412') ~= nil and r.data:find('[End of file]', 1, true) ~= nil, r.data:sub(-80))
  r = read({ filepath = 'main.tf', start_line = 1, end_line = 1000 })
  check('a range over 150 lines is cut to 150 and says why', r.data:find('lines 1%-150 of 412') ~= nil and r.data:find('One call returns at most 150 lines', 1, true) ~= nil)
  r = read({ filepath = 'main.tf', start_line = 500 })
  check('start past EOF: an error that gives the line count and the last window', r.status == 'error' and r.data:find('has 412 lines; start_line 500 is past the end', 1, true) ~= nil and r.data:find('start_line 263, end_line 412', 1, true) ~= nil, r.data)
  r = read({ filepath = 'main.tf', start_line = 20, end_line = 10 })
  check('end before start is an error', r.status == 'error' and r.data:find('end_line 10 comes before start_line 20', 1, true) ~= nil, r.data)
  r = read({ filepath = 'main.tf', start_line = 0 })
  check('start_line 0 (zero-based habit) reads from line 1', r.data:find('lines 1%-150 of 412') ~= nil)
  r = read({ filepath = 'main.tf', start_line = -5, end_line = -1 })
  check('negative bounds mean the default window', r.data:find('lines 1%-150 of 412') ~= nil)
  r = read({ filepath = 'main.tf', start_line = '10', end_line = '12' })
  check('numbers given as strings work', r.data:find('lines 10%-12 of 412') ~= nil and r.data:find('start_line 13, end_line 162', 1, true) ~= nil, r.data:sub(-100))
  r = read({ filepath = 'main.tf', start_line = 'ten' })
  check('a non-number is an error', r.status == 'error' and r.data:find('start_line must be a whole number', 1, true) ~= nil)
  r = read({ filepath = 'main.tf', start_line = vim.NIL, end_line = vim.NIL })
  check('JSON null bounds mean the default', r.data:find('lines 1%-150 of 412') ~= nil)
  r = read({ filepath = root .. '/main.tf', start_line = 5, end_line = 5 })
  check('an absolute path inside the project is shown relative', r.data:find('^`main.tf` lines 5%-5 of 412') ~= nil, r.data:sub(1, 60))

  wf(root .. '/empty.tf', '')
  r = read({ filepath = 'empty.tf' })
  check('empty file', r.status == 'success' and r.data == '`empty.tf` is empty (0 lines).', r.data)
  wf(root .. '/one.txt', 'only line, no newline')
  r = read({ filepath = 'one.txt' })
  check('one line without a trailing newline', r.data:find('lines 1%-1 of 1') ~= nil and r.data:find('1\tonly line, no newline', 1, true) ~= nil and r.data:find('[End of file]', 1, true) ~= nil, r.data)
  wf(root .. '/blank.txt', '\n')
  r = read({ filepath = 'blank.txt' })
  check('a file that is one newline has one empty line', r.data:find('lines 1%-1 of 1') ~= nil, r.data)
  wf(root .. '/win.tf', 'locals {\r\n  a = 1\r\n}\r\n')
  r = read({ filepath = 'win.tf' })
  check('CRLF: no \\r in the output, and it says so', r.data:find('\r', 1, true) == nil and r.data:find('CRLF line endings', 1, true) ~= nil and r.data:find('2\t  a = 1\n', 1, true) ~= nil, r.data)
  wf(root .. '/long.txt', 'short\n' .. string.rep('L', 50000) .. '\nafter\n')
  r = read({ filepath = 'long.txt' })
  check('a very long line is cut in a multi-line window and says how to see more', r.data:find('2\t' .. string.rep('L', 2000) .. ' …', 1, true) ~= nil
    and r.data:find('[Line 2 has 50000 columns; columns 1-2000 are shown. Next part: read_file with filepath "long.txt", start_line 2, end_line 2, start_col 2001]', 1, true) ~= nil and r.data:find('3\tafter', 1, true) ~= nil, r.data:sub(-400))
  r = read({ filepath = 'long.txt', start_line = 2, end_line = 2 })
  check('read alone, the long line gets the whole window budget (~7.6 KB, less its line number)', r.data:find('2\t' .. string.rep('L', 7596) .. ' …', 1, true) ~= nil
    and r.data:find('[Line 2 has 50000 columns; columns 1-7596 are shown. Next part: read_file with filepath "long.txt", start_line 2, end_line 2, start_col 7597]', 1, true) ~= nil
    and r.data:find('Next window: read_file with filepath "long.txt", start_line 3, end_line 3]', 1, true) ~= nil and #r.data < 9000, r.data:sub(-300))
  wf(root .. '/bin.dat', 'abc\0\1\2def')
  r = read({ filepath = 'bin.dat' })
  check('binary file: refused, with its size', r.status == 'error' and r.data:find('binary file (9 bytes)', 1, true) ~= nil, r.data)
  r = read({ filepath = 'nope/missing.tf' })
  check('missing file: an error that points at file_search', r.status == 'error' and r.data:find('does not exist', 1, true) ~= nil and r.data:find('file_search', 1, true) ~= nil, r.data)
  vim.fn.mkdir(root .. '/modules', 'p')
  r = read({ filepath = 'modules' })
  check('directory: an error', r.status == 'error' and r.data:find('is a directory', 1, true) ~= nil, r.data)
  wf(root .. '/secret.tf', 'locals {}\n')
  vim.uv.fs_chmod(root .. '/secret.tf', 0)
  r = read({ filepath = 'secret.tf' })
  vim.uv.fs_chmod(root .. '/secret.tf', 420)
  check('unreadable file: an error, not a crash', r.status == 'error' and r.data:find('Could not open `secret.tf`', 1, true) ~= nil, r.data)
  r = read({})
  check('no filepath: an error', r.status == 'error' and r.data:find('needs a filepath', 1, true) ~= nil)
  wf(root .. '/README.md', 'Example:\n```hcl\nlocals {}\n```\nend\n')
  r = read({ filepath = 'README.md' })
  check('a file containing ``` gets a longer fence, so the block stays intact', r.data:find('\n````markdown\n', 1, true) ~= nil and r.data:find('\n````\n', 1, true) ~= nil, r.data)
  wf(root .. '/ü dir/ü.tf', 'locals {\n  name = "ü"\n}\n')
  r = read({ filepath = 'ü dir/ü.tf' })
  check('paths with spaces and non-ASCII characters', r.status == 'success' and r.data:find('`ü dir/ü.tf` lines 1-3 of 3', 1, true) ~= nil, r.data)

  -- Nothing is out of reach: following every "Next window" from line 1 shows each line exactly once,
  -- even when windows stop early for the token budget or cut long lines.
  local mixed = {}
  for i = 1, 700 do
    mixed[i] = (i % 97 == 0) and string.rep('w', 3000) or ((i % 5 == 0) and string.rep('m', 180) or ('line ' .. i))
  end
  wf(root .. '/mixed.log', table.concat(mixed, '\n') .. '\n')
  local seen, calls, args, budget_stops = {}, 0, { filepath = 'mixed.log' }, 0
  while args and calls < 100 do
    calls = calls + 1
    r = read(args)
    if r.status ~= 'success' then break end
    for n in r.data:gmatch('\n(%d+)\t') do n = tonumber(n); seen[n] = (seen[n] or 0) + 1 end
    if r.data:find('to stay under ~4000 tokens', 1, true) then budget_stops = budget_stops + 1 end
    check('every window stays within ~4k tokens (+ framing)', tk.estimate(r.data) <= 4400, { args, tk.estimate(r.data) })
    local s, e = r.data:match('Next window: read_file with filepath "mixed.log", start_line (%d+), end_line (%d+)%]')
    args = s and { filepath = 'mixed.log', start_line = tonumber(s), end_line = tonumber(e) } or nil
  end
  local all_once = true
  for i = 1, 700 do if seen[i] ~= 1 then all_once = false end end
  check('reachability: following Next window shows lines 1-700 exactly once', all_once and r.data:find('[End of file]', 1, true) ~= nil, { calls = calls, missing = vim.tbl_filter(function(i) return seen[i] ~= 1 end, vim.fn.range(1, 700)) })
  check('reachability: the walk included windows stopped by the token budget', budget_stops > 0, budget_stops)

  -- Through CodeCompanion's tool shape: cmds[1] returns the window, output.success adds it to the chat.
  local added = {}
  local res = rf.cmds[1]({ tool = { opts = {} } }, { filepath = 'main.tf', start_line = 1, end_line = 3 }, {})
  rf.output.success({ args = {} }, { res.data }, { tools = { chat = { add_tool_output = function(_, _, o) table.insert(added, o.content) end } } })
  check('tool: cmds returns the window; success hands it to the chat as is', res.status == 'success' and added[1] == res.data and res.data:find('lines 1%-3 of 412') ~= nil)
  rf.output.error({ args = {} }, nil, { tools = { chat = { add_tool_output = function(_, _, o) table.insert(added, o.content) end } } })
  check('tool: an error with no text still tells the model something', added[2] == 'read_file returned nothing.', added[2])

  -- ===========================================================================================
  -- 3. grep_search
  if vim.fn.executable('rg') == 1 then
    wf(root .. '/modules/s3/main.tf', 'resource "aws_s3_bucket" "logs" {\n  bucket = "logs-bucket"\n}\n')
    wf(root .. '/modules/s3/variables.tf', 'variable "bucket" {\n  type = string\n}\n')
    local many = {}
    for i = 1, 120 do many[i] = 'needle ' .. i end
    wf(root .. '/many.txt', table.concat(many, '\n') .. '\n')
    wf(root .. '/wide.txt', string.rep('a', 300) .. ' NEEDLEX ' .. string.rep('b', 300) .. '\n')
    local function grep(a)
      local job = vim.system(ft.grep_command(a), { text = true, cwd = root }):wait()
      return ft.format_grep(a.query, job)
    end
    local g = grep({ query = 'logs-bucket' })
    check('grep: path:line: trimmed text, relative path, 1-based', g.status == 'success' and g.data:find('\nmodules/s3/main.tf:2: bucket = "logs-bucket"', 1, true) ~= nil, g.data)
    check('grep: header counts lines and files', g.data:find('^grep_search `logs%-bucket`: 1 matching line in 1 file') ~= nil, g.data)
    g = grep({ query = 'bucket', include_pattern = 'modules/**/*.tf' })
    check('grep: include_pattern limits files; sorted by path', g.data:find('modules/s3/main.tf:1:', 1, true) ~= nil and g.data:find('modules/s3/variables.tf:1:', 1, true) ~= nil
      and g.data:find('modules/s3/main.tf', 1, true) < g.data:find('modules/s3/variables.tf', 1, true) and not g.data:find('many.txt', 1, true), g.data)
    g = grep({ query = 'needle' })
    local shown = select(2, g.data:gsub('\nmany.txt:%d+:', ''))
    check('grep: at most 20 lines per file are collected, and it says so', shown == 20 and g.data:find('[1 file with more than 20 matches shows only the first 20.]', 1, true) ~= nil, g.data:sub(-300))
    local more = {}
    for i = 1, 30 do wf(root .. ('/spread/f%02d.txt'):format(i), 'hay\nneedle a\nneedle b\n') end
    g = grep({ query = 'needle', include_pattern = 'spread/**' })
    check('grep: capped at 50 lines, with a note giving the total', select(2, g.data:gsub('\nspread/', '')) == 50 and g.data:find('[Showing the first 50 of 60 matching lines.', 1, true) ~= nil, g.data:sub(-250))
    g = grep({ query = 'NEEDLEX' })
    local line = g.data:match('\n(wide.txt:1: [^\n]+)')
    check('grep: a long line is trimmed around the match', line ~= nil and line:find('NEEDLEX', 1, true) ~= nil and #line < 140 and line:find('…', 1, true) ~= nil, line)
    g = grep({ query = 'zzz_not_there_zzz' })
    check('grep: no matches says so plainly', g.status == 'success' and g.data == 'grep_search `zzz_not_there_zzz`: no matches.', g.data)
    g = grep({ query = '(unclosed', is_regexp = true })
    check('grep: an invalid regex is an error with rg\'s reason', g.status == 'error' and g.data:find('failed:', 1, true) ~= nil, g.data)
    g = grep({ query = '(unclosed' })
    check('grep: the same text as a plain string just searches', g.status == 'success', g.data)
    g = grep({ query = '--version' })
    check('grep: a query starting with - is searched for, not taken as an rg option', g.status == 'success' and not g.data:find('ripgrep', 1, true), g.data)
    local again = grep({ query = 'needle' })
    check('grep: the same search gives the same text (stable prompt)', again.data == grep({ query = 'needle' }).data)
    -- Through the tool: async, via output_cb.
    local gt = require('codecompanion.interactions.chat.tools').resolve(cfg.grep_search)
    local got
    gt.cmds[1]({ tool = { opts = {} } }, { query = 'logs-bucket' }, { output_cb = function(m) got = m end, register_job = function() end })
    vim.wait(5000, function() return got ~= nil end, 20)
    check('grep tool: runs rg and reports through output_cb', got and got.status == 'success' and got.data:find('modules/s3/main.tf:2:', 1, true) ~= nil, got)
    check('grep tool: an empty query is refused', gt.cmds[1]({}, { query = '' }, {}).status == 'error')
  else
    print('info rg not installed: grep_search tests skipped')
  end
  check('grep format: rg exit 2 with matches keeps them and notes the unreadable files',
    (function()
      local out = '{"type":"match","data":{"path":{"text":"./a.tf"},"lines":{"text":"x = 1\\n"},"line_number":3,"submatches":[{"start":0,"end":1}]}}'
      local g = ft.format_grep('x', { code = 2, stdout = out, stderr = 'b.tf: Permission denied (os error 13)\n' })
      return g.status == 'success' and g.data:find('\na.tf:3: x = 1', 1, true) and g.data:find('Some files could not be searched: b.tf: Permission denied', 1, true)
    end)())
  check('grep format: a non-UTF-8 line is labelled, not dumped',
    ft.format_grep('x', { code = 0, stdout = '{"type":"match","data":{"path":{"text":"bin"},"lines":{"bytes":"/w=="},"line_number":1,"submatches":[]}}' }).data:find('bin:1: (non-UTF-8 line)', 1, true) ~= nil)

  -- ===========================================================================================
  -- 4. Masking stale tool output (request only)
  -- These checks are about which results are masked, so the hysteresis target (mask_to_tokens, tested
  -- on its own below) is off here: the small fixtures could never bring a 30k request down to 12k.
  local function apply_rules(m, o)
    o = o or {}
    o.config = vim.tbl_extend('force', { mask_to_tokens = math.huge }, o.config or {})
    return mask.apply(m, o)
  end
  mask.reset()
  local function read_call(id, path, s, e)
    return { role = 'assistant', content = '', tool_calls = { { id = id, type = 'function', ['function'] = { name = 'read_file', arguments = vim.json.encode({ filepath = path, start_line = s, end_line = e }) } } } }
  end
  local function read_result(id, path, s, e, n)
    local body = {}
    for i = s, e do body[#body + 1] = i .. '\t' .. string.rep('r', 20) end
    return { role = 'tool', tool_call_id = id, content = ('`%s` lines %d-%d of %d:\n```hcl\n%s\n```\n[End of file]'):format(path, s, e, n or e, table.concat(body, '\n')) }
  end
  local function convo(rounds, opts)
    opts = opts or {}
    local m = { { role = 'system', content = 'sys' }, { role = 'user', content = 'Fix the buckets.' } }
    for i = 1, rounds do
      local path = (opts.same_file and 'main.tf') or ('f' .. i .. '.tf')
      table.insert(m, read_call('c' .. i, path, 1, 150))
      table.insert(m, read_result('c' .. i, path, 1, 150, 150))
    end
    return m
  end
  local function pairs_ok(msgs)
    local open = {}
    for _, m in ipairs(msgs) do
      for _, c in ipairs(m.tool_calls or {}) do open[c.id] = (open[c.id] or 0) + 1 end
    end
    for _, m in ipairs(msgs) do
      if m.role == 'tool' then
        if open[m.tool_call_id] ~= 1 then return false end
        open[m.tool_call_id] = 0
      end
    end
    for _, v in pairs(open) do if v ~= 0 then return false end end
    return true
  end
  local function masked_ids(msgs)
    local ids = {}
    for _, m in ipairs(msgs) do if m.role == 'tool' and m.content:find('elided to save context', 1, true) then table.insert(ids, m.tool_call_id) end end
    return ids
  end

  local small_convo = convo(8)
  local out, info = apply_rules(small_convo)
  check('mask: nothing is masked while the request is small (< 27k tokens)', #masked_ids(out) == 0 and info.masked_now == 0 and info.estimate < mask.DEFAULTS.mask_at_tokens, info)
  local before = vim.deepcopy(small_convo)
  out, info = apply_rules(small_convo, { known_tokens = 30000 })
  check('mask: over 27k (server count), results older than the last 2 tool rounds are masked', vim.deep_equal(masked_ids(out), { 'c1', 'c2', 'c3', 'c4', 'c5', 'c6' }), masked_ids(out))
  check('mask: the newest 2 results stay whole', out[#out].content == small_convo[#small_convo].content and not out[#out - 2].content:find('elided') and out[#out - 4].content:find('elided') ~= nil)
  check('mask: placeholder names the file and lines and how to get them back', out[4].content == '[read_file f1.tf lines 1-150: elided to save context (older than the last 2 tool rounds). Call read_file again if you need it.]', out[4].content)
  check('mask: same messages, roles and tool_call_ids; every call keeps its result', #out == #small_convo and pairs_ok(out) and vim.iter(ipairs(out)):all(function(i, m) return m.role == small_convo[i].role and m.tool_call_id == small_convo[i].tool_call_id end))
  check('mask: the input messages are not modified', vim.deep_equal(before, small_convo))
  check('mask: reports what it saved', info.masked_now == 6 and info.saved > 6 * 1000, info)

  -- Monotonic and stable: the next request (one more round, server count now lower) keeps the same
  -- placeholders, so the prompt prefix doesn't change between passes.
  local nxt = convo(9)
  local out2, info2 = apply_rules(nxt, { known_tokens = 12000 })
  check('mask: masked results stay masked when the request is small again', vim.deep_equal(masked_ids(out2), { 'c1', 'c2', 'c3', 'c4', 'c5', 'c6' }) and info2.masked_now == 0, masked_ids(out2))
  local same_prefix = true
  for i = 1, #out do if out2[i].content ~= out[i].content then same_prefix = false end end
  check('mask: the prompt prefix is byte-identical to the previous request', same_prefix)
  local out3, info3 = apply_rules(convo(10), { known_tokens = 30000 })
  check('mask: a pass needs enough to save (two newly stale results are < 4.5k tokens)', info3.masked_now == 0 and #masked_ids(out3) == 6, info3)
  local out4, info4 = apply_rules(convo(14), { known_tokens = 30000 })
  check('mask: a later pass masks the newly stale results in one batch', info4.masked_now == 6 and #masked_ids(out4) == 12, { info4, masked_ids(out4) })

  -- Superseded reads and repeated calls, user turns, size and tool exclusions.
  mask.reset()
  local m = convo(3, { same_file = true }) -- main.tf 1-150 read three times
  out = apply_rules(m, { known_tokens = 30000, config = { min_saved_tokens = 0, min_saved_fraction = 0 } })
  check('mask: an earlier read covered by a later read of the same lines is superseded, even inside the last 2 rounds', vim.deep_equal(masked_ids(out), { 'c1', 'c2' }) and out[4].content:find('superseded by a later read of these lines', 1, true) ~= nil, masked_ids(out))
  mask.reset()
  m = { { role = 'user', content = 'go' }, read_call('a', 'main.tf', 1, 150), read_result('a', 'main.tf', 1, 150, 400), read_call('b', 'main.tf', 151, 300), read_result('b', 'main.tf', 151, 300, 400) }
  out = apply_rules(m, { known_tokens = 30000, config = { min_saved_tokens = 0, min_saved_fraction = 0 } })
  check('mask: a different window of the same file does not supersede', #masked_ids(out) == 0, masked_ids(out))
  mask.reset()
  local function call(id, name, a) return { role = 'assistant', content = '', tool_calls = { { id = id, type = 'function', ['function'] = { name = name, arguments = a } } } } end
  local function result(id, text) return { role = 'tool', tool_call_id = id, content = text } end
  local big = string.rep('changed file line\n', 400)
  m = { { role = 'user', content = 'go' }, call('g1', 'get_changed_files', '{"a":1,"b":2}'), result('g1', big), call('g2', 'get_changed_files', '{"b":2,"a":1}'), result('g2', big) }
  out = apply_rules(m, { known_tokens = 30000, config = { min_saved_tokens = 0, min_saved_fraction = 0 } })
  check('mask: the same call repeated (arguments in any order) supersedes the earlier one', vim.deep_equal(masked_ids(out), { 'g1' }) and out[3].content:find('^%[get_changed_files {"a":1,"b":2}: output elided') ~= nil, out[3].content)
  mask.reset()
  m = { { role = 'user', content = 'read it' }, read_call('t1', 'main.tf', 1, 150), read_result('t1', 'main.tf', 1, 150, 150), { role = 'assistant', content = 'It defines buckets.' },
    { role = 'user', content = 'and?' }, { role = 'assistant', content = 'Two of them.' }, { role = 'user', content = 'ok, rename one' } }
  out = apply_rules(m, { known_tokens = 30000, config = { min_saved_tokens = 0, min_saved_fraction = 0 } })
  check('mask: a result 2 user turns back is stale even inside the last 2 tool rounds', vim.deep_equal(masked_ids(out), { 't1' }) and out[3].content:find('from an earlier turn', 1, true) ~= nil, out[3].content)
  mask.reset()
  m = convo(5)
  m[4].content = 'Edited f1.tf' -- a short result (errors are usually short too)
  table.insert(m, 5, call('p1', 'update_plan', '{}')); table.insert(m, 6, result('p1', string.rep('plan ', 400)))
  out = apply_rules(m, { known_tokens = 30000, config = { min_saved_tokens = 0, min_saved_fraction = 0 } })
  check('mask: short results and update_plan output are never masked', not vim.tbl_contains(masked_ids(out), 'c1') and not vim.tbl_contains(masked_ids(out), 'p1') and vim.tbl_contains(masked_ids(out), 'c2'), masked_ids(out))
  -- Whole-file writes: the file text is in the assistant's tool call, so masking a result can't drop it.
  mask.reset()
  local file_text = string.rep('resource "aws_s3_bucket" "b" { bucket = "x" }\n', 120) -- 120 lines, ~6k chars
  local function write_call(id, name, path, text, as_table)
    local a = { filepath = path, content = text }
    return call(id, name, as_table and a or vim.json.encode(a))
  end
  local function write_args(msgs, id)
    for _, mm in ipairs(msgs) do
      for _, c in ipairs(mm.tool_calls or {}) do
        if c.id == id then
          local a = c['function'].arguments
          return type(a) == 'string' and vim.json.decode(a) or a, a
        end
      end
    end
  end
  local loose = { min_saved_tokens = 0, min_saved_fraction = 0 }
  m = { { role = 'user', content = 'go' }, write_call('w1', 'overwrite_file', 'main.tf', file_text), result('w1', 'Overwrote `main.tf`') }
  vim.list_extend(m, vim.list_slice(convo(3), 3)) -- 3 later read rounds: the write is older than the last 2
  before = vim.deepcopy(m)
  out, info = apply_rules(m, { known_tokens = 30000, config = loose })
  local wa, raw = write_args(out, 'w1')
  check('mask: a stale successful overwrite_file has its content replaced by a one-line note', type(raw) == 'string' and wa.filepath == 'main.tf'
    and wa.content == '[120 lines written to main.tf; content elided to save context (older than the last 2 tool rounds). The file on disk is current: read_file shows it.]', wa)
  check('mask: the write keeps its id, name and result; the input messages are not modified', pairs_ok(out) and out[2].tool_calls[1].id == 'w1'
    and out[2].tool_calls[1]['function'].name == 'overwrite_file' and out[3].content == 'Overwrote `main.tf`' and vim.deep_equal(before, m))
  check('mask: the elided write counts toward the saving', info.saved > 1000 and info.masked_now >= 2, info)
  local out_again = apply_rules(m, { known_tokens = 12000 })
  check('mask: a masked write stays masked (same arguments) in the next request', select(2, write_args(out_again, 'w1')) == raw)

  mask.reset()
  m = { { role = 'user', content = 'go' }, write_call('w1', 'overwrite_file', 'main.tf', file_text, true), result('w1', 'Overwrote `main.tf`') }
  vim.list_extend(m, vim.list_slice(convo(3), 3))
  out = apply_rules(m, { known_tokens = 30000, config = loose })
  wa, raw = write_args(out, 'w1')
  check('mask: arguments given as a table stay a table', type(raw) == 'table' and wa.content:find('^%[120 lines written') ~= nil, raw)

  mask.reset()
  m = { { role = 'user', content = 'go' }, write_call('w1', 'overwrite_file', 'main.tf', file_text), result('w1', 'Could not overwrite `main.tf`: no such file') }
  vim.list_extend(m, vim.list_slice(convo(3), 3))
  out = apply_rules(m, { known_tokens = 30000, config = loose })
  check('mask: a failed or refused write keeps its content', write_args(out, 'w1').content == file_text)
  mask.reset()
  m = { { role = 'user', content = 'go' }, write_call('w1', 'overwrite_file', 'main.tf', file_text), result('w1', 'No change: `main.tf` already has exactly this content, so nothing was written.') }
  vim.list_extend(m, vim.list_slice(convo(3), 3))
  out = apply_rules(m, { known_tokens = 30000, config = loose })
  check('mask: a write the write guard refused keeps its content', write_args(out, 'w1').content == file_text)

  mask.reset()
  m = { { role = 'user', content = 'go' }, write_call('w1', 'overwrite_file', 'main.tf', file_text), result('w1', 'Overwrote `main.tf`'),
    write_call('w2', 'overwrite_file', 'main.tf', file_text .. 'x\n'), result('w2', 'Overwrote `main.tf`') }
  out = apply_rules(m, { known_tokens = 30000, config = loose })
  check('mask: an earlier write of a file written again later is superseded, even inside the last 2 rounds',
    write_args(out, 'w1').content:find('the file was written again later', 1, true) ~= nil and write_args(out, 'w2').content == file_text .. 'x\n', write_args(out, 'w1'))

  mask.reset()
  m = { { role = 'user', content = 'go' }, write_call('n1', 'create_file', 'new.tf', file_text), result('n1', 'Created file `new.tf` successfully') }
  vim.list_extend(m, vim.list_slice(convo(3), 3))
  out = apply_rules(m, { known_tokens = 30000, config = loose })
  check('mask: create_file content is elided the same way', write_args(out, 'n1').content:find('^%[120 lines written to new.tf') ~= nil, write_args(out, 'n1'))

  mask.reset()
  m = { { role = 'user', content = 'go' }, write_call('w1', 'overwrite_file', 'main.tf', file_text), result('w1', 'Overwrote `main.tf`') }
  vim.list_extend(m, vim.list_slice(convo(1), 3))
  out = apply_rules(m, { known_tokens = 30000, config = loose })
  check('mask: a write in the newest 2 tool rounds keeps its content', write_args(out, 'w1').content == file_text)
  mask.reset()
  m = { { role = 'user', content = 'go' }, write_call('w1', 'overwrite_file', 'main.tf', file_text), result('w1', 'Overwrote `main.tf`') }
  vim.list_extend(m, vim.list_slice(convo(3), 3))
  out = apply_rules(m, { known_tokens = 20000, config = loose })
  check('mask: below the masking threshold a stale write keeps its content (no extra re-reads)', write_args(out, 'w1').content == file_text)
  mask.reset()
  m = { { role = 'user', content = 'go' }, write_call('w1', 'overwrite_file', 'small.tf', 'a = 1\n'), result('w1', 'Overwrote `small.tf`') }
  vim.list_extend(m, vim.list_slice(convo(3), 3))
  out = apply_rules(m, { known_tokens = 30000, config = loose })
  check('mask: a short write keeps its content', write_args(out, 'w1').content == 'a = 1\n')
  mask.reset()
  m = { { role = 'user', content = 'go' }, write_call('w1', 'overwrite_file', 'main.tf', file_text), result('w1', 'Overwrote `main.tf`') }
  vim.list_extend(m, vim.list_slice(convo(3), 3))
  out = apply_rules(m, { known_tokens = 30000, config = vim.tbl_extend('force', loose, { write_tools = false }) })
  check('mask: write_tools = false turns write masking off', write_args(out, 'w1').content == file_text)
  mask.reset()
  m = { { role = 'user', content = 'go' }, write_call('w1', 'overwrite_file', 'main.tf', 'a = "' .. string.rep('x ', 600) .. '"\nb = 2'), result('w1', 'Overwrote `main.tf`') }
  vim.list_extend(m, vim.list_slice(convo(3), 3))
  out = apply_rules(m, { known_tokens = 30000, config = loose })
  check('mask: the note counts lines with or without a final newline', write_args(out, 'w1').content:find('^%[2 lines written') ~= nil, write_args(out, 'w1'))

  mask.reset()
  m = convo(6)
  table.insert(m, { role = 'tool', tool_call_id = 'orphan', content = string.rep('o', 5000) })
  out = apply_rules(m, { known_tokens = 30000 })
  check('mask: a tool result without a matching call is left alone', out[#out].content == m[#m].content)
  mask.reset()
  out = apply_rules(convo(4), { known_tokens = 30000, config = { keep_rounds = 0, keep_turns = 0, min_saved_tokens = 0, min_saved_fraction = 0 } })
  check('mask: keep_rounds = 0 still sends the newest round whole', not vim.tbl_contains(masked_ids(out), 'c4') and vim.tbl_contains(masked_ids(out), 'c3'), masked_ids(out))
  mask.reset()
  out = apply_rules(convo(8), { known_tokens = 30000, config = { enabled = false } })
  check('mask: enabled = false sends everything', #masked_ids(out) == 0)
  mask.reset()

  -- Hysteresis (defaults): a pass starts at 27k only if it gets the request to 12k, so passes are rare
  -- and each buys >= 15k tokens of room; once that is impossible the request grows until Context Guard's
  -- thresholds fire.
  check('hysteresis: target below the trigger, trigger below Context Guard\'s post-step and hard limits',
    mask.DEFAULTS.mask_to_tokens < mask.DEFAULTS.mask_at_tokens and mask.DEFAULTS.mask_at_tokens < cg.config().post_step_tokens
      and cg.config().post_step_tokens < cg.config().hard_tokens)
  -- Scripted long chats, with Context Guard's handoffs: the emergency stop before any request of 45k+ and,
  -- in the tool loop (a plan step every 6 rounds), the post-step rollover at 28k+. Every pass re-reads the
  -- whole prompt (0% cache reuse, check C), so passes are what this counts.
  local SYSTEM = string.rep('You are a careful coding assistant. Follow the plan and the rules. ', 200)
  local SCHEMA_TOKENS = 3000 -- tool schemas and chat template: in the server's count, not in the messages
  local function window(n)
    local shape = { 'variable "app_size_%d" {', '  description = "Setting %d for the tier."', '  type        = number', '  default     = %d', '}', '' }
    local b = {}
    for i = 1, 150 do
      local k = (i - 1) % 6 + 1
      b[i] = i .. '\t' .. shape[k]:format(i)
    end
    return ('`mod%d/main.tf` lines 1-150 of 900:\n```hcl\n%s\n```\n[Next window: read_file with filepath "mod%d/main.tf", start_line 151, end_line 300]'):format(n, table.concat(b, '\n'), n)
  end
  local function grep_out(n)
    local b = {}
    for i = 1, 40 do b[i] = ('mod%d/file_%d.tf:%d:  name = "svc-%d-%d"'):format(n, i, i * 3, n, i) end
    return table.concat(b, '\n')
  end
  local function simulate(cfg, rounds, chat_like)
    mask.reset()
    local function fresh(first)
      return { { role = 'system', content = SYSTEM }, { role = 'user', content = first and 'Implement the feature in the modules.' or ('Handoff summary: done so far, next steps, files. '):rep(140) } }
    end
    local msgs, known = fresh(true), nil
    local res = { passes = 0, reread = 0, handoffs = 0, skipped = 0, worst_after = 0, min_freed = math.huge, max_sent = 0 }
    local function handoff()
      res.handoffs = res.handoffs + 1
      msgs, known = fresh(false), nil
    end
    for r = 1, rounds do
      if chat_like and r % 2 == 1 then -- a turn: "read these two windows, then describe them"
        if r > 1 then table.insert(msgs, { role = 'assistant', content = ('Those lines define the module\'s variables and their defaults for each tier. '):rep(2) }) end
        table.insert(msgs, { role = 'user', content = ('Use read_file to read `mod%d/main.tf` lines 1-150, then lines 151-300 (two calls). Then describe them.'):format(r) })
      elseif not chat_like and r % 6 == 0 then -- a plan step done
        if known and known >= cg.config().post_step_tokens then handoff() end
        table.insert(msgs, { role = 'user', content = 'Looks good, continue with the next module.' })
      end
      local name, content, args = 'read_file', window(r), { filepath = 'mod' .. r .. '/main.tf' }
      if not chat_like and r % 4 == 1 then name, content, args = 'grep_search', grep_out(r), { query = 'name' }
      elseif not chat_like and r % 4 == 3 then name, content = 'edit_file', ('Edited `mod%d/main.tf`'):format(r) end
      table.insert(msgs, { role = 'assistant', content = ('Round %d: next I will check the module and then continue. '):format(r):rep(4),
        tool_calls = { { id = 'c' .. r, type = 'function', ['function'] = { name = name, arguments = vim.json.encode(args) } } } })
      table.insert(msgs, { role = 'tool', tool_call_id = 'c' .. r, content = content })
      local out, info = mask.apply(msgs, { known_tokens = known, config = cfg })
      local sent = SCHEMA_TOKENS
      for _, x in ipairs(out) do sent = sent + tk.message(x) end
      if sent >= cg.config().emergency_tokens then -- Context Guard stops the turn before this request
        handoff()
      else
        if info.masked_now > 0 then
          res.passes, res.reread = res.passes + 1, res.reread + sent
          res.worst_after = math.max(res.worst_after, info.size - info.saved)
          res.min_freed = math.min(res.min_freed, info.saved)
        end
        if info.skipped == 'target' then res.skipped = res.skipped + 1 end
        known = sent -- the server's count of what was sent
        res.max_sent = math.max(res.max_sent, sent)
      end
    end
    mask.reset()
    return res
  end
  local OLD = { mask_at_tokens = 24000, mask_to_tokens = 16000, keep_rounds = 3, keep_turns = 2 }
  local sims = {
    { name = 'check-C-like chat, 11 turns of two 150-line reads', rounds = 22, chat = true },
    { name = 'check-C-like chat, 30 turns', rounds = 60, chat = true },
    { name = 'tool loop, 120 rounds (reads, greps, edits; a plan step every 6)', rounds = 120, chat = false },
  }
  for _, sc in ipairs(sims) do
    sc.before, sc.after = simulate(OLD, sc.rounds, sc.chat), simulate(nil, sc.rounds, sc.chat)
    sc.no_target = simulate({ mask_to_tokens = math.huge }, sc.rounds, sc.chat)
    print(('info mask passes, %s: %d with the old 24k->16k / 3 rounds, %d now (%d without a target); handoffs %d -> %d; re-read %dk -> %dk tokens'):format(
      sc.name, sc.before.passes, sc.after.passes, sc.no_target.passes, sc.before.handoffs, sc.after.handoffs, math.floor(sc.before.reread / 1000), math.floor(sc.after.reread / 1000)))
  end
  check('hysteresis: fewer passes than the old settings in every scripted chat (11 turns: 2 -> 1, 30 turns: 5 -> 3, tool loop: 10 -> 5)',
    vim.iter(sims):all(function(sc) return sc.after.passes < sc.before.passes end) and sims[3].after.passes * 2 <= sims[3].before.passes,
    vim.tbl_map(function(sc) return { sc.before.passes, sc.after.passes } end, sims))
  check('hysteresis: fewer re-read tokens than the old settings in every scripted chat',
    vim.iter(sims):all(function(sc) return sc.after.reread < sc.before.reread end), vim.tbl_map(function(sc) return { sc.before.reread, sc.after.reread } end, sims))
  check('hysteresis: no more passes than masking without a target would make',
    vim.iter(sims):all(function(sc) return sc.after.passes <= sc.no_target.passes end), vim.tbl_map(function(sc) return { sc.no_target.passes, sc.after.passes } end, sims))
  check('hysteresis: every pass ends at or below the 12k target and frees at least 15k',
    vim.iter(sims):all(function(sc) return sc.after.passes > 0 and sc.after.worst_after <= mask.DEFAULTS.mask_to_tokens and sc.after.min_freed >= 15000 end),
    vim.tbl_map(function(sc) return { sc.after.worst_after, sc.after.min_freed } end, sims))
  check('hysteresis: no request reaches Context Guard\'s 45k limit; once masking cannot reach the target it stops and the guard hands off',
    vim.iter(sims):all(function(sc) return sc.after.max_sent < cg.config().hard_tokens end) and sims[2].after.skipped > 0 and sims[2].after.handoffs > 0,
    vim.tbl_map(function(sc) return sc.after end, sims))
  do
    -- A pass that can't reach the target leaves earlier masks in place and masks nothing new.
    mask.reset()
    local m1 = convo(8)
    local o1, i1 = mask.apply(m1, { known_tokens = 30000, config = { mask_to_tokens = math.huge } })
    local o2, i2 = mask.apply(convo(13), { known_tokens = 40000 }) -- 5 newly stale results (~6.5k), but 40k can't get to 12k
    check('hysteresis: a pass that cannot reach the target is skipped; earlier placeholders stay', i1.masked_now > 0 and i2.masked_now == 0 and i2.skipped == 'target'
      and i2.masked_total == i1.masked_total and vim.deep_equal(vim.list_slice(o1, 1, #o1), vim.list_slice(o2, 1, #o1)), { i1 = i1, i2 = i2 })
    mask.reset()
  end

  -- ===========================================================================================
  -- 4b. Review fixes: escapes and the shared binary test, column paging, line-number tokens, big files,
  -- grep timeouts and caps. Each check is a regression test for a reproduced failure.
  local text = require('local_ai.lib.text')
  check('strip_ansi: colours, cursor moves, OSC titles/links (BEL and ESC \\ ends), charset switches',
    text.strip_ansi('\27[1m\27[32m+\27[0m create\27[2K\27]0;title\7 x \27]8;;http://e\27\\link\27]8;;\27\\ \27(B\27=end') == '+ create x link end',
    text.strip_ansi('\27[1m\27[32m+\27[0m create\27[2K\27]0;title\7 x \27]8;;http://e\27\\link\27]8;;\27\\ \27(B\27=end'))
  check('strip_ansi: text without ESC is returned as is', text.strip_ansi('plain\ttext\n') == 'plain\ttext\n')
  check('is_binary: NUL is binary; > 1% control is binary; 1% or less is not; ANSI does not count',
    text.is_binary('ab\0cd') and text.is_binary(string.rep('a', 98) .. '\1\2') and not text.is_binary(string.rep('a', 99) .. '\1')
      and not text.is_binary(string.rep('\27[31mred\27[0m ', 200)))

  -- A saved coloured `terraform plan`: read_file used to report success while the guardrails replaced the
  -- whole result with "[Blocked binary/corrupted output ...]".
  local plan_lines = {}
  for i = 1, 300 do
    plan_lines[i] = ('  \27[32m+\27[0m \27[1mresource\27[0m "aws_s3_bucket" "b%d" {'):format(i)
  end
  wf(root .. '/plan.txt', table.concat(plan_lines, '\n') .. '\n')
  r = read({ filepath = 'plan.txt' })
  check('ANSI file: read succeeds, escapes removed, and says so', r.status == 'success' and not r.data:find('\27', 1, true)
    and r.data:find('2\t  + resource "aws_s3_bucket" "b2" {', 1, true) ~= nil and r.data:find('[Terminal colour/escape codes removed from the shown text.]', 1, true) ~= nil, r.data:sub(1, 300))
  local sanitized = guard.sanitize_messages({ { role = 'tool', content = r.data } })[1].content
  check('ANSI file: what read_file returns passes the guardrails unchanged (not blocked)', sanitized == r.data, sanitized:sub(1, 200))
  local colored_cmd = table.concat(plan_lines, '\n', 1, 40)
  sanitized = guard.sanitize_messages({ { role = 'tool', content = colored_cmd } })[1].content
  check('guardrails: coloured command output is shown without escapes, not blocked', not sanitized:find('Blocked binary', 1, true) and not sanitized:find('\27', 1, true)
    and sanitized:find('+ resource "aws_s3_bucket" "b40" {', 1, true) ~= nil, sanitized:sub(1, 200))
  local some_ctrl = {}
  for i = 1, 200 do some_ctrl[i] = 'line ' .. i .. (i % 50 == 0 and '\8' or '') end -- 3 backspaces in the first window
  wf(root .. '/ctrl.txt', table.concat(some_ctrl, '\n') .. '\n')
  r = read({ filepath = 'ctrl.txt' })
  check('a few control characters: removed with a note, and the guardrails pass the result', r.status == 'success' and not r.data:find('\8', 1, true)
    and r.data:find('[3 control characters removed from the shown text.]', 1, true) ~= nil and guard.sanitize_messages({ { role = 'tool', content = r.data } })[1].content == r.data, r.data:sub(-200))
  wf(root .. '/ctrl2.txt', string.rep('abcdefghijklmnopqrs\1\n', 100)) -- 5% control: what the guardrails block
  r = read({ filepath = 'ctrl2.txt' })
  check('binary test is the guardrails\' threshold: 5% control characters is refused as binary', r.status == 'error' and r.data:find('binary file', 1, true) ~= nil, r.data)

  -- Column paging: every byte of a 20 KB minified line is reachable (multi-byte characters included).
  local parts = {}
  for i = 1, 700 do parts[i] = ('{"k%d":"vé%d"}'):format(i, i) end
  local mini = '[' .. table.concat(parts, ',') .. ']'
  wf(root .. '/mini.json', mini .. '\n{"second":1}\n')
  local got, args, calls = {}, { filepath = 'mini.json', start_line = 1, end_line = 1 }, 0
  while args and calls < 20 do
    calls = calls + 1
    r = read(args)
    local seg = r.data:match('\n```json\n1\t(.-)\n```')
    if not seg then break end
    seg = seg:gsub('^… ', ''):gsub(' …$', '')
    got[#got + 1] = seg
    local nxt = r.data:match('start_col (%d+)%]')
    args = nxt and { filepath = 'mini.json', start_line = 1, end_line = 1, start_col = tonumber(nxt) } or nil
  end
  check('start_col: following the pointers rebuilds the 20 KB line exactly, in a few calls', table.concat(got) == mini and calls == math.ceil(#mini / 7596), { calls = calls, len = #mini, got = #table.concat(got) })
  wf(root .. '/one.json', mini .. '\n')
  local r1 = read({ filepath = 'one.json' })
  check('a one-line file whose line is cut: the note names the next part, and no "[End of file]" that reads as done',
    r1.data:find('start_col 2001]', 1, true) ~= nil and not r1.data:find('[End of file]', 1, true), r1.data:sub(-250))
  r1 = read({ filepath = 'one.json', start_line = 1, start_col = #mini - 10 })
  check('...and its last part does end with "[End of file]"', r1.data:find('[End of file]', 1, true) ~= nil, r1.data:sub(-120))
  check('start_col: the last part points at the next line', r.data:find('[End of line 1.', 1, true) == nil and r.data:find('Next window: read_file with filepath "mini.json", start_line 2', 1, true) ~= nil, r.data:sub(-200))
  r = read({ filepath = 'mini.json', start_line = 1, start_col = 5001, end_line = 50 })
  check('start_col: a column window shows one line, says which columns, and ignores end_line', r.status == 'success'
    and r.data:find('^`mini.json` line 1, columns %d+%-%d+ of ' .. #mini .. ' %(file has 2 lines%):') ~= nil and not r.data:find('\n2\t', 1, true), r.data:sub(1, 120))
  local c_from = tonumber(r.data:match('columns (%d+)%-'))
  check('start_col: a column inside a multi-byte character backs up to its start', c_from <= 5001 and c_from >= 4998 and vim.str_utf_start(mini, c_from) == 0, c_from)
  check('start_col: the column window is not taken for a whole-line read by masking', not r.data:find('^`[^`]+` lines %d+%-%d+ of %d+'))
  r = read({ filepath = 'mini.json', start_line = 1, start_col = #mini + 5 })
  check('start_col past the end of the line: an error with the line length', r.status == 'error' and r.data:find('has ' .. #mini .. ' columns; start_col ' .. (#mini + 5) .. ' is past its end', 1, true) ~= nil, r.data)
  r = read({ filepath = 'mini.json', start_col = 1 })
  check('start_col 1 (or 0) is an ordinary window, not a one-line read', r.data:find('^`mini.json` lines 1%-2 of 2:') ~= nil, r.data:sub(1, 80))
  check('start_col must be a number', read({ filepath = 'mini.json', start_col = 'x' }).status == 'error')

  -- Line-number prefixes: one token per digit plus the tab.
  check('line_prefix_tokens: digits + tab', tk.line_prefix_tokens(7) == 2 and tk.line_prefix_tokens(1234) == 5)
  local hcl_lines = {}
  for i = 1, 150 do hcl_lines[i] = ('  tag_%03d = "value-%03d-%s"'):format(i, i, string.rep('x', 40)) end
  wf(root .. '/wide.tf', table.concat(hcl_lines, '\n') .. '\n')
  r = read({ filepath = 'wide.tf' })
  local window_body = r.data:match('\n```hcl\n(.-)\n```')
  check('window budget includes the line numbers: the body stays within ~4,000 tokens', tk.estimate(window_body, 'hcl') <= ft.WINDOW_TOKENS + 1
    and r.data:find('to stay under ~4000 tokens', 1, true) ~= nil, { est = tk.estimate(window_body, 'hcl'), last = r.data:match('lines 1%-(%d+)') })

  -- Chunked reading: windows across 64 KB chunk boundaries, CRLF split between chunks, no trailing newline.
  local var, want = {}, {}
  for i = 1, 3000 do want[i] = ('%d:'):format(i) .. string.rep(string.char(97 + i % 26), (i * 37) % 180) end
  wf(root .. '/var.txt', table.concat(want, '\n'))
  local all_ok = true
  for _, start in ipairs({ 1, 151, 777, 1500, 2851, 2990 }) do
    r = read({ filepath = 'var.txt', start_line = start, end_line = start + 40 })
    for n = start, math.min(start + 40, 3000) do
      if not r.data:find('\n' .. n .. '\t' .. want[n] .. '\n', 1, true) then all_ok = false; var[#var + 1] = n end
    end
  end
  check('chunked read: every line of windows across chunk boundaries is exact', all_ok and r.data:find('lines 2990%-3000 of 3000:') ~= nil, var)
  local crlf_pad = string.rep('p', ft.READ_CHUNK - 1) .. '\r' -- the \r ends chunk 1, its \n starts chunk 2
  wf(root .. '/split.txt', crlf_pad .. '\nnext\r\n')
  r = read({ filepath = 'split.txt', start_line = 2 })
  check('chunked read: a CRLF split across chunks is still one line ending', r.data:find('^`split.txt` lines 2%-2 of 2 %(CRLF') ~= nil and r.data:find('2\tnext\n', 1, true) ~= nil, r.data:sub(1, 120))
  wf(root .. '/nonl.txt', 'a\nb')
  check('no trailing newline: the last line still counts', read({ filepath = 'nonl.txt' }).data:find('lines 1%-2 of 2:') ~= nil)

  -- Large files: only the window is kept, and lines after it are counted only if little remains.
  local big_line = string.rep('z', 119)
  local big = io.open(root .. '/big.log', 'wb')
  for _ = 1, 100 do big:write((big_line .. '\n'):rep(1000)) end -- 12 MB, 100,000 lines
  big:close()
  local t0 = vim.uv.hrtime()
  r = read({ filepath = 'big.log' })
  local first_ms = (vim.uv.hrtime() - t0) / 1e6
  check('large file: the first window does not count the remaining 12 MB, and says so', r.status == 'success'
    and r.data:find('^`big.log` lines 1%-%d+ of %? %(lines after the window not counted') ~= nil
    and r.data:find('More lines after line %d+%. Next window: read_file with filepath "big.log", start_line %d+') ~= nil, r.data:sub(-200))
  t0 = vim.uv.hrtime()
  r = read({ filepath = 'big.log', start_line = 99990 })
  local last_ms = (vim.uv.hrtime() - t0) / 1e6
  check('large file: a window at the end is found and counted (of 100000)', r.data:find('^`big.log` lines 99990%-100000 of 100000:') ~= nil and r.data:find('[End of file]', 1, true) ~= nil, r.data:sub(1, 100))
  check('large file: both reads stay quick on the main loop', first_ms < 1000 and last_ms < 2000, { first_ms = first_ms, last_ms = last_ms })
  print(('info read_file 12 MB: first window %.0f ms, last window %.0f ms'):format(first_ms, last_ms))

  -- grep: timeouts and other abnormal exits are never "no matches".
  local match_json = vim.json.encode({ type = 'match', data = { path = { text = './a.tf' }, lines = { text = 'needle here\n' }, line_number = 3, submatches = { { start = 0, ['end'] = 6 } } } })
  local slow = vim.system({ 'sh', '-c', 'sleep 5' }, { timeout = 200 }):wait()
  check('vim.system\'s timeout really ends with exit 124 / SIGTERM', slow.code == 124 and slow.signal == 15, slow)
  local g = ft.format_grep('needle', { code = slow.code, signal = slow.signal, stdout = '' }, { timeout_ms = 30000 })
  check('grep timeout with no matches: an error saying the result is unknown', g.status == 'error' and g.data:find('timed out after 30 s before finding any match', 1, true) ~= nil, g.data)
  g = ft.format_grep('needle', { code = slow.code, signal = slow.signal, stdout = match_json .. '\n' }, { timeout_ms = 30000 })
  check('grep timeout with matches: shown, marked incomplete', g.status == 'success' and g.data:find('a.tf:3: needle here', 1, true) ~= nil
    and g.data:find('[Search timed out after 30 s; these results are incomplete.', 1, true) ~= nil, g.data)
  g = ft.format_grep('needle', { code = 137, signal = 9, stdout = '' })
  check('grep killed: an error naming the exit', g.status == 'error' and g.data:find('stopped (exit 137, signal 9)', 1, true) ~= nil, g.data)
  check('grep exit 1: no matches; exit 2 without matches: failed', ft.format_grep('x', { code = 1, signal = 0, stdout = '' }).data:find('no matches', 1, true) ~= nil
    and ft.format_grep('x', { code = 2, signal = 0, stdout = '', stderr = 'regex parse error' }).status == 'error')
  local esc_json = vim.json.encode({ type = 'match', data = { path = { text = './c.log' }, lines = { text = '\27[31mERROR\27[0m needle\n' }, line_number = 1, submatches = { { start = 15, ['end'] = 21 } } } })
  g = ft.format_grep('needle', { code = 0, signal = 0, stdout = esc_json .. '\n' })
  check('grep: escapes are removed from matched lines', g.data:find('c.log:1: ERROR needle', 1, true) ~= nil and not g.data:find('\27', 1, true), g.data)
  if vim.fn.executable('rg') == 1 then
    local function rg(a)
      return ft.format_grep(a.query, vim.system(ft.grep_command(a), { text = true, cwd = root }):wait())
    end
    local twenty = {}
    for i = 1, 20 do twenty[i] = 'exactlytwenty ' .. i end
    wf(root .. '/twenty.txt', table.concat(twenty, '\n') .. '\n')
    g = rg({ query = 'exactlytwenty' })
    check('grep: a file with exactly 20 matches shows all 20 and no "more than 20" note', select(2, g.data:gsub('\ntwenty.txt:%d+:', '')) == 20 and not g.data:find('more than 20', 1, true), g.data:sub(-200))
    twenty[21] = 'exactlytwenty 21'
    wf(root .. '/twenty.txt', table.concat(twenty, '\n') .. '\n')
    g = rg({ query = 'exactlytwenty' })
    check('grep: 21 matches show 20, counted as 20, with the note', select(2, g.data:gsub('\ntwenty.txt:%d+:', '')) == 20
      and g.data:find('^grep_search `exactlytwenty`: 20 matching lines in 1 file') ~= nil and g.data:find('[1 file with more than 20 matches shows only the first 20.]', 1, true) ~= nil, g.data:sub(-200))
    g = rg({ query = 'NEEDLEX' })
    check('grep: a match in the middle of a long line gives its byte column and a read_file pointer', g.data:find('wide.txt:1: …[^\n]*NEEDLEX[^\n]* %[col 302%]') ~= nil
      and g.data:find('read_file with filepath "wide.txt", start_line 1, end_line 1, start_col 102]', 1, true) ~= nil, g.data)
    r = read({ filepath = 'wide.txt', start_line = 1, start_col = 302 })
    check('grep\'s column leads read_file to the match', r.data:find('1\t… NEEDLEX', 1, true) ~= nil, r.data:sub(1, 160))
  end

  -- ===========================================================================================
  -- 5. The real request path: chat.messages (CodeCompanion's shape) -> adapter -> fake server.
  chat = cc.last_chat()
  chat.adapter.env.url = 'http://127.0.0.1:' .. port
  local function cc_call(id, name, a) return { role = 'llm', content = '', tools = { calls = { { id = id, type = 'function', ['function'] = { name = name, arguments = vim.json.encode(a) } } } } } end
  local function cc_result(id, text) return { role = 'tool', content = text, tools = { call_id = id } } end
  -- Two real streamed turns first: the server's count must reach the adapter through the plugin's own
  -- chunk handling (chat:submit -> call_handler "parse_tokens"), once from a usage chunk and once from
  -- llama-server's timings alone. Masking below uses that count as the request size.
  local function sse_turn(text, last_chunk)
    local before = #requests()
    chat.adapter._local_ai_usage = nil
    wf(reply_file, 'SSE:' .. vim.json.encode({
      { id = 'c1', object = 'chat.completion.chunk', choices = { { index = 0, delta = { role = 'assistant', content = text } } } },
      last_chunk,
    }))
    chat:add_message({ role = 'user', content = 'say ' .. text })
    chat:submit()
    vim.wait(8000, function()
      return #requests() > before and chat.current_request == nil and vim.iter(chat.messages):any(function(x) return x.role == 'llm' and type(x.content) == 'string' and x.content:find(text, 1, true) ~= nil end)
    end, 50)
    return chat.adapter._local_ai_usage
  end
  local log_before = #vim.split(vim.trim(rd(vim.env.NVIM_LOCAL_TOKEN_LOG) or ''), '\n')
  local su = sse_turn('Streamed-one', { choices = {}, usage = { prompt_tokens = 27900, completion_tokens = 50, total_tokens = 27950 } })
  check('stream: a usage chunk reaches the adapter through chat:submit', su and su.source == 'usage' and su.prompt == 27900 and su.total == 27950, su)
  check('stream: the chat\'s token count is the server\'s', chat.tokens == 27950, chat.tokens)
  local loglines = vim.split(vim.trim(rd(vim.env.NVIM_LOCAL_TOKEN_LOG) or ''), '\n')
  local last_log = vim.json.decode(loglines[#loglines])
  check('stream: the turn writes one token log line (our estimate vs the server prompt)', #loglines == log_before + 1 and last_log.server_prompt == 27900 and last_log.est_tokens > 0, last_log)
  su = sse_turn('Streamed-two', { choices = { { index = 0, delta = {}, finish_reason = 'stop' } }, timings = { cache_n = 27400, prompt_n = 500, predicted_n = 50 } })
  check('stream: a timings-only final chunk reaches the adapter too', su and su.source == 'timings' and su.prompt == 27900 and su.total == 27950, su)
  wf(reply_file, 'OK')
  table.insert(chat.messages, { role = 'user', content = 'Run the tests, then fix main.tf.' })
  local window = ft.read_window({ filepath = 'main.tf' }).data
  for i = 1, 6 do
    table.insert(chat.messages, cc_call('r' .. i, 'read_file', { filepath = 'main.tf', start_line = (i - 1) * 150 % 400 + 1 }))
    table.insert(chat.messages, cc_result('r' .. i, i == 1 and window or ft.read_window({ filepath = 'main.tf', start_line = (i - 1) * 150 % 400 + 1 }).data))
  end
  local test_out = 'There was an error running `pytest`:\n' .. string.rep('E   AssertionError\n', 200)
  table.insert(chat.messages, cc_call('w1', 'run_command', { cmd = 'pytest' }))
  table.insert(chat.messages, cc_result('w1', test_out))
  for i = 7, 10 do
    table.insert(chat.messages, cc_call('r' .. i, 'grep_search', { query = 'attr_' .. i }))
    table.insert(chat.messages, cc_result('r' .. i, string.rep('main.tf:1: attr\n', 120)))
  end
  local snapshot = vim.deepcopy(chat.messages)
  check('request: masking sizes the request by the server count from the last turn', chat.adapter._local_ai_usage and chat.adapter._local_ai_usage.total == 27950, chat.adapter._local_ai_usage)
  local n0 = #requests()
  local okb, body = pcall(function()
    local copy = vim.tbl_map(function(x) return vim.tbl_extend('force', {}, x) end, chat.messages)
    return require('codecompanion.http').merge_body(chat.adapter, { messages = chat.adapter:map_roles(copy), tools = {} })
  end)
  check('request: the adapter builds the body', okb and type(body) == 'table' and type(body.messages) == 'table', body)
  local sent = okb and body.messages or {}
  local masked_tool = vim.tbl_filter(function(x) return x.role == 'tool' and x.content:find('elided to save context', 1, true) end, sent)
  check('request: old results go out as placeholders', #masked_tool >= 4, #masked_tool)
  local by_id = {}
  for _, x in ipairs(sent) do if x.role == 'tool' then by_id[x.tool_call_id] = x.content end end
  check('request: the run_command failure is masked in the request (older than 2 rounds)...', by_id.w1 and by_id.w1:find('^%[run_command') ~= nil, by_id.w1 and by_id.w1:sub(1, 80))
  check('request: ...the newest results go out whole', by_id.r10 == string.rep('main.tf:1: attr\n', 120))
  check('request: every assistant tool call still has its result', pairs_ok(sent))
  check('request: chat.messages is untouched', vim.deep_equal(snapshot, chat.messages))
  local wc = ps._write_calls(chat)
  check('write_calls (test gate, tf_check) still sees the real run_command result', #wc == 1 and wc[1].name == 'run_command' and wc[1].outcome == 'failed', wc)
  check('Context Guard\'s handoff transcript still sees the real output', cg._build_transcript(chat, 50000):find('AssertionError', 1, true) ~= nil)
  check('request: what was sent is noted for the token log', chat.adapter._local_ai_sent and chat.adapter._local_ai_sent.masked >= 4, chat.adapter._local_ai_sent)
  vim.wait(200, function() return false end)
  check('a masking pass is announced once', vim.iter(notes):any(function(x) return x.msg:find('old tool result%(s%) sent as placeholders') ~= nil end), notes)

  -- And over HTTP: the fake server receives the masked body and the windowed tool schema.
  local okr = pcall(function()
    chat:add_buf_message({ role = 'user', content = 'continue' })
    chat:submit()
  end)
  vim.wait(8000, function() return #requests() > n0 end, 50)
  local req = requests()[n0 + 1]
  check('http: a request reached the fake server', okr and req ~= nil, okr)
  if req then
    local masked_http = vim.tbl_filter(function(x) return x.role == 'tool' and type(x.content) == 'string' and x.content:find('elided to save context', 1, true) end, req.messages or {})
    check('http: the body carries the placeholders', #masked_http >= 4, #masked_http)
    local tools = {}
    for _, t in ipairs(req.tools or {}) do tools[(t['function'] or {}).name or '?'] = t['function'] end
    check('http: read_file\'s schema is the windowed one', tools.read_file and tools.read_file.description:find('1-based', 1, true) ~= nil, tools.read_file)
    check('http: grep_search\'s schema is the compact one', tools.grep_search and tools.grep_search.description:find('path:line', 1, true) ~= nil, tools.grep_search)
    check('http: still pinned to the chat slot', req.id_slot == 0, req.id_slot)
  end
end, debug.traceback)
check('spec ran without error', ok, err)

if srv then pcall(srv.kill, srv, 9) end
print(string.format('RESULT tool_output_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
