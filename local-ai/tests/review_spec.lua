-- Deterministic tests for /review (lib/review.lua): diff gathering, the two passes as direct
-- requests (captured by tests/fake_llama.py), reports written by code, and the follow-up chat.
-- Run via tests/run.sh, which starts this in a throwaway git repo on branch feat/foo.
local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra and vim.inspect(extra) or '') end
end
local notes = {}
vim.notify = function(m) table.insert(notes, tostring(m)) end
local function any_note(pat, from) for i = (from or 0) + 1, #notes do if notes[i]:find(pat, 1, true) then return notes[i] end end end
local function rd(p) local f = io.open(p); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function wf(p, s) vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p'); local f = io.open(p, 'w'); f:write(s); f:close() end
local function sh(cmd) return vim.fn.system(cmd) end
local root = vim.fn.getcwd()
local G = 'git -c user.email=t@e.invalid -c user.name=t '

local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
local port_file, reply_file, log_file = dir .. '/port', dir .. '/reply', dir .. '/requests.log'
wf(reply_file, '- [high] a.py:2 - adds without checking None -> guard it')
local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
local URL = 'http://127.0.0.1:' .. rd(port_file) .. '/v1/chat/completions'
vim.wait(5000, function() return package.loaded['codecompanion'] ~= nil end)
local cc, ps, rv = require('codecompanion'), require('local_ai.lib.plan_store'), require('local_ai.lib.review')
-- The follow-up chat /review opens uses the chat adapter; point new chats at the fake server too.
vim.api.nvim_create_autocmd('User', { pattern = 'CodeCompanionChatCreated', callback = function(ev)
  local c = ev.data and cc.buf_get_chat(ev.data.bufnr)
  if c then c.adapter.env.url = URL:gsub('/v1/chat/completions$', '') end
end })
local function requests()
  local out = {}
  for line in (rd(log_file) or ''):gmatch('[^\n]+') do local ok, b = pcall(vim.json.decode, line); if ok then table.insert(out, b) end end
  return out
end
local function run_review(opts)
  local result, n0 = nil, #requests()
  opts = vim.tbl_extend('force', { url = URL, model = 'test-model', on_done = function(r) result = r end }, opts or {})
  local started = rv.run(opts)
  vim.wait(10000, function() return result ~= nil end, 50)
  return result or {}, vim.list_slice(requests(), n0 + 1), started
end
local function user_of(req) return req and req.messages and req.messages[#req.messages].content or '' end

local ok, err = xpcall(function()
  -- Registration
  local lib = require('codecompanion.config').prompt_library
  local entry
  for _, p in pairs(lib) do if type(p) == 'table' and p.opts and p.opts.alias == 'review' then entry = p end end
  check('/review registered', entry ~= nil)
  check('/review runs code (prompts.n is a function)', entry and type(entry.prompts.n) == 'function')
  check(':LocalReview exists', vim.fn.exists(':LocalReview') == 2)

  -- 1. Nothing to review
  local res, reqs, started = run_review()
  check('clean tree with no branch commits: nothing to review', not started and res.error == 'nothing to review' and #reqs == 0, res)

  -- 2. The diff: tracked edits and new untracked files; .ai/ left out
  wf(root .. '/a.py', 'def add(a, b):\n    return a + b\n')
  sh(G .. 'add a.py && ' .. G .. 'commit -qm "add a.py"')
  wf(root .. '/a.py', 'def add(a, b):\n    return a + b + 0\n')
  wf(root .. '/b.py', 'print("new")\n')
  wf(root .. '/.ai/notes.md', 'not code\n')
  local d = rv.collect_diff(root)
  check('diff: uncommitted changes', d.source == 'uncommitted changes', d.source)
  check('diff: tracked edit included', d.text:find('return a + b + 0', 1, true) ~= nil, d.text)
  check('diff: new untracked file included', d.text:find('+print("new")', 1, true) ~= nil, d.text)
  check('diff: .ai/ left out', not d.text:find('notes.md', 1, true), d.files)
  check('diff: files listed', vim.deep_equal(d.files, { 'a.py', 'b.py' }), d.files)
  local cap = rv.DIFF_CHARS
  rv.DIFF_CHARS = 200
  wf(root .. '/b.py', string.rep('print("x")\n', 50))
  d = rv.collect_diff(root)
  check('diff: over the cap, whole files are left out and listed', #d.files == 1 and vim.deep_equal(d.omitted, { 'b.py' }), d)
  rv.DIFF_CHARS = cap
  wf(root .. '/b.py', 'print("new")\n')

  -- 3. No spec: standards pass only; report written by code; chat opened without sending
  res, reqs = run_review()
  check('no spec: one request (standards pass)', #reqs == 1, #reqs)
  check('standards pass uses built-in standards and the diff', user_of(reqs[1]):find('Standards (built-in)', 1, true) and user_of(reqs[1]):find('return a + b + 0', 1, true), user_of(reqs[1]))
  check('standards pass: model, non-streaming, capped reply', reqs[1] and reqs[1].model == 'test-model' and reqs[1].stream == false and reqs[1].max_tokens == rv.MAX_REPLY_TOKENS, reqs[1])
  local std = rd(root .. '/.ai/reviews/' .. res.id .. '-standards.md') or ''
  check('standards report written by code', std:find('# Review ' .. res.id .. ': standards', 1, true) and std:find('adds without checking None', 1, true), std)
  check('report header lists the diff', std:find('Diff: uncommitted changes (2 file(s): a.py, b.py)', 1, true) ~= nil, std)
  check('report records the pass prompt size', std:find('Prompt: %d+ tokens') ~= nil and res.prompt_tokens and res.prompt_tokens.standards ~= nil, std)
  check('pass 1 tells the model to report only what the diff shows', user_of(reqs[1]):find("Only report problems the diff itself shows", 1, true) ~= nil)
  check('spec pass skipped with a note', res.skipped[1] and res.skipped[1]:find('no spec found', 1, true), res.skipped)
  local chat = res.chat
  check('follow-up chat opened', chat ~= nil)
  local ctx = chat and vim.iter(chat.messages):find(function(m) return m.opts and m.opts.tag == 'local_ai_review' end)
  check('the model gets the findings as hidden context', ctx and ctx.role == 'system' and ctx.content:find('adds without checking None', 1, true), ctx and ctx.content)
  local shown = chat and table.concat(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false), '\n') or ''
  check('the findings are shown in the chat', shown:find('adds without checking None', 1, true) ~= nil, shown)
  check('no user message is added (your question goes in the empty input box)', chat and not vim.iter(chat.messages):any(function(m) return m.role == 'user' end))
  check('the results text is code speaking, not the user', ctx and not ps._is_user_words(ctx.content))
  local count_after = #requests()
  vim.wait(1500, function() return false end)
  check('follow-up chat sends nothing by itself', #requests() == count_after, { count_after, #requests() })
  check('follow-up chat is read-only', chat and not chat.tool_registry.in_use.run_command and not chat.tool_registry.in_use.edit_file)
  -- A real follow-up turn: what does the chat send when you ask about a finding?
  if chat then
    local before_q = #requests()
    local ib = chat.ui and (chat.ui.input_bufnr or (chat.ui.input and chat.ui.input.bufnr))
    local keep = {}
    for _, l in ipairs(vim.api.nvim_buf_get_lines(ib, 0, -1, false)) do if l:match('^>') then table.insert(keep, l) else break end end
    table.insert(keep, ''); table.insert(keep, 'Why is the a.py finding high severity?')
    vim.api.nvim_buf_set_lines(ib, 0, -1, false, keep)
    chat:submit()
    vim.wait(8000, function() return #requests() > before_q end, 50)
    local q = requests()[before_q + 1] or {}
    local all, tools = {}, {}
    for _, m in ipairs(q.messages or {}) do if type(m.content) == 'string' then table.insert(all, m.content) end end
    for _, t in ipairs(q.tools or {}) do tools[(t['function'] or {}).name or '?'] = true end
    all = table.concat(all, '\n')
    check('follow-up turn: your question is sent', all:find('Why is the a.py finding high severity?', 1, true) ~= nil)
    check('follow-up turn: the hidden findings are sent with it', all:find('adds without checking None', 1, true) ~= nil)
    check('follow-up turn: only the read-only tools + update_plan', vim.tbl_count(tools) == 6 and tools.update_plan and not tools.run_command and not tools.edit_file, vim.tbl_keys(tools))
    vim.wait(2000, function() return false end)
  end

  -- 4. Standards file and a spec: two passes
  wf(root .. '/.ai/standards.md', '- Every function has a docstring.\n')
  wf(root .. '/.ai/specs/adder.md', '# Spec: Adder\n## Behaviour\n1. add(a, b) returns the sum.\n')
  local before = #requests()
  res, reqs = run_review()
  check('with a spec: two requests', #reqs == 2, #reqs)
  check('pass 1 uses .ai/standards.md', user_of(reqs[1]):find('Standards (.ai/standards.md)', 1, true) and user_of(reqs[1]):find('docstring', 1, true), user_of(reqs[1]))
  check('pass 2 checks against the latest spec', user_of(reqs[2]):find('Spec (.ai/specs/adder.md)', 1, true) and user_of(reqs[2]):find('returns the sum', 1, true), user_of(reqs[2]))
  check('pass 2 includes the diff too', user_of(reqs[2]):find('return a + b + 0', 1, true) ~= nil)
  check('pass 2 also has the diff-evidence instruction', user_of(reqs[2]):find("Only report problems the diff itself shows", 1, true) ~= nil)
  check('both reports written', #res.files == 2 and rd(root .. '/' .. res.files[2]) ~= nil, res.files)
  check('the passes are separate requests (pass 2 does not see pass 1)', not user_of(reqs[2]):find('adds without checking None', 1, true))

  -- 5. The Active step's ticket is included; a named target wins
  wf(root .. '/.ai/tickets/003-adder.md', '# 003: Adder\n## Acceptance\n- test_add\n')
  wf(root .. '/.ai/plans/feat-foo.md', '# Plan: A\n\n## Goal\nadd\n\n## Active Decisions\n- none\n\n## Checklist\n- [ ] **1** 003-adder: Adder\n\n## Current Status\n- **Active step:** 1 003-adder: Adder\n- **Latest Handoff:** x\n')
  local sp = rv.find_spec(root)
  check("spec: the Active step's ticket plus the latest spec", sp and sp.label == '.ai/tickets/003-adder.md + .ai/specs/adder.md', sp and sp.label)
  sp = rv.find_spec(root, '.ai/tickets/003-adder.md')
  check('spec: a named file wins', sp and sp.label == '.ai/tickets/003-adder.md', sp and sp.label)
  check('spec: a missing named file means no spec', rv.find_spec(root, '.ai/specs/nope.md') == nil)

  -- 6. Branch against its base when the tree is clean
  sh(G .. 'add -A . && ' .. G .. 'commit -qm work')
  d = rv.collect_diff(root)
  check('clean tree: the branch against its base', d.source:find('this branch against', 1, true) ~= nil and d.text:find('return a + b + 0', 1, true) ~= nil, d.source)
  check('branch diff leaves out .ai/', not d.text:find('.ai/', 1, true))

  -- Findings tidied in code: sorted by severity, capped, the rest counted
  local noisy = {}
  for i = 1, 6 do table.insert(noisy, '- [low] x.py:' .. i .. ' - nit ' .. i .. ' -> y') end
  table.insert(noisy, '- **medium** x.py:20 - speculative -> y')
  table.insert(noisy, '- [high] report.py:30 - to_csv ignores the spec -> use csv')
  for i = 7, 10 do table.insert(noisy, '- [low] x.py:' .. i .. ' - nit ' .. i .. ' -> y') end
  local tidy = rv.tidy_findings(table.concat(noisy, '\n'))
  local tl = vim.split(tidy, '\n')
  check('tidy: the high finding comes first', tl[1]:find('to_csv ignores the spec', 1, true) ~= nil, tl[1])
  check('tidy: medium next, then lows in their order', tl[2]:find('speculative', 1, true) and tl[3]:find('nit 1', 1, true), tl)
  check('tidy: capped, with a count of the rest', #tl == rv.MAX_FINDINGS + 1 and tl[#tl]:find('4 lower-priority finding', 1, true), tl)
  check('tidy: "No findings." is kept as is', rv.tidy_findings('No findings.') == 'No findings.')

  -- Structured spec pass: verdict per item; met dropped, the rest become findings
  local verdicts = table.concat({
    '- met | 1. add returns the sum | a.py:2',
    '- missing | 2. negative input raises | not in the diff',
    '- wrong | 3. result is rounded | a.py:2 adds 0',
    '- out-of-scope | CLI flag added | b.py:1',
  }, '\n')
  local vf = rv.spec_verdicts(verdicts)
  local vl = vim.split(vf or '', '\n')
  check('spec verdicts: met dropped', vf and not vf:find('add returns the sum', 1, true), vf)
  check('spec verdicts: wrong and out-of-scope are high and come first', vl[1]:find('^%- %[high%]') and vl[2]:find('^%- %[high%]'), vl)
  check('spec verdicts: missing is medium', vf and vf:find('[medium] 2. negative input raises: missing (not in the diff)', 1, true), vf)
  check('spec verdicts: a count of met items', vf and vf:find('(1 of 3 spec items met)', 1, true), vf)
  check('spec verdicts: all met means no findings', (rv.spec_verdicts('- met | 1. x | a.py:1\n- met | 2. y | a.py:2')):find('^No findings%.') ~= nil)
  check('spec verdicts: free text falls back (nil)', rv.spec_verdicts('- [high] a.py:1 - bug -> fix') == nil)
  check('spec pass asks for a verdict per item', user_of(reqs[2] or {}):find('For EACH numbered behaviour or acceptance item', 1, true) ~= nil)

  -- 7. Server down: the pass fails, nothing written, no chat
  local n0 = #notes
  res = run_review({ url = 'http://127.0.0.1:9/v1/chat/completions' })
  check('server down: reported, no report written, no chat', res.error ~= nil and #res.files == 0 and res.chat == nil and any_note('failed', n0) ~= nil, res)

  -- 8. One review at a time
  wf(reply_file, 'SLEEP 2')
  local done1
  rv.run({ url = URL, open_chat = false, on_done = function() done1 = true end })
  n0 = #notes
  check('a second review while one runs is refused', not rv.run({ url = URL, open_chat = false }) and any_note('already running', n0) ~= nil)
  vim.wait(15000, function() return done1 end, 50)
  check('the lock is released after the review', rv.run({ url = 'http://127.0.0.1:9/v1/chat/completions', open_chat = false }))
end, debug.traceback)
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end

vim.wait(3000, function() return false end)
pcall(function() srv:kill(15) end)
vim.fn.delete(dir, 'rf')
print(string.format('RESULT review_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
