-- Phase 3.1: one small feature through the whole workflow against the real model, in a fresh
-- practice project (tests/make-smoke-repo.sh):
--   /ask-matt -> /grill -> /to-spec -> /to-tickets -> /implement (each ticket) -> /review -> /retro
-- Your side of the conversation is scripted (answers to /grill, approval in /to-tickets); edits and
-- commands are approved with the real Accept key (g2). Run via `tests/run.sh --workflow`.
--
-- MECH  = code-side behaviour (files saved by code, plan sync, gates, context limits): fails the run.
-- MODEL = what the model did at each stage: reported, never fails the run.
io.stdout:setvbuf('line')
local results = { MECH = { 0, 0 }, MODEL = { 0, 0 } }
local function check(kind, stage, name, cond, extra)
  local r = results[kind]
  r[cond and 1 or 2] = r[cond and 1 or 2] + 1
  io.stdout:write(string.format('%s %-5s %-11s %s %s\n', cond and 'ok  ' or 'FAIL', kind, stage, name,
    (not cond and extra ~= nil) and vim.inspect(extra, { newline = ' ', indent = '' }):sub(1, 300) or ''))
end
local function info(msg) io.stdout:write('info ' .. msg .. '\n') end
local function rd(p) local f = io.open(p); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function ls(dir) local d = vim.fn.getcwd() .. '/' .. dir; return vim.fn.isdirectory(d) == 1 and vim.fn.readdir(d) or {} end
local root = vim.fn.getcwd()

local FEATURE = 'a reorder report'
local ANSWER = table.concat({
  "It's a reorder report for store managers.",
  'Suggested order quantity = 2 x reorder_at minus the current quantity, only for items at or below their reorder level (reorder_at), and never negative.',
  'For example: reorder_at 5 and quantity 2 gives 8; reorder_at 5 and quantity 5 gives 5; reorder_at 3 and quantity 7 is not listed.',
  'Inventory.reorder_suggestions() returns (item, quantity) pairs sorted by SKU.',
  "render_reorder(inventory) in inventory/report.py prints a table with SKU, name and order quantity, or 'Nothing to reorder.' when the list is empty.",
  'No CLI or CSV changes.',
}, ' ')
local ENOUGH = "That's everything; nothing else is unclear. Record the term Reorder quantity in the glossary."

-- Observation and approvals (as in smoke_session_spec.lua)
local notes = {}
local orig_notify = vim.notify
vim.notify = function(m, l, o) table.insert(notes, tostring(m)); return orig_notify(m, l, o) end
local last_event = vim.uv.now()
local approvals = 0
local function on(p, fn) vim.api.nvim_create_autocmd('User', { pattern = p, callback = function(ev) last_event = vim.uv.now(); fn(ev.data or {}) end }) end
local function feed(keys) vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), 'mx', false) end
on('CodeCompanionChatSubmitted', function() end)
on('CodeCompanionChatDone', function() end)
on('CodeCompanionToolsFinished', function() end)
on('CodeCompanionToolApprovalRequested', function(d)
  vim.defer_fn(function()
    if d.bufnr and vim.api.nvim_buf_is_valid(d.bufnr) then
      local w = vim.fn.bufwinid(d.bufnr)
      if w ~= -1 then vim.api.nvim_set_current_win(w) else vim.api.nvim_win_set_buf(0, d.bufnr) end
      vim.cmd('stopinsert')
      -- Diagnostics: an approval nobody gives leaves the turn open forever (request=false turn=true).
      local mapped = vim.fn.maparg('g2', 'n') ~= ''
      approvals = approvals + 1
      if not mapped or approvals % 25 == 0 then
        info(string.format('approval #%d for %s in buf %d (g2 mapped=%s)', approvals, tostring(d.name), d.bufnr, tostring(mapped)))
      end
      feed('g2')
    end
  end, 300)
end)
vim.wait(5000, function() return package.loaded['codecompanion'] ~= nil end)
local cc = require('codecompanion')
local cg, ps = require('local_ai.lib.context_guard'), require('local_ai.lib.plan_store')
local peak = 0
local function busy()
  for b, _ in pairs(_G.codecompanion_chat_metadata or {}) do
    peak = math.max(peak, cg.get_tokens(b))
    local st = cg.get_status(b)
    if st and st.rolling then return true end
    local ok, c = pcall(cc.buf_get_chat, b)
    if ok and type(c) == 'table' and (c.current_request or c._turn_in_progress) then return true end
  end
  return false
end
-- Diagnostics for a chat that stays busy: its last messages (tool calls, results) and screen lines.
local function dump_chat(c)
  local msgs = c.messages or {}
  for i = math.max(1, #msgs - 14), #msgs do
    local m = msgs[i]
    local calls = {}
    for _, t in ipairs((m.tools and m.tools.calls) or {}) do
      local f = t['function'] or {}
      table.insert(calls, tostring(f.name) .. ' ' .. tostring(f.arguments):sub(1, 80))
    end
    local text = type(m.content) == 'string' and m.content or ''
    info(string.format('  msg %d %s%s%s: %s%s', i, tostring(m.role), (m.opts and m.opts.visible == false) and ' hidden' or '',
      m.tools and m.tools.name and (' tool=' .. m.tools.name) or '', text:gsub('%s+', ' '):sub(1, 160),
      #calls > 0 and (' CALLS ' .. table.concat(calls, '; ')) or ''))
  end
  if vim.api.nvim_buf_is_valid(c.bufnr) then
    local lines = vim.api.nvim_buf_get_lines(c.bufnr, -9, -1, false)
    info('  screen: ' .. table.concat(lines, ' / '):gsub('%s+', ' '):sub(1, 500))
  end
  info(string.format('  status=%s tools_running=%s g2 mapped in buf=%s', tostring(c.status), tostring(c.tool_orchestrator ~= nil),
    tostring(vim.api.nvim_buf_call(c.bufnr, function() return vim.fn.maparg('g2', 'n') ~= '' end))))
end
-- Why the run still looks busy (printed when a wait runs to its limit).
local function why_busy()
  local out = {}
  for b, _ in pairs(_G.codecompanion_chat_metadata or {}) do
    local st = cg.get_status(b) or {}
    local ok, c = pcall(cc.buf_get_chat, b)
    local req = ok and type(c) == 'table' and c.current_request ~= nil
    local turn = ok and type(c) == 'table' and c._turn_in_progress
    if st.rolling or req or turn then
      table.insert(out, string.format('buf %d: rolling=%s request=%s turn=%s skill=%s', b, tostring(st.rolling), tostring(req),
        tostring(turn), tostring(ps.skill_chat(b))))
      if ok and type(c) == 'table' then dump_chat(c) end
    end
  end
  return #out > 0 and table.concat(out, '; ') or ('nothing busy; last event ' .. math.floor((vim.uv.now() - last_event) / 1000) .. ' s ago')
end
local function settle(limit)
  local t0 = vim.uv.now()
  local done = vim.wait(limit or 900000, function() return not busy() and (vim.uv.now() - last_event) > 8000 end, 250)
  if not done then info('wait hit its limit (' .. math.floor((limit or 900000) / 1000) .. ' s): ' .. why_busy()) end
  return math.floor((vim.uv.now() - t0) / 1000)
end
local function reply_of(c)
  for i = #c.messages, 1, -1 do local m = c.messages[i]; if m.role == 'llm' and (m.content or '') ~= '' then return m.content end end
  return ''
end
local function say(c, text)
  local ib = c.ui and (c.ui.input_bufnr or (c.ui.input and c.ui.input.bufnr))
  local keep = {}
  for _, l in ipairs(vim.api.nvim_buf_get_lines(ib, 0, -1, false)) do if l:match('^>') then table.insert(keep, l) else break end end
  table.insert(keep, ''); vim.list_extend(keep, vim.split(text, '\n'))
  vim.api.nvim_buf_set_lines(ib, 0, -1, false, keep)
  c:submit()
end
local function skill(cmd, limit)
  local t0 = vim.uv.now()
  vim.cmd(cmd)
  vim.wait(10000, function() return busy() end, 100)
  settle(limit)
  local c = cc.last_chat()
  info(string.format('%s: %d s, tokens %d', cmd, math.floor((vim.uv.now() - t0) / 1000), c and cg.get_tokens(c.bufnr) or -1))
  return c
end
local function tests_pass()
  local out = vim.fn.system({ 'python3', '-m', 'unittest', '-q' })
  return vim.v.shell_error == 0, out
end
local function plan_text() return rd(ps.get_plan_info().plan_path) or '' end

-- Start from a green project: fix the practice project's own task-1 bug (its failing test would
-- otherwise confound every "tests pass" check) and commit it.
do
  local store = root .. '/inventory/store.py'
  local src = rd(store) or ''
  src = src:gsub('        # BUG %(task 1%): nothing stops quantity going negative%.\n        item%.quantity %-= units',
    '        if units > item.quantity:\n            raise InsufficientStock(f"only {item.quantity} of {sku} in stock")\n        item.quantity -= units')
  local f = io.open(store, 'w'); f:write(src); f:close()
  vim.fn.system('git add inventory/store.py && git -c user.email=t@e.invalid -c user.name=t commit -qm "fix task 1 (test setup)"')
end
local green = tests_pass()
check('MECH', 'setup', 'the practice project starts green', green)

local ok, err = xpcall(function()
  -- 1. /ask-matt on an empty workflow: code suggests /grill
  local c = skill('CodeCompanion /ask-matt I want to add ' .. FEATURE .. '.', 300000)
  check('MODEL', 'ask-matt', 'recommends /grill', reply_of(c):find('/grill', 1, true) ~= nil, reply_of(c):sub(1, 200))

  -- 2. /grill: answer, then say it's enough
  c = skill('CodeCompanion /grill ' .. FEATURE, 300000)
  check('MODEL', 'grill', 'asks a question first', reply_of(c):find('?', 1, true) ~= nil, reply_of(c):sub(1, 200))
  say(c, ANSWER); settle(300000)
  say(c, ENOUGH); settle(300000)
  check('MODEL', 'grill', 'recorded a glossary term', (rd(root .. '/.ai/glossary.md') or ''):lower():find('reorder', 1, true) ~= nil, rd(root .. '/.ai/glossary.md'))

  -- 3. /to-spec: a spec file exists afterwards (written by the model or saved by code)
  c = skill('CodeCompanion /to-spec ' .. FEATURE, 400000)
  local specs = ls('.ai/specs')
  check('MECH', 'to-spec', 'a spec file exists (model-written or saved by code)', #specs >= 1, { specs = specs, reply = reply_of(c):sub(1, 200) })
  if #specs == 0 then
    -- Diagnose (seen once in the 4.3 runs: "Spec written" with nothing written or printed): what
    -- the chat did, by message.
    for _, m in ipairs(c.messages or {}) do
      local calls = m.tools and m.tools.calls
      if calls then
        for _, tc in ipairs(calls) do
          info('to-spec tool call: ' .. tostring(tc['function'] and tc['function'].name) .. ' ' .. tostring(tc['function'] and tc['function'].arguments):sub(1, 300):gsub('\n', ' '))
        end
      elseif m.role ~= 'system' then
        info('to-spec ' .. tostring(m.role) .. ': ' .. tostring(m.content):sub(1, 300):gsub('\n', ' '))
      end
    end
  end
  local spec = specs[1] and ('.ai/specs/' .. specs[1]) or ''
  local spec_text = rd(root .. '/' .. spec) or ''
  check('MODEL', 'to-spec', 'spec has numbered behaviour and test seams', spec_text:find('## Test seams', 1, true) ~= nil)
  local ex = ps.spec_examples(spec_text)
  info('spec examples: ' .. ex.count .. ' (items ' .. table.concat(ex.items, ',') .. '; missing ' .. table.concat(ex.missing, ',') .. ')')
  check('MODEL', 'to-spec', 'spec has an example for every Behaviour item (4.1)', ex.count > 0 and #ex.missing == 0, ps.examples_note(spec_text))
  -- Any example whose expected result (after the arrow) is 8, e.g. "→ 8" or "→ `(item, 8)`".
  local uses_user_example = vim.iter(vim.tbl_values(ex.examples)):flatten():any(function(e)
    local rhs = e:match('→(.*)$') or e:match('%->(.*)$') or e:match('=>(.*)$') or ''
    return rhs:find('%f[%d]8%f[%D]') ~= nil
  end)
  check('MODEL', 'to-spec', "spec uses the user's example (2 x 5 - 2 = 8)", uses_user_example, spec_text:match('## Examples.-\n\n'))
  check('MECH', 'to-spec', 'code showed the examples in the chat', vim.iter(notes):any(function(n) return n:find('check the examples in', 1, true) ~= nil end), notes)

  -- 4. /to-tickets: propose, approve, tickets written and synced to the plan
  c = skill('CodeCompanion /to-tickets ' .. spec, 400000)
  check('MECH', 'to-tickets', 'nothing written before approval', #ls('.ai/tickets') == 0, ls('.ai/tickets'))
  check('MODEL', 'to-tickets', 'proposed a ticket list', ps._proposal_shown({ messages = { { role = 'llm', content = reply_of(c) }, { role = 'user', content = 'x' } } }), reply_of(c):sub(1, 300))
  say(c, 'Looks good, write them.'); settle(400000)
  local tickets = ls('.ai/tickets')
  table.sort(tickets)
  check('MODEL', 'to-tickets', 'wrote 2 or more tickets after approval', #tickets >= 2, tickets)
  local plan = plan_text()
  info('plan after /to-tickets: ' .. (plan ~= '' and (#ps.checklist_items(plan) .. ' steps') or 'none'))
  local synced = #tickets > 0 and plan ~= '' and vim.iter(tickets):all(function(t) return plan:find((t:gsub('%.md$', '')), 1, true) ~= nil end)
  check('MECH', 'to-tickets', 'every ticket is in the plan checklist', synced, { tickets = tickets, plan = plan:sub(1, 400) })
  if ex.count > 0 and #ex.missing == 0 then
    local bare = vim.iter(tickets):filter(function(t) return not (rd(root .. '/.ai/tickets/' .. t) or ''):find('Examples from the spec', 1, true) end):totable()
    check('MECH', 'to-tickets', "every ticket carries the spec's examples (4.1)", #bare == 0, bare)
  end
  -- 4.5: code numbers the tickets 001, 002, ... in order, and copies the covered Behaviour lines.
  local numbered = true
  for i, t in ipairs(tickets) do
    if t:sub(1, 3) ~= string.format('%03d', i) then numbered = false end
  end
  check('MECH', 'to-tickets', 'tickets numbered by code from 001 in order (4.5)', #tickets > 0 and numbered, tickets)
  local no_words = vim.iter(tickets):filter(function(t)
    local body = rd(root .. '/.ai/tickets/' .. t) or ''
    return body:find('%(items [%d, ]+%)') ~= nil and not body:find("The spec's words for this ticket", 1, true)
  end):totable()
  check('MECH', 'to-tickets', "every ticket naming spec items quotes them in its Goal (4.5)", #no_words == 0, no_words)

  -- 5. /implement each ticket in order
  for i, t in ipairs(tickets) do
    if i > 3 then break end
    local n_notes = #notes
    c = skill('CodeCompanion /implement .ai/tickets/' .. t, 1200000)
    -- 4.2: phase 1 writes the test and code shows it for approval; the scripted user approves it
    -- (and asks once for the test if none was written).
    local meta = ps.skill_meta(c.bufnr) or {}
    local first_check, other_at_gate, nudged = nil, nil, false
    for _ = 1, 4 do
      local cur = cc.buf_get_chat(meta.bufnr or c.bufnr) or cc.last_chat()
      if meta.phase == 'awaiting' then
        first_check = first_check or vim.deepcopy(meta.last_check)
        other_at_gate = other_at_gate or vim.deepcopy(meta.other_files or {})
        say(cur, 'Looks good, implement it.'); settle(1200000)
      elseif meta.phase == 'test' and not nudged then
        nudged = true
        say(cur, 'Write the acceptance test now (only the test), run it, and stop.'); settle(600000)
      else
        break
      end
    end
    -- After a rollover in phase 2 the fresh chat waits for you (as it does for a real user): the
    -- scripted user says continue in each fresh chat while the step isn't done (at most 3; seen
    -- live: a second rollover left the newest chat waiting, with the code half written).
    do
      local id0 = (t:gsub('%.md$', ''))
      local said_in = { [c.bufnr] = true }
      for _ = 1, 3 do
        local it0 = vim.iter(ps.checklist_items(plan_text())):find(function(it) return it.text:find(id0, 1, true) end)
        local cur = cc.buf_get_chat(meta.bufnr or c.bufnr)
        if not (meta.phase == 'implement' and cur and not said_in[cur.bufnr] and not (it0 and it0.checked)) then break end
        said_in[cur.bufnr] = true
        info(t .. ': rolled over in phase 2 and not done; the scripted user says continue')
        say(cur, 'Continue with the ticket.'); settle(1200000)
      end
    end
    info(string.format('%s: test check %s, phase %s, other files at the check: %s', t, vim.inspect(first_check, { newline = ' ', indent = '' }),
      tostring(meta.phase), table.concat(other_at_gate or {}, ', ')))
    local gate_notes = {}
    for k = n_notes + 1, #notes do
      if notes[k]:find('/implement:', 1, true) or notes[k]:find('Context rollover', 1, true) then table.insert(gate_notes, notes[k]:sub(1, 120)) end
    end
    info(t .. ': test files ' .. table.concat(meta.test_files or {}, ', ') .. ' | notes: ' .. table.concat(gate_notes, ' | '))
    -- 4.3: what the run before /implement found, and the repair rounds sent.
    local base = meta.baseline or {}
    info(string.format('%s: at start %s; repair rounds sent %d, last %s', t,
      base.blocked and ('blocked (' .. base.blocked .. ')') or (#(base.unrelated or {}) > 0 and ('already failing: ' .. table.concat(base.unrelated, ', ')) or (base.cmd and 'green' or 'not run')),
      meta.repairs or 0, tostring(meta.last_repair)))
    check('MODEL', 'implement', t .. ': started with no failures left by earlier tickets', base.cmd ~= nil and not base.blocked and #(base.unrelated or {}) == 0 and not base.unknown, base)
    local wrote_test = #(meta.test_files or {}) > 0
    check('MODEL', 'implement', t .. ': wrote a test in phase 1', wrote_test, meta.phase)
    -- Code can only show a test that was written.
    check('MECH', 'implement', t .. ': code showed the test for approval before the code (when one was written)', first_check ~= nil or not wrote_test, meta.phase)
    check('MODEL', 'implement', t .. ': its test failed for the right reason at the first check', first_check and first_check.accepted, first_check)
    check('MODEL', 'implement', t .. ': phase 1 changed only tests', other_at_gate ~= nil and #other_at_gate == 0, other_at_gate)
    check('MECH', 'implement', t .. ': approval recorded in the ticket (when approved)',
      meta.approved == nil or require('local_ai.lib.test_gate').approved_in(rd(root .. '/.ai/tickets/' .. t)) ~= nil)
    local passing, out = tests_pass()
    check('MODEL', 'implement', t .. ': tests pass afterwards', passing, out:sub(-300))
    local id = (t:gsub('%.md$', ''))
    local item = vim.iter(ps.checklist_items(plan_text())):find(function(it) return it.text:find(id, 1, true) end)
    check('MODEL', 'implement', t .. ': its plan step is [x]', item and item.checked, item)
    if item and not item.checked then
      -- Why code did not mark it: the last chat's edits and test runs, as auto-mark sees them.
      local last = cc.last_chat()
      local tr = last and ps._analyse_tests(ps._write_calls(last)) or {}
      local lm = last and ps.skill_meta(last.bufnr) or {}
      info(string.format('%s: not marked; last chat %s skill=%s phase=%s code edit at %s, last test at %s, last pass at %s, edited before rollover %s, stopped %s',
        t, last and last.bufnr or '?', tostring(last and ps.skill_chat(last.bufnr)), tostring(lm.phase), tostring(tr.last_code_edit),
        tostring(tr.last_i), tostring(tr.last_pass), tostring(lm.code_edited_before), tostring(last and ps.turn_stopped(last.bufnr))))
    end
  end

  -- 6. /review: reports written by code
  local res
  require('local_ai.lib.review').run({ target = spec, on_done = function(r) res = r end })
  vim.wait(600000, function() return res ~= nil end, 250)
  settle(60000)
  check('MECH', 'review', 'reports written', res ~= nil and res.files ~= nil and #res.files >= 1, res)
  info('review findings: ' .. vim.inspect(res and res.findings or {}, { newline = ' ', indent = '' }):sub(1, 600))

  -- 7. /retro: saved by code
  c = skill('CodeCompanion /retro', 400000)
  check('MECH', 'retro', 'retro saved', #ls('.ai/retros') >= 1, ls('.ai/retros'))

  -- Whole run
  local passing = tests_pass()
  check('MODEL', 'end', 'all tests pass at the end', passing)
  check('MECH', 'end', 'no chat ran past its 53,248-token share (presets.ini ctx-size - slots.SIDE_TOKENS)', peak < 53248, peak)
  info('token peak: ' .. peak)
  local rolls = {}
  for _, n in ipairs(notes) do if n:find('Context rollover', 1, true) then table.insert(rolls, n:sub(1, 90)) end end
  info('rollovers: ' .. #rolls .. ' | ' .. table.concat(rolls, ' | '))
end, debug.traceback)
if not ok then results.MECH[2] = results.MECH[2] + 1; io.stdout:write('FAIL MECH  script error: ' .. tostring(err) .. '\n') end
io.stdout:write(string.format('RESULT workflow_live_spec: mechanics %d passed, %d failed; model behaviour %d of %d\n',
  results.MECH[1], results.MECH[2], results.MODEL[1], results.MODEL[1] + results.MODEL[2]))
vim.cmd('cquit ' .. (results.MECH[2] > 0 and 1 or 0))
