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
-- Findings quote a diff line (4.4); the a.py edit below has `return a + b + 0`.
wf(reply_file, '- [high] a.py:2 | "return a + b + 0" | adds without checking None -> guard it')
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
  check('spec pass lists the items itself (4.4)', user_of(reqs[2] or {}):find('Write exactly one line per item, in this order:\n1. add(a, b) returns the sum.', 1, true) ~= nil, user_of(reqs[2] or {}))


  -- ---- 4.4: quotes checked by code ----
  local DIFF = table.concat({
    'diff --git a/inventory/store.py b/inventory/store.py',
    'index 1..2 100644',
    '--- a/inventory/store.py',
    '+++ b/inventory/store.py',
    '@@ -80,3 +80,9 @@ class Inventory:',
    '     def reorder_suggestions(self):',
    '+        suggestions = []',
    '+        for item in self.items():',
    '+            if item.quantity <= item.reorder_at and item.reorder_quantity > 0:',
    '+                suggestions.append((item, item.reorder_quantity))',
    '+        print("a | b")',
    '+        return suggestions',
    'diff --git a/inventory/report.py b/inventory/report.py',
    'new file',
    '--- /dev/null',
    '+++ b/inventory/report.py',
    '+from typing import List',
    '+def render(rows: List[str]):',
    '+    return "\n".join(rows)',
  }, '\n')
  local BODY = rv.diff_body(DIFF)
  check('diff body: code lines without +/space prefix', BODY:find('\nsuggestions = []\n', 1, true) ~= nil, BODY)
  check('diff body: headers left out', not BODY:find('index 1..2', 1, true) and not BODY:find('@@', 1, true) and not BODY:find('new file', 1, true), BODY)
  check('quote: found with different indentation', rv.quote_in('   if item.quantity <= item.reorder_at and item.reorder_quantity > 0:', BODY))
  check('quote: across two lines', rv.quote_in('suggestions = [] for item in self.items():', BODY))
  check('quote: not in the diff', not rv.quote_in('return sorted(suggestions, key=lambda p: p[0].sku)', BODY))
  check('quote: too short to mean anything', not rv.quote_in('pass', BODY) and not rv.quote_in('  []  ', BODY))
  check('quote: a header line is not code', not rv.quote_in('index 1..2 100644', BODY))
  check('quote: spec words match without ** and backticks (loose)', rv.quote_in('Render the report as a table with columns: **SKU**, **name**', 'Render the report as a table with columns: **SKU**, **name**, and **order quantity**.', true)
    and rv.quote_in("Display 'Nothing to reorder.' if no items", "6. Display `'Nothing to reorder.'` if no items meet the criteria.", true))
  local okq = function(c) return rv.quote_in(c, BODY) end
  check('verified quote: backticks around double quotes (live shape)', rv.verified_quote('`"        return suggestions"`', okq) == '        return suggestions')
  check('verified quote: quote marks inside the code', rv.verified_quote('| "print("a | b")" | prints', okq) == 'print("a | b")')
  check('verified quote: none when nothing quoted checks out', rv.verified_quote('"return sorted(x)" and "no such line"', okq) == nil)
  check('verified quote: unquoted text is not a quote', select(2, rv.verified_quote('suggestions = []', okq)) == false)

  -- Items: listed by code from the spec's Behaviour and the ticket's Acceptance (not its examples).
  local SPEC = '# Spec: R\n\n## Behaviour\n1. Calculate the **reorder quantity** as `max(0, 2 * reorder_at - quantity)`.\n2. Include an item only if `quantity <= reorder_at`.\n3. Exclude items with a negative or zero reorder quantity.\n4. Sort the list by **SKU**.\n5. Render the report as a table with columns: **SKU**, **name**, and **order quantity**.\n\n## Examples\n- **1**: `reorder_at=5`, `quantity=2` → 8\n\n## Out of scope\n- CSV output.\n'
  local TICKET = '# 003: Sort\ndepends_on: [002]\nspec: .ai/specs/r.md (items 4)\n\n## Acceptance\n- Suggestions come back sorted by SKU.\n\nExamples from the spec (use these exact values in the tests):\n- Spec item 4: three items → sorted by SKU\n\n## Files\n- x\n'
  local items = rv.check_items({ { rel = '.ai/specs/r.md', text = SPEC }, { rel = '.ai/tickets/003-sort.md', text = TICKET } })
  local ids = vim.tbl_map(function(it) return it.id end, items)
  check('items: spec 1-5 then the ticket acceptance as A1', vim.deep_equal(ids, { '1', '2', '3', '4', '5', 'A1' }), ids)
  check('items: the ticket examples are not acceptance items', #items == 6, ids)
  check('items: text without bold', items[4].text == 'Sort the list by SKU.', items[4].text)
  wf(root .. '/.ai/specs/r.md', SPEC); wf(root .. '/.ai/tickets/003-sort.md', TICKET)
  local fs = rv.find_spec(root, '.ai/tickets/003-sort.md')
  check('a named ticket brings the spec it names', fs and fs.label == '.ai/tickets/003-sort.md + .ai/specs/r.md', fs and fs.label)
  check('a named ticket: only the spec items it covers, plus its acceptance', fs and vim.deep_equal(vim.tbl_map(function(it) return it.id end, fs.items), { '4', 'A1' }),
    fs and vim.tbl_map(function(it) return it.id end, fs.items))
  check('a named spec alone: only its items', #(rv.find_spec(root, '.ai/specs/r.md').items) == 5)

  -- The spec pass's reply, checked line by line (shapes taken from live replies).
  local CTX = { items = items, body = BODY, docs = SPEC .. '\n' .. TICKET }
  local reply = table.concat({
    '- 1 | met | `"        return suggestions"`',
    '- 1 | wrong | `"        return suggestions"` | a second line for the same item',
    '- 2 | met | `"            if item.quantity <= item.reorder_at and item.reorder_quantity > 0:"`',
    '- wrong | 3 | "if item.quantity <= item.reorder_at and item.reorder_quantity > 0:" | should exclude zero',
    '- 4 | met | `"suggestions = sorted(suggestions)"`',
    '- 5 | missing | "Render the report as a table with columns: **SKU**, **name**, and **order quantity**"',
    '- A1 | missing | "Return sorted suggestions: ...sorted by SKU"',
    '- 7 | missing | "Exports a CSV file"',
    '- out-of-scope | "print("a | b")" | prints to stdout',
    '- out-of-scope | "writer.writerow(row)" | CSV',
  }, '\n')
  local out, st = rv.spec_check(reply, CTX)
  local ol = vim.split(out, '\n')
  check('spec check: one verdict per item, the first checked line counts', st.met == 2 and st.wrong == 1 and st.missing == 1, st)
  check('spec check: wrong is high, with the quoted line and the note', out:find('[high] 3. Exclude items with a negative or zero reorder quantity.: wrong. The diff has "if item.quantity <= item.reorder_at and item.reorder_quantity > 0:" (should exclude zero)', 1, true) ~= nil, out)
  check('spec check: the old order (verdict | item) still works', st.wrong == 1)
  check('spec check: missing quotes the spec (bold kept as written)', out:find('[medium] 5. Render the report as a table with columns: SKU, name, and order quantity.: missing. Spec/ticket: "Render the report', 1, true) ~= nil, out)
  check('spec check: a met whose quote is not in the diff decides nothing', out:find('no checked verdict for item(s) 4, A1', 1, true) ~= nil, out)
  check('spec check: a paraphrased missing quote is dropped', not out:find('...sorted by SKU', 1, true), out)
  check('spec check: an item that is not listed is dropped', not out:find('CSV file', 1, true) and st.unknown == 1, st)
  check('spec check: out-of-scope with a real diff line is high and first', ol[1]:find('^%- %[high%] out of scope: "print%("a | b"%)" %(prints to stdout%)') ~= nil, ol[1])
  check('spec check: out-of-scope with a quote not in the diff is dropped', not out:find('writerow', 1, true), out)
  check('spec check: count of met items and of dropped lines', out:find('(2 of 6 items met)', 1, true) and out:find('(4 lines dropped by code', 1, true), out)
  local allmet = rv.spec_check('- 1 | met | "return suggestions"\n- 2 | met | "suggestions = []"', { items = { items[1], items[2] }, body = BODY, docs = SPEC })
  check('spec check: all met with checked quotes means no findings', allmet == 'No findings. (2 of 2 items met)', allmet)
  local garbled = rv.spec_check('- 3 | wrong | `"        return suggestions"` | `Spec item 2` (test should check inclusion)', CTX)
  check('spec check: the note after the quote is kept whole', garbled:find('(`Spec item 2` (test should check inclusion))', 1, true) ~= nil and not garbled:find('())', 1, true), garbled)
  check('spec check: an empty note leaves no brackets', not rv.spec_check('- 3 | wrong | "        return suggestions" | ', CTX):find('()', 1, true))
  check('spec check: an empty bracket note is dropped', not rv.spec_check('- 3 | wrong | "        return suggestions" ()', CTX):find('()', 1, true))

  -- Standards findings need a quoted diff line; imports only for a file the diff shows whole.
  local WHOLE = rv.whole_files(DIFF)
  check('whole files: a new (untracked) file', WHOLE['inventory/report.py'] == true and not WHOLE['inventory/store.py'], WHOLE)
  local sf = table.concat({
    '- high `inventory/store.py`:`            if item.quantity <= item.reorder_at and item.reorder_quantity > 0:` | No handling for None -> guard it',
    '- [high] inventory/store.py:84 - returns the wrong list -> fix it',
    '- [medium] inventory/store.py:85 | "return sorted(suggestions)" | not sorted -> sort',
    '- [medium] inventory/store.py:81 | "suggestions = []" | `List` is not imported -> add from typing import List',
    '- [low] inventory/report.py:2 | "def render(rows: List[str]):" | unused import of List -> remove',
  }, '\n')
  local vf2 = rv.verify_findings(sf, BODY, WHOLE)
  check('standards: a finding quoting a real line is kept (live shape, no brackets)', vf2:find('No handling for None', 1, true) ~= nil, vf2)
  check('standards: a finding without a quote is dropped', not vf2:find('returns the wrong list', 1, true), vf2)
  check('standards: a finding whose quote is not in the diff is dropped', not vf2:find('not sorted', 1, true), vf2)
  check('standards: an import finding on a partly shown file is dropped', not vf2:find('is not imported', 1, true), vf2)
  check('standards: an import finding on a whole new file is kept', vf2:find('unused import of List', 1, true) ~= nil, vf2)
  check('standards: the drops are counted', vf2:find('(2 lines dropped by code: no quoted diff line', 1, true) and vf2:find('(1 line dropped by code: about imports', 1, true), vf2)
  check('standards: "No findings." stays', rv.verify_findings('No findings.', BODY, WHOLE) == 'No findings.')
  check('standards: everything dropped reads as no findings, with the count', rv.verify_findings('- [high] x.py:1 - bug -> fix', BODY, WHOLE) == 'No findings.\n(1 line dropped by code: no quoted diff line, or the quote isn\'t in the diff)')
  os.remove(root .. '/.ai/specs/r.md'); os.remove(root .. '/.ai/tickets/003-sort.md')

  -- A whole run: the tests run first; the spec pass gets the result and the items; reports checked.
  wf(reply_file, '- 1 | wrong | "return a + b + 0" | adds a zero')
  local TCMD = 'echo "FAIL: test_add (tests.T.test_add)"; echo "FAILED (failures=1)"; exit 1'
  res, reqs = run_review({ test_cmd = TCMD })
  local sp_user = user_of(reqs[2] or {})
  check('run: the spec pass gets the last test run with the failing names', sp_user:find('Last test run: `' .. TCMD:sub(1, 20), 1, true) and sp_user:find('failing: test_add (tests.T.test_add)', 1, true), sp_user:sub(1, 600))
  check('run: the standards pass does not get it', not user_of(reqs[1] or {}):find('Last test run', 1, true))
  local sp_rep = rd(root .. '/.ai/reviews/' .. res.id .. '-spec.md') or ''
  check('run: the report says what the tests did', sp_rep:find('Tests: `', 1, true) and sp_rep:find('failing', 1, true), sp_rep)
  check('run: the spec report is checked by code', sp_rep:find('[high] 1. add(a, b) returns the sum.: wrong. The diff has "return a + b + 0" (adds a zero)', 1, true) ~= nil, sp_rep)
  local st_rep = rd(root .. '/.ai/reviews/' .. res.id .. '-standards.md') or ''
  check('run: the standards report drops a reply without a finding line format', st_rep:find('No findings.', 1, true) or st_rep:find('dropped by code', 1, true), st_rep)
  wf(reply_file, '- [high] a.py:2 | "return a + b + 0" | adds without checking None -> guard it')


  -- ---- 4.4 review fixes (independent review; each with the input that broke it) ----
  -- The quote must be in the quote field, not in the note.
  local fromnote = rv.spec_check('- 3 | wrong | "for x in made_up():" | spec says: "suggestions = []" and "return suggestions"', CTX)
  check('spec check: a real line quoted in the note does not stand in for the quote', not fromnote:find('wrong.', 1, true) and fromnote:find('(1 line dropped', 1, true), fromnote)
  local sfn = rv.verify_findings('- [high] inventory/store.py:1 | "made_up_line()" | the bug is near "return suggestions" -> fix "suggestions = []"', BODY, WHOLE)
  check('standards: a real line quoted in the problem or fix does not count', not sfn:find('made_up', 1, true), sfn)
  check('standards: a lone name in backticks is not a quoted line', not rv.verify_findings('- [medium] `inventory/store.py`:`reorder_at` | `reorder_quantity` may be negative -> clamp', BODY, WHOLE):find('may be negative', 1, true))
  -- Every line with a severity is a finding, whatever its list marker.
  local numbered = rv.verify_findings('1. [high] s.py:41 | "made up line()" | fake -> fix\n2. **[medium]** x.py:1 - invented\n3. [low] inventory/store.py:81 | "suggestions = []" | starts empty -> fine', BODY, WHOLE)
  check('standards: numbered and bold findings are checked too', not numbered:find('fake', 1, true) and not numbered:find('invented', 1, true) and numbered:find('(2 lines dropped', 1, true), numbered)
  check('standards: a checked numbered finding is kept as a list line', numbered:find('^%- %[low%] inventory/store.py:81') ~= nil, numbered)
  -- Paths with spaces.
  local SPACED = 'diff --git a/old.py b/old.py\nindex 1..2 100644\n--- a/old.py\n+++ b/old.py\n@@ -1 +1 @@\n+x = 1\ndiff --git a/my file.py b/my file.py\nnew file mode 100644\n--- /dev/null\n+++ b/my file.py\n@@ -0,0 +1 @@\n+from os import path\n'
  local wsp = rv.whole_files(SPACED)
  check('whole files: a path with a space', wsp['my file.py'] == true and not wsp['old.py'], wsp)
  -- Import words only in the finding's own words, as whole words.
  local imp = rv.verify_findings(table.concat({
    '- [high] inventory/store.py:83 | "if item.quantity <= item.reorder_at and item.reorder_quantity > 0:" | important: off by one -> use <',
    '- [medium] inventory/report.py:1 | "from typing import List" | List shadows a builtin name -> rename',
    '- [medium] inventory/store.py:81 | "suggestions = []" | `List` is not imported -> import it',
  }, '\n'), BODY, WHOLE)
  check('imports: "important" is not about imports', imp:find('important: off by one', 1, true) ~= nil, imp)
  check('imports: a quote containing import is fine when the problem is not about imports', imp:find('shadows a builtin', 1, true) ~= nil, imp)
  check('imports: "not imported" on a partly shown file is dropped', not imp:find('is not imported', 1, true), imp)
  local selfc = rv.verify_findings('- [low] inventory/store.py:81 | "suggestions = []" | formula yields 5 (correct) -> No issue, but clarify the comment\n- [low] inventory/store.py:82 | "for item in self.items():" | loops twice -> no-issue-free fix', BODY, WHOLE)
  check('standards: a finding that says there is no issue is dropped and counted', not selfc:find('clarify the comment', 1, true)
    and selfc:find('(1 line dropped by code: the finding itself says there is no issue)', 1, true) and selfc:find('loops twice', 1, true), selfc)
  -- Item lists in other markdown shapes.
  local shapes = rv.check_items({ { rel = '.ai/specs/s.md', text = '## Behaviour\n1. Do a\n   1. sub a\n   2. sub b\n2. Do b,\n   wrapped here\n\n### Notes\n4) stray\n' },
    { rel = '.ai/tickets/1.md', text = '## Acceptance\n- [ ] First check\n  and wraps here\n- Second\n  - nested detail\n- [x] Third\n' } })
  local sids = vim.tbl_map(function(it) return it.id .. '=' .. it.text end, shapes)
  check('items: nested numbers are part of their item', sids[1] == '1=Do a 1. sub a 2. sub b' and sids[2] == '2=Do b, wrapped here', sids)
  check('items: another heading ends Behaviour', not vim.iter(shapes):any(function(it) return it.id == '4' end), sids)
  check('items: wrapped and nested acceptance lines stay with their item; checkboxes dropped',
    vim.deep_equal(vim.list_slice(sids, 3), { 'A1=First check and wraps here', 'A2=Second nested detail', 'A3=Third' }), sids)
  -- The diff as evidence: what the code has now, per file and hunk.
  local LUA = 'diff --git a/a.lua b/a.lua\nindex 1..2 100644\n--- a/a.lua\n+++ b/a.lua\n@@ -1,3 +1,3 @@\n--- old comment line\n+-- new comment line here\n local keep_me = true\nsimilarity index 90%\nrename from x.lua\nrename to y.lua\ndiff --git a/b.py b/b.py\n--- a/b.py\n+++ b/b.py\n@@ -1 +1 @@\n+import os\n'
  local LB = rv.diff_body(LUA)
  check('diff body: an added Lua comment line is code', rv.quote_in('-- new comment line here', LB), LB)
  check('diff body: a removed line is not evidence', not rv.quote_in('-- old comment line', LB) and not rv.quote_in('old comment line', LB), LB)
  check('diff body: rename headers are not code', not rv.quote_in('rename from x.lua', LB) and not rv.quote_in('similarity index 90%', LB))
  check('diff body: a quote can not span two files', not rv.quote_in('local keep_me = true import os', LB))
  check('diff body: a quote can span lines in one hunk', rv.quote_in('-- new comment line here local keep_me = true', LB))
  local LBE = rv.evidence(LB)
  check('imports: an import line quoted from a partly shown file, problem not about imports, is kept',
    rv.verify_findings('- [medium] b.py:1 | "import os" | os is only used once -> inline it', LBE, rv.whole_files(LUA)):find('used once', 1, true) ~= nil)
  -- Fast on long replies: one squash of the diff, not one per quote.
  local big = {}
  for i = 1, 400 do table.insert(big, '+        value_' .. i .. ' = compute("x", "y", `z`) + other_' .. i .. '("a", "b")') end
  local BIGB = rv.evidence(rv.diff_body('diff --git a/z.py b/z.py\n--- a/z.py\n+++ b/z.py\n@@ -1 +1,400 @@\n' .. table.concat(big, '\n')))
  local noisy_reply = {}
  for i = 1, 30 do table.insert(noisy_reply, '- ' .. ((i - 1) % 5 + 1) .. ' | met | "a" "b" `c` "d" "e" `f` "g" "h" "i" "j" "k" "l" "m" "n" "o" "p" "q" "r" "s" "t" "u" "v" "w" "x" "y" "z" "1" "2"') end
  local t0 = vim.uv.hrtime()
  rv.spec_check(table.concat(noisy_reply, '\n'), { items = items, body = BIGB, docs = SPEC })
  local ms = (vim.uv.hrtime() - t0) / 1e6
  check('spec check: 30 lines with many quote marks on a big diff stay fast', ms < 500, ms)
  -- Verdict and item spellings.
  local spell = rv.spec_check(table.concat({
    '- 1 | met. | "return suggestions"',
    '- [2] | met ✅ | "suggestions = []"',
    '- 3 | partially met | "return suggestions"',
    '- Item 5 | missing | "Render the report as a table"',
  }, '\n'), CTX)
  check('spec check: "met." and "met ✅" read as met; "[2]" and "Item 5" as items', spell:find('(2 of 6 items met)', 1, true) and spell:find('[medium] 5.', 1, true), spell)
  check('spec check: a verdict code cannot read is counted as dropped', spell:find('(1 line dropped', 1, true) ~= nil, spell)
  -- A ticket's spec line in other shapes; never outside .ai/specs.
  for text, want in pairs({
    ['spec: `.ai/specs/a.md` (items 1, 2)'] = '.ai/specs/a.md',
    ['# T\nSpec: ./.ai/specs/b.md'] = '.ai/specs/b.md',
    ['- spec: ".ai/specs/c.md"'] = '.ai/specs/c.md',
    ['spec: .ai/specs/../../etc/x.md'] = false,
    ['spec: docs/other.md'] = false,
  }) do
    local got, sc = rv.linked_spec(text)
    check('linked spec: ' .. text:gsub('\n', ' / '), (got or false) == want, got)
    if text:find('items 1, 2', 1, true) then check('linked spec: its items', sc and sc['1'] and sc['2'] and not sc['3'], sc) end
  end
  -- M.run: a refused test command is reported; a failure while reading the run still runs the passes.
  local orig_tc, orig_sum = ps.test_command, ps.summarize_test_run
  ps.test_command = function() return nil, '.ai/test-command is tracked by git' end
  res = run_review()
  check('run: a refused test command is said in the report', (rd(root .. '/' .. (res.files and res.files[1] or 'none')) or ''):find('Tests: not run (.ai/test-command is tracked by git)', 1, true) ~= nil, res.files)
  ps.test_command = orig_tc
  ps.summarize_test_run = function() error('boom') end
  res = run_review({ test_cmd = 'true' })
  ps.summarize_test_run = orig_sum
  check('run: an error reading the test run still runs both passes', #(res.files or {}) == 2 and (res.tests or ''):find("couldn't be read", 1, true), res)
  check('run: and releases the lock', rv.run({ url = 'http://127.0.0.1:9/v1/chat/completions', open_chat = false, test_cmd = false }))
  vim.wait(3000, function() return false end)


  -- ---- items named instead of numbered; placeholders; deletions (workflow run after 4.4) ----
  local NSPEC = '## Behaviour\n1. **Filter items**: Only include items where `current_quantity <= reorder_at`.\n2. **Calculate suggested quantity**: For each qualifying item, compute `suggested_quantity = 2 * reorder_at - current_quantity`. If the result is negative, exclude the item from the report.\n3. **Sort output**: Return `(item, suggested_quantity)` pairs sorted by SKU.\n4. **Render report**: Print a table with columns `SKU`, `name`, and `order_quantity`. If no items qualify, display `\'Nothing to reorder.\'`.\n'
  local NDIFF = 'diff --git a/inventory/store.py b/inventory/store.py\n--- a/inventory/store.py\n+++ b/inventory/store.py\n@@ -1,3 +1,6 @@\n+            if suggested_quantity > 0:\n+        return sorted(suggestions, key=lambda x: x[0].sku)\n-    def low_stock(self, limit=5):\n-        return [i for i in self.items() if i.quantity < limit]\n'
  local NCTX = { items = rv.check_items({ { rel = '.ai/specs/r.md', text = NSPEC } }), body = rv.diff_body(NDIFF), docs = NSPEC }
  -- The live reply, as the model wrote it.
  local named = rv.spec_check(table.concat({
    '- Filter items | wrong | `"return sorted((i for i in self._items.values() if i.quantity <= i.reorder_at), key=lambda i: i.sku)"` | should only filter',
    '- Calculate suggested quantity | wrong | `"if suggested_quantity > 0:"` | Should exclude items where `current_quantity > reorder_at`',
    '- Calculate suggested quantity | missing | "Compute `suggested_quantity = 2 * reorder_at - current_quantity` for items where `current_quantity <= reorder_at`."',
    '- Sort output | met | `"return sorted(suggestions, key=lambda x: x[0].sku)"`',
    "- Render report | missing | \"Print a table with columns `SKU`, `name`, and `order_quantity` or `'Nothing to reorder.'`\"",
    '- out-of-scope | `<no lines>` | `<none>`',
  }, '\n'), NCTX)
  check('named items: matched to their numbers (live reply)', named:find('(1 of 4 items met)', 1, true) and named:find('[high] 2. Calculate suggested quantity', 1, true), named)
  check('named items: unchecked quotes still dropped, placeholder not counted', named:find('(2 lines dropped', 1, true) ~= nil and named:find('no checked verdict for item(s) 1, 4', 1, true) ~= nil, named)
  local amb = rv.spec_check('- Sort | met | "return sorted(suggestions, key=lambda x: x[0].sku)"',
    { items = { { id = '1', text = 'Sort output by SKU' }, { id = '2', text = 'Sort output again' } }, body = NCTX.body, docs = '' })
  check('named items: an ambiguous name decides nothing', amb:find('(0 of 2 items met)', 1, true) ~= nil and amb:find('(1 line dropped', 1, true) ~= nil, amb)
  check('named items: a partial word is not a name', rv.spec_check('- Sort outp | met | "return sorted(suggestions, key=lambda x: x[0].sku)"', NCTX):find('(0 of 4 items met)', 1, true) ~= nil)
  check('spec pass asks for the item number', user_of(reqs[2] or {}):find('<item number> is the number or id from the list above', 1, true) ~= nil)
  -- A deletion: the standards pass may quote a removed line; a spec verdict may not.
  local dctx = { body = rv.evidence(rv.diff_body(NDIFF)), with_removed = rv.evidence(rv.diff_body(NDIFF, { removed = true })), whole = rv.whole_files(NDIFF), items = NCTX.items, docs = rv.evidence(NSPEC, true) }
  local del = rv.findings_for('standards', '- [high] inventory/store.py:1 | "def low_stock(self, limit=5):" | deletes low_stock, which other code still calls -> restore it', dctx)
  check('deletions: a standards finding quoting a removed line is kept', del:find('deletes low_stock', 1, true) ~= nil, del)
  local delspec = rv.findings_for('spec', '- 1 | met | "return [i for i in self.items() if i.quantity < limit]"', dctx)
  check('deletions: a removed line does not prove a spec item met', delspec:find('(0 of 4 items met)', 1, true) ~= nil, delspec)

  -- ---- 4.5: untracked clutter is left out of the diff and listed ----
  do
    local sub = vim.fn.tempname(); vim.fn.mkdir(sub, 'p')
    local function gsh(c) return vim.fn.system('cd ' .. vim.fn.shellescape(sub) .. ' && ' .. c) end
    gsh('git init -q && ' .. G .. 'commit -q --allow-empty -m init && git checkout -q -b feat/x')
    wf(sub .. '/app.py', 'x = 1\n')
    gsh('git add app.py && ' .. G .. 'commit -qm app')
    wf(sub .. '/new_mod.py', 'def f():\n    return 1\n')
    wf(sub .. '/run.log', 'started\n')
    wf(sub .. '/.app.py.swp', 'swap')
    wf(sub .. '/__pycache__/m.cpython-312.pyc', 'pyc')
    wf(sub .. '/notes.txt~', 'old')
    wf(sub .. '/.DS_Store', 'ds')
    wf(sub .. '/big.csv', string.rep('a,b,c\n', 20000))
    local bf = io.open(sub .. '/img.bin', 'wb'); bf:write('PNG\0\1\2'); bf:close()
    wf(sub .. '/my notes.py', 'y = 2\n')
    wf(sub .. '/café.log', 'x\n')
    wf(sub .. '/target.dat', string.rep('z', 200000))
    vim.uv.fs_symlink(sub .. '/target.dat', sub .. '/link.lua')
    local cd = rv.collect_diff(sub)
    local sk = table.concat(cd.skipped or {}, ' | ')
    check('clutter: a non-ASCII name is read raw (its .log found)', sk:find('café.log (log)', 1, true) ~= nil, sk)
    check('clutter: a symlink is not judged by its target size', not sk:find('link.lua', 1, true), sk)
    check('clutter: a symlink shows as its target path', vim.tbl_contains(cd.files, 'link.lua') and cd.text:find('+' .. sub .. '/target.dat', 1, true) ~= nil and not cd.text:find('zzzzzzzzzz', 1, true), cd.files)
    check('clutter: the new code files are reviewed', vim.tbl_contains(cd.files, 'new_mod.py') and cd.text:find('return 1', 1, true) ~= nil, cd.files)
    check('clutter: a path with a space keeps its name', vim.tbl_contains(cd.files, 'my notes.py'), cd.files)
    for path, why in pairs({ ['run.log'] = 'log', ['.app.py.swp'] = 'editor swap file', ['__pycache__/m.cpython-312.pyc'] = 'compiled', ['notes.txt~'] = 'backup',
      ['.DS_Store'] = 'system file', ['big.csv'] = 'KB', ['img.bin'] = 'binary' }) do
      check('clutter: ' .. path .. ' left out (' .. why .. ')', sk:find(path .. ' (', 1, true) ~= nil and sk:find(why, 1, true) ~= nil and not cd.text:find(path, 1, true), sk)
    end
    -- Only clutter left: the branch's commits are reviewed, not "nothing".
    os.remove(sub .. '/new_mod.py'); os.remove(sub .. '/my notes.py'); os.remove(sub .. '/link.lua')
    gsh('git branch main HEAD~1')
    cd = rv.collect_diff(sub)
    check('clutter only: falls back to the branch against its base', cd.source == 'this branch against main' and cd.text:find('x = 1', 1, true) ~= nil, cd.source)
    check('clutter only: the stray files are still listed', #(cd.skipped or {}) >= 6, cd.skipped)
    check('clutter only: not reported as uncommitted changes', cd.source ~= 'uncommitted changes', cd.source)
    vim.fn.delete(sub, 'rf')
  end
  -- The run notes what was left out (in the report header and the chat).
  wf(root .. '/scratch.log', 'noise\n')
  res = run_review({ test_cmd = false, open_chat = false })
  local hdr = rd(root .. '/' .. (res.files and res.files[1] or 'none')) or ''
  check('clutter: the report header lists what was left out', hdr:find('untracked files left out: scratch.log (log)', 1, true) ~= nil, hdr:sub(1, 400))
  check('clutter: the run says so too', vim.iter(res.skipped or {}):any(function(x) return x:find('scratch.log (log)', 1, true) end), res.skipped)
  os.remove(root .. '/scratch.log')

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
