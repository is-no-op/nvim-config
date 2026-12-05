-- lib/reply_cap.lua: a streamed tool call cut off at the reply limit is stored with truncated arguments, and
-- llama-server answers HTTP 500 to any later request that carries them. Code sends such arguments as {}.
-- Unit checks, then end to end with a real chat against tests/fake_llama.py. Run via tests/run.sh.
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra and vim.inspect(extra, { newline = ' ', indent = '' }) or '') end
end
local function rd(p) local f = io.open(p, 'rb'); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function wf(p, s) vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p'); local f = io.open(p, 'wb'); f:write(s); f:close() end

vim.cmd('CodeCompanionChat Toggle')
vim.wait(5000, function() return package.loaded['local_ai.lib.context_guard'] ~= nil and require('codecompanion').last_chat() ~= nil end)

local ok, err = xpcall(function()
  local rc = require('local_ai.lib.reply_cap')

  -- Unit: a cut-off call's arguments go out as {} (llama-server 500s on any unparseable stored arguments)
  local E = 'You made an error in calling the create_file tool: "Expected comma or object end but found T_END at character 7001"'
  local hist = {
    { role = 'user', content = 'go' },
    { role = 'assistant', content = '', tool_calls = {
      { id = 'a', type = 'function', ['function'] = { name = 'create_file', arguments = '{"filepath": "x.sh", "content": "ec' } },
      { id = 'b', type = 'function', ['function'] = { name = 'read_file', arguments = '{"filepath": "y"}' } },
      { id = 'c', type = 'function', ['function'] = { name = 'read_file', arguments = { filepath = 'z' } } } } },
    { role = 'tool', tool_call_id = 'a', content = E },
  }
  local before = vim.deepcopy(hist)
  local sout, nfix = rc.sanitize(hist)
  check('sanitize: the cut-off call gets {} and is counted', nfix == 1 and sout[2].tool_calls[1]['function'].arguments == '{}'
    and sout[2].tool_calls[1].id == 'a' and sout[2].tool_calls[1]['function'].name == 'create_file', { nfix, sout[2] })
  check('sanitize: valid string and table arguments are left as they are', sout[2].tool_calls[2]['function'].arguments == '{"filepath": "y"}'
    and type(sout[2].tool_calls[3]['function'].arguments) == 'table')
  check('sanitize: the tool result and other messages are kept', #sout == 3 and sout[3] == hist[3] and sout[1] == hist[1], { #sout, sout[3] == hist[3], sout[1] == hist[1] })
  check('sanitize: the caller\'s messages are not modified', vim.deep_equal(hist, before))
  local _, n0fix = rc.sanitize({ { role = 'assistant', content = 'hi' }, { role = 'assistant', tool_calls = { { ['function'] = { arguments = '"str"' } } } } })
  check('sanitize: arguments that are JSON but not an object count as cut off too', n0fix == 1)
  check('sanitize: nil and empty input are safe', rc.sanitize(nil) == nil and #rc.sanitize({}) == 0)
  local _, nclean = rc.sanitize({ { role = 'user', content = 'x' }, { role = 'assistant', content = 'y' } })
  check('sanitize: a history without tool calls is untouched', nclean == 0)

  -- End to end: the fake server streams one create_file call whose arguments stop mid-JSON
  -- (finish_reason "length"), then answers in text.
  local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
  local sdir = vim.fn.tempname(); vim.fn.mkdir(sdir, 'p')
  local port_file, reply_file, log_file = sdir .. '/port', sdir .. '/reply', sdir .. '/requests.log'
  local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
  vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
  local function reqs()
    local out = {}
    for line in (rd(log_file) or ''):gmatch('[^\n]+') do local okj, b = pcall(vim.json.decode, line); if okj then table.insert(out, b) end end
    return out
  end
  local cc = require('codecompanion')
  local function run(args_json, fname)
    wf(reply_file, 'SSE:' .. vim.json.encode({
      { id = 'c1', object = 'chat.completion.chunk', choices = { { index = 0, delta = { role = 'assistant', content = '',
        tool_calls = { { index = 0, id = 'call_{N}', type = 'function', ['function'] = { name = 'create_file', arguments = args_json } } } } } } },
      { id = 'c1', object = 'chat.completion.chunk', choices = { { index = 0, delta = {}, finish_reason = 'length' } } },
    }))
    local n0 = #reqs()
    vim.cmd('CodeCompanionChat')
    local chat = cc.last_chat()
    chat.adapter.env.url = 'http://127.0.0.1:' .. rd(port_file)
    require('codecompanion.interactions.chat.tools.approvals'):set_mode(chat.bufnr, { mode = 'yolo' })
    chat.tool_registry:add('create_file')
    chat:add_message({ role = 'user', content = 'Write ' .. fname .. '.' })
    chat:submit()
    vim.wait(10000, function() return #reqs() >= n0 + 1 end, 50)
    wf(reply_file, 'I will write it in parts.')
    vim.wait(10000, function() return #reqs() >= n0 + 2 and chat.current_request == nil end, 50)
    local tm = vim.tbl_filter(function(m) return m.role == 'tool' end, chat.messages)
    local nxt = reqs()[n0 + 2]
    -- every stored tool call in the next request must parse (llama-server would answer 500 otherwise)
    local args_ok, nargs = true, 0
    for _, m in ipairs(nxt and nxt.messages or {}) do
      for _, c in ipairs(m.tool_calls or {}) do
        nargs = nargs + 1
        local a = c['function'] and c['function'].arguments
        local okd, v = pcall(vim.json.decode, type(a) == 'string' and a or vim.json.encode(a))
        if not okd or type(v) ~= 'table' then args_ok = false end
      end
    end
    -- what the chat itself keeps (CodeCompanion stores calls as message.tools.calls; the sanitizer only
    -- changes what is sent)
    local kept_bad = vim.iter(chat.messages):any(function(m)
      return vim.iter(m.tools and m.tools.calls or m.tool_calls or {}):any(function(c)
        local a = c['function'] and c['function'].arguments
        return type(a) == 'string' and not pcall(vim.json.decode, a)
      end)
    end)
    return chat, tm[1] and tostring(tm[1].content) or '', { args_ok = args_ok, nargs = nargs, kept_bad = kept_bad, sent = nxt ~= nil }
  end

  local long = vim.json.encode({ filepath = 'deploy.sh', content = string.rep('echo step\n', 900) }):sub(1, 7000)
  local _, tc, rq = run(long, 'deploy.sh')
  check('e2e: the tool result is CodeCompanion\'s plain error', tc:find('You made an error in calling the create_file tool', 1, true) ~= nil, tc:sub(1, 300))
  check('e2e: a next request was sent', rq.sent == true, rq)
  check('e2e: the next request carries the cut-off call with parseable arguments', rq.args_ok and rq.nargs >= 1, rq)
  check('e2e (control): the chat itself still holds the cut-off arguments, so the sanitizer is what fixed the request', rq.kept_bad == true, rq)
  check('e2e: the file was not created', vim.fn.filereadable(vim.uv.cwd() .. '/deploy.sh') == 0)

  local _, _, rq2 = run('{"filepath": "a.sh", "content": "echo hi', 'a.sh')
  check('e2e: a short malformed call is also sent with parseable arguments', rq2.args_ok and rq2.nargs >= 1, rq2)
  pcall(function() srv:kill(15) end)
  vim.fn.delete(sdir, 'rf')
end, debug.traceback)
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end
print(string.format('RESULT reply_cap_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
