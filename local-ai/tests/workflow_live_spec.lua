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
      vim.cmd('stopinsert'); feed('g2')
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
local function settle(limit)
  local t0 = vim.uv.now()
  vim.wait(limit or 900000, function() return not busy() and (vim.uv.now() - last_event) > 8000 end, 250)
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
  local spec = specs[1] and ('.ai/specs/' .. specs[1]) or ''
  check('MODEL', 'to-spec', 'spec has numbered behaviour and test seams', (rd(root .. '/' .. spec) or ''):find('## Test seams', 1, true) ~= nil)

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

  -- 5. /implement each ticket in order
  for i, t in ipairs(tickets) do
    if i > 3 then break end
    c = skill('CodeCompanion /implement .ai/tickets/' .. t, 1200000)
    local passing, out = tests_pass()
    check('MODEL', 'implement', t .. ': tests pass afterwards', passing, out:sub(-300))
    local id = (t:gsub('%.md$', ''))
    local item = vim.iter(ps.checklist_items(plan_text())):find(function(it) return it.text:find(id, 1, true) end)
    check('MODEL', 'implement', t .. ': its plan step is [x]', item and item.checked, item)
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
  check('MECH', 'end', 'no chat ran past the 16k context', peak < 16384, peak)
  info('token peak: ' .. peak)
  local rolls = {}
  for _, n in ipairs(notes) do if n:find('Context rollover', 1, true) then table.insert(rolls, n:sub(1, 90)) end end
  info('rollovers: ' .. #rolls .. ' | ' .. table.concat(rolls, ' | '))
end, debug.traceback)
if not ok then results.MECH[2] = results.MECH[2] + 1; io.stdout:write('FAIL MECH  script error: ' .. tostring(err) .. '\n') end
io.stdout:write(string.format('RESULT workflow_live_spec: mechanics %d passed, %d failed; model behaviour %d of %d\n',
  results.MECH[1], results.MECH[2], results.MODEL[1], results.MODEL[1] + results.MODEL[2]))
vim.cmd('cquit ' .. (results.MECH[2] > 0 and 1 or 0))
