-- Deterministic tests for the workflow skills (lib/skills.lua): what each skill's FIRST request
-- actually sends, captured by tests/fake_llama.py (no model needed). Run via tests/run.sh, which
-- starts this in a throwaway git repo on branch feat/foo.
local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra and vim.inspect(extra) or '') end
end
vim.notify = function() end
local function rd(p) local f = io.open(p); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function wf(p, s) vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p'); local f = io.open(p, 'w'); f:write(s); f:close() end
local root = vim.fn.getcwd()

-- Fake server, and every new chat pointed at it before its first (auto-submitted) request.
local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
local port_file, reply_file, log_file = dir .. '/port', dir .. '/reply', dir .. '/requests.log'
wf(reply_file, 'OK')
local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
local port = rd(port_file)
vim.wait(5000, function() return package.loaded['codecompanion'] ~= nil end)
local cc, ps = require('codecompanion'), require('local_ai.lib.plan_store')
vim.api.nvim_create_autocmd('User', { pattern = 'CodeCompanionChatCreated', callback = function(ev)
  local c = ev.data and cc.buf_get_chat(ev.data.bufnr)
  if c then c.adapter.env.url = 'http://127.0.0.1:' .. port end
end })
local function requests()
  local out = {}
  for line in (rd(log_file) or ''):gmatch('[^\n]+') do
    local ok, b = pcall(vim.json.decode, line)
    if ok then table.insert(out, b) end
  end
  return out
end
local function run_skill(cmd)
  local n = #requests()
  vim.cmd(cmd)
  vim.wait(8000, function() return #requests() > n end, 50)
  local b = requests()[n + 1] or {}
  local tools = {}
  for _, t in ipairs(b.tools or {}) do tools[(t['function'] or {}).name or '?'] = true end
  local all = {}
  for _, m in ipairs(b.messages or {}) do if type(m.content) == 'string' then table.insert(all, m.content) end end
  local last = b.messages and b.messages[#b.messages] or {}
  return { tools = tools, text = table.concat(all, '\n'), last = type(last.content) == 'string' and last.content or '' }
end
local READ_ONLY = { 'read_file', 'grep_search', 'file_search', 'get_changed_files', 'get_diagnostics', 'update_plan' }
local WRITE = { 'create_file', 'edit_file', 'overwrite_file', 'delete_file', 'run_command' }

local ok, err = xpcall(function()
  -- Registration
  local lib = require('codecompanion.config').prompt_library
  local by_alias = {}
  for name, p in pairs(lib) do if type(p) == 'table' and p.opts and p.opts.alias then by_alias[p.opts.alias] = p end end
  check('/ask-matt registered', by_alias['ask-matt'] ~= nil)
  check('/implement registered', by_alias['implement'] ~= nil)
  check('the markdown prompts folder is still configured', lib.markdown and lib.markdown.dirs ~= nil)
  for alias, p in pairs(by_alias) do
    check('skill ' .. alias .. ' is not an in-chat slash command (tools would only be added there)', not p.opts.is_slash_cmd)
  end

  -- Snapshot with no plan yet
  local snap = ps.repo_snapshot()
  check('snapshot: branch', snap:find('Branch: feat/foo', 1, true) ~= nil, snap)
  check('snapshot: no plan yet', snap:find('Plan: none yet (.ai/plans/feat-foo.md)', 1, true) ~= nil, snap)
  check('snapshot: no test command', snap:find('Test command: none', 1, true) ~= nil, snap)
  check('snapshot: fresh project suggests /grill', snap:find('Suggested next (computed by code from these facts): /grill', 1, true) ~= nil, snap)

  -- suggest_next rules (computed in code; the model confirms or overrides)
  local function st(o)
    return vim.tbl_extend('force', { plan = false, total = 0, done = 0, active = nil, changed = {}, specs = {}, tickets = {}, adrs = {}, reviews = {} }, o)
  end
  local function sug(o) return (ps.suggest_next(st(o))) end
  check('suggest: nothing yet -> /grill', sug({}) == '/grill')
  check('suggest: spec, no tickets -> /to-tickets <spec>', sug({ specs = { 'a.md', 'greet.md' } }) == '/to-tickets .ai/specs/greet.md', sug({ specs = { 'a.md', 'greet.md' } }))
  check('suggest: plan with open steps -> /implement', sug({ plan = true, total = 3, done = 1, active = '2 x', tickets = { '001-a.md' }, specs = { 's.md' } }) == '/implement')
  check('suggest: spec without tickets wins over open steps', sug({ plan = true, total = 3, done = 1, specs = { 's.md' } }) == '/to-tickets .ai/specs/s.md')
  check('suggest: tickets but no plan -> /implement <first ticket>', sug({ tickets = { '001-a.md', '002-b.md' } }) == '/implement .ai/tickets/001-a.md')
  check('suggest: plan without steps -> /to-spec', sug({ plan = true, total = 0 }) == '/to-spec')
  check('suggest: all done, unreviewed changes -> /review', sug({ plan = true, total = 2, done = 2, changed = { 'a.py' } }) == '/review')
  check('suggest: all done, reviewed -> /retro', sug({ plan = true, total = 2, done = 2, changed = { 'a.py' }, reviews = { 'r1-spec.md' } }) == '/retro')
  check('suggest: all done, nothing changed -> /retro', sug({ plan = true, total = 2, done = 2 }) == '/retro')

  -- A project with a plan, tickets, a spec and a test command
  wf(root .. '/.ai/plans/feat-foo.md', '# Plan: Greet\n\n## Goal\nA greet CLI.\n\n## Active Decisions\n- argparse\n\n## Checklist\n- [x] **1** Write greet()\n- [ ] **2** Add the CLI\n\n## Current Status\n- **Active step:** 2 Add the CLI\n- **Latest Handoff:** Done: greet() Files: greet.py Next: CLI\n')
  for i = 1, 10 do wf(string.format('%s/.ai/tickets/%03d-t.md', root, i), 'x') end
  wf(root .. '/.ai/specs/greet.md', 'x')
  wf(root .. '/.ai/test-command', 'python3 -m unittest -q\n')
  wf(root .. '/greet.py', 'print(1)\n')
  snap = ps.repo_snapshot()
  check('snapshot: plan progress and Active step', snap:find('(1/2 steps done; active: 2 Add the CLI)', 1, true) ~= nil, snap)
  check('snapshot: changed files', snap:find('Changed files (1): greet.py', 1, true) ~= nil, snap)
  check('snapshot: listings are capped', snap:find('.ai/tickets/ (10): 001-t.md', 1, true) and snap:find('(+2 more)', 1, true), snap)
  check('snapshot: spec listed', snap:find('.ai/specs/ (1): greet.md', 1, true) ~= nil, snap)
  check('snapshot: test command', snap:find('Test command: python3 -m unittest -q', 1, true) ~= nil, snap)
  check('snapshot: suggests /implement with the reason', snap:find('Suggested next (computed by code from these facts): /implement (1 of 2 plan steps are unfinished; the Active step is 2 Add the CLI)', 1, true) ~= nil, snap)

  -- /ask-matt: read-only tools only; plan, snapshot and your question in the first request
  local r = run_skill('CodeCompanion /ask-matt which ticket is next?')
  for _, t in ipairs(READ_ONLY) do check('/ask-matt sends ' .. t, r.tools[t]) end
  for _, t in ipairs(WRITE) do check('/ask-matt does NOT send ' .. t, not r.tools[t]) end
  check('/ask-matt: plan attached in the first request', r.text:find('# Plan: Greet', 1, true) ~= nil)
  check('/ask-matt: snapshot in the first request', r.last:find('Project snapshot (gathered by code)', 1, true) and r.last:find('Branch: feat/foo', 1, true), r.last)
  check('/ask-matt: your question included', r.last:find('My question: which ticket is next?', 1, true) ~= nil, r.last)
  check('/ask-matt: router instructions sent', r.text:find('You are /ask-matt', 1, true) ~= nil)

  -- /implement: read-only + agent tools; the named ticket is the target
  r = run_skill('CodeCompanion /implement .ai/tickets/001-t.md')
  for _, t in ipairs(READ_ONLY) do check('/implement sends ' .. t, r.tools[t]) end
  for _, t in ipairs(WRITE) do check('/implement sends ' .. t, r.tools[t]) end
  check('/implement: plan attached in the first request', r.text:find('# Plan: Greet', 1, true) ~= nil)
  check('/implement: the named ticket is the target', r.last:find('Target: .ai/tickets/001-t.md', 1, true) ~= nil, r.last)
  check('/implement: test-first instructions sent', r.text:find('You are /implement', 1, true) ~= nil)

  -- /implement with nothing named: the plan's Active step is the target
  r = run_skill('CodeCompanion /implement')
  check('/implement with no ticket targets the Active step', r.last:find("Target: the plan's Active step (2 Add the CLI)", 1, true) ~= nil, r.last)

  -- Opening a skill never changes the tools of the chat you were in
  local before = cc.last_chat()
  run_skill('CodeCompanion /ask-matt')
  check('each skill opens a fresh chat', cc.last_chat() ~= before)
  check('the earlier /implement chat keeps its own tools', before.tool_registry.in_use.run_command == true)

  -- ---- /grill, /to-spec, /to-tickets, /retro: read-only, with code-supplied facts ----
  lib = require('codecompanion.config').prompt_library
  by_alias = {}
  for _, p in pairs(lib) do if type(p) == 'table' and p.opts and p.opts.alias then by_alias[p.opts.alias] = p end end
  for _, a in ipairs({ 'grill', 'to-spec', 'to-tickets' }) do
    check('/' .. a .. ' registered', by_alias[a] ~= nil)
    check('/' .. a .. ' adds no tools (read-only + update_plan)', by_alias[a] and by_alias[a].tools == nil)
  end
  -- 4.5: /retro gets its evidence in the message and code saves its reply: no tools at all.
  check('/retro registered with no tools', by_alias.retro ~= nil and by_alias.retro.tools == 'none', by_alias.retro and by_alias.retro.tools)
  r = run_skill('CodeCompanion /grill the export format')
  for _, t in ipairs(WRITE) do check('/grill does NOT send ' .. t, not r.tools[t]) end
  check('/grill: next ADR number from code', r.last:find('Next ADR number: 001', 1, true) ~= nil, r.last)
  check('/grill: topic passed', r.last:find('Topic: the export format', 1, true) ~= nil, r.last)
  check('/grill: no suggested-next line (that is for /ask-matt)', not r.last:find('Suggested next', 1, true), r.last)
  r = run_skill('CodeCompanion /to-spec')
  check('/to-spec: topic defaults to the plan Goal', r.last:find('Topic: A greet CLI.', 1, true) ~= nil, r.last)
  check('/to-spec: spec structure sent', r.text:find('## Test seams', 1, true) ~= nil)
  local spec_chat = cc.last_chat()
  check('/to-spec chat is marked', ps.skill_chat(spec_chat.bufnr) == 'to-spec')
  local tcmd = ps.tool_def().cmds[1]
  local sres = tcmd({ chat = { bufnr = spec_chat.bufnr, messages = { { role = 'user', content = 'write it' } } } }, { mode = 'check_step', step_match = '2', active_step = '2 x' })
  check('/to-spec: plan edits refused (seen live: it kept marking steps)', sres.status == 'error' and sres.data:find("doesn't change the plan", 1, true), sres)
  -- Seen live (4.3 runs): the spec sent to the plan (no path) is saved as the spec file.
  local plan_before = rd(ps.get_plan_info().plan_path)
  local rres = tcmd({ chat = { bufnr = spec_chat.bufnr, messages = { { role = 'user', content = 'write it' } } } },
    { mode = 'replace', content = '# Spec: Reorder Report\n\n## Problem\nx\n\n## Behaviour\n1. y\n' })
  check('/to-spec: a spec sent to the plan is saved as the spec file', rres.status == 'success' and (rd(root .. '/.ai/specs/reorder-report.md') or ''):find('^# Spec: Reorder Report') ~= nil, rres)
  check('/to-spec: ... and the plan is left alone (or created from the spec), never overwritten with it', not (rd(ps.get_plan_info().plan_path) or ''):find('^# Spec:'), rd(ps.get_plan_info().plan_path))
  check('/to-spec: the tool result says where it went', rres.data and tostring(rres.data):find('saved as the spec file .ai/specs/reorder-report.md', 1, true), rres)
  local pres = tcmd({ chat = { bufnr = spec_chat.bufnr, messages = { { role = 'user', content = 'write it' } } } }, { mode = 'replace', content = '# Plan: something\n\n## Goal\nx\n' })
  check('/to-spec: a plan (not a spec) sent to the plan is still refused', pres.status == 'error' and pres.data:find("doesn't change the plan", 1, true), pres)
  os.remove(root .. '/.ai/specs/reorder-report.md')
  if plan_before then local f = io.open(ps.get_plan_info().plan_path, 'w'); f:write(plan_before); f:close() end
  ps._reset_spec_written(spec_chat.bufnr)
  -- The failure cap: past 3 failures a call that works still goes through; a failing one gets the cap note.
  local cap_chat = { chat = { bufnr = spec_chat.bufnr, messages = { { role = 'user', content = 'cap test' } } } }
  for _ = 1, 3 do tcmd(cap_chat, { mode = 'replace', content = '# Plan: no\n' }) end
  local cfail = tcmd(cap_chat, { mode = 'replace', content = '# Plan: no\n' })
  check('failure cap: a fourth failing call gets the stop note', cfail.status == 'error' and cfail.data:find('times in a row', 1, true) ~= nil, cfail.data)
  local cok = tcmd(cap_chat, { path = '.ai/specs/cap-test.md', mode = 'replace', content = '# Spec: Cap test\n\n## Behaviour\n1. x\n' })
  check('failure cap: a correct call after the cap is run (seen live: refused unrun)', cok.status == 'success' and rd(root .. '/.ai/specs/cap-test.md') ~= nil, cok)
  os.remove(root .. '/.ai/specs/cap-test.md')
  ps._reset_spec_written(spec_chat.bufnr)
  -- The model printed the spec instead of writing it: code saves it when the turn ends.
  table.insert(spec_chat.messages, { role = 'llm', content = 'Here it is:\n\n# Spec: Greet CLI name flag\n\n## Problem\nx\n\n## Behaviour\n1. y\n```' })
  local saved = ps.save_spec_from_reply(spec_chat)
  check('/to-spec: a spec left in the reply is saved by code', saved == '.ai/specs/greet-cli-name-flag.md' and (rd(root .. '/' .. saved) or ''):find('^# Spec: Greet CLI name flag') ~= nil, saved)
  check('/to-spec: saved without the trailing code fence', not (rd(root .. '/' .. (saved or 'x')) or ''):find('```', 1, true))
  check('/to-spec: saved only once', ps.save_spec_from_reply(spec_chat) == nil)
  os.remove(root .. '/' .. saved)
  ps._reset_spec_written(spec_chat.bufnr)
  table.insert(spec_chat.messages, { role = 'llm', content = '# Spec: Tail test\n\n## Problem\nx\n\n---\nSuggested next step: `/to-tickets .ai/specs/x.md`' })
  local saved2 = ps.save_spec_from_reply(spec_chat)
  check('/to-spec: a trailing "---" suggestion is not saved into the spec', saved2 and not (rd(root .. '/' .. saved2) or ''):find('Suggested next', 1, true), saved2 and rd(root .. '/' .. saved2))
  if saved2 then os.remove(root .. '/' .. saved2) end
  check('/to-spec: only /to-spec chats are saved this way', ps.save_spec_from_reply({ bufnr = 9500, messages = { { role = 'llm', content = '# Spec: X' } } }) == nil)
  os.remove(root .. '/.ai/specs/greet-cli-name-flag.md')
  r = run_skill('CodeCompanion /retro')
  local retro_path = '.ai/retros/' .. os.date('%Y-%m-%d') .. '-feat-foo.md'
  check('/retro: dated path under .ai/retros/', r.last:find('Code saves your reply to: ' .. retro_path, 1, true) ~= nil, r.last)
  check('/retro: evidence gathered by code (plan checklist and handoff)', r.last:find('Evidence:', 1, true) and r.last:find('- **Latest Handoff:** Done: greet()', 1, true), r.last)
  check('/retro: its request carries no tools (4.5)', vim.tbl_count(r.tools) == 0, vim.tbl_keys(r.tools))
  local retro_chat = cc.last_chat()
  check('/retro chat is marked', ps.skill_chat(retro_chat.bufnr) == 'retro')
  table.insert(retro_chat.messages, { role = 'llm', content = '# Retro\n\n1. Add a CSV round-trip test (S): the review found unescaped quotes.\n2. Lint for unused imports (S).' })
  check('/retro: the reply is saved by code', ps.save_retro_from_reply(retro_chat) == retro_path and (rd(root .. '/' .. retro_path) or ''):find('CSV round%-trip') ~= nil)
  check('/retro: an existing retro file is not overwritten', ps.save_retro_from_reply(retro_chat) == nil)
  os.remove(root .. '/' .. retro_path)
  for _, t in ipairs(WRITE) do check('/retro does NOT send ' .. t, not r.tools[t]) end

  -- ---- /to-tickets approval gate (in code) ----
  r = run_skill('CodeCompanion /to-tickets')
  local gate = cc.last_chat()
  check('/to-tickets: latest spec is the default', r.last:find('Spec: .ai/specs/greet.md', 1, true) ~= nil, r.last)
  check('/to-tickets: next ticket number from code', r.last:find('Next ticket number: 011', 1, true) ~= nil, r.last)
  check('/to-tickets: the spec text is in the prompt (the model asked for it instead of reading it)', r.last:find('```markdown\nx', 1, true) ~= nil, r.last)
  check('proposal_shown: a reply with NNN- lines counts', ps._proposal_shown({ messages = { { role = 'llm', content = '1. `011-a`: x' }, { role = 'user', content = 'ok' } } }))
  check('proposal_shown: a date is not a ticket id', not ps._proposal_shown({ messages = { { role = 'llm', content = 'Done on 2026-11-28 at 10:00.' }, { role = 'user', content = 'ok' } } }))
  check('proposal_shown: a question back does not count', not ps._proposal_shown({ messages = { { role = 'llm', content = 'Please share the spec.' }, { role = 'user', content = 'ok' } } }))
  check('/to-tickets chat is gated', ps.ticket_gate(gate.bufnr))
  check('other chats are not gated', not ps.ticket_gate(before.bufnr))
  local cmd = ps.tool_def().cmds[1]
  local function as(chat, user) return { chat = { bufnr = chat.bufnr, messages = { { role = 'user', content = user } } } } end
  -- The same chat after the model has shown its ticket list.
  local PROPOSAL = 'Proposed tickets:\n- 011-export: Export as CSV | depends_on: none | test: test_export'
  local function after_list(chat, user)
    return { chat = { bufnr = chat.bufnr, messages = { { role = 'user', content = 'Split the spec.' }, { role = 'llm', content = PROPOSAL }, { role = 'user', content = user } } } }
  end
  local TICKET = '# 011: Export as CSV\ndepends_on: []\n\n## Goal\nx\n\n## Acceptance\n- test_export\n\n## Files\n- report.py\n'
  local res = cmd(as(gate, 'Split the spec.'), { mode = 'replace', path = '.ai/tickets/011-export.md', content = TICKET })
  check('gate: ticket write refused before approval', res.status == 'error' and res.data:find("hasn't approved", 1, true), res)
  check('gate: nothing written', rd(root .. '/.ai/tickets/011-export.md') == nil)
  res = cmd(as(gate, 'Looks good, write them.'), { mode = 'replace', path = '.ai/tickets/011-export.md', content = TICKET })
  check('gate: approval before any ticket list was shown is refused', res.status == 'error', res)
  res = cmd(after_list(gate, 'Change ticket 2 to be smaller.'), { mode = 'replace', path = '.ai/tickets/011-export.md', content = TICKET })
  check('gate: a revision request is not approval', res.status == 'error', res)
  res = cmd(as(gate, 'Split the spec.'), { mode = 'check_step', handoff = 'Done: x Files: none Next: y' })
  check('gate: plan writes are refused in /to-tickets', res.status == 'error' and res.data:find('code adds each ticket', 1, true), res)
  res = cmd(after_list(gate, 'Looks good, write them.'), { mode = 'check_step', handoff = 'Done: x Files: none Next: y' })
  check('gate: plan writes stay refused after approval (code syncs; seen live: duplicates)', res.status == 'error', res)
  res = cmd(after_list(gate, 'Looks good, write them.'), { mode = 'replace', path = '.ai/tickets/011-export.md', content = TICKET })
  check('gate: ticket written after approval', res.status == 'success' and rd(root .. '/.ai/tickets/011-export.md') ~= nil, res)
  local plan_now = rd(root .. '/.ai/plans/feat-foo.md') or ''
  check('ticket added to the plan checklist by code', plan_now:find('%- %[ %] %*%*3%*%* 011%-export: Export as CSV') ~= nil, plan_now)
  check('the tool says the plan was synced', res.data:find('Added to the plan', 1, true) ~= nil, res.data)
  res = cmd(after_list(gate, 'Yes, go ahead.'), { mode = 'replace', path = '.ai/tickets/011-export.md', content = TICKET })
  local _, count = (rd(root .. '/.ai/plans/feat-foo.md') or ''):gsub('011%-export', '')
  check('rewriting a ticket does not add it twice', res.status == 'success' and count == 1, count)
  res = cmd(as(before, 'Split the spec.'), { mode = 'replace', path = '.ai/tickets/012-other.md', content = '# 012: Other\n' })
  check('tickets written from a non-/to-tickets chat are not gated', res.status == 'success', res)

  -- ---- a skill's own prompt is not the user speaking (seen live: its "1/2 steps done" snapshot
  --      line passed for the user saying a step was done, and the model marked step 2) ----
  local skill_msg = ps.SKILL_PROMPT_PREFIX .. '\nPlan: .ai/plans/feat-foo.md (1/2 steps done; active: 2 Add the CLI)\nAdd the CLI is done.'
  local skill_chat = { chat = { bufnr = 9400, messages = { { role = 'user', content = skill_msg } } } }
  wf(root .. '/.ai/plans/feat-foo.md', (rd(root .. '/.ai/plans/feat-foo.md') or ''):gsub('%- %[x%] %*%*2%*%*', '- [ ] **2**'))
  res = cmd(skill_chat, { mode = 'check_step', step_match = '2' })
  check('a skill prompt is not evidence that a step is done', res.status == 'error' and res.data:find('no finished work', 1, true), res)
  check('a skill prompt marks no step from its text', #ps.mark_from_user_message(skill_chat.chat) == 0)
  check('a skill prompt is not approval', not ps.user_approves(ps.SKILL_PROMPT_PREFIX .. '\nLooks good, write them.'))
  check('is_user_words: plain text yes, skill prompt no', ps._is_user_words('Step 2 is done.') and not ps._is_user_words(skill_msg))

  -- ---- /grill answers are saved and reach /to-spec (seen live: they were lost between chats) ----
  r = run_skill('CodeCompanion /grill the reorder report')
  local grill_chat = cc.last_chat()
  check('/grill chat is marked', ps.skill_chat(grill_chat.bufnr) == 'grill')
  table.insert(grill_chat.messages, { role = 'llm', content = 'Who uses the report?' })
  table.insert(grill_chat.messages, { role = 'user', content = 'Store managers; order quantity = 2 x reorder_at minus quantity; no CLI changes.' })
  table.insert(grill_chat.messages, { role = 'llm', content = 'Anything else?' })
  table.insert(grill_chat.messages, { role = 'user', content = "That's everything." })
  local grill_rel = ps.save_grill_notes(grill_chat)
  local notes_text = rd(root .. '/' .. (grill_rel or 'x')) or ''
  check('/grill: Q&A saved to .ai/grill/<branch>.md', grill_rel == '.ai/grill/feat-foo.md' and notes_text:find('no CLI changes', 1, true) and notes_text:find('Who uses the report?', 1, true), notes_text)
  check('/grill: the skill prompt is not saved as an answer', not notes_text:find('Project snapshot', 1, true))
  check('/grill: topic in the heading', notes_text:find('# Grill: the reorder report', 1, true) ~= nil, notes_text:sub(1, 80))
  local gres = ps.tool_def().cmds[1]({ chat = { bufnr = grill_chat.bufnr, messages = { { role = 'user', content = 'ok' } } } }, { mode = 'check_step', active_step = '1 x', handoff = 'Done: x Files: none Next: y' })
  check('/grill: plan edits refused (seen live: it wrote its own plan)', gres.status == 'error' and gres.data:find("doesn't change the plan", 1, true), gres)
  gres = ps.tool_def().cmds[1]({ chat = { bufnr = grill_chat.bufnr, messages = { { role = 'user', content = 'ok' } } } }, { mode = 'append', path = '.ai/glossary.md', content = '- **Reorder quantity**: 2 x reorder_at - quantity' })
  check('/grill: glossary writes still allowed', gres.status == 'success', gres)
  r = run_skill('CodeCompanion /to-spec the reorder report')
  check('/to-spec: the /grill record is in the prompt', r.last:find('Agreed in /grill (.ai/grill/feat-foo.md)', 1, true) and r.last:find('no CLI changes', 1, true), r.last:sub(-400))
  check('/to-spec: told to build only what was agreed', r.text:find('Build only what was agreed', 1, true) ~= nil)

  -- ---- the plan is created when the first spec is written (seen live: no plan until a rollover) ----
  local plan_path = root .. '/.ai/plans/feat-foo.md'
  local saved_plan2 = rd(plan_path)
  os.remove(plan_path)
  local pres = cmd({ chat = { bufnr = 9600, messages = {} } }, { mode = 'replace', path = '.ai/specs/reorder.md', content = '# Spec: Reorder report\n\n## Problem\nManagers need a reorder list.\n\n## Behaviour\n1. x\n' })
  local newplan = rd(plan_path) or ''
  check('a spec written with no plan creates the plan', pres.status == 'success' and newplan:find('# Plan: Reorder report', 1, true) and newplan:find('Managers need a reorder list.', 1, true), newplan)
  check('the new plan names the spec and suggests /to-tickets', newplan:find('Spec: .ai/specs/reorder.md', 1, true) and newplan:find('/to-tickets .ai/specs/reorder.md', 1, true), newplan)
  local st2 = ps.repo_state()
  st2.tickets = {}
  check('routing with a new empty plan and a spec: /to-tickets', (ps.suggest_next(st2)):find('^/to%-tickets') ~= nil, ps.suggest_next(st2))
  ps.sync_ticket_to_plan('.ai/tickets/020-logic.md', '# 020: Reorder logic\n')
  newplan = rd(plan_path) or ''
  check('a ticket added to an empty checklist', newplan:find('%- %[ %] %*%*1%*%* 020%-logic: Reorder logic') ~= nil, newplan)
  check('Active step moves from "none yet" to the first ticket', newplan:find('**Active step:** 1 020-logic: Reorder logic', 1, true) ~= nil, newplan)
  os.remove(plan_path)
  ps.sync_ticket_to_plan('.ai/tickets/021-only.md', '# 021: Only ticket\n')
  check('a ticket written with no plan creates the plan and lists the ticket', (rd(plan_path) or ''):find('021%-only: Only ticket') ~= nil, rd(plan_path))
  if saved_plan2 then wf(plan_path, saved_plan2) end
  os.remove(root .. '/.ai/specs/reorder.md')

  -- ---- on approval, code writes the approved tickets (seen live: the model sometimes wrote none) ----
  local LIVE_LIST = table.concat({
    'Here are the proposed tickets:', '',
    '1. **030-reorder-calc**: Implement reorder quantity logic (`2 * reorder_at - quantity`, min 0) | depends_on: none | test: `test_reorder_calc`',
    '2. **031-render-reorder**: Render the reorder table | depends_on: 030 | test: `test_render_reorder`',
  }, '\n')
  local parsed = ps.parse_ticket_proposal({ messages = { { role = 'llm', content = LIVE_LIST }, { role = 'user', content = 'ok' } } })
  check('proposal parsed (numbered, bold, backticks)', #parsed == 2 and parsed[1].id == '030-reorder-calc' and parsed[2].depends == '030' and parsed[1].test == 'test_reorder_calc', parsed)
  check('proposal title without markup', parsed[1] and parsed[1].title:find('^Implement reorder quantity logic') ~= nil, parsed[1])
  local function gate_msgs(user) return { bufnr = gate.bufnr, messages = { { role = 'user', content = ps.SKILL_PROMPT_PREFIX .. '\nspec' }, { role = 'llm', content = LIVE_LIST }, { role = 'user', content = user } } } end
  check('no tickets written on a revision request', #ps.write_approved_tickets(gate_msgs('Change 031 to include a total.')) == 0)
  -- 4.5: code numbers the tickets from the next free number (the list said 030, 031).
  local nxt = ps.next_number('tickets')
  local nxt2 = string.format('%03d', tonumber(nxt) + 1)
  local wrote = ps.write_approved_tickets(gate_msgs('Looks good, write them.'))
  local w1, w2 = '.ai/tickets/' .. nxt .. '-reorder-calc.md', '.ai/tickets/' .. nxt2 .. '-render-reorder.md'
  check('approved tickets written by code, numbered by code', vim.deep_equal(wrote, { w1, w2 }), { wrote, nxt })
  check('the proposed numbers are not used', vim.fn.filereadable(root .. '/.ai/tickets/030-reorder-calc.md') == 0)
  check('depends_on follows the new numbers', (rd(root .. '/' .. w2) or ''):find('depends_on: [' .. nxt .. ']', 1, true) ~= nil, rd(root .. '/' .. w2))
  check('the ticket heading has the new number', (rd(root .. '/' .. w1) or ''):find('^# ' .. nxt .. ': Implement reorder quantity logic') ~= nil, rd(root .. '/' .. w1))
  check('approved ticket has its acceptance test', (rd(root .. '/' .. w1) or ''):find('test_reorder_calc', 1, true) ~= nil)
  check('approved tickets added to the plan under the new numbers', (rd(root .. '/.ai/plans/feat-foo.md') or ''):find(nxt2 .. '-render-reorder', 1, true) ~= nil)
  check('written once per approval', #ps.write_approved_tickets(gate_msgs('Looks good, write them.')) == 0)
  check('a second approval of the same list writes no duplicates', #ps.write_approved_tickets(gate_msgs('Approved.')) == 0
    and vim.fn.filereadable(root .. '/.ai/tickets/' .. string.format('%03d', tonumber(nxt) + 2) .. '-reorder-calc.md') == 0)
  local rn = cmd({ chat = gate_msgs('Looks good, write them.') }, { mode = 'replace', path = '.ai/tickets/030-reorder-calc.md', content = '# 030: x\n' })
  check("the model's own number points at the file code wrote", rn.status == 'success' and rn.data:find('code already wrote ' .. w1, 1, true) ~= nil
    and vim.fn.filereadable(root .. '/.ai/tickets/030-reorder-calc.md') == 0, rn)
  check('not in other chats', #ps.write_approved_tickets({ bufnr = before.bufnr, messages = gate_msgs('Looks good, write them.').messages }) == 0)
  os.remove(root .. '/' .. w1); os.remove(root .. '/' .. w2)

  -- 4.5 review fixes: numbering never reuses another spec's ticket by slug; same slugs, shared numbers.
  do
    wf(root .. '/.ai/tickets/001-cli.md', '# 001: Old CLI (spec A)\n')
    local LIST_B = '001-cli: New CLI for B | depends_on: none | test: t1\n002-export: Export | depends_on: 001 | test: t2\n003-x: X1 | depends_on: none | test: t3\n004-x: X2 | depends_on: 003-x, 001-cli | test: t4'
    local bmsgs = { bufnr = gate.bufnr, messages = { { role = 'user', content = ps.SKILL_PROMPT_PREFIX .. '\nspec' }, { role = 'llm', content = LIST_B }, { role = 'user', content = 'Approve.' } } }
    local n0 = tonumber(ps.next_number('tickets'))
    local bw = ps.write_approved_tickets(bmsgs)
    local function num(k) return string.format('%03d', n0 + k) end
    check("numbering: another spec's ticket with the same slug is not reused", vim.deep_equal(bw, {
      '.ai/tickets/' .. num(0) .. '-cli.md', '.ai/tickets/' .. num(1) .. '-export.md', '.ai/tickets/' .. num(2) .. '-x.md', '.ai/tickets/' .. num(3) .. '-x.md' }), { bw, n0 })
    check('numbering: the earlier ticket is untouched', rd(root .. '/.ai/tickets/001-cli.md') == '# 001: Old CLI (spec A)\n')
    check('numbering: depends_on points at the new ticket, not the old one', (rd(root .. '/' .. (bw[2] or '?')) or ''):find('depends_on: [' .. num(0) .. ']', 1, true) ~= nil, rd(root .. '/' .. (bw[2] or '?')))
    check('numbering: full ids in depends_on are remapped by id', (rd(root .. '/' .. (bw[4] or '?')) or ''):find('depends_on: [' .. num(2) .. '-x, ' .. num(0) .. '-cli]', 1, true) ~= nil, rd(root .. '/' .. (bw[4] or '?')))
    local mw = cmd({ chat = bmsgs }, { mode = 'replace', path = '.ai/tickets/001-cli.md', content = '# 001: New CLI\n' })
    check("numbering: the model's write to its proposed path is answered with the new file, the old one kept", mw.data:find('code already wrote .ai/tickets/' .. num(0) .. '-cli.md', 1, true) ~= nil
      and rd(root .. '/.ai/tickets/001-cli.md') == '# 001: Old CLI (spec A)\n', mw)
    for _, f in ipairs(bw) do os.remove(root .. '/' .. f) end
    os.remove(root .. '/.ai/tickets/001-cli.md')
    local ids, nums = ps.ticket_numbers({ { id = '010-a' }, { id = '010-b' }, { id = '011-c' } })
    check('remap: a number two proposed tickets share stays as written', ps.remap_depends('010', ids, nums) == '010' and nums['010'] == false, nums)
    check('remap: an id outside the proposal stays as written', ps.remap_depends('003-z, 011', ids, nums) == '003-z, ' .. ids['011-c']:match('^%d+'), ps.remap_depends('003-z, 011', ids, nums))
    check('remap: a longer number is not a ticket number', ps.remap_depends('0110', ids, nums) == '0110')
  end
  -- 4.5: after a ticket list, code says what reply writes them and the numbers it will use.
  local shown_hint = {}
  local hchat = { bufnr = gate.bufnr, add_buf_message = function(_, m) table.insert(shown_hint, m.content) end,
    messages = { { role = 'user', content = ps.SKILL_PROMPT_PREFIX .. '\nspec' }, { role = 'llm', content = LIVE_LIST } } }
  local hint = ps.show_ticket_approval(hchat) or ''
  check('approval note: names the reply that writes them', hint:find('reply `approve`', 1, true) and hint:find('"looks good"', 1, true) and hint:find('nothing is written until you approve', 1, true), hint)
  check('approval note: the numbers code will use', hint:find('030-reorder-calc → ' .. nxt .. '-reorder-calc', 1, true) ~= nil, hint)
  check('approval note: shown in the chat, once per list', #shown_hint == 1 and ps.show_ticket_approval(hchat) == nil and #shown_hint == 1)
  table.insert(hchat.messages, { role = 'user', content = 'Looks good, write them.' })
  table.insert(hchat.messages, { role = 'llm', content = 'Wrote 030-reorder-calc and 031-render-reorder.' })
  check('approval note: not after the list was approved', ps.show_ticket_approval(hchat) == nil)
  check('approval note: not in other chats', ps.show_ticket_approval({ bufnr = before.bufnr, messages = { { role = 'llm', content = LIVE_LIST } } }) == nil)
  wf(root .. '/.ai/tickets/090-q.md', '# 090: Q\n')
  local later = { bufnr = gate.bufnr, add_buf_message = function() end, messages = { { role = 'user', content = 'what should I do next' }, { role = 'llm', content = 'Run /implement .ai/tickets/090-q.md next; 090-q: Q is the first ticket.' } } }
  check('approval note: not for a reply that only mentions tickets already written', ps.show_ticket_approval(later) == nil)
  os.remove(root .. '/.ai/tickets/090-q.md')

  -- ---- /implement: a bare check_step marks the chat's own ticket (seen live: the model called
  --      update_plan with only mode='check_step' until the failure cap) ----
  local saved_plan3 = rd(root .. '/.ai/plans/feat-foo.md')
  wf(root .. '/.ai/plans/feat-foo.md', '# Plan: R\n\n## Goal\nr\n\n## Active Decisions\n- x\n\n## Checklist\n- [ ] **1** 040-calc: Calc\n- [ ] **2** 041-render: Render\n\n## Current Status\n- **Active step:** 1 040-calc: Calc\n- **Latest Handoff:** x\n')
  wf(root .. '/.ai/tickets/041-render.md', '# 041: Render\n')
  run_skill('CodeCompanion /implement .ai/tickets/041-render.md')
  local ichat = cc.last_chat()
  check('/implement chat is marked with its ticket', ps.skill_chat(ichat.bufnr) == 'implement')
  -- /implement's tools: the agent's, without ask_questions (seen live: the model asked a question
  -- with it, the turn stayed open waiting for an answer, and none of /implement's checks ran).
  do
    local reg = ichat.tool_registry or {}
    local got = (reg.groups or {}).implement or {}
    local has = function(name) return vim.tbl_contains(got, name) end
    check('/implement gets the edit and command tools', has('edit_file') and has('create_file') and has('run_command') and has('overwrite_file'), got)
    check('/implement does not get ask_questions', not has('ask_questions') and not ((reg.schemas or {})['ask_questions']), got)
    check('/implement keeps the agent system prompt', vim.iter(ichat.messages):any(function(m)
      return m.role == 'system' and type(m.content) == 'string' and m.content:find('You are an automated coding agent', 1, true) ~= nil end))
    check('@{agent} in your own chats keeps ask_questions',
      vim.tbl_contains(require('codecompanion.config').interactions.chat.tools.groups.agent.tools, 'ask_questions'))
  end
  local ires = ps.tool_def().cmds[1]({ chat = { bufnr = ichat.bufnr, messages = { { role = 'llm', content = '', tools = { calls = { { id = 'e1', ['function'] = { name = 'edit_file', arguments = '{"filepath":"render.py"}' } } } } }, { role = 'tool', tools = { call_id = 'e1', id = 'e1', name = 'edit_file' }, content = 'Edited render.py' } } } }, { mode = 'check_step' })
  local iplan = rd(root .. '/.ai/plans/feat-foo.md') or ''
  check('/implement: a bare check_step marks its ticket (041), not the Active step', ires.status == 'success' and iplan:find('%- %[x%] %*%*2%*%* 041%-render') and iplan:find('%- %[ %] %*%*1%*%*'), { ires, iplan })
  local ires2 = ps.tool_def().cmds[1]({ chat = { bufnr = ichat.bufnr, messages = {} } }, { mode = 'check_step' })
  check('/implement: once its ticket is marked, a bare check_step has nothing left to mark', ires2.status == 'error', ires2)
  -- When the turn ends, code marks the step if the chat changed code and its tests then passed.
  wf(root .. '/.ai/plans/feat-foo.md', '# Plan: R\n\n## Goal\nr\n\n## Active Decisions\n- x\n\n## Checklist\n- [ ] **1** 040-calc: Calc\n- [ ] **2** 041-render: Render\n\n## Current Status\n- **Active step:** 1 040-calc: Calc\n- **Latest Handoff:** x\n')
  local function step_calls(list)
    local msgs = {}
    for n, c in ipairs(list) do
      local id = 's' .. n
      local args = c[1] == 'run_command' and { cmd = c[2] } or { filepath = c[2] }
      table.insert(msgs, { role = 'llm', content = '', tools = { calls = { { id = id, ['function'] = { name = c[1], arguments = vim.json.encode(args) } } } } })
      table.insert(msgs, { role = 'tool', tools = { call_id = id, id = id, name = c[1] }, content = c[3] })
    end
    return { bufnr = ichat.bufnr, messages = msgs }
  end
  local OKRUN, FAILRUN = 'Ran 4 tests\n\nOK', 'There was an error running the `python3 -m unittest` command:\nFAIL: test_new (t.T)\nFAILED (failures=1)'
  check('auto-mark: no mark when the last test run failed', ps.auto_mark_implement(step_calls({ { 'edit_file', 'render.py', 'Edited render.py' }, { 'run_command', 'python3 -m unittest', FAILRUN } })) == nil)
  check('auto-mark: no mark when no test ran after the edit', ps.auto_mark_implement(step_calls({ { 'run_command', 'python3 -m unittest', OKRUN }, { 'edit_file', 'render.py', 'Edited render.py' } })) == nil)
  local marked = ps.auto_mark_implement(step_calls({ { 'run_command', 'python3 -m unittest', OKRUN }, { 'edit_file', 'render.py', 'Edited render.py' }, { 'run_command', 'python3 -m unittest', OKRUN } }))
  check('auto-mark: edit then passing tests marks the chat ticket step (041 = step 2)', marked == 2 and (rd(root .. '/.ai/plans/feat-foo.md') or ''):find('%- %[x%] %*%*2%*%* 041%-render') ~= nil, marked)
  local OLDFAIL = 'There was an error running the `python3 -m unittest` command:\nFAIL: test_old (t.T)\nFAILED (failures=1)'
  wf(root .. '/.ai/plans/feat-foo.md', (rd(root .. '/.ai/plans/feat-foo.md') or ''):gsub('%- %[x%] %*%*2%*%*', '- [ ] **2**'))
  check('auto-mark: a failure that was there before the first edit does not block', ps.auto_mark_implement(step_calls({ { 'run_command', 'python3 -m unittest', OLDFAIL }, { 'edit_file', 'render.py', 'Edited render.py' }, { 'run_command', 'python3 -m unittest', OLDFAIL } })) == 2)
  wf(root .. '/.ai/plans/feat-foo.md', (rd(root .. '/.ai/plans/feat-foo.md') or ''):gsub('%- %[x%] %*%*2%*%*', '- [ ] **2**'))
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatStopped', data = { bufnr = ichat.bufnr } })
  local GOOD_RUN = { { 'run_command', 'python3 -m unittest', OKRUN }, { 'edit_file', 'render.py', 'Edited render.py' }, { 'run_command', 'python3 -m unittest', OKRUN } }
  check('auto-mark: never after a stopped turn (q or emergency stop also end with ChatDone)', ps.auto_mark_implement(step_calls(GOOD_RUN)) == nil)
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatSubmitted', data = { bufnr = ichat.bufnr } })
  check('auto-mark: a new submission starts a new turn', ps.auto_mark_implement(step_calls(GOOD_RUN)) == 2)
  check('auto-mark: only /implement chats', ps.auto_mark_implement({ bufnr = 9700, messages = step_calls({ { 'edit_file', 'r.py', 'ok' }, { 'run_command', 'python3 -m unittest', OKRUN } }).messages }) == nil)
  -- A rollover in phase 2 after the code was written (seen live in the workflow run: the fresh chat
  -- only ran the tests, they passed, and the step was never marked).
  local unmark = function() wf(root .. '/.ai/plans/feat-foo.md', (rd(root .. '/.ai/plans/feat-foo.md') or ''):gsub('%- %[x%] %*%*2%*%*', '- [ ] **2**')) end
  unmark()
  check('auto-mark: a passing run with no code edit anywhere marks nothing', ps.auto_mark_implement(step_calls({ { 'run_command', 'python3 -m unittest', OKRUN } })) == nil)
  local imeta = ps.skill_meta(ichat.bufnr)
  imeta.phase = 'implement'
  ichat.messages = step_calls({ { 'edit_file', 'render.py', 'Edited render.py' }, { 'run_command', 'python3 -m unittest', FAILRUN } }).messages
  check('rollover in phase 2: inherit_skill arms the fresh chat', ps.inherit_skill(ichat.bufnr) == true)
  local fresh = cc.chat()
  vim.wait(300)
  check('rollover in phase 2: the fresh chat knows the code was edited before', ps.skill_chat(fresh.bufnr) == 'implement'
    and (ps.skill_meta(fresh.bufnr) or {}).code_edited_before == true, ps.skill_meta(fresh.bufnr))
  local function fresh_calls(list) local t = step_calls(list); t.bufnr = fresh.bufnr; return t end
  check('rollover in phase 2: the fresh chat still needs a failing run to stay unmarked', ps.auto_mark_implement(fresh_calls({ { 'run_command', 'python3 -m unittest', FAILRUN } })) == nil)
  check('rollover in phase 2: its own edit after the passing run marks nothing', ps.auto_mark_implement(fresh_calls({ { 'run_command', 'python3 -m unittest', OKRUN }, { 'edit_file', 'render.py', 'Edited render.py' } })) == nil)
  check('rollover in phase 2: passing tests in the fresh chat mark the step', ps.auto_mark_implement(fresh_calls({ { 'run_command', 'python3 -m unittest', OKRUN } })) == 2)
  unmark()
  -- Only code edits count: a chat that touched only tests before the rollover carries nothing over.
  imeta.code_edited_before = nil
  fresh.messages = fresh_calls({ { 'edit_file', 'tests/test_render.py', 'Edited tests/test_render.py' }, { 'run_command', 'python3 -m unittest', FAILRUN } }).messages
  ps.inherit_skill(fresh.bufnr)
  local fresh2 = cc.chat()
  vim.wait(300)
  check('rollover in phase 2: test-only edits before the rollover are not code', (ps.skill_meta(fresh2.bufnr) or {}).code_edited_before == nil, ps.skill_meta(fresh2.bufnr))
  local f2 = step_calls({ { 'run_command', 'python3 -m unittest', OKRUN } }); f2.bufnr = fresh2.bufnr
  check('rollover in phase 2: so passing tests alone mark nothing', ps.auto_mark_implement(f2) == nil)
  os.remove(root .. '/.ai/tickets/041-render.md')
  if saved_plan3 then wf(root .. '/.ai/plans/feat-foo.md', saved_plan3) end

  -- ---- approval matcher ----
  for text, want in pairs({
    ['Approved.'] = true, ['Looks good, write them.'] = true, ['yes'] = true, ['LGTM'] = true, ['Go ahead'] = true,
    ['Change ticket 2 to be smaller.'] = false, ['Yes but split ticket 3.'] = false, ['Not yet.'] = false,
    ["Don't write them yet"] = false, ['Can you write them?'] = false, ['Split the spec.'] = false, ['Wait.'] = false,
  }) do
    check('user_approves: ' .. text, ps.user_approves(text) == want)
  end

  -- ---- non-plan .ai/ writes: no plan rules apply ----
  local plain = { chat = { bufnr = 9300, messages = {} } }
  res = cmd(plain, { mode = 'replace', path = '.ai/specs/notes.md', content = '# Notes\nno plan sections here\n' })
  check('a spec needs no plan sections', res.status == 'success', res)
  res = cmd(plain, { mode = 'replace', path = '.ai/tickets/013-done.md', content = '# 013: Done one\n- [x] acceptance written\n' })
  check('a ticket may contain [x] without evidence (evidence rule is for the plan)', res.status == 'success', res)
  check('a [x] in a ticket is not a finished plan step', ps.has_step_completed(9300) == nil)
  res = cmd(plain, { mode = 'append', path = '.ai/glossary.md', content = '- **SKU**: stock keeping unit' })
  check('glossary append works', res.status == 'success' and (rd(root .. '/.ai/glossary.md') or ''):find('SKU', 1, true) ~= nil, res)
  check('next_number counts existing tickets', ps.next_number('tickets') == '014', ps.next_number('tickets'))

  -- ---- 4.1: worked examples in specs, tickets and /implement (a wrong expected value in a
  --      model-written test failed every later check in workflow run #5) ----
  local SPEC_EX = table.concat({
    '# Spec: Reorder', '', '## Problem', 'p', '', '## Behaviour',
    '1. Suggested quantity is 2 x reorder_at minus quantity, never negative.',
    '2. Items above reorder_at are left out.',
    '3. The report says Nothing to reorder. when empty.', '',
    '## Examples',
    '- 1: reorder_at=5, quantity=2 → 8',
    '- **Item 1**: reorder_at=3, quantity=7 -> 0 (never negative)',
    '- Item 2: reorder_at=5, quantity=6 => left out',
    '- reorder_at=5: a value, not an item number -> ignored as an item',
    '', '## Test seams', '- x', '',
  }, '\n')
  local ex = ps.spec_examples(SPEC_EX)
  check('examples: Behaviour items found', vim.deep_equal(ex.items, { 1, 2, 3 }), ex.items)
  check('examples: numbered by "1:", "**Item 1**:" and "Item 2:" with any arrow', ex.examples[1] and #ex.examples[1] == 2 and ex.examples[2] and ex.examples[2][1] == 'reorder_at=5, quantity=6 => left out', ex.examples)
  check('examples: "reorder_at=5:" is a value, not item 5', ex.examples[5] == nil and #ex.unnumbered == 1, ex)
  check('examples: item 3 has none', vim.deep_equal(ex.missing, { 3 }), ex.missing)
  check('examples note names the item without an example', (ps.examples_note(SPEC_EX) or ''):find('item%(s%) 3 have no example') ~= nil, ps.examples_note(SPEC_EX))
  check('examples note: no section at all', (ps.examples_note('# Spec: X\n\n## Behaviour\n1. a\n') or ''):find('no `## Examples` section', 1, true) ~= nil)
  check('examples note: a line without an arrow is not an example', (ps.examples_note('# Spec: X\n\n## Behaviour\n1. a\n\n## Examples\n- 1: just words\n') or ''):find('no `## Examples`', 1, true) ~= nil)
  local SPEC_OK = SPEC_EX:gsub('## Test seams', '- 3: no items at or below reorder_at → "Nothing to reorder."\n\n## Test seams')
  check('examples note: none when every item has one', ps.examples_note(SPEC_OK) == nil, ps.examples_note(SPEC_OK))
  check('examples: numbered-list form "1. ... →" counts for item 1', (ps.spec_examples('## Behaviour\n1. a\n\n## Examples\n1. qty 2 → 8\n').examples[1] or {})[1] == 'qty 2 → 8')

  -- A spec written without examples is saved, and the model is told what is missing.
  local excmd, exchat = ps.tool_def().cmds[1], { chat = { bufnr = 9600, messages = {} } }
  res = excmd(exchat, { mode = 'replace', path = '.ai/specs/ex.md', content = SPEC_EX })
  check('spec missing an example: saved, model told which item', res.status == 'success' and res.data:find('Saved, but Behaviour item(s) 3 have no example', 1, true) ~= nil, res)
  res = excmd(exchat, { mode = 'replace', path = '.ai/specs/ex.md', content = SPEC_OK })
  check('complete spec: no examples note', res.status == 'success' and not res.data:find('Saved, but', 1, true), res)
  res = excmd(exchat, { mode = 'replace', path = '.ai/tickets/090-x.md', content = '# 090: X\n' })
  check('examples note only for specs', not res.data:find('Examples', 1, true), res)
  os.remove(root .. '/.ai/tickets/090-x.md')

  -- After /to-spec, code shows the examples in the chat for you to check, once per version.
  excmd(exchat, { mode = 'replace', path = '.ai/specs/ex.md', content = SPEC_EX })
  local shown = {}
  local showchat = { bufnr = 9600, messages = {}, add_buf_message = function(_, m) table.insert(shown, m.content) end }
  local msg = ps.show_spec_examples(showchat)
  check('examples shown in the chat after /to-spec', #shown == 1 and msg:find('Check these examples before /to-tickets', 1, true) and msg:find('- 1: reorder_at=5, quantity=2 → 8', 1, true) and msg:find('Missing: Behaviour item(s) 3', 1, true), shown)
  check('examples shown once per spec version', ps.show_spec_examples(showchat) == nil and #shown == 1)
  excmd(exchat, { mode = 'replace', path = '.ai/specs/ex.md', content = SPEC_OK })
  check('a revised spec shows its examples again, without the missing note', (ps.show_spec_examples(showchat) or ''):find('Nothing to reorder', 1, true) and not shown[2]:find('Missing:', 1, true), shown[2])
  check('nothing shown for a chat that wrote no spec', ps.show_spec_examples({ bufnr = 9601, add_buf_message = function() error('shown') end }) == nil)

  -- Prompts: /grill asks for a concrete example; /to-spec has the Examples section; /to-tickets
  -- asks for covers and leaves writing to code.
  r = run_skill('CodeCompanion /grill reorder')
  check('/grill asks for a concrete example on calculations', r.text:find('ask me for one concrete example', 1, true) ~= nil)
  r = run_skill('CodeCompanion /to-spec')
  check('/to-spec: Examples section in the structure', r.text:find('## Examples (at least one per Behaviour item', 1, true) ~= nil)
  check('/to-spec: unsure values go to Open questions', r.text:find('never a guess', 1, true) ~= nil)
  r = run_skill('CodeCompanion /to-tickets .ai/specs/ex.md')
  local exgate = cc.last_chat()
  check('/to-tickets: proposal format has covers', r.text:find('covers: <Behaviour item numbers>', 1, true) ~= nil)
  check('/to-tickets: the spec with its examples is in the prompt', r.last:find('reorder_at=5, quantity=2 → 8', 1, true) ~= nil)

  -- On approval, code copies the covered items' examples into each ticket.
  local EX_LIST = table.concat({
    '050-calc: Reorder quantity | covers: 1 | depends_on: none | test: test_reorder_qty',
    '051-report: Reorder report | covers: 2, 3 | depends_on: 050 | test: test_report',
    '052-docs: Docs | depends_on: 051 | test: test_docs',
  }, '\n')
  local exparsed = ps.parse_ticket_proposal({ messages = { { role = 'llm', content = EX_LIST }, { role = 'user', content = 'ok' } } })
  check('proposal covers parsed', vim.deep_equal(exparsed[1].covers, { 1 }) and vim.deep_equal(exparsed[2].covers, { 2, 3 }) and #exparsed[3].covers == 0, exparsed)
  check('proposal title stops before covers', exparsed[1].title == 'Reorder quantity', exparsed[1].title)
  local exmsgs = { bufnr = exgate.bufnr, messages = { { role = 'user', content = ps.SKILL_PROMPT_PREFIX .. '\nspec' }, { role = 'llm', content = EX_LIST }, { role = 'user', content = 'Looks good, write them.' } } }
  local exwrote = ps.write_approved_tickets(exmsgs)
  local p50, p51, p52 = exwrote[1] or '?', exwrote[2] or '?', exwrote[3] or '?'
  local n50, n51 = p50:match('tickets/(.-)%.md$') or '?', p51:match('tickets/(.-)%.md$') or '?'
  local t50, t51, t52 = rd(root .. '/' .. p50) or '', rd(root .. '/' .. p51) or '', rd(root .. '/' .. p52) or ''
  -- 4.5: the spec's own words for the covered items go into the Goal.
  check("Goal: the spec's words for the item it covers", t50:find("## Goal\nReorder quantity.\n\nThe spec's words for this ticket (.ai/specs/ex.md):\n- 1. Suggested quantity is 2 x reorder_at minus quantity, never negative.\n", 1, true) ~= nil, t50)
  check('Goal: both covered items, verbatim', t51:find('- 2. Items above reorder_at are left out.\n- 3. The report says Nothing to reorder. when empty.', 1, true) ~= nil, t51)
  check('Goal: a ticket without covers gets only its title', t52:find('## Goal\nDocs.\n\n## Acceptance', 1, true) ~= nil, t52)
  check('ticket names its spec and items', #exwrote == 3 and t50:find('spec: .ai/specs/ex.md (items 1)', 1, true) ~= nil, t50)
  check('ticket gets the examples of the items it covers, and only those', t50:find('- Spec item 1: reorder_at=5, quantity=2 → 8', 1, true) and t50:find('quantity=7 -> 0', 1, true) and not t50:find('Spec item 2', 1, true), t50)
  check('ticket covering 2 and 3 gets item 2\'s example (3 has none)', t51:find('Spec item 2: reorder_at=5, quantity=6 => left out', 1, true) and not t51:find('Spec item 1', 1, true), t51)
  check('ticket with no covers gets every example, told to use the ones it covers', t52:find('use the exact values of the ones this ticket covers', 1, true) and t52:find('Spec item 1', 1, true) and t52:find('ignored as an item', 1, true), t52)
  check('examples sit under Acceptance, before Files', (t50:find('## Acceptance', 1, true) or 99) < (t50:find('Spec item 1', 1, true) or 0) and (t50:find('Spec item 1', 1, true) or 99) < (t50:find('## Files', 1, true) or 0), t50)
  -- A model rewrite of a code-written ticket would drop the examples: it is a no-op.
  res = excmd({ chat = exmsgs }, { mode = 'replace', path = p50, content = '# 050: Reorder quantity\n## Acceptance\n- test\n' })
  check('model rewrite of a code-written ticket is a no-op', res.status == 'success' and res.data:find('Nothing to do: code already wrote', 1, true) and (rd(root .. '/' .. p50) or ''):find('Spec item 1', 1, true), res)
  res = excmd({ chat = exmsgs }, { mode = 'replace', path = '.ai/tickets/053-other.md', content = '# 053: Other\n' })
  check('other ticket writes after approval still work', res.status == 'success' and not res.data:find('Nothing to do', 1, true), res)
  -- A spec without examples: tickets are written as before, without an Examples block.
  wf(root .. '/.ai/specs/plain.md', '# Spec: Plain\n\n## Behaviour\n1. a\n')
  run_skill('CodeCompanion /to-tickets .ai/specs/plain.md')
  local pgate = cc.last_chat()
  local p60 = ps.write_approved_tickets({ bufnr = pgate.bufnr, messages = { { role = 'llm', content = '060-a: A | covers: 1 | depends_on: none | test: t' }, { role = 'user', content = 'Looks good, write them.' } } })[1] or '?'
  local t60 = rd(root .. '/' .. p60) or ''
  check('ticket from a spec without examples has no Examples block', t60:find('## Acceptance\n- t\n\n## Files', 1, true) ~= nil, t60)

  -- /implement gets the ticket text (its examples are the test values), named or via the Active step.
  r = run_skill('CodeCompanion /implement ' .. p50)
  check('/implement: the named ticket text is in the prompt', r.last:find('Ticket (' .. p50 .. '):', 1, true) and r.last:find('Spec item 1: reorder_at=5, quantity=2 → 8', 1, true), r.last:sub(-500))
  check('/implement: told to use the examples as exact test values', r.text:find("never compute your own expected values", 1, true) ~= nil)
  local saved_plan4 = rd(root .. '/.ai/plans/feat-foo.md')
  wf(root .. '/.ai/plans/feat-foo.md', '# Plan: R\n\n## Goal\nr\n\n## Active Decisions\n- x\n\n## Checklist\n- [ ] **1** ' .. n51 .. ': Reorder report\n\n## Current Status\n- **Active step:** 1 ' .. n51 .. ': Reorder report\n- **Latest Handoff:** x\n')
  r = run_skill('CodeCompanion /implement')
  check('/implement with no ticket: the Active step\'s ticket text is in the prompt', r.last:find('Ticket (' .. p51 .. '):', 1, true) ~= nil, r.last:sub(-300))
  wf(root .. '/.ai/plans/feat-foo.md', '# Plan: R\n\n## Goal\nr\n\n## Active Decisions\n- x\n\n## Checklist\n- [ ] **1** Write docs\n\n## Current Status\n- **Active step:** 1 Write docs\n- **Latest Handoff:** x\n')
  r = run_skill('CodeCompanion /implement')
  check('/implement on a plan step without a ticket: no ticket block', not r.last:find('Ticket (', 1, true), r.last:sub(-300))
  -- 4.5: /implement on a review file fixes its findings: both passes' reports, no test phase, no step.
  wf(root .. '/.ai/reviews/20261130-101010-standards.md', '# Review 20261130-101010: standards\n\n- [high] a.py:2 | "return a + b" | adds without checking None -> guard it\n')
  wf(root .. '/.ai/reviews/20261130-101010-spec.md', '# Review 20261130-101010: spec\n\n- [medium] 3. The report says Nothing to reorder. when empty.: missing.\n')
  wf(root .. '/.ai/plans/feat-foo.md', '# Plan: R\n\n## Goal\nr\n\n## Active Decisions\n- x\n\n## Checklist\n- [ ] **1** ' .. n51 .. ': Reorder report\n\n## Current Status\n- **Active step:** 1 ' .. n51 .. ': Reorder report\n- **Latest Handoff:** x\n')
  r = run_skill('CodeCompanion /implement .ai/reviews/20261130-101010-spec.md')
  local rchat = cc.last_chat()
  local rmeta = ps.skill_meta(rchat.bufnr) or {}
  check('/implement on a review: both reports of that review in the prompt', r.last:find('Review (.ai/reviews/20261130-101010-standards.md + .ai/reviews/20261130-101010-spec.md):', 1, true)
    and r.last:find('adds without checking None', 1, true) and r.last:find('Nothing to reorder', 1, true), r.last:sub(-700))
  check('/implement on a review: told to fix the findings, not to mark a step', r.last:find('Fixing review findings', 1, true) and r.last:find("don't mark anything in the plan", 1, true) and not r.last:find('Phase 1 (test)', 1, true), r.last:sub(-400))
  check('/implement on a review: no ticket, no step, phase 2', rmeta.review == '.ai/reviews/20261130-101010-spec.md' and rmeta.ticket == nil and rmeta.step == nil and rmeta.phase == 'implement', rmeta)
  local rx = ps.tool_def().cmds[1]({ chat = rchat }, { mode = 'check_step', step_match = '1' })
  check('/implement on a review: [x] is refused (not a plan step)', rx.status == 'error' and rx.data:find("that isn't a plan step", 1, true) ~= nil, rx)
  check('/implement on a review: auto-mark marks nothing', ps.auto_mark_implement({ bufnr = rchat.bufnr, messages = { { role = 'llm', content = '', tools = { calls = { { id = 'e', ['function'] = { name = 'edit_file', arguments = '{"filepath":"a.py"}' } } } } }, { role = 'tool', tools = { call_id = 'e', id = 'e', name = 'edit_file' }, content = 'Edited' }, { role = 'llm', content = '', tools = { calls = { { id = 'r', ['function'] = { name = 'run_command', arguments = '{"cmd":"python3 -m unittest"}' } } } } }, { role = 'tool', tools = { call_id = 'r', id = 'r', name = 'run_command' }, content = 'Ran 1 test\n\nOK' } } }) == nil)
  wf(root .. '/outside-standards.md', 'SECRET OUTSIDE\n')
  check('review target: no path outside .ai/reviews/', ps ~= nil and require('local_ai.lib.skills').review_target('.ai/reviews/../../outside-standards.md') == nil
    and require('local_ai.lib.skills').review_target('.ai/reviews/../outside-standards.md') == nil)
  os.remove(root .. '/outside-standards.md')
  check('review target: dashed ids work', select(2, require('local_ai.lib.skills').review_target('.ai/reviews/20261130-101010-spec.md'))[1] == '.ai/reviews/20261130-101010-standards.md')
  r = run_skill('CodeCompanion /implement .ai/reviews/20261130-999999-spec.md')
  check('/implement on a missing review: no review block (treated as before)', not r.last:find('Fixing review findings', 1, true), r.last:sub(-300))
  vim.fn.delete(root .. '/.ai/reviews', 'rf')
  -- 4.5: :LocalPlan lists plans for branches that are gone; :LocalPlanClean! deletes them.
  do
    local seen_notes = {}
    local orig_notify = vim.notify
    vim.notify = function(m) table.insert(seen_notes, tostring(m)) end
    wf(root .. '/.ai/plans/gone-branch.md', '# Plan: gone\n')
    local cur = vim.api.nvim_get_current_buf()
    vim.cmd('LocalPlan')
    check(':LocalPlan names plans whose branch is gone', vim.iter(seen_notes):any(function(m) return m:find('.ai/plans/gone-branch.md', 1, true) and m:find(':LocalPlanClean', 1, true) end), seen_notes)
    vim.api.nvim_set_current_buf(cur)
    check(':LocalPlan deletes nothing', vim.fn.filereadable(root .. '/.ai/plans/gone-branch.md') == 1)
    vim.cmd('LocalPlanClean!')
    check(':LocalPlanClean! deletes it', vim.fn.filereadable(root .. '/.ai/plans/gone-branch.md') == 0 and vim.fn.filereadable(root .. '/.ai/plans/feat-foo.md') == 1)
    vim.cmd('LocalPlanClean')
    check(':LocalPlanClean with nothing stale says so', seen_notes[#seen_notes]:find('no plans for branches that no longer exist', 1, true) ~= nil, seen_notes[#seen_notes])
    vim.notify = orig_notify
  end
  if saved_plan4 then wf(root .. '/.ai/plans/feat-foo.md', saved_plan4) end
  for _, f in ipairs({ p50, p51, p52, '.ai/tickets/053-other.md', p60 }) do os.remove(root .. '/' .. f) end
  os.remove(root .. '/.ai/specs/ex.md'); os.remove(root .. '/.ai/specs/plain.md')
  -- /design and /design-review (2026-12-03): no tools; facts gathered and replies saved by code.
  do
    local dz = require('local_ai.lib.design')
    lib = require('codecompanion.config').prompt_library
    by_alias = {}
    for _, p in pairs(lib) do if type(p) == 'table' and p.opts and p.opts.alias then by_alias[p.opts.alias] = p end end
    check('/design registered with no tools', by_alias.design ~= nil and by_alias.design.tools == 'none')
    check('/design-review registered with no tools', by_alias['design-review'] ~= nil and by_alias['design-review'].tools == 'none')
    vim.fn.delete(root .. '/.ai/adrs', 'rf'); vim.fn.delete(root .. '/.ai/design-reviews', 'rf')
    wf(root .. '/infra/main.tf', 'resource "aws_s3_bucket" "b" {}\n'); wf(root .. '/go.mod', 'module example.com/x\n')
    vim.system({ 'git', 'add', 'infra/main.tf', 'go.mod' }, { cwd = root }):wait()
    local r = run_skill('CodeCompanion /design where to run the export worker')
    check('/design: question passed', r.last:find('Question to decide: where to run the export worker', 1, true) ~= nil, r.last:sub(-600))
    check('/design: ADR number and save path from code', r.last:find('ADR number: 001', 1, true) and r.last:find('Code saves your ADR to: .ai/adrs/001-<slug', 1, true), r.last:sub(-300))
    check('/design: stack detected by code', (r.last:match("Stack %(from the repo's files%): ([^\n]*)") or ''):find('Go', 1, true) and (r.last:match("Stack %(from the repo's files%): ([^\n]*)") or ''):find('Terraform', 1, true), r.last:match('Stack[^\n]*'))
    check('/design: repo files listed', r.last:find('infra/main.tf', 1, true) ~= nil)
    check('/design: no tools in its request', vim.tbl_count(r.tools) == 0, vim.tbl_keys(r.tools))
    check('/design: its system prompt asks for the ADR sections', r.text:find('## Implementation', 1, true) and r.text:find('```mermaid', 1, true))
    local dchat = cc.last_chat()
    check('/design chat is marked', ps.skill_chat(dchat.bufnr) == 'design')
    table.insert(dchat.messages, { role = 'llm', content = 'Before I decide: how many exports per hour, and how large is one? Is a 15-minute limit a problem?' })
    check('/design: a reply with questions only is not saved', dz.save_design(dchat) == nil)
    local adr = table.concat({
      '# ADR 1: Run the export worker on ECS Fargate', '', '## Status', 'Proposed', '', '## Context', 'Exports take up to 40 minutes.',
      '', '## Options', '1. Lambda: too short (15 min).', '2. ECS Fargate.', '', '## Decision', 'ECS Fargate in eu-west-1, two AZs.',
      '', '## Diagram', '```mermaid', 'flowchart LR', '  Q[SQS queue] --> W[Worker (Go)]', '  W --> B[(S3 bucket)]', '```',
      '', '## Consequences', 'More to run.', '', '## Implementation', '1. Task definition.', '2. Queue consumer.' }, '\n')
    table.insert(dchat.messages, { role = 'llm', content = adr })
    local saved = dz.save_design(dchat)
    check('/design: the ADR is saved under .ai/adrs/ with a slug of its title', saved == '.ai/adrs/001-run-the-export-worker-on-ecs.md', saved)
    local body = rd(root .. '/' .. (saved or 'x')) or ''
    check('/design: a Mermaid label with ( ) is quoted', body:find('W["Worker (Go)"]', 1, true) ~= nil, body:match('```mermaid.-```'))
    check('/design: a cylinder shape is left alone', body:find('B[(S3 bucket)]', 1, true) ~= nil)
    table.insert(dchat.messages, { role = 'llm', content = (adr:gsub('two AZs', 'three AZs')) })
    check('/design: a revision replaces the same file', dz.save_design(dchat) == saved and (rd(root .. '/' .. saved) or ''):find('three AZs', 1, true) ~= nil)
    check('/design: missing sections are named', table.concat(dz.missing_sections('\n# ADR\n## Context\n## Decision\n'), ',') == 'Options,Diagram,Consequences,Implementation,a ```mermaid diagram')
    -- /design-review: the newest ADR by default; region facts found by code; quotes checked by code
    wf(root .. '/.ai/adrs/002-static-site.md', table.concat({ '# ADR 2: Static site', '', '## Decision',
      'Serve the site from S3 through CloudFront, in eu-west-1.', 'The TLS certificate comes from ACM in eu-west-1.',
      'Sessions are kept on one EC2 instance.', 'The database password is set as an environment variable in the task definition.' }, '\n'))
    r = run_skill('CodeCompanion /design-review')
    check('/design-review: the newest ADR is the target', r.last:find('Design (.ai/adrs/002-static-site.md)', 1, true) ~= nil, r.last:sub(1, 300))
    check('/design-review: code found the certificate region', r.last:find('- [region] "The TLS certificate comes from ACM in eu-west-1." — CloudFront uses ACM certificates only from us-east-1', 1, true) ~= nil, r.last:match('Already found by code:.-\n\n'))
    check('/design-review: checklist sent', r.text:find('You are /design-review', 1, true) and r.text:find('egress:', 1, true))
    -- 2026-12-03 eval: without it the model kept to the checklist and missed the design's own ordering requirement
    check('/design-review: checks the design against its own requirements', r.text:find('- requirements: each requirement the design states', 1, true) ~= nil)
    check('/design-review: no tools in its request', vim.tbl_count(r.tools) == 0)
    local rchat = cc.last_chat()
    check('/design-review chat is marked', ps.skill_chat(rchat.bufnr) == 'design-review')
    table.insert(rchat.messages, { role = 'llm', content = table.concat({ '# Design review',
      '- [availability] "Sessions are kept on one EC2 instance." — one instance is a single point of failure. Fix: an ASG over two AZs, sessions in ElastiCache.',
      '- [secrets] "password = hunter2" — a secret in plain text. Fix: Secrets Manager.',
      'Checked: limits, egress, access' }, '\n') })
    local rp = dz.save_review(rchat)
    check('/design-review: saved under .ai/design-reviews/', rp == '.ai/design-reviews/' .. os.date('%Y-%m-%d') .. '-002-static-site.md', rp)
    local rb = rd(root .. '/' .. (rp or 'x')) or ''
    check('/design-review: code findings first', rb:find('## Found by code\n- [region]', 1, true) ~= nil and rb:find('## Found by the model', 1, true) ~= nil, rb)
    check('/design-review: a quote that is in the design is not marked', rb:find('EC2 instance." — one instance is a single point of failure. Fix: an ASG over two AZs, sessions in ElastiCache.\n', 1, true) ~= nil, rb)
    check('/design-review: a quote that is not in the design is marked', rb:find('Fix: Secrets Manager.' .. dz.QUOTE_NOTE, 1, true) ~= nil, rb)
    check('/design-review: a named path outside the repo is refused', dz.review_target('../../etc/hosts') == nil and dz.review_target('/etc/hosts') == nil)
    check('/design-review: a named file in the repo works', dz.review_target('.ai/adrs/002-static-site.md') == '.ai/adrs/002-static-site.md')
    check('design checks: nothing when us-east-1 is named', #dz.code_findings('CloudFront with an ACM certificate in us-east-1') == 0)
    check('design checks: WAF and Lambda@Edge', #dz.code_findings('CloudFront with WAF\nLambda@Edge rewrites paths\nregion eu-central-1') == 2)
    check('design checks: ACM without CloudFront is fine', #dz.code_findings('An ALB with an ACM certificate in eu-west-1') == 0)
    check('design: slug', dz.slug('ADR: Use SQS (FIFO) for the export queue now!') == 'adr-use-sqs-fifo-for-the')
    vim.fn.delete(root .. '/.ai/adrs', 'rf'); vim.fn.delete(root .. '/.ai/design-reviews', 'rf')
    vim.system({ 'git', 'rm', '-q', '--cached', 'infra/main.tf', 'go.mod' }, { cwd = root }):wait()
    vim.fn.delete(root .. '/infra', 'rf'); os.remove(root .. '/go.mod')
  end
end, debug.traceback)
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end

pcall(function() srv:kill(15) end)
vim.fn.delete(dir, 'rf')
print(string.format('RESULT skills_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
