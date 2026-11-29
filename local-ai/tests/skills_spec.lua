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
  for _, a in ipairs({ 'grill', 'to-spec', 'to-tickets', 'retro' }) do
    check('/' .. a .. ' registered', by_alias[a] ~= nil)
    check('/' .. a .. ' adds no tools (read-only + update_plan)', by_alias[a] and by_alias[a].tools == nil)
  end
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
  local wrote = ps.write_approved_tickets(gate_msgs('Looks good, write them.'))
  check('approved tickets written by code', #wrote == 2 and (rd(root .. '/.ai/tickets/031-render-reorder.md') or ''):find('depends_on: %[030%]') ~= nil, wrote)
  check('approved ticket has its acceptance test', (rd(root .. '/.ai/tickets/030-reorder-calc.md') or ''):find('test_reorder_calc', 1, true) ~= nil)
  check('approved tickets added to the plan', (rd(root .. '/.ai/plans/feat-foo.md') or ''):find('031-render-reorder', 1, true) ~= nil)
  check('written once per approval', #ps.write_approved_tickets(gate_msgs('Looks good, write them.')) == 0)
  check('not in other chats', #ps.write_approved_tickets({ bufnr = before.bufnr, messages = gate_msgs('Looks good, write them.').messages }) == 0)
  os.remove(root .. '/.ai/tickets/030-reorder-calc.md'); os.remove(root .. '/.ai/tickets/031-render-reorder.md')

  -- ---- /implement: a bare check_step marks the chat's own ticket (seen live: the model called
  --      update_plan with only mode='check_step' until the failure cap) ----
  local saved_plan3 = rd(root .. '/.ai/plans/feat-foo.md')
  wf(root .. '/.ai/plans/feat-foo.md', '# Plan: R\n\n## Goal\nr\n\n## Active Decisions\n- x\n\n## Checklist\n- [ ] **1** 040-calc: Calc\n- [ ] **2** 041-render: Render\n\n## Current Status\n- **Active step:** 1 040-calc: Calc\n- **Latest Handoff:** x\n')
  wf(root .. '/.ai/tickets/041-render.md', '# 041: Render\n')
  run_skill('CodeCompanion /implement .ai/tickets/041-render.md')
  local ichat = cc.last_chat()
  check('/implement chat is marked with its ticket', ps.skill_chat(ichat.bufnr) == 'implement')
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
end, debug.traceback)
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end

pcall(function() srv:kill(15) end)
vim.fn.delete(dir, 'rf')
print(string.format('RESULT skills_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
