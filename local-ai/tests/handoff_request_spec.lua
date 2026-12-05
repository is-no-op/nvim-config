-- Deterministic tests for the handoff request (Context Guard writes the handoff with a small
-- separate request, not a turn in the chat). Uses tests/fake_llama.py instead of the model, so no
-- llama-server is needed. Run via tests/run.sh, which starts this in a throwaway git repo.
local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra and vim.inspect(extra) or '') end
end
local notes = {}
vim.notify = function(msg) table.insert(notes, tostring(msg)) end
local function notes_since(n) return vim.list_slice(notes, n + 1) end
local function any_since(n, pat) for _, m in ipairs(notes_since(n)) do if m:find(pat) then return m end end end
local function rd(p) local f = io.open(p); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function wf(p, s) local f = io.open(p, 'w'); f:write(s); f:close() end

-- Fake server.
local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
local port_file, reply_file, log_file = dir .. '/port', dir .. '/reply', dir .. '/requests.log'
wf(reply_file, 'Done: nothing yet\nFiles: none\nNext: start')
local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
local port = rd(port_file)
check('fake server started', port ~= nil and port ~= '', port)
local function last_request()
  local lines = vim.split(vim.trim(rd(log_file) or ''), '\n')
  local ok, body = pcall(vim.json.decode, lines[#lines] or '')
  return ok and body or {}
end
local function request_count() return #vim.split(vim.trim(rd(log_file) or ''), '\n', { trimempty = true }) end

vim.cmd('CodeCompanionChat Toggle')
vim.wait(5000, function() return package.loaded['local_ai.lib.context_guard'] ~= nil and require('codecompanion').last_chat() ~= nil end)
local cc, cg, ps = require('codecompanion'), require('local_ai.lib.context_guard'), require('local_ai.lib.plan_store')
local function point_at_fake(chat) chat.adapter.env.url = 'http://127.0.0.1:' .. port end
local function wait_rollover(n, ms)
  vim.wait(ms or 10000, function() return any_since(n, 'Context rollover') ~= nil end, 50)
  return any_since(n, 'Context rollover')
end
local plan_path = ps.get_plan_info().plan_path

local ok, err = xpcall(function()
  -- 1. No plan yet: the reply is a whole plan; it's saved with every box unchecked.
  local A = cc.last_chat(); point_at_fake(A)
  table.insert(A.messages, { role = 'user', content = "Let's build greet.py with argparse and tests." })
  table.insert(A.messages, { role = 'llm', content = 'Sounds good: greet(), a CLI, then pytest tests.' })
  -- The plan is attached as a hidden system message (plan_store.attach_to_chat); it must not be repeated.
  table.insert(A.messages, { role = 'system', content = 'secret plan text', opts = { tag = 'local_ai_plan', visible = false } })
  local function turns(c) local k = 0 for _, m in ipairs(c.messages) do if m.role == 'user' or m.role == 'llm' then k = k + 1 end end return k end
  local turns_before = turns(A)
  wf(reply_file, table.concat({
    '```markdown', '# Plan: Greet', '', '## Goal', 'A greet CLI.', '', '## Active Decisions', '- argparse', '',
    '## Checklist', '- [x] **1** Write greet()', '- [ ] **2** Add the CLI', '', '## Current Status',
    '- **Active step:** 2 Add the CLI', '- **Latest Handoff:** Done: discussed\nFiles: none\nNext: write greet()', '```',
  }, '\n'))
  local n = #notes
  local tok_log = dir .. '/token-log.jsonl' -- the usage log (lib/tokens.lua); run.sh turns it off for other specs
  vim.env.NVIM_LOCAL_TOKEN_LOG = tok_log
  check('handoff starts', cg.handoff(A.bufnr, { manual = true }))
  check('second handoff refused while one runs', not cg.handoff(A.bufnr, { manual = true }) and any_since(n, 'already in progress'))
  vim.env.NVIM_LOCAL_TOKEN_LOG = 'off'
  local ev_lines = vim.fn.filereadable(tok_log) == 1 and vim.fn.readfile(tok_log) or {}
  local ev = ev_lines[1] and vim.json.decode(ev_lines[1]) or {}
  check('usage log: the handoff writes one event line (the refused second one writes none)', #ev_lines == 1
    and ev.event == 'handoff' and ev.manual == true and ev.reason == 'manual handoff', ev_lines)
  check('usage log: the event has the chat size, the limits, the time and the nvim pid',
    type(ev.tokens) == 'number' and type(ev.hard) == 'number' and type(ev.emergency) == 'number'
    and type(ev.t) == 'string' and ev.pid == vim.uv.os_getpid(), ev)
  local rolled = wait_rollover(n)
  check('rolls over to a fresh chat', rolled and cc.last_chat().bufnr ~= A.bufnr, notes_since(n))
  check('the handoff added no turn to the old chat', turns(A) == turns_before, turns(A))
  local body = last_request()
  local prompt = body.messages and body.messages[#body.messages].content or ''
  check('request uses the chat model, not streaming, capped reply', body.model == 'gemma-4-12b' and body.stream == false and body.max_tokens == 1200 and vim.deep_equal(body.chat_template_kwargs, { enable_thinking = false }), body)
  check('request runs in the side slot, not the chat\'s', body.id_slot == 1, body.id_slot)
  check('request asks for a plan when there is none', prompt:find('There is no project plan yet', 1, true) ~= nil, prompt:sub(1, 300))
  check('request includes the end of the chat', prompt:find("[user] Let's build greet.py", 1, true) and prompt:find('[assistant] Sounds good', 1, true), prompt)
  check('request leaves out the attached plan text', not prompt:find('secret plan text', 1, true))
  local p = rd(plan_path) or ''
  check('plan created from the reply', p:find('# Plan: Greet', 1, true) ~= nil, p)
  check('every step left unchecked (a handoff never finishes a step)', p ~= '' and not p:find('%[[xX]%]'), p)
  check('Active step points at step 1', (p:match('%*%*Active step:%*%*%s*([^\n]*)') or ''):find('^1 ') ~= nil, p)
  check('Latest Handoff saved on one line', (ps.get_handoff() or ''):find('Done: discussed Files: none Next: write greet', 1, true) ~= nil, ps.get_handoff())
  check('Facts line written', p:find('%*%*Facts %(auto') ~= nil, p)
  check('reported as written by the model', rolled and rolled:find('written by the model'), rolled)

  -- 2. Plan exists: the reply's three lines become Latest Handoff.
  local B = cc.last_chat(); point_at_fake(B)
  table.insert(B.messages, { role = 'llm', content = '', tools = { calls = { { id = 'c1', ['function'] = { name = 'edit_file', arguments = '{"filepath":"greet.py"}' } } } } })
  table.insert(B.messages, { role = 'tool', tools = { call_id = 'c1', id = 'c1', name = 'edit_file' }, content = 'Edited greet.py' })
  wf(reply_file, '**Done:** wrote greet()\n- Files: greet.py\nNext: add the CLI')
  n = #notes
  cg.handoff(B.bufnr, { manual = true })
  rolled = wait_rollover(n)
  body = last_request(); prompt = body.messages and body.messages[#body.messages].content or ''
  check('request asks for the three lines when a plan exists', prompt:find('Write exactly these three lines', 1, true) and body.max_tokens == 300, body.max_tokens)
  check('request includes the plan and the facts', prompt:find('# Plan: Greet', 1, true) and prompt:find('Facts gathered by code', 1, true), prompt:sub(1, 400))
  check('request shows the tool call', prompt:find('[called edit_file', 1, true) ~= nil, prompt)
  check('Latest Handoff is the parsed reply', ps.get_handoff() == 'Done: wrote greet() Files: greet.py Next: add the CLI', ps.get_handoff())
  check('reported as written by the model (plan exists)', rolled and rolled:find('written by the model'), rolled)

  -- 2b. A long chat: the request sees up to 16,000 chars of its end (was 6,000) and still fits the side
  -- slot with its reply (slots.SIDE_TOKENS), even with a full 5,000-char plan.
  local L = cc.last_chat(); point_at_fake(L)
  for i = 1, 60 do
    table.insert(L.messages, { role = 'user', content = ('step %d: please check the retry handling in worker.py and keep the API stable. '):format(i):rep(8) })
    table.insert(L.messages, { role = 'llm', content = ('Checked step %d; the retry loop now backs off exponentially. '):format(i):rep(10) })
    table.insert(L.messages, { role = 'tool', tools = { call_id = 'l' .. i, id = 'l' .. i, name = 'read_file' }, content = ('%d\tdef retry(fn, n=3):\n'):format(i):rep(40) })
  end
  table.insert(L.messages, { role = 'user', content = 'LAST-USER-MARKER: now update the docs.' })
  wf(reply_file, 'Done: retry backoff Files: worker.py Next: docs')
  n = #notes
  cg.handoff(L.bufnr, { manual = true })
  rolled = wait_rollover(n)
  body = last_request(); prompt = body.messages and body.messages[#body.messages].content or ''
  local tr = prompt:match('The end of the chat, oldest first:\n(.-)\n\nWrite exactly') or ''
  check('long chat: the transcript uses the wider window (over 6,000 and at most 16,000 chars)', #tr > 6000 and #tr <= 16000, #tr)
  check('long chat: the transcript ends with the latest message', tr:find('LAST-USER-MARKER', 1, true) ~= nil)
  local tk = require('local_ai.lib.tokens')
  local est = 0
  for _, m in ipairs(body.messages or {}) do est = est + tk.estimate(m.content or '') end
  local worst = est + tk.estimate(('x'):rep(5000)) -- a full-size plan on top of this short one
  check('long chat: request + a 5,000-char plan + the reply fit the side slot', worst + (body.max_tokens or 0) <= require('local_ai.lib.slots').SIDE_TOKENS, { est = est, worst = worst, max_tokens = body.max_tokens })

  -- 3. Unusable reply: Latest Handoff built from facts, and the notice says so.
  local C = cc.last_chat(); point_at_fake(C)
  wf(reply_file, 'I am not sure what happened here.')
  n = #notes
  cg.handoff(C.bufnr, { manual = true })
  rolled = wait_rollover(n)
  check('unusable reply falls back to a facts-built handoff', (ps.get_handoff() or ''):find('^%(auto') ~= nil, ps.get_handoff())
  check('fallback is reported', rolled and rolled:find('built from facts'), rolled)

  -- 4. Timeout: the request is given up and the rollover still happens.
  cg.setup({ handoff_timeout_ms = 1000 })
  local D = cc.last_chat(); point_at_fake(D)
  wf(reply_file, 'SLEEP 3')
  n = #notes
  cg.handoff(D.bufnr, { manual = true })
  rolled = wait_rollover(n, 8000)
  check('timeout rolls over with a facts-built handoff', rolled and rolled:find('took longer than 1s') and rolled:find('built from facts'), notes_since(n))
  cg.setup({})

  -- 5. Stopping the chat cancels a running handoff and releases the lock at once.
  local E = cc.last_chat(); point_at_fake(E)
  wf(reply_file, 'SLEEP 3')
  n = #notes
  cg.handoff(E.bufnr, { manual = true })
  vim.wait(400, function() return false end)
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatStopped', data = { bufnr = E.bufnr } })
  check('stopping the chat cancels the handoff', any_since(n, 'handoff cancelled') ~= nil, notes_since(n))
  check('cancelled handoff does not roll over', not any_since(n, 'Context rollover') and not cg.get_status(E.bufnr).rolling)
  vim.wait(3500, function() return false end)
  check('a cancelled handoff never rolls over later', not any_since(n, 'Context rollover') and cc.last_chat().bufnr == E.bufnr, notes_since(n))

  -- 6. Server down: the rollover still happens with a facts-built handoff.
  E.adapter.env.url = 'http://127.0.0.1:9' -- nothing listens there
  vim.wait(1600, function() return false end) -- after a stop, the handoff waits STOP_SETTLE_MS
  local count = request_count()
  n = #notes
  cg.handoff(E.bufnr, { manual = true })
  rolled = wait_rollover(n, 10000)
  check('server down still rolls over (facts-built)', rolled and rolled:find('request failed') and rolled:find('built from facts'), notes_since(n))
  check('no request reached the fake server', request_count() == count)

  -- 7. Opt-in `.ai/test-command`: the tests run first; the handoff request and the Facts line both
  --    show the result (a step can be [x] on the user's word while its tests fail).
  local tc_path = ps.get_plan_info().root .. '/.ai/test-command'
  wf(tc_path, "printf 'Ran 2 tests in 0.001s\\n\\nFAILED (failures=1)\\n' >&2; exit 1\n")
  local T = cc.last_chat(); point_at_fake(T)
  wf(reply_file, 'Done: wrote the CSV export\nFiles: report.py\nNext: fix the failing test')
  n = #notes
  cg.handoff(T.bufnr, { manual = true })
  rolled = wait_rollover(n)
  body = last_request(); prompt = body.messages and body.messages[#body.messages].content or ''
  check('the project tests run at the handoff', any_since(n, 'running the project tests') ~= nil, notes_since(n))
  check('the handoff request sees the failing tests', prompt:find('Tests: `printf', 1, true) and prompt:find('failing (FAILED (failures=1))', 1, true), prompt:sub(1, 600))
  p = rd(plan_path) or ''
  check('the Facts line shows the failing tests', (p:match('%*%*Facts[^\n]*') or ''):find('failing (FAILED (failures=1))', 1, true) ~= nil, p:match('%*%*Facts[^\n]*'))
  check('rollover still written by the model', rolled and rolled:find('written by the model'), rolled)

  -- 8. A test run that hangs is given up after test_timeout_ms; the handoff carries on.
  cg.setup({ test_timeout_ms = 1000 })
  wf(tc_path, 'sleep 5\n')
  local U = cc.last_chat(); point_at_fake(U)
  n = #notes
  local t0 = vim.uv.now()
  cg.handoff(U.bufnr, { manual = true })
  rolled = wait_rollover(n, 8000)
  p = rd(plan_path) or ''
  check('a hanging test run times out and the rollover still happens', rolled ~= nil and (vim.uv.now() - t0) < 4500, { notes_since(n), vim.uv.now() - t0 })
  check('the Facts line says the tests timed out', (p:match('%*%*Facts[^\n]*') or ''):find('`sleep 5` timed out', 1, true) ~= nil, p:match('%*%*Facts[^\n]*'))

  -- 9. Stopping the chat during the test run cancels the handoff.
  cg.setup({})
  local V = cc.last_chat(); point_at_fake(V)
  count = request_count()
  n = #notes
  cg.handoff(V.bufnr, { manual = true })
  vim.wait(400, function() return false end)
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatStopped', data = { bufnr = V.bufnr } })
  vim.wait(5500, function() return false end)
  check('stopping during the test run cancels the handoff (no request, no rollover)', any_since(n, 'handoff cancelled') and not any_since(n, 'Context rollover') and request_count() == count, notes_since(n))
  -- 10. A test command tracked by git is not run at the handoff; a warning says why.
  wf(tc_path, 'touch ran-it\n')
  vim.fn.system({ 'git', 'add', '-f', '.ai/test-command' })
  local W = cc.last_chat(); point_at_fake(W)
  wf(reply_file, 'Done: x\nFiles: none\nNext: y')
  n = #notes
  cg.handoff(W.bufnr, { manual = true })
  wait_rollover(n)
  check('a git-tracked test command is not run at the handoff', not any_since(n, 'running the project tests') and vim.fn.filereadable('ran-it') == 0, notes_since(n))
  check('the refusal is reported', any_since(n, 'tracked by git') ~= nil, notes_since(n))
  vim.fn.system({ 'git', 'rm', '-q', '--cached', '.ai/test-command' })
  os.remove(tc_path)
  -- ---- 4.6: the mid-turn emergency never strands a chat (seen live in --session: a chat went from
  --      ~12k to 16.2k mid-turn without an emergency stop) ----
  do
    local saved = vim.deepcopy(cg.config())
    cg.setup(vim.tbl_extend('force', saved, { emergency_tokens = 1, cooldown_ms = 0 }))
    local H = cc.chat(); point_at_fake(H)
    local E = cc.chat(); point_at_fake(E)
    table.insert(H.messages, { role = 'user', content = 'busy chat' })
    table.insert(E.messages, { role = 'user', content = 'a tool result that pushed this chat over the limit' })
    -- 1. Another handoff holds the lock: nothing to do now, and the reason is kept.
    wf(reply_file, 'SLEEP 3')
    check('emergency test: a slow handoff takes the lock', cg.handoff(H.bufnr, { manual = false, reason = 'test lock' }))
    cg._emergency_check(E.bufnr)
    local d = cg.debug_state(E.bufnr)
    check('emergency skipped while another handoff holds the lock, and says why', d.emergency == nil and d.skipped and d.skipped.why == 'another handoff holds the lock', d)
    vim.wait(15000, function() return not cg.debug_state(E.bufnr).locked end, 100)
    -- 2. It fires, then the lock is taken before its handoff starts: the flag is cleared, not stranded.
    wf(reply_file, 'Done: x\nFiles: none\nNext: y')
    local n = #notes
    cg._emergency_check(E.bufnr)
    check('emergency fires once the lock is free', any_since(n, 'mid%-turn %(emergency limit') ~= nil and cg.debug_state(E.bufnr).emergency ~= nil, notes_since(n))
    local H2 = cc.chat(); point_at_fake(H2)
    table.insert(H2.messages, { role = 'user', content = 'another busy chat' })
    wf(reply_file, 'SLEEP 3')
    cg.handoff(H2.bufnr, { manual = false, reason = 'test lock 2' })
    vim.wait(2500, function() return false end)
    d = cg.debug_state(E.bufnr)
    check("emergency flag cleared when its handoff couldn't start", d.emergency == nil and d.skipped and d.skipped.why == "the emergency handoff didn't start", d)
    vim.wait(15000, function() return not cg.debug_state(E.bufnr).locked end, 100)
    -- 3. The next check fires again and the chat rolls over.
    wf(reply_file, 'Done: x\nFiles: none\nNext: y')
    n = #notes
    cg._emergency_check(E.bufnr)
    local em = wait_rollover(n, 15000)
    check('the chat is checked again and rolls over as an emergency', em ~= nil and em:find('emergency @', 1, true) ~= nil, notes_since(n))
    vim.wait(2000, function() return false end)
    check('the emergency flag is cleared once its handoff is over', cg.debug_state(E.bufnr).emergency == nil, cg.debug_state(E.bufnr))
    cg.setup(saved)
  end
  -- ---- 4.7: an emergency limit at or below a chat's opening size never starts a handoff: the fresh chat
  --      would start over it too and roll over again at its first tool round (seen live with a 2,000-token
  --      limit below the ~3.4k opening prompt: a new chat every ~2.3 s) ----
  do
    local saved = vim.deepcopy(cg.config())
    cg.setup(vim.tbl_extend('force', saved, { emergency_tokens = 2000, cooldown_ms = 0 }))
    local function set_tokens(chat, t)
      chat.tokens = t
      _G.codecompanion_chat_metadata = _G.codecompanion_chat_metadata or {}
      _G.codecompanion_chat_metadata[chat.bufnr] = vim.tbl_extend('force', _G.codecompanion_chat_metadata[chat.bufnr] or {}, { tokens = t })
    end
    -- 4.8: the token count is the chat's latest one, not CodeCompanion's metadata copy, which is refreshed
    --      only after the tool rounds (it read 0 through a chat's whole first tool loop).
    local M8 = cc.chat(); point_at_fake(M8)
    _G.codecompanion_chat_metadata = _G.codecompanion_chat_metadata or {}
    _G.codecompanion_chat_metadata[M8.bufnr] = vim.tbl_extend('force', _G.codecompanion_chat_metadata[M8.bufnr] or {}, { tokens = 0 })
    M8.tokens = 3400
    check('token count: the latest server count, not the stale metadata copy (0)', cg.get_tokens(M8.bufnr) == 3400, cg.get_tokens(M8.bufnr))
    _G.codecompanion_chat_metadata[M8.bufnr].tokens = 1200
    M8.tokens = 5000
    check('token count: the latest server count, not the previous request\'s (1,200)', cg.get_tokens(M8.bufnr) == 5000, cg.get_tokens(M8.bufnr))
    M8.tokens = nil
    check('token count: the metadata copy when the chat has no count of its own', cg.get_tokens(M8.bufnr) == 1200, cg.get_tokens(M8.bufnr))
    local O = cc.chat(); point_at_fake(O)
    table.insert(O.messages, { role = 'user', content = 'first message' })
    set_tokens(O, 3400) -- the server's count for the first request
    wf(reply_file, 'Done: x\nFiles: none\nNext: y')
    local n, reqs = #notes, request_count()
    cg._emergency_check(O.bufnr)
    vim.wait(2500, function() return false end)
    local d = cg.debug_state(O.bufnr)
    check('limit below the opening size: no emergency, no handoff request', d.emergency == nil and request_count() == reqs and not any_since(n, 'Context rollover'), { d = d, notes = notes_since(n) })
    check('limit below the opening size: the reason is kept', d.skipped and d.skipped.why:find('at or below this chat', 1, true) ~= nil, d)
    check('limit below the opening size: one warning', any_since(n, 'avoid a rollover loop') ~= nil, notes_since(n))
    n = #notes
    set_tokens(O, 5000)
    cg._emergency_check(O.bufnr)
    check('limit below the opening size: warned only once per chat', not any_since(n, 'avoid a rollover loop'), notes_since(n))
    -- Control: a limit above the opening size still fires once the chat grows past it (a new chat, so the
    -- one-time warning above can't hide a wrong one here).
    local Q = cc.chat(); point_at_fake(Q)
    table.insert(Q.messages, { role = 'user', content = 'first message' })
    set_tokens(Q, 3400)
    cg._emergency_check(Q.bufnr) -- records the opening size; under the limit
    set_tokens(Q, 5000)
    cg.config().emergency_tokens = 4000
    n = #notes
    cg._emergency_check(Q.bufnr)
    check('limit above the opening size: the grown chat fires', cg.debug_state(Q.bufnr).emergency ~= nil, notes_since(n))
    -- While its handoff is under way the opening-size warning must not show with another reason (seen:
    -- "an emergency handoff is already under way. Skipping ... to avoid a rollover loop").
    cg.config().emergency_tokens = 2000
    cg._emergency_check(Q.bufnr)
    d = cg.debug_state(Q.bufnr)
    check('emergency under way: skipped for that reason, no rollover-loop warning', d.skipped and d.skipped.why == 'an emergency handoff is already under way' and not any_since(n, 'avoid a rollover loop'), { d = d, notes = notes_since(n) })
    cg.config().emergency_tokens = 4000
    local em = wait_rollover(n, 15000)
    check('limit above the opening size: the grown chat still rolls over', em ~= nil and em:find('emergency @', 1, true) ~= nil, notes_since(n))
    vim.wait(2000, function() return false end)
    cg.setup(saved)
  end
end, debug.traceback)
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end

pcall(function() srv:kill(15) end)
vim.fn.delete(dir, 'rf')
print(string.format('RESULT handoff_request_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
