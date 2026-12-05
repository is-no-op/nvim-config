-- Deterministic tests for /implement's test check before the code (lib/test_gate.lua, plan 4.2):
-- phase 1 writes the test, code runs it and checks it fails for the right reason, you approve, phase
-- 2 writes the code. Against tests/fake_llama.py (no model). Run via tests/run.sh (throwaway git
-- repo on branch feat/foo).
local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra ~= nil and vim.inspect(extra) or '') end
end
local notes = {}
vim.notify = function(m) table.insert(notes, tostring(m)) end
local function rd(p) local f = io.open(p); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function wf(p, s) vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p'); local f = io.open(p, 'w'); f:write(s); f:close() end
local root = vim.fn.getcwd()

local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
local port_file, reply_file, log_file = dir .. '/port', dir .. '/reply', dir .. '/requests.log'
wf(reply_file, 'OK')
local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
local port = rd(port_file)
vim.wait(5000, function() return package.loaded['codecompanion'] ~= nil end)
local cc, ps = require('codecompanion'), require('local_ai.lib.plan_store')
local gate = require('local_ai.lib.test_gate')
gate.SEND_DELAY_MS = 50
vim.api.nvim_create_autocmd('User', { pattern = 'CodeCompanionChatCreated', callback = function(ev)
  local c = ev.data and cc.buf_get_chat(ev.data.bufnr)
  if c then c.adapter.env.url = 'http://127.0.0.1:' .. port end
end })
local function requests()
  local out = {}
  for line in (rd(log_file) or ''):gmatch('[^\n]+') do local ok, b = pcall(vim.json.decode, line); if ok then table.insert(out, b) end end
  return out
end
local function busy(c) return c.current_request ~= nil or c._turn_in_progress end
local function run_skill(cmd)
  local n = #requests()
  vim.cmd(cmd)
  vim.wait(8000, function() return #requests() > n end, 50)
  local c = cc.last_chat()
  vim.wait(5000, function() return not busy(c) end, 50)
  vim.wait(300)
  local b = requests()[n + 1] or {}
  local last = b.messages and b.messages[#b.messages] or {}
  return c, type(last.content) == 'string' and last.content or ''
end
-- Tool calls as CodeCompanion records them: { tool, path-or-cmd, result }.
local function add_calls(chat, list)
  for _, c in ipairs(list) do
    local id = 'g' .. tostring(math.random(1e9))
    local args = c[1] == 'run_command' and { cmd = c[2] } or { filepath = c[2] }
    table.insert(chat.messages, { role = 'llm', content = '', tools = { calls = { { id = id, ['function'] = { name = c[1], arguments = vim.json.encode(args) } } } } })
    table.insert(chat.messages, { role = 'tool', tools = { call_id = id, id = id, name = c[1] }, content = c[3] })
  end
end
local function buf_text(c) return table.concat(vim.api.nvim_buf_get_lines(c.bufnr, 0, -1, false), '\n') end
local OKRUN = 'Ran 1 test\n\nOK'
local ASSERT_FAIL = 'There was an error running the `python3 -m unittest -q` command:\nFAIL: test_qty (tests.test_r.T)\nAssertionError: 0 != 8\nFAILED (failures=1)'
local IMPORT_FAIL = "There was an error running the `python3 -m unittest -q` command:\nERROR: tests.test_r (unittest.loader._FailedTest)\nImportError: cannot import name 'reorder_qty' from 'inventory.store'\nFAILED (errors=1)"

local ok, err = xpcall(function()
  -- ---- which files are tests ----
  for path, want in pairs({
    ['tests/test_r.py'] = true, ['test_r.py'] = true, ['inventory/store.py'] = false, ['pkg/foo_test.go'] = true,
    ['src/a.test.ts'] = true, ['web/a.spec.jsx'] = true, ['spec/x_spec.lua'] = true, ['lib/testing.py'] = false,
    ['contest.py'] = false, ['./tests/x.py'] = true, ['app/__tests__/a.js'] = true, ['src/FooTest.java'] = true,
  }) do
    check('is_test_path ' .. path, gate.is_test_path(path) == want)
  end

  -- ---- how a red run is judged ----
  local function cls(out, code) return (gate.classify(out, code)) end
  check('classify: passing run is refused', cls(OKRUN, 0) == 'passes' and not select(2, gate.classify(OKRUN, 0)))
  check('classify: no run is refused', cls(nil, nil) == 'not_run')
  check('classify: unittest assertion failure is a proper red', cls(ASSERT_FAIL, 1) == 'assertion' and select(2, gate.classify(ASSERT_FAIL, 1)))
  check('classify: import of a function that does not exist yet is a proper red', cls(IMPORT_FAIL, 1) == 'missing')
  check('classify: pytest collection error for a missing name is a proper red (not "no tests")',
    cls("collected 0 items / 1 error\nE   ImportError: cannot import name 'reorder_qty'", 2) == 'missing')
  check('classify: AttributeError is a missing symbol', cls("AttributeError: 'Inventory' object has no attribute 'reorder_suggestions'", 1) == 'missing')
  check('classify: go undefined symbol is a missing symbol', cls('./store_test.go:9:2: undefined: ReorderQty\nFAIL\tinv [build failed]', 1) == 'missing')
  check('classify: python syntax error is refused', cls('  File "tests/test_r.py", line 3\n    def test(:\nSyntaxError: invalid syntax', 1) == 'syntax')
  check('classify: go syntax error is refused', cls('./a_test.go:4:1: syntax error: unexpected }', 1) == 'syntax')
  check('classify: no tests ran is refused', cls('\n----------------------------------------------------------------------\nRan 0 tests in 0.000s\n\nNO TESTS RAN', 5) == 'no_tests')
  -- Rust (outputs captured from real cargo runs, 2026-12-03)
  local RS_SYNTAX = 'error: this file contains an unclosed delimiter\n  --> src/lib.rs:22:3\n   |\n22 | }\n   | -^\n\nerror: could not compile `task` (lib) due to 1 previous error'
  local RS_PARSE = 'error: expected one of `!` or `::`, found `:`\n --> src/lib.rs:166:10'
  local RS_TYPE = 'error[E0308]: mismatched types\n --> src/lib.rs:5:9\n  |\n  = note: expected `u32`, found `&str`'
  local RS_MISSING = 'error[E0425]: cannot find function `parse` in the crate root\n --> tests/t.rs:3:13'
  local RS_ASSERT = "running 5 tests\nbasic --- FAILED\n..\nfailures:\n\n---- basic stdout ----\n\nthread 'basic' (26969282) panicked at tests/t.rs:8:5:\nassertion `left == right` failed\n  left: None\n right: Some((\"b\", 2))\n\nfailures:\n    basic\n\ntest result: FAILED. 4 passed; 1 failed"
  check('classify: rust unclosed delimiter is refused as syntax', cls(RS_SYNTAX, 101) == 'syntax')
  check('classify: rust parse error is refused as syntax', cls(RS_PARSE, 101) == 'syntax')
  check('classify: rust type error is not syntax', cls(RS_TYPE, 101) ~= 'syntax', cls(RS_TYPE, 101))
  check('classify: rust missing function is a missing symbol', cls(RS_MISSING, 101) == 'missing')
  check('classify: rust assertion is a proper red', cls(RS_ASSERT, 101) == 'assertion')
  local rset, rn = ps._test_failures(RS_ASSERT .. '\ntest tests::other ... FAILED\ntest tests::fine ... ok')
  check('cargo test: failing test names are read', rn == 2 and rset.basic and rset['tests::other'] and not rset['tests::fine'], rset)
  local trimmed = gate.trim_output('warning: unused variable: `x`\n --> src/lib.rs:2:9\n  |\n2 |     let x = 1;\n\nwarning: `t` (lib) generated 1 warning\n' .. RS_ASSERT)
  check('repair output drops compiler warnings, keeps the failures', not trimmed:find('unused variable', 1, true)
    and not trimmed:find('generated 1 warning', 1, true) and trimmed:find("panicked at tests/t.rs:8:5", 1, true) ~= nil, trimmed)
  check('repair output without warnings is unchanged', gate.trim_output(RS_ASSERT) == RS_ASSERT)
  check('classify: another error is accepted but flagged', cls('TypeError: unsupported operand', 1) == 'other' and select(2, gate.classify('TypeError: x', 1)))

  -- ---- /implement starts in phase 1 in a project with tests ----
  wf(root .. '/tests/test_existing.py', 'import unittest\n')
  wf(root .. '/.ai/tickets/070-qty.md', '# 070: Reorder quantity\ndepends_on: []\n\n## Acceptance\n- test_qty\n\nExamples from the spec (use these exact values in the tests):\n- Spec item 1: reorder_at=5, quantity=2 → 8\n')
  wf(root .. '/.ai/plans/feat-foo.md', '# Plan: R\n\n## Goal\nr\n\n## Active Decisions\n- x\n\n## Checklist\n- [ ] **1** 070-qty: Reorder quantity\n\n## Current Status\n- **Active step:** 1 070-qty: Reorder quantity\n- **Latest Handoff:** x\n')
  local chat, last = run_skill('CodeCompanion /implement .ai/tickets/070-qty.md')
  local meta = ps.skill_meta(chat.bufnr)
  check('/implement in a project with tests starts in phase 1 (test)', meta and meta.phase == 'test', meta)
  check('/implement phase 1 prompt', last:find('Phase 1 (test): write the acceptance test only, run it, see it fail, and stop.', 1, true) ~= nil, last:sub(-300))
  check('/implement system prompt describes both phases', vim.iter(requests()):any(function(b)
    return vim.iter(b.messages or {}):any(function(m) return type(m.content) == 'string' and m.content:find('Phase 2 (implement)', 1, true) ~= nil end)
  end))
  check('the fake reply wrote no test: you are told, phase stays 1', meta.phase == 'test' and buf_text(chat):find('no test file was written', 1, true) ~= nil, buf_text(chat):sub(-400))

  -- [x] is refused while the test isn't approved.
  local res = ps.tool_def().cmds[1]({ chat = chat }, { mode = 'check_step', step_match = '1' })
  check('[x] refused before the test is approved', res.status == 'error' and res.data:find("before its test is approved", 1, true) ~= nil, res)

  -- ---- a proper red: shown to you, waiting for approval ----
  wf(root .. '/tests/test_r.py', 'import unittest\nfrom inventory.store import reorder_qty\n\nclass T(unittest.TestCase):\n    def test_qty(self):\n        self.assertEqual(reorder_qty(5, 2), 8)\n')
  add_calls(chat, { { 'create_file', 'tests/test_r.py', 'Created tests/test_r.py' }, { 'run_command', 'python3 -m unittest -q', IMPORT_FAIL } })
  check('after a red run (model\'s own run, no .ai/test-command): decided', gate.after_turn(chat) == 'decided')
  check('waiting for your approval', meta.phase == 'awaiting', meta.phase)
  vim.wait(1000)
  do
    local st = require('local_ai.lib.context_guard').get_status(chat.bufnr) or {}
    check('the chat is not left busy by the check message', not busy(chat) and not st.rolling,
      { req = chat.current_request ~= nil, turn = chat._turn_in_progress, rolling = st.rolling, phase = st.phase })
  end
  local shown = buf_text(chat)
  check('message: test file, why it fails, the test itself', shown:find('Test check before the code', 1, true) and shown:find('tests/test_r.py', 1, true)
    and shown:find("doesn't exist yet, as expected", 1, true) and shown:find('assertEqual(reorder_qty(5, 2), 8)', 1, true), shown:sub(-1200))
  check('message: asks you to approve', shown:find('Reply **approve**', 1, true) ~= nil)
  check('the model gets the instructions for after your answer (hidden)', vim.iter(chat.messages):any(function(m)
    return m.role == 'system' and type(m.content) == 'string' and m.content:find('If they approve it, start phase 2', 1, true) ~= nil end))
  check('auto-mark does nothing while waiting, even after a passing run', (function()
    add_calls(chat, { { 'edit_file', 'inventory/store.py', 'Edited' }, { 'run_command', 'python3 -m unittest -q', OKRUN } })
    local r = ps.auto_mark_implement(chat)
    for _ = 1, 4 do table.remove(chat.messages) end
    return r == nil
  end)())

  -- A revision request sends it back to phase 1.
  table.insert(chat.messages, { role = 'user', content = 'Change the expected value to 8 and add the zero case.' })
  check('a change request returns to phase 1', gate.on_submit(chat) == 'revise' and meta.phase == 'test' and meta.sent_back == false, meta.phase)
  check('the same message is handled once (ChatSubmitted fires per resend)', gate.on_submit(chat) == nil)

  -- Model's next round passes on an assertion; then you approve.
  add_calls(chat, { { 'edit_file', 'tests/test_r.py', 'Edited tests/test_r.py' }, { 'run_command', 'python3 -m unittest -q', ASSERT_FAIL } })
  gate.after_turn(chat)
  check('second round: assertion failure accepted', meta.phase == 'awaiting' and buf_text(chat):find('fails on an assertion', 1, true) ~= nil)
  check('a code message is never taken as your approval', not ps._is_user_words(gate.PREFIX .. ' approve'))
  table.insert(chat.messages, { role = 'user', content = 'Looks good, implement it.' })
  check('approval starts phase 2', gate.on_submit(chat) == 'approved' and meta.phase == 'implement', meta.phase)
  local ticket = rd(root .. '/.ai/tickets/070-qty.md') or ''
  check('approval recorded in the ticket', ticket:find('## Status\n- Test written and approved (', 1, true) and ticket:find('): tests/test_r.py', 1, true), ticket)
  check('approved_in reads it back', gate.approved_in(ticket) == 'tests/test_r.py', gate.approved_in(ticket))
  res = ps.tool_def().cmds[1]({ chat = chat }, { mode = 'check_step', step_match = '1' })
  check('[x] no longer refused for the test check in phase 2', not (res.data or ''):find('before its test is approved', 1, true), res)

  -- A new /implement of the same ticket starts at phase 2.
  local chat2, last2 = run_skill('CodeCompanion /implement .ai/tickets/070-qty.md')
  check('a ticket with an approved test starts at phase 2', ps.skill_meta(chat2.bufnr).phase == 'implement'
    and last2:find('Phase 2 (implement): the acceptance test is already written and approved (tests/test_r.py)', 1, true) ~= nil, last2:sub(-300))

  -- ---- refused reds go back to the model once, then to you ----
  wf(root .. '/.ai/tickets/071-render.md', '# 071: Render\n\n## Acceptance\n- test_render\n')
  local chat3 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  local meta3 = ps.skill_meta(chat3.bufnr)
  local before = #requests()
  add_calls(chat3, { { 'create_file', 'tests/test_render.py', 'Created' }, { 'run_command', 'python3 -m unittest -q', OKRUN } })
  gate.after_turn(chat3)
  vim.wait(4000, function() return #requests() > before end, 50)
  local sent = requests()[before + 1]
  local sent_text = sent and sent.messages[#sent.messages].content or ''
  check('a test that already passes goes back to the model', type(sent_text) == 'string' and sent_text:find('^Test check %(by code%): the new test already passes') ~= nil, sent_text)
  -- Same tools as the chat's own first request (/implement's tool group; no ask_questions).
  local first3 = requests()[before] or {}
  check('the send-back keeps the chat\'s tools', sent and #(sent.tools or {}) > 0 and #(sent.tools or {}) == #(first3.tools or {}),
    { sent = sent and #(sent.tools or {}), first = #(first3.tools or {}) })
  check('the send-back offers no ask_questions', sent and not vim.iter(sent.tools or {}):any(function(t)
    return (t['function'] or {}).name == 'ask_questions' end))
  check('sent back once: still phase 1', meta3.sent_back == true)
  vim.wait(5000, function() return not busy(chat3) end, 50)
  vim.wait(300)
  -- The fake reply changed nothing, so the turn end checks again: refused again -> shown to you.
  check('refused twice: shown to you with the reason', meta3.phase == 'awaiting' and buf_text(chat3):find('(still, after one retry)', 1, true) ~= nil, meta3.phase)

  -- Non-test code changed in phase 1 is pointed out; no run after the test was written -> not_run.
  local chat4 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  local meta4 = ps.skill_meta(chat4.bufnr)
  meta4.sent_back = true -- skip the send-back to check the message directly
  add_calls(chat4, { { 'run_command', 'python3 -m unittest -q', ASSERT_FAIL }, { 'create_file', 'tests/test_render.py', 'Created' }, { 'edit_file', 'inventory/report.py', 'Edited' } })
  gate.after_turn(chat4)
  local t4 = buf_text(chat4)
  check('a run from before the test was written does not count (not run)', t4:find('Not run: no test run was seen after the test was written', 1, true) ~= nil, t4:sub(-800))
  check('code changed outside the tests before approval is pointed out', t4:find('Also changed outside the tests before approval: inventory/report.py', 1, true) ~= nil)

  -- Stopped turns and other phases are left alone.
  local chat5 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatStopped', data = { bufnr = chat5.bufnr } })
  add_calls(chat5, { { 'create_file', 'tests/test_render.py', 'Created' }, { 'run_command', 'python3 -m unittest -q', ASSERT_FAIL } })
  check('no check after a stopped turn', gate.after_turn(chat5) == nil and ps.skill_meta(chat5.bufnr).phase == 'test')
  check('no check outside phase 1', gate.after_turn(chat2) == nil)

  -- ---- your .ai/test-command is run by code when there is one ----
  wf(root .. '/.ai/test-command', 'python3 -m unittest -q\n')
  local chat6 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  add_calls(chat6, { { 'create_file', 'tests/test_render.py', 'Created' } })
  local ran
  check('runs .ai/test-command', gate.after_turn(chat6, { run = function(cmd, dir, cb) ran = { cmd, dir }; cb(ASSERT_FAIL, 1) end }) == 'running'
    and ran and ran[1] == 'python3 -m unittest -q' and ran[2] == root, ran)
  check('its result decides', ps.skill_meta(chat6.bufnr).phase == 'awaiting' and buf_text(chat6):find('`python3 -m unittest -q`: fails on an assertion', 1, true) ~= nil)
  os.remove(root .. '/.ai/test-command')

  -- ---- send() leaves your typing alone ----
  local chat7 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  local ib = chat7.ui and (chat7.ui.input_bufnr or (chat7.ui.input and chat7.ui.input.bufnr))
  if ib then
    local lines = vim.api.nvim_buf_get_lines(ib, 0, -1, false)
    table.insert(lines, 'my half-typed question')
    vim.api.nvim_buf_set_lines(ib, 0, -1, false, lines)
    check('no send-back over text you typed', gate._send(chat7, gate.PREFIX .. ' x') == false)
  else
    check('chat has a split input box', false)
  end

  -- ---- a rollover carries the work (same meta) and shows a waiting approval again ----
  check('inherit_skill arms the next chat', ps.inherit_skill(chat6.bufnr) == true)
  vim.cmd('CodeCompanionChat')
  vim.wait(2000, function() return cc.last_chat() and cc.last_chat().bufnr ~= chat7.bufnr end, 50)
  local fresh = cc.last_chat()
  vim.wait(1500, function() return buf_text(fresh):find('Test check before the code', 1, true) ~= nil end, 50)
  check('fresh chat continues the /implement work', ps.skill_chat(fresh.bufnr) == 'implement' and ps.skill_meta(fresh.bufnr) == ps.skill_meta(chat6.bufnr))
  check('meta follows the work to the fresh chat', ps.skill_meta(fresh.bufnr).bufnr == fresh.bufnr)
  check('the waiting approval is shown again there', buf_text(fresh):find('Test check before the code', 1, true) ~= nil, buf_text(fresh):sub(-300))
  check('other chats are not carried over', ps.inherit_skill(9999) == false)

  -- ---- paths the model gives are made relative to the project (seen live: an absolute path) ----
  local real = vim.uv.fs_realpath(root) or root
  check('relpath: ./x', gate.relpath('./tests/test_a.py', root) == 'tests/test_a.py')
  check('relpath: already relative', gate.relpath('tests/test_a.py', root) == 'tests/test_a.py')
  check('relpath: absolute under the root', gate.relpath(root .. '/tests/test_a.py', root) == 'tests/test_a.py', gate.relpath(root .. '/tests/test_a.py', root))
  check('relpath: absolute under the real root (/private/var vs /var)', gate.relpath(real .. '/tests/test_a.py', root) == 'tests/test_a.py'
    and gate.relpath(root .. '/tests/test_a.py', real) == 'tests/test_a.py', { real, root })
  local alias = real:match('^/private(/.*)$') or ('/private' .. real)
  check('relpath: the other spelling of the same root', gate.relpath(alias .. '/tests/test_a.py', root) == 'tests/test_a.py'
    or vim.uv.fs_realpath(alias) == nil, alias)
  check('relpath: outside the root left alone', gate.relpath('/etc/hosts', root) == '/etc/hosts')
  check('relpath: a sibling directory with the root as prefix is outside', gate.relpath(root .. 'x/tests/a.py', root) == root .. 'x/tests/a.py')

  local chat10 = run_skill('CodeCompanion /implement .ai/tickets/070-qty.md')
  local meta10 = ps.skill_meta(chat10.bufnr)
  meta10.phase, meta10.sent_back, meta10.ticket = 'test', true, '.ai/tickets/071-render.md'
  add_calls(chat10, { { 'create_file', root .. '/tests/test_render.py', 'Created' }, { 'edit_file', './inventory/report.py', 'Edited' },
    { 'run_command', 'python3 -m unittest -q', ASSERT_FAIL } })
  gate.after_turn(chat10)
  check('an absolute test path is shown relative', vim.deep_equal(meta10.test_files, { 'tests/test_render.py' }) and vim.deep_equal(meta10.other_files, { 'inventory/report.py' }), meta10)
  table.insert(chat10.messages, { role = 'user', content = 'approve' })
  gate.on_submit(chat10)
  local t71 = rd(root .. '/.ai/tickets/071-render.md') or ''
  check('the ticket records the relative path', gate.approved_in(t71) == 'tests/test_render.py', t71)

  -- Files from earlier rounds are kept, code files too (a send-back turn may touch only the test).
  local m = { test_files = { 'tests/test_a.py' }, other_files = { 'inventory/store.py' } }
  local c11 = { messages = {} }
  add_calls(c11, { { 'edit_file', 'tests/test_b.py', 'Edited' } })
  gate.collect_files(m, c11)
  check('collect_files keeps earlier test and code files', vim.deep_equal(m.test_files, { 'tests/test_b.py', 'tests/test_a.py' })
    and vim.deep_equal(m.other_files, { 'inventory/store.py' }), m)

  -- ---- a rollover in phase 1 (seen live: the emergency stop came right after the model wrote the
  --      test and ran it red; the turn never ended, so the check never ran, and the fresh chat
  --      wandered) ----
  local function roll(from)
    check('phase-1 rollover: inherit_skill arms the next chat', ps.inherit_skill(from.bufnr) == true)
    vim.cmd('CodeCompanionChat')
    vim.wait(2000, function() return cc.last_chat() and cc.last_chat().bufnr ~= from.bufnr end, 50)
    return cc.last_chat()
  end
  -- A: test written and run (red) in the old chat -> checked at once, shown in the fresh chat.
  local chat12 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  local meta12 = ps.skill_meta(chat12.bufnr)
  meta12.phase, meta12.sent_back, meta12.test_files, meta12.other_files = 'test', false, {}, {}
  add_calls(chat12, { { 'create_file', root .. '/tests/test_render.py', 'Created' }, { 'run_command', 'python3 -m unittest -q', IMPORT_FAIL } })
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatStopped', data = { bufnr = chat12.bufnr } })
  local fresh12 = roll(chat12)
  check('phase-1 rollover: the old chat\'s test file is kept', vim.deep_equal(meta12.test_files, { 'tests/test_render.py' }), meta12.test_files)
  vim.wait(2000, function() return meta12.phase == 'awaiting' end, 50)
  check('phase-1 rollover: a test run red before the stop is checked in the fresh chat', meta12.phase == 'awaiting'
    and buf_text(fresh12):find("doesn't exist yet, as expected", 1, true) ~= nil, { meta12.phase, buf_text(fresh12):sub(-400) })
  check('phase-1 rollover: the check names the test file', buf_text(fresh12):find('Test file(s): tests/test_render.py', 1, true) ~= nil)

  -- B: no test written yet -> the fresh chat is told phase 1 continues (you and the model).
  local chat13 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  local meta13 = ps.skill_meta(chat13.bufnr)
  meta13.phase, meta13.sent_back, meta13.test_files, meta13.other_files = 'test', false, {}, {}
  add_calls(chat13, { { 'read_file', 'inventory/store.py', 'Read' } })
  local fresh13 = roll(chat13)
  vim.wait(1500, function() return buf_text(fresh13):find('phase 1, the acceptance test only', 1, true) ~= nil end, 50)
  check('phase-1 rollover, no test yet: the fresh chat says phase 1 continues', meta13.phase == 'test'
    and buf_text(fresh13):find('phase 1, the acceptance test only', 1, true) ~= nil, buf_text(fresh13):sub(-300))
  check('phase-1 rollover, no test yet: the model is told to finish only the test (hidden)', vim.iter(fresh13.messages):any(function(x)
    return x.role == 'system' and type(x.content) == 'string' and x.content:find("Don't write the code yet", 1, true) ~= nil end))
  -- Later, the fresh chat only runs a test the old chat wrote: that run counts.
  meta13.test_files = { 'tests/test_render.py' }
  add_calls(fresh13, { { 'run_command', 'python3 -m unittest -q', ASSERT_FAIL } })
  check('a run of a test written in an earlier chat is checked (not "no test written")', gate.after_turn(fresh13) == 'decided'
    and meta13.phase == 'awaiting' and buf_text(fresh13):find('fails on an assertion', 1, true) ~= nil, buf_text(fresh13):sub(-500))

  -- ======== 4.3: the tests before /implement starts, and one repair round ========
  local guard = require('local_ai.lib.context_guard')
  local function set_tokens(c, n) -- both counts, as CodeCompanion keeps them (context_guard.get_tokens reads chat.tokens first)
    c.tokens = n
    _G.codecompanion_chat_metadata = _G.codecompanion_chat_metadata or {}
    _G.codecompanion_chat_metadata[c.bufnr] = vim.tbl_extend('force', _G.codecompanion_chat_metadata[c.bufnr] or {}, { tokens = n })
  end
  local now_out, now_code = OKRUN, 0
  local real_run_now, real_run_tests = gate.run_now, gate.run_tests
  gate.run_now = function() return now_out, now_code end
  local run_out, run_code, runs = OKRUN, 0, 0
  gate.run_tests = function(_, _, cb) runs = runs + 1; cb(run_out, run_code) end
  local OLD_FAIL = 'FAIL: test_qty (tests.test_r.T.test_qty)\nAssertionError: 0 != 8\n\nRan 3 tests\nFAILED (failures=1)'
  local BOTH_FAIL = 'FAIL: test_qty (tests.test_r.T.test_qty)\nAssertionError: 0 != 8\nFAIL: test_render (tests.test_render.R.test_render)\nAssertionError: \'\' != \'SKU-1\'\n\nRan 4 tests\nFAILED (failures=2)'
  local SYNTAX_OUT = 'Traceback (most recent call last):\n  File "inventory/store.py", line 12\n    def reorder(:\n                ^\nSyntaxError: invalid syntax\n'

  -- ---- start_check: what the run before /implement records ----
  check('start_check: no .ai/test-command, no run', gate.start_check(root) == nil)
  wf(root .. '/.ai/test-command', 'python3 -m unittest -q\n')
  now_out, now_code = OKRUN, 0
  local b0 = gate.start_check(root)
  check('start_check: green suite, nothing failing', b0 and #b0.unrelated == 0 and not b0.blocked and gate.start_note(b0) == '', b0)
  now_out, now_code = OLD_FAIL, 1
  local b1 = gate.start_check(root)
  check('start_check: a failing test is recorded as not this ticket\'s', b1 and vim.deep_equal(b1.unrelated, { 'test_qty (tests.test_r.T.test_qty)' }) and b1.unrelated_set['test_qty (tests.test_r.T.test_qty)'], b1)
  check('start_note names it', gate.start_note(b1):find('Already failing before this ticket (not yours; leave them alone', 1, true) and gate.start_note(b1):find('test_qty', 1, true), gate.start_note(b1))
  local b2 = gate.start_check(root, { 'tests/test_r.py' })
  check('start_check: a failure in the ticket\'s own approved test file is its target, not "before"', b2 and vim.deep_equal(b2.own, { 'test_qty (tests.test_r.T.test_qty)' }) and #b2.unrelated == 0 and gate.start_note(b2) == '', b2)
  now_out, now_code = SYNTAX_OUT, 1
  local b3 = gate.start_check(root)
  check('start_check: a syntax error blocks', b3 and b3.blocked == 'a syntax error' and b3.excerpt:find('SyntaxError', 1, true), b3)
  now_out, now_code = '==== ERRORS ====\n___ ERROR collecting tests/test_r.py ___\nE   NameError: x\n!!!! Interrupted: 1 error during collection !!!!', 2
  check('start_check: a pytest collection error blocks', (gate.start_check(root) or {}).blocked == 'a collection error')
  now_out, now_code = 'ERROR tests/test_a.py\nERROR tests/test_b.py\n2 errors during collection', 2
  check('start_check: "errors during collection" alone blocks', (gate.start_check(root) or {}).blocked == 'a collection error')
  now_out, now_code = '!!!!! Interrupted: keyboard or setup error !!!!!', 2
  check('start_check: an interrupted pytest run alone blocks', (gate.start_check(root) or {}).blocked == 'a collection error')
  now_out, now_code = "ERROR: tests.test_r (unittest.loader._FailedTest)\nImportError: cannot import name 'reorder_qty'\nFAILED (errors=1)", 1
  local b4 = gate.start_check(root)
  check('start_check: a test module that can\'t import a name is a failing test, not a block', b4 and not b4.blocked and #b4.unrelated == 1, b4)
  now_out, now_code = 'TypeError: something odd', 1
  local b5 = gate.start_check(root)
  check('start_check: a failure code can\'t name is noted as unknown', b5 and b5.unknown and gate.start_note(b5):find('already fail before this ticket', 1, true), b5)
  now_out, now_code = '', nil
  local b6 = gate.start_check(root)
  check('start_check: a run that timed out records nothing', b6 and b6.timed_out and gate.start_note(b6) == '' and not b6.blocked, b6)
  now_out, now_code = '\nRan 0 tests in 0.000s\n\nNO TESTS RAN', 5
  check('start_check: no tests yet is a clean start', (function() local b = gate.start_check(root); return b and not b.blocked and #b.unrelated == 0 and not b.unknown end)())
  check('run_now really runs and returns the exit code', (function()
    local out, code = real_run_now('echo hi; exit 3', root); return code == 3 and out:find('hi', 1, true) ~= nil end)())
  check('run_now: a command past the time limit is reported as timed out (nil)', (function()
    local keep = gate.START_TIMEOUT_MS; gate.START_TIMEOUT_MS = 200
    local _, code = real_run_now('sleep 3', root); gate.START_TIMEOUT_MS = keep; return code == nil end)())

  -- 4.3 review: the ticket's own failures are never "not yours".
  local GO_FAIL = '--- FAIL: TestReorder (0.00s)\n    store_test.go:9: got 0, want 8\nFAIL\nFAIL\tinv\t0.01s'
  now_out, now_code = GO_FAIL, 1
  local bg = gate.start_check(root, { 'store_test.go' })
  check('review: go output names no file -> with approved test files every failure is the ticket\'s own', bg and #bg.unrelated == 0 and #bg.own == 1 and gate.start_note(bg) == '', bg)
  now_out, now_code = 'not ok 1 - reorder works\n1..1', 1
  local bt = gate.start_check(root, { 'test/reorder.t' })
  check('review: TAP the same', bt and #bt.unrelated == 0 and #bt.own == 1, bt)
  now_out, now_code = 'some jest summary we cannot parse', 1
  local bj = gate.start_check(root, { 'src/reorder.test.ts' })
  check('review: unparsed failures with approved test files are not called "not yours"', bj and not bj.unknown and gate.start_note(bj) == '', bj)
  now_out, now_code = "==== ERRORS ====\n___ ERROR collecting tests/test_r.py ___\nImportError: cannot import name 'reorder_qty' from 'inventory.store'\n!!!! Interrupted: 1 error during collection !!!!", 2
  local bc = gate.start_check(root, { 'tests/test_r.py' })
  check('review: the approved test importing what doesn\'t exist yet (pytest collection) is its red, not a block', bc and not bc.blocked, bc)
  check('review: ... but without approved files the same output blocks', (gate.start_check(root) or {}).blocked == 'a collection error')
  now_out, now_code = OLD_FAIL, 1
  local bk = gate.start_check(root, nil, '# 070\n## Acceptance\n- test_qty checks reorder_at=5 -> 8\n')
  check('review: a failing test the ticket names is its own (phase 1 re-run after an aborted try)', bk and #bk.unrelated == 0 and #bk.own == 1, bk)
  local bk2 = gate.start_check(root, nil, '# 071\n## Acceptance\n- test_qty_zero\n')
  check('review: a different test name that merely starts the same is not', bk2 and #bk2.unrelated == 1, bk2)
  check('review: run_now kills the whole run at the limit (a child holding the pipes)', (function()
    local keep = gate.START_TIMEOUT_MS; gate.START_TIMEOUT_MS = 300
    local t0 = vim.uv.now()
    local _, code = real_run_now('sleep 37 & sleep 37; wait', root)
    gate.START_TIMEOUT_MS = keep
    local left = vim.fn.system({ 'pgrep', '-f', 'sleep 37' })
    return code == nil and (vim.uv.now() - t0) < 4000 and vim.trim(left) == ''
  end)())

  -- ---- /implement names tests already failing in its first message ----
  vim.fn.mkdir(root .. '/tests', 'p')
  now_out, now_code = OLD_FAIL, 1
  local chat20, last20 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  local meta20 = ps.skill_meta(chat20.bufnr)
  check('/implement first message names the tests already failing', last20:find('Already failing before this ticket (not yours; leave them alone', 1, true) and last20:find('test_qty', 1, true), last20:sub(-400))
  check('/implement keeps them as its baseline', meta20.baseline and vim.deep_equal(meta20.baseline.unrelated, { 'test_qty (tests.test_r.T.test_qty)' }), meta20.baseline)

  -- ---- the 4.2 check leaves them out ----
  meta20.phase, meta20.sent_back, meta20.test_files, meta20.other_files = 'test', true, {}, {}
  add_calls(chat20, { { 'create_file', 'tests/test_render.py', 'Created' } })
  gate.after_turn(chat20, { run = function(_, _, cb) cb(OLD_FAIL, 1) end })
  local t20 = buf_text(chat20)
  check('4.3: only the old failure fails -> the new test passes (refused)', meta20.last_check.kind == 'passes' and t20:find('already passes before any code', 1, true) ~= nil, meta20.last_check)
  check('4.3: the message lists the old failure as left out', t20:find('Already failing before this ticket (left out of the check): test_qty (tests.test_r.T.test_qty)', 1, true) ~= nil, t20:sub(-700))
  meta20.phase = 'test'
  gate.after_turn(chat20, { run = function(_, _, cb) cb(BOTH_FAIL, 1) end })
  t20 = buf_text(chat20)
  check('4.3: a new failure next to the old one is a proper red', meta20.last_check.kind == 'assertion' and meta20.last_check.accepted, meta20.last_check)
  meta20.phase = 'test'
  gate.after_turn(chat20, { run = function(_, _, cb) cb('FAIL: test_qty (tests.test_other.T.test_qty)\nAssertionError\nFAILED (failures=1)', 1) end })
  check('review: a new failure with the same method name in another file is new', meta20.last_check.accepted, meta20.last_check)
  meta20.phase = 'awaiting'
  gate.after_turn(chat20, { run = function(_, _, cb) cb(BOTH_FAIL, 1) end })
  check('4.3: "Failing" lists only the new one', t20:find('- Failing: test_render (tests.test_render.R.test_render)\n', 1, true) ~= nil, t20:sub(-700))

  -- ---- 4.2's send-back is skipped when the chat is near its limit ----
  local chat21 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  local meta21 = ps.skill_meta(chat21.bufnr)
  meta21.phase, meta21.sent_back, meta21.test_files, meta21.other_files, meta21.baseline = 'test', false, {}, {}, nil
  set_tokens(chat21, guard.config().warn_tokens + 500)
  local n21 = #requests()
  add_calls(chat21, { { 'create_file', 'tests/test_render.py', 'Created' } })
  gate.after_turn(chat21, { run = function(_, _, cb) cb(OKRUN, 0) end })
  vim.wait(400)
  check('near the limit: a refused test is not sent back', #requests() == n21 and meta21.phase == 'awaiting', { #requests(), n21, meta21.phase })
  check('near the limit: you are told why', buf_text(chat21):find('not sent back to the model: the chat is near its context limit', 1, true) ~= nil, buf_text(chat21):sub(-500))
  set_tokens(chat21, 3000)

  -- ---- a suite that can't run stops /implement before it starts ----
  now_out, now_code = SYNTAX_OUT, 1
  local chat22, last22 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  local meta22 = ps.skill_meta(chat22.bufnr)
  check('blocked: phase', meta22.phase == 'blocked', meta22.phase)
  check('blocked: the prompt tells the model not to edit', last22:find('Stopped by code before starting: `python3 -m unittest -q` can\'t run the tests (a syntax error)', 1, true) ~= nil, last22:sub(-300))
  vim.wait(4000, function() return buf_text(chat22):find('/implement stopped before starting', 1, true) ~= nil end, 50)
  local t22 = buf_text(chat22)
  check('blocked: you are told, with the error and what to do', t22:find('/implement stopped before starting', 1, true) and t22:find('SyntaxError', 1, true)
    and t22:find('then run `/implement .ai/tickets/071-render.md` again', 1, true), t22:sub(-600))
  check('blocked: the request was stopped', ps.turn_stopped(chat22.bufnr), ps.turn_stopped(chat22.bufnr))
  check('blocked: shown once', gate.on_submit(chat22) == nil)
  check('blocked: no test check and no repair round', gate.after_turn(chat22) == nil and gate.repair_after_turn(chat22) == nil)
  local res22 = ps.tool_def().cmds[1]({ chat = chat22 }, { mode = 'check_step', step_match = '1' })
  check('blocked: [x] refused', res22.status == 'error' and res22.data:find('stopped before it started', 1, true) ~= nil, res22)
  vim.wait(5000, function() return not busy(chat22) end, 50)

  -- ---- the repair round ----
  now_out, now_code = OLD_FAIL, 1
  local chat23 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  vim.wait(5000, function() return not busy(chat23) end, 50)
  vim.wait(500)
  local meta23 = ps.skill_meta(chat23.bufnr)
  meta23.phase = 'implement'
  set_tokens(chat23, 4000)
  local function repair_once(out, code)
    run_out, run_code = out, code
    local n = #requests()
    local r = gate.repair_after_turn(chat23)
    if meta23.last_repair == 'sent' then
      vim.wait(4000, function() return #requests() > n end, 50)
      vim.wait(5000, function() return not busy(chat23) end, 50)
      vim.wait(200)
    end
    local b = requests()[n + 1]
    return r, b and b.messages[#b.messages].content or nil
  end
  meta23.last_repair = nil
  local r23, sent23 = repair_once(BOTH_FAIL, 1)
  check('repair: new failures are sent back', r23 == 'running' and type(sent23) == 'string' and sent23:find('^Test check %(by code%): the tests fail after this turn') ~= nil, { r23, sent23 })
  check('repair: names the new failure and the old one separately', type(sent23) == 'string' and sent23:find('New failures: test_render (tests.test_render.R.test_render).', 1, true)
    and sent23:find('Already failing before this ticket (leave them): test_qty (tests.test_r.T.test_qty).', 1, true), sent23)
  check('repair: says fix the code, not the test', type(sent23) == 'string' and sent23:find("Fix the code, not the test, unless the test contradicts the ticket's examples.", 1, true) ~= nil)
  check('repair: the output is included', type(sent23) == 'string' and sent23:find("AssertionError: '' != 'SKU-1'", 1, true) ~= nil)
  check('repair: the message is not your words', not ps._is_user_words(sent23))
  check('repair: once per message of yours (the fake reply\'s turn end did not send another)', meta23.repairs == 1 and meta23.repair_budget == 0, { meta23.repairs, meta23.repair_budget })
  check('repair: a second call is spent', gate.repair_after_turn(chat23) == 'spent')
  table.insert(chat23.messages, { role = 'user', content = 'Try again please.' })
  gate.on_submit(chat23)
  check('repair: a new message of yours allows another round', meta23.repair_budget == 1)
  gate.on_submit(chat23)
  meta23.repair_budget = 1
  local mark = meta23.repair_budget
  check('repair: the same message does not reset it twice', (function() meta23.repair_budget = 0; gate.on_submit(chat23); local v = meta23.repair_budget; meta23.repair_budget = mark; return v == 0 end)())
  meta23.last_repair = nil
  check('repair: only the old failure -> nothing sent', select(2, repair_once(OLD_FAIL, 1)) == nil and meta23.last_repair == 'clean', meta23.last_repair)
  meta23.last_repair = nil
  check('repair: green -> nothing sent', select(2, repair_once(OKRUN, 0)) == nil and meta23.last_repair == 'clean')
  meta23.last_repair = nil
  local _, sent_syn = repair_once(SYNTAX_OUT, 1)
  check('repair: a syntax error is sent back', type(sent_syn) == 'string' and sent_syn:find('The run stops on a syntax error.', 1, true) ~= nil, sent_syn)
  -- Long output is capped (the tail, where tracebacks end).
  table.insert(chat23.messages, { role = 'user', content = 'And again.' }); gate.on_submit(chat23)
  local long = string.rep('noise line that the cap should drop\n', 200) .. BOTH_FAIL
  local _, sent_long = repair_once(long, 1)
  check('repair: the output is capped to its tail', type(sent_long) == 'string' and #sent_long < gate.REPAIR_CHARS + 700 and sent_long:find('FAILED (failures=2)', 1, true) ~= nil, sent_long and #sent_long)
  -- 4.3 review: a run that finishes after you sent a new message, or while a turn runs, is dropped.
  table.insert(chat23.messages, { role = 'user', content = 'Before the stale run.' }); gate.on_submit(chat23)
  local held
  gate.run_tests = function(_, _, cb) held = cb end
  local ns = #requests()
  check('review: the run is started', gate.repair_after_turn(chat23) == 'running' and held ~= nil)
  table.insert(chat23.messages, { role = 'user', content = 'A newer message.' }); gate.on_submit(chat23)
  held(BOTH_FAIL, 1)
  vim.wait(300)
  check('review: a run older than your newest message is dropped, its round kept', meta23.last_repair == 'stale' and meta23.repair_budget == 1 and #requests() == ns, { meta23.last_repair, meta23.repair_budget })
  held = nil
  gate.repair_after_turn(chat23)
  chat23._turn_in_progress = true
  held(BOTH_FAIL, 1)
  chat23._turn_in_progress = nil
  check('review: a run that finishes while a turn runs is dropped', meta23.last_repair == 'stale' and meta23.repair_budget == 1 and #requests() == ns, meta23.last_repair)
  gate.run_tests = function(_, _, cb) runs = runs + 1; cb(run_out, run_code) end
  -- Hidden user-role context (a watched file's diff) is not your message.
  meta23.repair_budget = 0
  table.insert(chat23.messages, { role = 'user', content = '<attachment filepath="inventory/store.py">The file `inventory/store.py` has been modified.</attachment>', opts = { visible = false }, context = { id = 'w1' } })
  gate.on_submit(chat23)
  check('review: a hidden context message does not reset the round', meta23.repair_budget == 0, meta23.repair_budget)
  -- A round waiting for a rollover is dropped by your next message.
  meta23.repair_pending = 'Test check (by code): old'
  table.insert(chat23.messages, { role = 'user', content = 'Something else now.' }); gate.on_submit(chat23)
  check('review: your message drops a pending round', meta23.repair_pending == nil and meta23.repair_budget == 1)
  -- A send that finds a turn in progress keeps the round.
  meta23.last_repair = nil
  run_out, run_code = BOTH_FAIL, 1
  local nb = #requests()
  gate.repair_after_turn(chat23)
  chat23._turn_in_progress = true
  vim.wait(300)
  chat23._turn_in_progress = nil
  check('review: the delayed send finds a turn in progress: not sent, round kept', meta23.last_repair == 'busy' and meta23.repair_budget == 1 and #requests() == nb, { meta23.last_repair, meta23.repair_budget })

  -- Stopped turns, handoffs and other phases are left alone.
  table.insert(chat23.messages, { role = 'user', content = 'Once more.' }); gate.on_submit(chat23)
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatStopped', data = { bufnr = chat23.bufnr } })
  check('repair: never after a stopped turn', gate.repair_after_turn(chat23) == nil)
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatSubmitted', data = { bufnr = chat23.bufnr } })
  local real_active = guard.handoff_active
  guard.handoff_active = function() return true end
  check('repair: never while a handoff runs', gate.repair_after_turn(chat23) == nil)
  guard.handoff_active = real_active
  check('handoff_active is false for an idle chat', guard.handoff_active(chat23.bufnr) == false)
  meta23.phase = 'awaiting'
  check('repair: not while the test waits for approval', gate.repair_after_turn(chat23) == nil)
  meta23.phase = 'implement'
  -- Near the limit: Context Guard hands off first (once), after that you are told.
  set_tokens(chat23, guard.config().warn_tokens + 600)
  local real_handoff, handoffs = guard.handoff, {}
  guard.handoff = function(b, o) table.insert(handoffs, { b, o }); return true end
  local nh = #requests()
  run_out, run_code = BOTH_FAIL, 1
  gate.repair_after_turn(chat23)
  check('near the limit: hands off instead of sending', meta23.last_repair == 'handoff' and #handoffs == 1 and handoffs[1][1] == chat23.bufnr
    and handoffs[1][2].reason:find('repair round needs room', 1, true) ~= nil, { meta23.last_repair, handoffs })
  check('near the limit: the round is kept for the fresh chat', meta23.repair_budget == 1, meta23.repair_budget)
  gate.repair_after_turn(chat23)
  vim.wait(300)
  check('near the limit again: shown to you, not sent, no second handoff', meta23.last_repair == 'shown' and #handoffs == 1 and #requests() == nh
    and buf_text(chat23):find('not sent back to the model: the chat is near its context limit', 1, true) ~= nil, { meta23.last_repair, #handoffs })
  guard.handoff = real_handoff
  set_tokens(chat23, 4000)

  -- The round the room handoff made room for is sent in the fresh chat (which otherwise waits for you).
  run_out, run_code = OKRUN, 0
  local chat24 = run_skill('CodeCompanion /implement .ai/tickets/071-render.md')
  vim.wait(5000, function() return not busy(chat24) end, 50)
  vim.wait(500)
  local meta24 = ps.skill_meta(chat24.bufnr)
  meta24.phase, meta24.repair_budget, meta24.repairs, meta24.last_repair = 'implement', 1, 0, nil
  set_tokens(chat24, guard.config().warn_tokens + 600)
  guard.handoff = function() return true end
  run_out, run_code = BOTH_FAIL, 1
  gate.repair_after_turn(chat24)
  guard.handoff = real_handoff
  check('room handoff: the round waits for the fresh chat', meta24.last_repair == 'handoff' and type(meta24.repair_pending) == 'string', meta24.last_repair)
  local n24 = #requests()
  check('room handoff: inherit_skill arms the next chat', ps.inherit_skill(chat24.bufnr) == true)
  vim.cmd('CodeCompanionChat')
  vim.wait(2000, function() return cc.last_chat() and cc.last_chat().bufnr ~= chat24.bufnr end, 50)
  local fresh24 = cc.last_chat()
  vim.wait(4000, function() return #requests() > n24 end, 50)
  local b24 = requests()[n24 + 1]
  local s24 = b24 and b24.messages[#b24.messages].content or ''
  check('room handoff: the fresh chat gets the failures', type(s24) == 'string' and s24:find('^Test check %(by code%): the tests fail after this turn') ~= nil
    and s24:find('New failures: test_render (tests.test_render.R.test_render).', 1, true) ~= nil, s24)
  check('room handoff: sent once, counted as the round', meta24.repair_pending == nil and meta24.repairs == 1 and meta24.repair_budget == 0, meta24)
  vim.wait(5000, function() return not busy(fresh24) end, 50)
  vim.wait(300)
  check('room handoff: no further round after the fresh chat\'s reply', meta24.repairs == 1 and #requests() == n24 + 1, { meta24.repairs, #requests() - n24 })
  check('send_pending: nothing pending, nothing sent', gate.send_pending(fresh24.bufnr) == false)

  -- Without .ai/test-command: the model's own last run after its last edit.
  os.remove(root .. '/.ai/test-command')
  table.insert(chat23.messages, { role = 'user', content = 'Go on.' }); gate.on_submit(chat23)
  meta23.baseline = nil
  add_calls(chat23, { { 'edit_file', 'inventory/report.py', 'Edited' }, { 'run_command', 'python3 -m unittest -q', 'There was an error running the `python3 -m unittest -q` command:\n' .. BOTH_FAIL } })
  local nn = #requests()
  check('no test-command: the model\'s failing run after its edit is sent back', gate.repair_after_turn(chat23) == 'sent')
  vim.wait(4000, function() return #requests() > nn end, 50)
  vim.wait(5000, function() return not busy(chat23) end, 50)
  table.insert(chat23.messages, { role = 'user', content = 'Next.' }); gate.on_submit(chat23)
  add_calls(chat23, { { 'run_command', 'python3 -m unittest -q', OKRUN }, { 'edit_file', 'inventory/report.py', 'Edited' } })
  check('no test-command: no run after the last edit -> nothing to judge', gate.repair_after_turn(chat23) == nil)
  add_calls(chat23, { { 'run_command', 'python3 -m unittest -q', OKRUN } })
  check('no test-command: a passing run -> clean', gate.repair_after_turn(chat23) == 'clean')

  -- ChatDone wiring: a phase-2 turn that isn't done gets the repair check; a marked one doesn't.
  local real_repair, repair_calls = gate.repair_after_turn, 0
  gate.repair_after_turn = function() repair_calls = repair_calls + 1 end
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatSubmitted', data = { bufnr = chat23.bufnr } })
  add_calls(chat23, { { 'run_command', 'python3 -m unittest -q', 'There was an error running the `python3 -m unittest -q` command:\n' .. BOTH_FAIL } })
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatDone', data = { bufnr = chat23.bufnr } })
  check('ChatDone in phase 2, tests failing: the repair check runs', repair_calls == 1, repair_calls)
  meta23.ticket = '.ai/tickets/070-qty.md'
  add_calls(chat23, { { 'edit_file', 'inventory/store.py', 'Edited' }, { 'run_command', 'python3 -m unittest -q', OKRUN } })
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatDone', data = { bufnr = chat23.bufnr } })
  check('ChatDone in phase 2, step marked: no repair check', repair_calls == 1 and (rd(ps.get_plan_info().plan_path) or ''):find('- [x] **1** 070-qty', 1, true) ~= nil, repair_calls)
  gate.repair_after_turn = real_repair
  gate.run_now, gate.run_tests = real_run_now, real_run_tests

  -- ---- a project without tests goes straight to phase 2 ----
  vim.fn.delete(root .. '/tests', 'rf')
  wf(root .. '/.ai/tickets/072-plain.md', '# 072: Plain\n\n## Acceptance\n- prints it\n')
  local chat8, last8 = run_skill('CodeCompanion /implement .ai/tickets/072-plain.md')
  check('no test setup: phase 2 directly', ps.skill_meta(chat8.bufnr).phase == 'implement' and last8:find('this project has no test setup', 1, true) ~= nil, last8:sub(-200))
end, debug.traceback)
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end

pcall(function() srv:kill(15) end)
vim.fn.delete(dir, 'rf')
print(string.format('RESULT test_gate_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
