-- Tests for lib/write_guard.lua and tools/overwrite_file.lua: a whole-file write that would not
-- change the file is refused by code, without writing or asking. No model or server needed.
-- Run via tests/run.sh (throwaway git repo on branch feat/foo).
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra ~= nil and vim.inspect(extra) or '') end
end
local function wf(p, s) vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p'); local f = io.open(p, 'wb'); f:write(s); f:close() end
local function rd(p) local f = io.open(p, 'rb'); if not f then return nil end local s = f:read('*a'); f:close(); return s end

local ok, err = xpcall(function()
  vim.wait(5000, function() return package.loaded['codecompanion'] ~= nil end)
  local wg = require('local_ai.lib.write_guard')
  local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
  local f = dir .. '/main.tf'
  wf(f, 'resource "x" "y" {\n  a = 1\n}\n')

  -- unchanged(): what counts as "no change"
  check('same content: refused', (wg.unchanged(f, 'resource "x" "y" {\n  a = 1\n}\n') or ''):find('No change: `' .. f .. '` already has exactly this content', 1, true) ~= nil)
  check('same content without the final newline: refused', wg.unchanged(f, 'resource "x" "y" {\n  a = 1\n}') ~= nil)
  check('same content with CRLF line endings: refused', wg.unchanged(f, 'resource "x" "y" {\r\n  a = 1\r\n}\r\n') ~= nil)
  check('one character different: allowed', wg.unchanged(f, 'resource "x" "y" {\n  a = 2\n}\n') == nil)
  check('different indentation: allowed', wg.unchanged(f, 'resource "x" "y" {\n    a = 1\n}\n') == nil)
  check('missing file: allowed (the tool reports it)', wg.unchanged(dir .. '/nope.tf', 'x') == nil)
  check('bad arguments: allowed (the tool reports them)', wg.unchanged(nil, 'x') == nil and wg.unchanged(f, nil) == nil
    and wg.unchanged(vim.NIL, vim.NIL) == nil and wg.unchanged('', '') == nil)
  check('the refusal says what to do next', (wg.unchanged(f, rd(f)) or ''):find('change the lines it names', 1, true) ~= nil)

  -- relative paths resolve under the working directory
  local cwd = vim.uv.cwd()
  vim.cmd('cd ' .. vim.fn.fnameescape(dir))
  check('relative path: refused when unchanged', wg.unchanged('main.tf', rd(f)) ~= nil)
  check('relative path with ./: refused when unchanged', wg.unchanged('./main.tf', rd(f)) ~= nil)
  vim.cmd('cd ' .. vim.fn.fnameescape(cwd))

  -- a loaded buffer with unsaved edits is what the tool would overwrite, so it wins over the disk
  local g = dir .. '/buf.tf'
  wf(g, 'on disk\n')
  vim.cmd('edit ' .. vim.fn.fnameescape(g))
  local b = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { 'in the buffer' })
  check('loaded buffer: its unsaved text counts', wg.unchanged(g, 'in the buffer\n') ~= nil and wg.unchanged(g, 'on disk\n') == nil)
  vim.cmd('bwipeout! ' .. b)

  -- decide(): per-turn memory of versions, refusal count, stop
  local st = wg.new_state()
  local r1, s1 = wg.decide(st, 'a.tf', 'A', 'A')
  check('decide: no change is refused, not yet stopped', r1 and r1:find('^No change') and s1 == false and st.refusals == 1, { r1, s1 })
  wg.record(st, wg.abs_path('a.tf'), 'A'); wg.record(st, wg.abs_path('a.tf'), 'B')
  local r2, s2 = wg.decide(st, 'a.tf', 'A\n', 'C')
  check('decide: going back to a version held earlier this turn is refused', r2 and r2:find('^Not written: `a.tf` already held exactly this content earlier') and s2 == false, r2)
  check('decide: a new version is allowed and does not count', wg.decide(st, 'a.tf', 'D', 'C') == nil and st.refusals == 2)
  check('decide: another file\'s versions do not count', wg.decide(st, 'b.tf', 'A', 'Z') == nil)
  local r3, s3 = wg.decide(st, 'a.tf', 'B', 'C')
  check('decide: the third refusal stops the turn and says so', r3 and s3 == true and r3:find('That makes 3 refused writes this turn, so the turn is stopped here', 1, true) ~= nil, r3)

  -- wrap(): refuses before the builtin runs; otherwise the builtin runs with the same arguments
  local calls = {}
  local base = { name = 'fake', cmds = { function(_, args, opts) table.insert(calls, args); opts.output_cb({ status = 'success', data = 'ran' }) end },
    opts = { require_confirmation_after = true } }
  local tool = wg.wrap(base)
  local out
  tool.cmds[1]({}, { filepath = f, content = rd(f) }, { output_cb = function(o) out = o end })
  check('wrap: a no-change write never reaches the builtin', #calls == 0 and out.status == 'error' and out.data:find('No change', 1, true) ~= nil, out)
  tool.cmds[1]({}, { filepath = f, content = 'new' }, { output_cb = function(o) out = o end })
  check('wrap: a real change runs the builtin unchanged', #calls == 1 and calls[1].content == 'new' and out.data == 'ran', { calls, out })
  check('wrap: the builtin module itself is not modified', base.cmds[1] ~= tool.cmds[1] and tool.opts.require_confirmation_after == true)

  -- wrap() with a chat: per-turn memory, oscillation, stop on the third refusal, reset on your next message
  wg._reset()
  local stopped = 0
  local fchat = { bufnr = 9901, messages = { { role = 'user', content = 'make it valid' } }, stop = function() stopped = stopped + 1 end }
  local h = dir .. '/osc.tf'
  wf(h, 'v0\n')
  local real_calls = {}
  local writer = wg.wrap({ cmds = { function(_, args, opts) table.insert(real_calls, args.content); wf(h, args.content); opts.output_cb({ status = 'success', data = 'ok' }) end } })
  local outs = {}
  local function w(content) writer.cmds[1]({ chat = fchat }, { filepath = h, content = content }, { output_cb = function(o) table.insert(outs, o) end }) end
  w('v1\n'); w('v2\n')
  w('v1\n') -- back to v1: refused (1)
  w('v0\n') -- the version before the turn's first write: refused (2)
  check('wrap: A, B, then A again is refused; so is the version replaced at the start', #real_calls == 2 and outs[3].status == 'error'
    and outs[3].data:find('^Not written') ~= nil and outs[4].status == 'error' and rd(h) == 'v2\n', { real_calls, outs })
  w('v2\n') -- unchanged: refused (3) -> stop at the tool loop's next automatic resubmission
  local reset_called = false
  fchat:submit({ auto_submit = true, callback = function() reset_called = true end }) -- what agent_loop.after_tools does
  check('wrap: the third refusal drops the automatic resubmission and stops the chat once', stopped == 1 and reset_called
    and outs[5].data:find('turn is stopped', 1, true) ~= nil and rawget(fchat, 'submit') == nil, { stopped, reset_called, outs[5] })
  table.insert(fchat.messages, { role = 'user', content = 'try once more' })
  outs = {}
  w('v1\n')
  check('wrap: your next message starts a new turn (old versions allowed again)', outs[1].status == 'success' and #real_calls == 3, outs)
  local rejected = wg.wrap({ cmds = { function(_, _, opts) opts.output_cb({ status = 'error', data = 'rejected by user' }) end } })
  outs = {}
  rejected.cmds[1]({ chat = fchat }, { filepath = h, content = 'never written\n' }, { output_cb = function(o) table.insert(outs, o) end })
  w('never written\n')
  check('wrap: content the builtin did not write (rejected diff) is not remembered', outs[2] and outs[2].status == 'success', outs)
  local seen_opts
  local passthru = wg.wrap({ cmds = { function(_, _, opts) seen_opts = opts; opts.output_cb({ status = 'success' }) end } })
  passthru.cmds[1]({}, { filepath = dir .. '/new.tf', content = 'x' }, { output_cb = function() end, extra = 42 })
  check('wrap: the builtin gets the caller\'s other opts too', seen_opts and seen_opts.extra == 42)
  local badargs
  local bad = wg.wrap({ cmds = { function(_, args) badargs = args end } })
  bad.cmds[1]({}, { filepath = vim.NIL, content = vim.NIL }, { output_cb = function() end })
  check('wrap: bad arguments go to the builtin, which reports them', badargs ~= nil)

  -- the real tool module and the merged config
  local real = require('local_ai.tools.overwrite_file')
  local builtin = require('codecompanion.interactions.chat.tools.builtin.overwrite_file')
  check('tools/overwrite_file: same name, schema and output handlers as the builtin', real.name == builtin.name
    and vim.deep_equal(real.schema, builtin.schema) and type(real.output) == 'table'
    and real.output.success == builtin.output.success and real.output.error == builtin.output.error, real.name)
  out = nil
  real.cmds[1]({}, { filepath = f, content = rd(f) }, { output_cb = function(o) out = o end })
  check('tools/overwrite_file: refuses a no-change write', out and out.status == 'error' and out.data:find('No change', 1, true) ~= nil, out)
  local cfg = require('codecompanion.config').interactions.chat.tools.overwrite_file
  check('config: overwrite_file points at the local module', cfg and cfg.path == 'local_ai.tools.overwrite_file', cfg and cfg.path)
  check('config: the builtin options are kept (diff review after, no approval before)', cfg and cfg.opts
    and cfg.opts.require_confirmation_after == true and cfg.opts.require_approval_before == false, cfg and cfg.opts)

  -- End to end: a real chat, the real tool registry and orchestrator, and a fake server that answers
  -- every request with the same overwrite_file call (the eval's loop). The turn must stop after the
  -- third refusal, with no fourth request.
  wg._reset()
  local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
  local sdir = vim.fn.tempname(); vim.fn.mkdir(sdir, 'p')
  local port_file, reply_file, log_file = sdir .. '/port', sdir .. '/reply', sdir .. '/requests.log'
  local loop_file = vim.uv.cwd() .. '/loop.tf'
  wf(loop_file, 'x = 1\n')
  wf(reply_file, 'SSE:' .. vim.json.encode({
    { id = 'c1', object = 'chat.completion.chunk', choices = { { index = 0, delta = { role = 'assistant', content = '',
      tool_calls = { { index = 0, id = 'call_{N}', type = 'function', ['function'] = { name = 'overwrite_file',
        arguments = vim.json.encode({ filepath = 'loop.tf', content = 'x = 1\n' }) } } } } } } },
    { id = 'c1', object = 'chat.completion.chunk', choices = { { index = 0, delta = {}, finish_reason = 'tool_calls' } } },
  }))
  local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
  vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
  local nreq = function() local n = 0; for _ in (rd(log_file) or ''):gmatch('[^\n]+') do n = n + 1 end; return n end
  local warned = {}
  local real_notify = vim.notify
  -- Only nvim-local's own notices count: language servers (e.g. terraform-ls's "single file" warning for
  -- loop.tf) can notify first, in any order, and must not end the wait or shift the checked message.
  vim.notify = function(m, lvl)
    m = tostring(m)
    if not m:find('^LSP%[') then table.insert(warned, m) end
    if lvl ~= vim.log.levels.WARN then return real_notify(m, lvl) end
  end
  local cc = require('codecompanion')
  vim.cmd('CodeCompanionChat')
  local chat = cc.last_chat()
  chat.adapter.env.url = 'http://127.0.0.1:' .. rd(port_file)
  chat.tool_registry:add('overwrite_file')
  chat:add_message({ role = 'user', content = 'Make loop.tf valid.' })
  chat:submit()
  -- Regression: terraform-ls used to warn first and fail this spec now and then; make that happen every run.
  vim.notify('LSP[terraformls] Some capabilities may be reduced when editing a single file.', vim.log.levels.WARN)
  vim.wait(20000, function() return #warned > 0 and chat.current_request == nil end, 50)
  vim.wait(1500) -- would a fourth request follow?
  local tool_msgs = vim.tbl_filter(function(m) return m.role == 'tool' end, chat.messages)
  if os.getenv('WG_DEBUG') then
    for i, m in ipairs(chat.messages) do print('MSG', i, m.role, (m.tools and m.tools.call_id) or '', (m.tools and m.tools.calls and #m.tools.calls) or '', tostring(m.content):sub(1, 70):gsub('\n', ' ')) end
    print('WARNED', vim.inspect(warned))
  end
  check('e2e: the loop stops after the third refusal (3 requests, no 4th)', nreq() == 3, nreq())
  check('e2e: three refusals reached the chat, the last one saying it stops', #tool_msgs == 3
    and tostring(tool_msgs[3].content):find('turn is stopped', 1, true) ~= nil, vim.tbl_map(function(m) return tostring(m.content):sub(1, 60) end, tool_msgs))
  check('e2e: you are told why the turn stopped', (warned[1] or ''):find('stopped the turn: the model kept rewriting `loop.tf`', 1, true) ~= nil, warned)
  check('e2e: the file was never touched', rd(loop_file) == 'x = 1\n')
  check('e2e: the chat is free again (no request running, normal submit restored)', chat.current_request == nil and rawget(chat, 'submit') == nil)
  -- your next message goes through normally (a plain text reply this time)
  wf(reply_file, 'Understood.')
  local before = nreq()
  chat:add_message({ role = 'user', content = 'Stop rewriting it.' })
  chat:submit()
  vim.wait(8000, function() return nreq() > before and chat.current_request == nil end, 50)
  check('e2e: your next message is sent', nreq() == before + 1, { before, nreq() })
  vim.notify = real_notify
  pcall(function() srv:kill(15) end)
  vim.fn.delete(sdir, 'rf')

  vim.fn.delete(dir, 'rf')
end, debug.traceback)
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end
print(string.format('RESULT write_guard_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
