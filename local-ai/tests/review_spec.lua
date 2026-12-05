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
wf(reply_file, '- [high] a.py:2 | "return a + b + 0" | when b is None -> adds without checking None and raises TypeError')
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
    check('a real chat turn is pinned to slot 0 (the review passes ran in slot 1)', q.id_slot == 0, q.id_slot)
    local all, tools = {}, {}
    for _, m in ipairs(q.messages or {}) do if type(m.content) == 'string' then table.insert(all, m.content) end end
    for _, t in ipairs(q.tools or {}) do tools[(t['function'] or {}).name or '?'] = true end
    all = table.concat(all, '\n')
    check('follow-up turn: your question is sent', all:find('Why is the a.py finding high severity?', 1, true) ~= nil)
    check('follow-up turn: the hidden findings are sent with it', all:find('adds without checking None', 1, true) ~= nil)
    check('follow-up turn: only the read-only tools + update_plan', vim.tbl_count(tools) == 7 and tools.update_plan and tools.terraform_schema and not tools.run_command and not tools.edit_file, vim.tbl_keys(tools))
    vim.wait(2000, function() return false end)
  end

  -- 4. Standards file and a spec: two passes
  wf(root .. '/.ai/standards.md', '- Every function has a docstring.\n')
  wf(root .. '/.ai/specs/adder.md', '# Spec: Adder\n## Behaviour\n1. add(a, b) returns the sum.\n')
  local before = #requests()
  res, reqs = run_review()
  check('with a spec: two requests', #reqs == 2, #reqs)
  check('both passes run in the side slot (slot 1), never the chat\'s', reqs[1] and reqs[1].id_slot == 1 and reqs[2] and reqs[2].id_slot == 1, { reqs[1] and reqs[1].id_slot, reqs[2] and reqs[2].id_slot })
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
    '- wrong | 3 | "if item.quantity <= item.reorder_at and item.reorder_quantity > 0:" | when reorder_quantity is 0 -> the item is still listed',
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
  check('spec check: wrong is high, with the quoted line and the note', out:find('[high] 3. Exclude items with a negative or zero reorder quantity.: wrong. The diff has "if item.quantity <= item.reorder_at and item.reorder_quantity > 0:" (when reorder_quantity is 0 -> the item is still listed)', 1, true) ~= nil, out)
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
  local garbled = rv.spec_check('- 3 | wrong | `"        return suggestions"` | `Spec item 2` (when quantity is 5 -> excluded)', CTX)
  check('spec check: the note after the quote is kept whole', garbled:find('(`Spec item 2` (when quantity is 5 -> excluded))', 1, true) ~= nil and not garbled:find('())', 1, true), garbled)
  check('spec check: an empty note leaves no brackets', not rv.spec_check('- 3 | wrong | "        return suggestions" | ', CTX):find('()', 1, true))
  check('spec check: an empty bracket note is dropped', not rv.spec_check('- 3 | wrong | "        return suggestions" ()', CTX):find('()', 1, true))

  -- Standards findings need a quoted diff line; imports only for a file the diff shows whole.
  local WHOLE = rv.whole_files(DIFF)
  check('whole files: a new (untracked) file', WHOLE['inventory/report.py'] == true and not WHOLE['inventory/store.py'], WHOLE)
  local sf = table.concat({
    '- high `inventory/store.py`:`            if item.quantity <= item.reorder_at and item.reorder_quantity > 0:` | when reorder_at is None -> No handling for None, TypeError',
    '- [high] inventory/store.py:84 - returns the wrong list -> fix it',
    '- [medium] inventory/store.py:85 | "return sorted(suggestions)" | not sorted -> sort',
    '- [medium] inventory/store.py:81 | "suggestions = []" | `List` is not imported -> add from typing import List',
    '- [low] inventory/report.py:2 | "def render(rows: List[str]):" | unused import of List -> the module imports a name it never uses',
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
  wf(reply_file, '- 1 | wrong | "return a + b + 0" | when called -> adds a zero to the sum')
  local TCMD = 'echo "FAIL: test_add (tests.T.test_add)"; echo "FAILED (failures=1)"; exit 1'
  res, reqs = run_review({ test_cmd = TCMD })
  local sp_user = user_of(reqs[2] or {})
  check('run: the spec pass gets the last test run with the failing names', sp_user:find('Last test run: `' .. TCMD:sub(1, 20), 1, true) and sp_user:find('failing: test_add (tests.T.test_add)', 1, true), sp_user:sub(1, 600))
  check('run: the standards pass does not get it', not user_of(reqs[1] or {}):find('Last test run', 1, true))
  local sp_rep = rd(root .. '/.ai/reviews/' .. res.id .. '-spec.md') or ''
  check('run: the report says what the tests did', sp_rep:find('Tests: `', 1, true) and sp_rep:find('failing', 1, true), sp_rep)
  check('run: the spec report is checked by code', sp_rep:find('[high] 1. add(a, b) returns the sum.: wrong. The diff has "return a + b + 0" (when called -> adds a zero to the sum)', 1, true) ~= nil, sp_rep)
  local st_rep = rd(root .. '/.ai/reviews/' .. res.id .. '-standards.md') or ''
  check('run: the standards report drops a reply without a finding line format', st_rep:find('No findings.', 1, true) or st_rep:find('dropped by code', 1, true), st_rep)
  wf(reply_file, '- [high] a.py:2 | "return a + b + 0" | when b is None -> adds without checking None and raises TypeError')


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
    '- [high] inventory/store.py:83 | "if item.quantity <= item.reorder_at and item.reorder_quantity > 0:" | important: off by one when quantity equals reorder_at -> the item is skipped',
    '- [medium] inventory/report.py:1 | "from typing import List" | when List is used later -> List shadows a builtin name',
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
    rv.verify_findings('- [medium] b.py:1 | "import os" | when the module loads -> os is only used once', LBE, rv.whole_files(LUA)):find('used once', 1, true) ~= nil)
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
  check('named items: matched to their numbers (live reply)', named:find('(1 of 4 items met)', 1, true) ~= nil, named)
  -- 3: item 1's wrong and both paraphrased missing lines (item 2's is read now that its wrong line decides nothing).
  check('named items: unchecked quotes still dropped, placeholder not counted', named:find('(3 lines dropped', 1, true) ~= nil and named:find('no checked verdict for item(s) 1, 2, 4', 1, true) ~= nil, named)
  check('named items: the live wrong line has no failing condition: dropped and counted', named:find('(1 line dropped by code: wrong without a failing condition', 1, true) ~= nil, named)
  local named2 = rv.spec_check('- Calculate suggested quantity | wrong | `"if suggested_quantity > 0:"` | when quantity is above reorder_at -> the item is still listed', NCTX)
  check('named items: a named wrong line with a failing condition is high', named2:find('[high] 2. Calculate suggested quantity', 1, true) ~= nil, named2)
  local amb = rv.spec_check('- Sort | met | "return sorted(suggestions, key=lambda x: x[0].sku)"',
    { items = { { id = '1', text = 'Sort output by SKU' }, { id = '2', text = 'Sort output again' } }, body = NCTX.body, docs = '' })
  check('named items: an ambiguous name decides nothing', amb:find('(0 of 2 items met)', 1, true) ~= nil and amb:find('(1 line dropped', 1, true) ~= nil, amb)
  check('named items: a partial word is not a name', rv.spec_check('- Sort outp | met | "return sorted(suggestions, key=lambda x: x[0].sku)"', NCTX):find('(0 of 4 items met)', 1, true) ~= nil)
  check('spec pass asks for the item number', user_of(reqs[2] or {}):find('<item number> is the number or id from the list above', 1, true) ~= nil)
  -- A deletion: the standards pass may quote a removed line; a spec verdict may not.
  local dctx = { body = rv.evidence(rv.diff_body(NDIFF)), with_removed = rv.evidence(rv.diff_body(NDIFF, { removed = true })), whole = rv.whole_files(NDIFF), items = NCTX.items, docs = rv.evidence(NSPEC, true) }
  local del = rv.findings_for('standards', '- [high] inventory/store.py:1 | "def low_stock(self, limit=5):" | when other code calls low_stock -> AttributeError: this deletes low_stock', dctx)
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

  -- ---- precision first: quoted line + failing condition, tool verdicts, seeded set ----
  -- Prompts: findings state the failing condition only; no "explain" and no fix.
  local pm = rv.pass_messages('standards', { source = 'x', text = '+a = 1', omitted = {} }, { label = 'built-in', text = rv.DEFAULT_STANDARDS })
  local pu = pm[2].content
  check('prompt: a finding is a quoted line and "when <input or state> -> <wrong result>"', pu:find('| "<the line(s), copied exactly from the diff>" | when <input or state> -> <wrong result>', 1, true) ~= nil, pu)
  check('prompt: no fix asked for (old "<problem> -> <fix>" gone)', not pu:find('<fix>', 1, true) and pu:find('no explanation, no fix', 1, true) ~= nil, pu)
  check('prompt: the system message says to leave out what it is not sure of', pm[1].content:find('when you are not sure something is wrong, leave it out', 1, true) ~= nil)
  local spm = rv.pass_messages('spec', { source = 'x', text = '+a = 1', omitted = {} }, { label = 's', text = 'x', items = { { id = '1', text = 'Do a' } } })[2].content
  check('prompt: a spec "wrong" names the failing condition too', spm:find('| wrong | "<the line from the diff that does it differently>" | when <input or state> -> ', 1, true) ~= nil, spm)

  -- The failing condition, read by code.
  for note, want in pairs({
    ['when dir is empty -> rm deletes /cache'] = true,
    ['when x is None → raises TypeError'] = true,
    ['when `count == 0` -> IndexError'] = true,
    ['when n is 0 -> `make` fails'] = true,
    ['adds without checking None -> guard it'] = false, -- the old "problem -> fix"
    ['when called -> Should return a list'] = false,
    ['-> crashes'] = false,
    ['when empty ->'] = false,
    ['returns the wrong list'] = false,
    [''] = false,
  }) do
    check('failing condition: ' .. (note == '' and '(empty)' or note), (rv.failing_condition(note) ~= nil) == want, rv.failing_condition(note))
  end
  local fc = rv.failing_condition('when dir is empty -> rm deletes /cache')
  check('failing condition: trigger and result split at the arrow', fc and fc.trigger == 'when dir is empty' and fc.result == 'rm deletes /cache', fc)
  local nc = rv.verify_findings(table.concat({
    '- [high] inventory/store.py:81 | "suggestions = []" | starts empty -> initialize it from the cache',
    '- [medium] inventory/store.py:82 | "for item in self.items():" | iterates the items, which may be slow',
    '- [low] inventory/store.py:82 | "for item in self.items():" | when items() is a generator -> it is consumed twice',
  }, '\n'), BODY, WHOLE)
  check('standards: a fix or a remark instead of a failing condition is dropped', not nc:find('cache', 1, true) and not nc:find('may be slow', 1, true), nc)
  check('standards: a finding with a failing condition is kept', nc:find('consumed twice', 1, true) ~= nil, nc)
  check('standards: the no-condition drops are counted on their own line', nc:find('(2 lines dropped by code: no failing condition (when <input or state> -> <wrong result>))', 1, true) ~= nil, nc)
  local sw = rv.spec_check('- 3 | wrong | "        return suggestions" | the spec wants it sorted\n- 3 | met | "suggestions = []"', CTX)
  check('spec check: a wrong without a failing condition decides nothing; a later line still can', sw:find('(1 line dropped by code: wrong without a failing condition', 1, true) ~= nil
    and not sw:find('wrong.', 1, true) and sw:find('(1 of 6 items met)', 1, true) ~= nil, sw)

  -- Which file a finding is about: decided by its quote, not by the path the model wrote.
  local DIFF2 = 'diff --git a/x/a.sh b/x/a.sh\n--- a/x/a.sh\n+++ b/x/a.sh\n@@ -1 +1,2 @@\n+rm -rf "$tmp"\n+echo one two\n'
    .. 'diff --git a/y/b.sh b/y/b.sh\n--- a/y/b.sh\n+++ b/y/b.sh\n@@ -1 +1,2 @@\n+rm -rf "$tmp"\n+echo three four\n-old line removed\n'
  local FB = rv.file_bodies(DIFF2)
  check('file bodies: one evidence per file', FB['x/a.sh'] ~= nil and FB['y/b.sh'] ~= nil and vim.tbl_count(FB) == 2, vim.tbl_keys(FB))
  check('finding file: the quote decides over a wrong path', rv.finding_file('- [high] x/a.sh:2 |', 'echo three four', FB) == 'y/b.sh')
  check('finding file: a line in two files: the path named', rv.finding_file('- [high] y/b.sh:1 |', 'rm -rf "$tmp"', FB) == 'y/b.sh'
    and rv.finding_file('- [high] x/a.sh:1 |', 'rm -rf "$tmp"', FB) == 'x/a.sh')
  check('finding file: a line in two files: a unique base name', rv.finding_file('- [high] b.sh:1 |', 'rm -rf "$tmp"', FB) == 'y/b.sh')
  check('finding file: a line in two files, neither named: unknown', rv.finding_file('- [high] z.sh:1 |', 'rm -rf "$tmp"', FB) == nil)
  check('finding file: a removed line only with removed lines', rv.finding_file('', 'old line removed', FB) == nil
    and rv.finding_file('', 'old line removed', rv.file_bodies(DIFF2, { removed = true })) == 'y/b.sh')
  local _, _, kept2 = rv.verify_findings('- [high] x/a.sh:9 | "echo three four" | when run -> prints the wrong words', rv.diff_body(DIFF2), {}, { files = FB })
  check('verify: a kept finding carries its quote, condition and file', kept2[1] and kept2[1].file == 'y/b.sh' and kept2[1].quote == 'echo three four'
    and kept2[1].cond.result == 'prints the wrong words' and kept2[1].sev == 'high', kept2)

  -- Where a quote sits in the file now.
  local QT = 'a = 1\n  if x:\n      do_it()\n\nb = 2\nif x:\n    do_it()\n'
  check('quote lines: a two-line quote, found twice, whitespace squashed', vim.deep_equal(rv.quote_lines(QT, 'if x: do_it()'), { { 2, 3 }, { 6, 7 } }), rv.quote_lines(QT, 'if x: do_it()'))
  check('quote lines: one line', vim.deep_equal(rv.quote_lines(QT, 'b = 2\nif x:'), { { 5, 6 } }))
  check('quote lines: shorter than a line-like quote is nothing', #rv.quote_lines(QT, 'b = 2') == 0)
  -- (review) "count = 1" is not in "count = 10": a quote never cuts a word.
  check('quote lines: no match inside a longer number or name', vim.deep_equal(rv.quote_lines('a = {\n  count = 10\n}\nb = {\n  count = 1\n}\n', 'count = 1'), { { 5, 5 } }))
  check('quote lines: not in the file', #rv.quote_lines(QT, 'c = 3') == 0)

  -- Which tools check which file (only installed ones; never an install).
  local tdir = vim.fn.tempname(); vim.fn.mkdir(tdir .. '/infra', 'p'); vim.fn.mkdir(tdir .. '/bin', 'p')
  wf(tdir .. '/infra/main.tf', 'variable "a" {}\noutput "o" {\n  value = var.b\n}\n')
  wf(tdir .. '/infra/vars.tf', 'variable "x" {}\n')
  wf(tdir .. '/infra/prod.tfvars', 'a = 1\n')
  wf(tdir .. '/bin/run', '#!/usr/bin/env bash\necho $1\n')
  wf(tdir .. '/bin/tool.sh', 'echo $HOME\n')
  wf(tdir .. '/app.py', 'x = 1\n')
  wf(tdir .. '/notes.txt', 'n\n')
  local orig_exe, orig_exec = rv.executable, rv.exec
  local have = { terraform = true, tflint = true, conftest = true, shellcheck = true }
  rv.executable = function(n) return have[n] == true end
  local function tools(rel) return table.concat(vim.tbl_map(function(c) return c.tool end, (rv.checkers_for(tdir, rel))), ',') end
  check('checkers: .tf gets fmt, validate and tflint (no policy dir: no conftest)', tools('infra/main.tf') == 'terraform fmt,terraform validate,tflint', tools('infra/main.tf'))
  vim.fn.mkdir(tdir .. '/policy', 'p')
  check('checkers: conftest when installed and the project has policy/', tools('infra/main.tf') == 'terraform fmt,terraform validate,tflint,conftest', tools('infra/main.tf'))
  check('checkers: .tfvars gets fmt only', tools('infra/prod.tfvars') == 'terraform fmt', tools('infra/prod.tfvars'))
  check('checkers: a .sh file and a bash shebang get shellcheck', tools('bin/tool.sh') == 'shellcheck' and tools('bin/run') == 'shellcheck')
  check('checkers: Python and text have none', tools('app.py') == '' and tools('notes.txt') == '' and #select(2, rv.checkers_for(tdir, 'app.py')) == 0)
  have = { terraform = true }
  check('checkers: tflint/conftest not installed: left out silently', tools('infra/main.tf') == 'terraform fmt,terraform validate')
  have = {}
  local _, miss1 = rv.checkers_for(tdir, 'infra/main.tf')
  local _, miss2 = rv.checkers_for(tdir, 'bin/tool.sh')
  check('checkers: terraform/shellcheck not installed: said why', miss1[1] == 'terraform is not installed' and miss2[1] == 'shellcheck is not installed', { miss1, miss2 })
  vim.fn.delete(tdir .. '/policy', 'rf')

  -- Running them (stubbed): one command at a time, a directory-wide one once, outputs parsed.
  have = { terraform = true, tflint = true, shellcheck = true }
  local calls = {}
  local outputs = {
    fmt = { 0, '', '' },
    validate = { 1, vim.json.encode({ valid = false, diagnostics = { { severity = 'error', summary = 'Reference to undeclared input variable',
      detail = 'An input variable with the name "b" has not been declared.', range = { filename = 'main.tf', start = { line = 3 }, ['end'] = { line = 3 } } } } }), '' },
    tflint = { 2, vim.json.encode({ issues = {
      { rule = { name = 'terraform_required_version' }, message = 'required_version is required', range = { filename = 'main.tf', start = { line = 1 }, ['end'] = { line = 1 } } },
      { rule = { name = 'terraform_unused_declarations' }, message = 'variable "x" is declared but not used', range = { filename = 'vars.tf', start = { line = 1 }, ['end'] = { line = 1 } } } }, errors = {} }), '' },
    shellcheck = { 1, vim.json.encode({ comments = {
      { line = 2, endLine = 2, level = 'info', code = 2086, message = 'Double quote to prevent globbing and word splitting.' },
      { line = 2, endLine = 2, level = 'warning', code = 2154, message = 'dir is referenced but not assigned.' } } }), '' },
  }
  rv.exec = function(cmd, cwd, cb)
    local k = cmd[1] == 'terraform' and cmd[2] or cmd[1]
    table.insert(calls, k .. '@' .. vim.fn.fnamemodify(cwd, ':t'))
    local o = outputs[k] or { 127, '', 'not found' }
    vim.schedule(function() cb(o[1], o[2], o[3]) end)
  end
  local checks
  rv.check_files(tdir, { 'infra/main.tf', 'infra/vars.tf', 'bin/run', 'app.py', 'gone.sh', '../outside.tf' }, function(c) checks = c end)
  vim.wait(5000, function() return checks ~= nil end, 20)
  table.sort(calls)
  check('check files: validate and tflint once per directory, fmt per file', vim.deep_equal(calls, { 'fmt@infra', 'fmt@infra', 'shellcheck@bin', 'tflint@infra', 'validate@infra' }), calls)
  check('check files: validate error tied to its file and line', checks and #checks['infra/main.tf'].issues == 1 and checks['infra/main.tf'].issues[1].line == 3, checks and checks['infra/main.tf'])
  check('check files: a module-wide tflint rule at line 1 is ignored', checks and not vim.iter(checks['infra/main.tf'].issues):any(function(i) return i.msg:find('required_version', 1, true) end))
  check('check files: a tflint issue in the other file goes to that file', checks and #checks['infra/vars.tf'].issues == 1 and checks['infra/vars.tf'].issues[1].msg:find('unused_declarations', 1, true), checks and checks['infra/vars.tf'])
  check('check files: tools that ran are listed', checks and vim.deep_equal(checks['infra/main.tf'].ran, { 'terraform fmt', 'terraform validate', 'tflint' }), checks and checks['infra/main.tf'].ran)
  check('check files: a deleted file and a path outside the project are not run', checks and checks['gone.sh'].skipped[1] == 'the file is not in the working tree'
    and checks['../outside.tf'].skipped[1] == 'the path is outside the project', checks and { checks['gone.sh'], checks['../outside.tf'] })

  check('check files: shellcheck info/style advice is ignored, warnings kept', checks and #checks['bin/run'].issues == 1 and checks['bin/run'].issues[1].msg:find('SC2154', 1, true), checks and checks['bin/run'].issues)

  -- The verdicts (here without the diff's line numbers: the quote is looked up in the file).
  local function V(file, quote, cond) return rv.tool_verdict({ file = file, quote = quote, cond = cond }, checks) end
  local C = function(t, r) return { trigger = t, result = r } end
  check('verdict: confirmed when a tool reports the quoted line and names what the finding names', V('infra/main.tf', 'value = var.b', C('when planned', 'fails: var.b is not declared'))
    == 'confirmed by terraform validate: Reference to undeclared input variable (line 3)', V('infra/main.tf', 'value = var.b', C('when planned', 'fails: var.b is not declared')))
  check('verdict: a tool message about something else on that line is only "flagged"', V('infra/main.tf', 'value = var.b', C('when applied', 'the output leaks a secret'))
    :find('^flagged by terraform validate: Reference to undeclared input variable %(line 3%), not clearly about this finding') ~= nil)
  check('verdict: a multi-line quote overlapping the issue', V('infra/main.tf', 'output "o" { value = var.b', C('when planned', 'b is not declared')):find('^confirmed by terraform validate') ~= nil)
  check('verdict: not reproduced when the tools are clean on those lines; fmt (syntax only) not named', V('infra/main.tf', 'variable "a" {}') == 'not reproduced: terraform validate, tflint report nothing on these lines', V('infra/main.tf', 'variable "a" {}'))
  check('verdict: shellcheck confirms with a related message on a shebang script', V('bin/run', 'echo $1', C('when dir is unset', 'prints nothing')):find('^confirmed by shellcheck SC2154 %(warning%)') ~= nil, V('bin/run', 'echo $1', C('when dir is unset', 'prints nothing')))
  check('verdict: one tool reads "reports"', V('bin/run', '#!/usr/bin/env bash') == 'not reproduced: shellcheck reports nothing on these lines', V('bin/run', '#!/usr/bin/env bash'))
  check('verdict: no checker for the file type', V('app.py', 'x = 1') == 'not checkable: no checker for this file type')
  check('verdict: a removed line is not checkable', V('infra/main.tf', 'variable "gone" {}') == "not checkable: the quoted line isn't in the file now")
  check('verdict: a deleted file is not checkable', V('gone.sh', 'echo hi there') == 'not checkable: the file is not in the working tree')
  check('verdict: unknown file', rv.tool_verdict({ quote = 'x = 1' }, checks) == "not checkable: can't tell which file the quote is from")

  -- Bad tool output: said, never a crash; a cached result is reused by the next pass.
  outputs.validate = { 1, 'not json at all', 'Error: something broke' }
  outputs.tflint = { 1, vim.json.encode({ issues = {}, errors = { { message = 'Plugin "aws" not found. Did you run "tflint --init"?' } } }), '' }
  outputs.fmt = { 1, '', 'weird failure' }
  calls, checks = {}, nil
  rv.check_files(tdir, { 'infra/main.tf' }, function(c) checks = c end)
  vim.wait(5000, function() return checks ~= nil end, 20)
  local sk = checks and table.concat(checks['infra/main.tf'].skipped, ' | ') or ''
  check('bad output: every tool skipped with its reason', sk:find('terraform fmt: terraform fmt did not run: weird failure', 1, true) and sk:find('terraform validate: validate did not run', 1, true)
    and sk:find('tflint: tflint did not run: Plugin "aws" not found', 1, true), sk)
  check('bad output: nothing ran, so the finding is not checkable', checks and rv.tool_verdict({ file = 'infra/main.tf', quote = 'value = var.b' }, checks):find('^not checkable: terraform fmt') ~= nil)
  outputs.validate = { 1, vim.json.encode({ diagnostics = { { severity = 'error', summary = 'Missing required provider', detail = 'run terraform init' } } }), '' }
  outputs.fmt = { 0, '', '' }
  outputs.tflint = { 0, vim.json.encode({ issues = {}, errors = {} }), '' }
  checks = nil
  rv.check_files(tdir, { 'infra/main.tf' }, function(c) checks = c end)
  vim.wait(5000, function() return checks ~= nil end, 20)
  local vi = checks and rv.tool_verdict({ file = 'infra/main.tf', quote = 'value = var.b' }, checks) or ''
  check('needs init: validate skipped with a note, tflint still counts', vi:find('^not reproduced: tflint reports nothing') and vi:find('not run: terraform validate: the directory needs `terraform init`', 1, true), vi)
  local n_calls = #calls
  local again
  rv.check_files(tdir, { 'infra/main.tf' }, function(c) again = c end, checks)
  vim.wait(2000, function() return again ~= nil end, 20)
  check('check files: a file already checked is not run again', again == checks and #calls == n_calls, #calls - n_calls)
  -- (review) fmt alone says nothing about a finding: not checkable, not "not reproduced".
  outputs.tflint = { 1, '', 'Failed to initialize plugins; Plugin "aws" not found' }
  checks = nil
  rv.check_files(tdir, { 'infra/main.tf' }, function(c) checks = c end)
  vim.wait(5000, function() return checks ~= nil end, 20)
  local vf1 = checks and rv.tool_verdict({ file = 'infra/main.tf', quote = 'value = var.b' }, checks) or ''
  check('fmt only: not checkable, and says why the others did not run', vf1:find('^not checkable: only terraform fmt ran, which checks syntax only; not run: terraform validate: the directory needs') ~= nil
    and vf1:find('tflint: tflint did not run: Failed to initialize plugins', 1, true) ~= nil, vf1)
  -- A runner that throws: the tool is skipped with the reason; the callback still comes, once.
  rv.exec = function() error('exec exploded') end
  checks = nil
  local ncb = 0
  local okc = pcall(rv.check_files, tdir, { 'bin/tool.sh' }, function(c) checks = c; ncb = ncb + 1 end)
  vim.wait(2000, function() return checks ~= nil end, 20)
  vim.wait(200, function() return false end)
  check('check files: a runner that throws is "could not start", not a crash', okc and ncb == 1 and checks and #checks['bin/tool.sh'].ran == 0
    and table.concat(checks['bin/tool.sh'].skipped, ' '):find('shellcheck: shellcheck did not run: could not start: ', 1, true) ~= nil, checks and checks['bin/tool.sh'])
  -- (review) A runner that answers twice (a timeout and the exit, say): the second answer is ignored,
  -- so the issues are not doubled, the tool is listed once and the next command is not started twice.
  local twice_calls = {}
  rv.exec = function(cmd, cwd, cb)
    local k = cmd[1] == 'terraform' and cmd[2] or cmd[1]
    table.insert(twice_calls, k)
    local o = outputs[k] or { 127, '', 'not found' }
    vim.schedule(function() cb(o[1], o[2], o[3]); cb(o[1], o[2], o[3]) end)
  end
  checks = nil
  ncb = 0
  rv.check_files(tdir, { 'bin/tool.sh', 'infra/main.tf' }, function(c) checks = c; ncb = ncb + 1 end)
  vim.wait(3000, function() return checks ~= nil end, 20)
  vim.wait(300, function() return false end)
  check('check files: a runner that answers twice counts once', ncb == 1 and checks and #checks['bin/tool.sh'].issues == 1
    and vim.deep_equal(checks['bin/tool.sh'].ran, { 'shellcheck' }) and vim.deep_equal(checks['infra/main.tf'].ran, { 'terraform fmt' })
    and #checks['infra/main.tf'].skipped == 2
    and #twice_calls == 4, vim.inspect({ ncb = ncb, calls = twice_calls, sh = checks and checks["bin/tool.sh"], tf = checks and checks["infra/main.tf"] }, { newline = " ", indent = "" }))
  -- The callback is always later, never inside the call (M.run's pcall would otherwise write twice).
  local sync = false
  rv.check_files(tdir, {}, function() sync = true end)
  local was_sync = sync
  vim.wait(1000, function() return sync end, 10)
  check('check files: nothing to check still calls back, later', was_sync == false and sync == true)
  -- A total time budget: what is left is skipped with a note.
  local budget = rv.CHECK_BUDGET_MS
  rv.CHECK_BUDGET_MS = 0
  rv.exec = orig_exec
  checks = nil
  rv.check_files(tdir, { 'bin/tool.sh' }, function(c) checks = c end)
  vim.wait(2000, function() return checks ~= nil end, 20)
  rv.CHECK_BUDGET_MS = budget
  check('check files: over the time budget: skipped with a note', checks and table.concat(checks['bin/tool.sh'].skipped, ' '):find('shellcheck: over the time budget', 1, true) ~= nil, checks and checks['bin/tool.sh'])
  -- Offline: tflint's update check off; online configs skipped; conftest gets an absolute path.
  local envout
  rv.exec({ 'env' }, tdir, function(_, out) envout = out end)
  vim.wait(5000, function() return envout ~= nil end, 20)
  check('exec: tflint version check off, terraform non-interactive', (envout or ''):find('TFLINT_DISABLE_VERSION_CHECK=1', 1, true) and (envout or ''):find('CHECKPOINT_DISABLE=1', 1, true), envout)
  have = { terraform = true, tflint = true, conftest = true }
  vim.fn.mkdir(tdir .. '/policy', 'p')
  local cmds = rv.checkers_for(tdir, 'infra/main.tf')
  local conf = vim.iter(cmds):find(function(c) return c.tool == 'conftest' end)
  check('conftest: the file by absolute path (a name like "-x" is not a flag)', conf and conf.cmd[#conf.cmd] == vim.fs.normalize(tdir .. '/infra/main.tf'), conf and conf.cmd)
  wf(tdir .. '/infra/.tflint.hcl', 'plugin "aws" {\n  enabled = true\n  deep_check = true\n}\n')
  wf(tdir .. '/conftest.toml', 'update = ["https://example.invalid/policy.rego"]\n')
  local cmds2, notes2 = rv.checkers_for(tdir, 'infra/main.tf')
  local names2 = table.concat(vim.tbl_map(function(c) return c.tool end, cmds2), ',')
  check('offline: tflint with deep_check and conftest that downloads are skipped, with notes', names2 == 'terraform fmt,terraform validate'
    and table.concat(notes2, ' '):find('deep_check', 1, true) and table.concat(notes2, ' '):find('downloads policies', 1, true), { names2, notes2 })
  os.remove(tdir .. '/infra/.tflint.hcl'); os.remove(tdir .. '/conftest.toml'); vim.fn.delete(tdir .. '/policy', 'rf')
  have = { terraform = true, tflint = true, shellcheck = true }
  outputs.tflint = { 0, vim.json.encode({ issues = {}, errors = {} }), '' }
  rv.exec = orig_exec

  -- Verdicts in the findings: shown on the line, counted, confirmed first within a severity.
  local VDIFF = 'diff --git a/infra/main.tf b/infra/main.tf\n--- a/infra/main.tf\n+++ b/infra/main.tf\n@@ -1 +1,4 @@\n variable "a" {}\n+output "o" {\n+  value = var.b\n+}\n'
  local vctx = { parsed = rv.parse_diff(VDIFF), whole = {} }
  checks = nil
  outputs.validate = { 1, vim.json.encode({ valid = false, diagnostics = { { severity = 'error', summary = 'Reference to undeclared input variable',
    detail = 'An input variable with the name "b" has not been declared.', range = { filename = 'main.tf', start = { line = 3 }, ['end'] = { line = 3 } } } } }), '' }
  rv.exec = function(cmd, cwd, cb) local k = cmd[1] == 'terraform' and cmd[2] or cmd[1]; local o = outputs[k]; vim.schedule(function() cb(o[1], o[2], o[3]) end) end
  rv.check_files(tdir, { 'infra/main.tf' }, function(c) checks = c end)
  vim.wait(5000, function() return checks ~= nil end, 20)
  vctx.checks = checks
  local vout, _, vkept = rv.findings_for('standards', table.concat({
    '- [high] infra/main.tf:1 | "variable \\"a\\" {}" | when applied -> a has no type',
    '- [high] infra/main.tf:2 | `output "o" {` | when planned -> outputs nothing useful',
    '- [high] infra/main.tf:3 | "value = \\"\\" .. var.b" | when planned -> nothing',
    '- [high] infra/main.tf:3 | "value = var.b" | when planned -> fails: var.b is not declared',
  }, '\n'), vctx)
  local vl2 = vim.split(vout, '\n')
  -- 4 in: the context-line quote (line 1, escaped quotes read fine) and the made-up quote are dropped, 2 kept.
  check('verdicts: every finding is accounted for (2 kept, 1 unchanged-line quote, 1 not in the diff)', #vkept == 2
    and vout:find('(1 line dropped by code: the quote is only unchanged lines', 1, true) and vout:find('(1 line dropped by code: no quoted diff line', 1, true), vout)
  check('verdicts: a confirmed finding comes first within its severity', vl2[1]:find('var.b is not declared [tool: confirmed by terraform validate', 1, true) ~= nil, vl2)
  check('verdicts: the other says not reproduced (not deleted)', vl2[2] and vl2[2]:find('outputs nothing useful [tool: not reproduced: terraform validate, tflint report nothing', 1, true) ~= nil, vl2)
  check('verdicts: a count line', vout:find('(tool check: 1 confirmed, 1 not reproduced)', 1, true) ~= nil, vout)
  check('verdicts: the diff gives the added lines a tool is compared with', vkept[1] and vim.deep_equal(vkept[1].lines, { 2 }) and vkept[2] and vim.deep_equal(vkept[2].lines, { 3 }), vkept)
  check('verdicts: none without checks (as before)', not rv.findings_for('standards', '- [high] infra/main.tf:3 | "value = var.b" | when planned -> fails', { parsed = vctx.parsed, whole = {} }):find('[tool:', 1, true))
  rv.exec, rv.executable = orig_exec, orig_exe

  -- Go, Rust and IAM policies (2026-12-03): go vet (+ staticcheck), clippy, and the IAM check in code.
  do -- own block: the spec's main function is at Lua's 200-locals limit
  rv.executable = function(n) return have[n] == true end
  local gdir = vim.fn.tempname()
  wf(gdir .. '/go.mod', 'module example.com/r\n\ngo 1.21\n')
  wf(gdir .. '/p/p.go', 'package p\n\nimport "fmt"\n\nfunc S(s string) string { return fmt.Sprintf("%d", s) }\n')
  local ndir = vim.fn.tempname()
  wf(ndir .. '/nomod.go', 'package x\n')
  wf(gdir .. '/crate/Cargo.toml', '[package]\nname = "c"\nversion = "0.1.0"\nedition = "2021"\n')
  wf(gdir .. '/crate/src/lib.rs', 'pub fn f() {}\n')
  wf(gdir .. '/policy.json', '{\n  "Version": "2012-10-17",\n  "Statement": [\n    {\n      "Effect": "Allow",\n      "Action": ["ecr:GetAuthorizationToken", "ecr:BatchGetImage"],\n      "Resource": "arn:aws:ecr:eu-west-1:111122223333:repository/web"\n    }\n  ]\n}\n')
  wf(gdir .. '/package.json', '{ "name": "x", "version": "1.0.0" }\n')
  wf(gdir .. '/iam.tf', 'data "aws_iam_policy_document" "d" {\n  statement {\n    actions   = ["s3:GetObject"]\n    resources = ["arn:aws:s3:eu-west-1:111122223333:bucket/x"]\n  }\n}\n')
  have = { go = true, staticcheck = true }
  local function gtools(rel) return table.concat(vim.tbl_map(function(c) return c.tool end, (rv.checkers_for(gdir, rel))), ',') end
  check('checkers: .go gets go vet and staticcheck', gtools('p/p.go') == 'go vet,staticcheck', gtools('p/p.go'))
  local nomod, gmiss = rv.checkers_for(ndir, 'nomod.go')
  check('checkers: .go outside a module: said why', #nomod == 0 and (gmiss[1] or ''):find('no go.mod', 1, true) ~= nil, gmiss)
  have = { go = true }
  check('checkers: staticcheck not installed: go vet only', gtools('p/p.go') == 'go vet')
  local rcmds = rv.checkers_for(gdir, 'crate/src/lib.rs')
  check('checkers: .rs gets clippy in its crate, offline and locked', (rcmds[1] and rcmds[1].tool == 'clippy' and vim.tbl_contains(rcmds[1].cmd, '--offline')
    and vim.tbl_contains(rcmds[1].cmd, '--locked') and vim.fs.normalize(rcmds[1].cwd) == vim.fs.normalize(gdir .. '/crate')) or require('local_ai.lib.rust_check').cargo() == nil, rcmds)
  check('checkers: a policy JSON gets the IAM check; other JSON none', gtools('policy.json') == 'iam check' and gtools('package.json') == '', gtools('package.json'))
  have = { terraform = true }
  check('checkers: a .tf with a policy document gets the IAM check too', gtools('iam.tf') == 'terraform fmt,terraform validate,iam check', gtools('iam.tf'))
  local gouts = {
    go = { 1, '', '# example.com/r/p\n./p.go:5:42: fmt.Sprintf format %d has arg s of wrong type string\n' },
    staticcheck = { 1, vim.json.encode({ code = 'SA1006', severity = 'error', location = { file = gdir .. '/p/p.go', line = 5, column = 9 }, message = 'printf-style function with dynamic format' }) .. '\n', '' },
  }
  rv.exec = function(cmd, cwd, cb) local o = gouts[cmd[1]] or { 0, '', '' }; vim.schedule(function() cb(o[1], o[2], o[3]) end) end
  have = { go = true, staticcheck = true }
  local gchecks
  rv.check_files(gdir, { 'p/p.go', 'policy.json', 'iam.tf' }, function(c) gchecks = c end)
  vim.wait(5000, function() return gchecks ~= nil end, 20)
  local gp = gchecks and gchecks['p/p.go'] or { issues = {}, ran = {} }
  check('check files: go vet and staticcheck issues tied to the file and line', #gp.issues == 2 and gp.issues[1].line == 5
    and vim.deep_equal(gp.ran, { 'go vet', 'staticcheck' }), gp)
  check('verdict: a go vet finding confirms a finding about it', rv.tool_verdict({ file = 'p/p.go', quote = 'fmt.Sprintf("%d", s)', cond = C('when called', 'Sprintf prints a wrong type: %d of a string') }, gchecks)
    :find('^confirmed by go vet') ~= nil, rv.tool_verdict({ file = 'p/p.go', quote = 'fmt.Sprintf("%d", s)', cond = C('when called', 'Sprintf prints a wrong type') }, gchecks))
  local pj = gchecks and gchecks['policy.json'] or { issues = {} }
  check('iam check: an account-level action scoped to an ARN is reported on its statement', #pj.issues == 1 and pj.issues[1].line == 5
    and pj.issues[1].msg:find('ecr:GetAuthorizationToken has no resource-level permissions', 1, true) ~= nil, pj.issues)
  check('verdict: the IAM check confirms a finding about it', rv.tool_verdict({ file = 'policy.json', quote = '"Effect": "Allow",', cond = C('when the task pulls its image', 'GetAuthorizationToken is denied: it needs Resource *') }, gchecks)
    :find('^confirmed by iam check') ~= nil, rv.tool_verdict({ file = 'policy.json', quote = '"Effect": "Allow",', cond = C('x', 'GetAuthorizationToken denied') }, gchecks))
  local it = gchecks and gchecks['iam.tf'] or { issues = {} }
  check('iam check: an S3 ARN with a region and account is reported in Terraform', vim.iter(it.issues):any(function(i) return i.msg:find('S3 bucket and object ARNs have no region', 1, true) ~= nil and i.line == 3 end), it.issues)
  local iam = require('local_ai.lib.iam_check')
  check('iam check: Resource "*" is fine for an account-level action', #iam.check_text('{"Statement":[{"Effect":"Allow","Action":"ecr:GetAuthorizationToken","Resource":"*"}]}', 'p.json') == 0)
  check('iam check: Deny statements are left alone', #iam.check_text('{"Statement":[{"Effect":"Deny","Action":"*","Resource":"*"}]}', 'p.json') == 0)
  check('iam check: interpolated ARNs are not judged', #iam.check_text('{"Statement":[{"Effect":"Allow","Action":"s3:GetObject","Resource":"arn:aws:s3:::${bucket}/*"}]}', 'p.json') == 0)
  check('iam check: a wildcard action is reported', #iam.check_text('{"Statement":[{"Effect":"Allow","Action":"s3:*","Resource":"arn:aws:s3:::b/*"}]}', 'p.json') == 1)
  check('iam check: broken JSON is reported', (iam.check_text('{"Statement": [', 'p.json')[1] or {}).msg == 'the policy is not valid JSON')
  rv.exec, rv.executable = orig_exec, orig_exe
  if vim.fn.executable('go') == 1 then
    local rg
    rv.check_files(gdir, { 'p/p.go' }, function(c) rg = c end)
    vim.wait(60000, function() return rg ~= nil end, 50)
    check('real go vet: the Sprintf format is reported on line 5', rg and vim.iter(rg['p/p.go'].issues):any(function(i) return i.line == 5 and i.msg:find('go vet:', 1, true) end), rg and rg['p/p.go'])
  end
  vim.fn.delete(gdir, 'rf'); vim.fn.delete(ndir, 'rf')
  end

  -- The same with the real tools, when installed (never installed here).
  if vim.fn.executable('shellcheck') == 1 then
    local rdir = vim.fn.tempname(); vim.fn.mkdir(rdir, 'p')
    wf(rdir .. '/s.sh', '#!/bin/bash\nrm -rf $DIR/*\necho "ok"\n')
    local rc
    rv.check_files(rdir, { 's.sh' }, function(c) rc = c end)
    vim.wait(20000, function() return rc ~= nil end, 50)
    check('real shellcheck: flags the unquoted rm (SC2115 warning; the SC2086 info is ignored)', rc and rv.tool_verdict({ file = 's.sh', quote = 'rm -rf $DIR/*', cond = C('when DIR is unset', 'deletes /*') }, rc):find('^flagged by shellcheck SC2115 %(warning%)') ~= nil, rc)
    check('real shellcheck: clean line not reproduced', rc and rv.tool_verdict({ file = 's.sh', quote = 'echo "ok"' }, rc):find('^not reproduced: shellcheck reports') ~= nil, rc)
    vim.fn.delete(rdir, 'rf')
  else
    print('info real shellcheck checks skipped: shellcheck not installed')
  end
  if vim.fn.executable('terraform') == 1 then
    local rdir = vim.fn.tempname(); vim.fn.mkdir(rdir .. '/plain', 'p'); vim.fn.mkdir(rdir .. '/aws', 'p')
    wf(rdir .. '/plain/main.tf', 'variable "a" {\n  type = string\n}\n\noutput "o" {\n  value = var.b\n}\n')
    wf(rdir .. '/aws/main.tf', 'resource "aws_s3_bucket" "b" {\n  bucket = "x"\n}\n')
    local rc
    rv.check_files(rdir, { 'plain/main.tf', 'aws/main.tf' }, function(c) rc = c end)
    vim.wait(60000, function() return rc ~= nil end, 50)
    check('real terraform: validate confirms an undeclared variable (no init needed)', rc and rv.tool_verdict({ file = 'plain/main.tf', quote = 'value = var.b', cond = C('when planned', 'var.b is not declared') }, rc):find('^confirmed by terraform validate') ~= nil, rc and rc['plain/main.tf'])
    check('real terraform: a provider directory needs init: noted, nothing installed', rc and table.concat(rc['aws/main.tf'].skipped, ' '):find('needs `terraform init`', 1, true) ~= nil
      and vim.fn.isdirectory(rdir .. '/aws/.terraform') == 0, rc and rc['aws/main.tf'])
    vim.fn.delete(rdir, 'rf')
  else
    print('info real terraform checks skipped: terraform not installed')
  end
  vim.fn.delete(tdir, 'rf')

  -- A whole run with tool checks (stubbed): verdict in the report, the legend in the chat; off = none.
  wf(root .. '/deploy.sh', '#!/bin/bash\nrm -rf $DIR/*\n')
  wf(reply_file, '- [high] deploy.sh:2 | "rm -rf $DIR/*" | when DIR is unset -> deletes /*\n- [low] deploy.sh:2 | "rm -rf $DIR/*" | iterates slowly -> use find')
  local rcalls = 0
  rv.executable = function(n) return n == 'shellcheck' end
  rv.exec = function(cmd, cwd, cb)
    rcalls = rcalls + 1
    vim.schedule(function() cb(1, vim.json.encode({ comments = { { line = 2, endLine = 2, level = 'warning', code = 2115, message = 'Use "${var:?}" to ensure this never expands to /* .' } } }), '') end)
  end
  res = run_review({ test_cmd = false })
  local trep = rd(root .. '/.ai/reviews/' .. tostring(res.id) .. '-standards.md') or ''
  check('run: the finding gets the tool verdict in the report', trep:find('when DIR is unset -> deletes /* [tool: flagged by shellcheck SC2115 (warning)', 1, true) ~= nil, trep)
  check('run: the fix-instead-of-condition finding is dropped and counted', not trep:find('iterates slowly', 1, true) and trep:find('(1 line dropped by code: no failing condition', 1, true) ~= nil, trep)
  check('run: shellcheck ran once', rcalls == 1, rcalls)
  check('run: a warning on a line a finding covers is not repeated as a shellcheck-only finding', not trep:find('Found by shellcheck alone', 1, true), trep)
  check('run: result.kept has the structured finding', res.kept and res.kept.standards and res.kept.standards[1] and res.kept.standards[1].file == 'deploy.sh'
    and (res.kept.standards[1].verdict or ''):find('^flagged') ~= nil and vim.deep_equal(res.kept.standards[1].lines, { 2 }), res.kept)
  local tctx = res.chat and vim.iter(res.chat.messages):find(function(m) return m.opts and m.opts.tag == 'local_ai_review' end)
  check('run: the chat explains the tool verdicts', tctx and tctx.content:find("[tool: ...] is a tool's check of the quoted added line(s)", 1, true) ~= nil, tctx and tctx.content)
  rcalls = 0
  res = run_review({ test_cmd = false, tool_checks = false, open_chat = false })
  trep = rd(root .. '/.ai/reviews/' .. tostring(res.id) .. '-standards.md') or ''
  check('run: tool_checks = false runs no tool and adds no verdict', rcalls == 0 and trep:find('deletes /*', 1, true) and not trep:find('[tool:', 1, true), trep)
  rv.exec = function() error('exec exploded') end
  res = run_review({ test_cmd = false, open_chat = false })
  trep = rd(root .. '/.ai/reviews/' .. tostring(res.id) .. '-standards.md') or ''
  check('run: a tool runner that fails still writes the review', trep:find('deletes /*', 1, true) ~= nil and #(res.files or {}) >= 1, { trep, res.skipped })
  -- (review) A check runner that calls back at once and then throws: each pass is written once.
  rv.exec = orig_exec
  local orig_cf = rv.check_files
  rv.check_files = function(_, _, cb, cache) cb(cache or {}); error('late failure') end
  local n_before = #requests()
  local dres, dreqs = run_review({ test_cmd = false, open_chat = false })
  vim.wait(1500, function() return false end)
  rv.check_files = orig_cf
  check('run: a runner that calls back and then fails: one request and one report per pass', #dreqs == 2 and #(dres.files or {}) == 2
    and #requests() - n_before == 2, { #dreqs, dres.files, #requests() - n_before })
  rv.exec, rv.executable = orig_exec, orig_exe

  -- Shellcheck on every changed shell file: what it finds on added lines the model said nothing about
  -- becomes a finding of its own (seen 2026-12-03: the model missed `local rev=$(cmd)`, SC2155).
  do
  wf(reply_file, '- [high] bin/run:2 | `echo "fine"` | when stdout is closed -> echo fails and the script still exits 0')
  vim.fn.mkdir(root .. '/bin', 'p')
  wf(root .. '/bin/run', '#!/usr/bin/env bash\necho "fine"\n')
  local sc_out = {
    [vim.fs.normalize(root .. '/deploy.sh')] = { comments = {
      { line = 2, endLine = 2, level = 'warning', code = 2115, message = 'Use "${var:?}" to ensure this never expands to /* .' },
      { line = 2, endLine = 2, level = 'info', code = 2086, message = 'Double quote to prevent globbing and word splitting.' } } },
    [vim.fs.normalize(root .. '/bin/run')] = { comments = {} },
  }
  local sc_files = {}
  rv.executable = function(n) return n == 'shellcheck' end
  rv.exec = function(cmd, cwd, cb)
    local abs = vim.fs.normalize(cmd[#cmd])
    table.insert(sc_files, abs)
    vim.schedule(function() cb(sc_out[abs] and #sc_out[abs].comments > 0 and 1 or 0, vim.json.encode(sc_out[abs] or { comments = {} }), '') end)
  end
  res = run_review({ test_cmd = false })
  trep = rd(root .. '/.ai/reviews/' .. tostring(res.id) .. '-standards.md') or ''
  table.sort(sc_files)
  check('shellcheck-only: every changed shell file is checked, not only those a finding names',
    vim.deep_equal(sc_files, { vim.fs.normalize(root .. '/bin/run'), vim.fs.normalize(root .. '/deploy.sh') }), sc_files)
  check('shellcheck-only: the warning on an added line is reported, the info note is not',
    trep:find('Found by shellcheck alone (run on every changed shell file; the model did not report these lines):\n- [medium] deploy.sh:2 | `rm -rf $DIR/*` | shellcheck SC2115 (warning)', 1, true) ~= nil
    and not trep:find('SC2086', 1, true), trep)
  check('shellcheck-only: the model\'s own finding is still first', trep:find('echo fails and the script still exits 0', 1, true) ~= nil
    and trep:find('echo fails and the script still exits 0', 1, true) < (trep:find('Found by shellcheck alone', 1, true) or 0), trep)
  local tk = res.kept and res.kept.standards or {}
  check('shellcheck-only: in result.kept, scored like any finding', #tk == 2 and tk[2].tool_only and tk[2].file == 'deploy.sh'
    and tk[2].quote == 'rm -rf $DIR/*' and vim.deep_equal(tk[2].lines, { 2 }) and (tk[2].verdict or ''):find('^found by shellcheck SC2115') ~= nil, tk)
  local tctx2 = res.chat and vim.iter(res.chat.messages):find(function(m) return m.opts and m.opts.tag == 'local_ai_review' end)
  check('shellcheck-only: shown in the chat too', tctx2 and tctx2.content:find('Found by shellcheck alone', 1, true) ~= nil, tctx2 and tctx2.content)
  wf(reply_file, 'No findings.')
  res = run_review({ test_cmd = false, open_chat = false })
  trep = rd(root .. '/.ai/reviews/' .. tostring(res.id) .. '-standards.md') or ''
  check('shellcheck-only: when the model finds nothing, it says so and still lists the tool finding',
    trep:find('No findings from the model.', 1, true) ~= nil and trep:find('deploy.sh:2 | `rm -rf $DIR/*`', 1, true) ~= nil, trep)
  sc_files = {}
  res = run_review({ test_cmd = false, open_chat = false, tool_checks = false })
  trep = rd(root .. '/.ai/reviews/' .. tostring(res.id) .. '-standards.md') or ''
  check('shellcheck-only: tool_checks = false runs nothing and adds nothing', #sc_files == 0 and not trep:find('shellcheck', 1, true), { sc_files, trep })
  local orig_tf = rv.tool_findings
  rv.tool_findings = function() error('tool findings exploded') end
  res = run_review({ test_cmd = false, open_chat = false })
  rv.tool_findings = orig_tf
  trep = rd(root .. '/.ai/reviews/' .. tostring(res.id) .. '-standards.md') or ''
  check('shellcheck-only: a failure there still writes the review, with a note', trep:find('No findings.', 1, true) ~= nil
    and table.concat(res.skipped or {}, ' '):find('shellcheck findings could not be added: .*tool findings exploded') ~= nil, { trep, res.skipped })
  rv.exec, rv.executable = orig_exec, orig_exe
  os.remove(root .. '/deploy.sh')
  vim.fn.delete(root .. '/bin', 'rf')
  end
  wf(reply_file, '- [high] a.py:2 | "return a + b + 0" | when b is None -> adds without checking None and raises TypeError')

  -- M.tool_findings on its own: only added lines, only shellcheck, once per line and rule.
  do
    local tdir2 = vim.fn.tempname(); vim.fn.mkdir(tdir2, 'p')
    wf(tdir2 .. '/x.sh', '#!/bin/bash\nold=$(a)\nlocal r=$(b)\ncp "$s" /t\nnew=1\nrm -rf $D/*\n')
    local TD = table.concat({ 'diff --git a/x.sh b/x.sh', '--- a/x.sh', '+++ b/x.sh', '@@ -1,4 +1,6 @@', ' #!/bin/bash', ' old=$(a)',
      '-r=$(b)', '+local r=$(b)', ' cp "$s" /t', '+new=1', '+rm -rf $D/*', '' }, '\n')
    local tp = rv.parse_diff(TD)
    local abs = vim.fs.normalize(tdir2 .. '/x.sh')
    local function I(line, code, level, end_line) return { file = abs, line = line, end_line = end_line,
      msg = string.format('shellcheck SC%d (%s): m%d', code, level, code), text = 'm' } end
    local tc = { ['x.sh'] = { abs = abs, ran = { 'shellcheck' }, whole = {}, skipped = {}, issues = {
      I(2, 2034, 'warning'),          -- an unchanged line: not this change's
      I(3, 2155, 'warning'),          -- added: reported
      I(3, 2155, 'warning'),          -- the same again: once
      I(3, 2168, 'error'),            -- another rule on that line: its own finding, high
      I(4, 2154, 'warning', 5),       -- spans context line 4 and added line 5: reported at 5
      { file = abs, line = 6, msg = 'tflint aws_x: not shellcheck', text = 'x' },
    } } }
    local tf = rv.tool_findings(tc, tp, {})
    local got = vim.tbl_map(function(f) return f.lines[1] .. ' ' .. f.sev .. ' ' .. f.verdict:match('SC%d+') end, tf)
    check('tool_findings: added lines only; one per line and rule; error = high; a span lands on its first added line; other tools ignored',
      vim.deep_equal(got, { '3 medium SC2155', '3 high SC2168', '5 medium SC2154' }), { got, tf })
    tf = rv.tool_findings(tc, tp, { { file = 'x.sh', lines = { 3 } } })
    check('tool_findings: a line a kept finding covers is skipped', #tf == 1 and tf[1].lines[1] == 5, tf)
    wf(tdir2 .. '/x.sh', '#!/bin/bash\nold=$(a)\nedited since the diff\ncp "$s" /t\nnew=1\nrm -rf $D/*\n')
    tf = rv.tool_findings(tc, tp, {})
    check('tool_findings: a line whose text changed since the diff is skipped', #tf == 1 and tf[1].lines[1] == 5, tf)
    tc['x.sh'].ran = {}
    check('tool_findings: nothing when shellcheck did not run', #rv.tool_findings(tc, tp, {}) == 0)
    check('tool_findings: nothing without checks or a parsed diff', #rv.tool_findings(nil, tp, {}) == 0 and #rv.tool_findings(tc, nil, {}) == 0)
    if vim.fn.executable('shellcheck') == 1 then
      wf(tdir2 .. '/rev.sh', '#!/bin/bash\nrevision() {\n  local rev=$(git rev-parse HEAD 2>/dev/null)\n  if [ $? -ne 0 ]; then\n    return 1\n  fi\n  echo "$rev"\n}\nrevision\n')
      local rc2
      rv.check_files(tdir2, { 'rev.sh' }, function(c) rc2 = c end)
      vim.wait(20000, function() return rc2 ~= nil end, 50)
      local RDIFF = 'diff --git a/rev.sh b/rev.sh\nnew file mode 100644\n--- /dev/null\n+++ b/rev.sh\n@@ -0,0 +1,9 @@\n'
        .. table.concat(vim.tbl_map(function(l) return '+' .. l end, vim.split(rd(tdir2 .. '/rev.sh'):gsub('\n$', ''), '\n')), '\n') .. '\n'
      local rf = rv.tool_findings(rc2, rv.parse_diff(RDIFF), {})
      check('real shellcheck: local x=$(cmd) is reported as SC2155 on its line (the $? style note is not)',
        #rf == 1 and rf[1].lines[1] == 3 and rf[1].quote == 'local rev=$(git rev-parse HEAD 2>/dev/null)' and rf[1].verdict:find('SC2155', 1, true) ~= nil, rf)
    end
    vim.fn.delete(tdir2, 'rf')
  end

  -- ---- independent review of the precision-first change: each input that broke it ----
  local RD = table.concat({ 'diff --git a/infra/main.tf b/infra/main.tf', '--- a/infra/main.tf', '+++ b/infra/main.tf', '@@ -1,4 +1,4 @@',
    ' resource "aws_s3_bucket" "b" {', '-  count  = 1', '+  count  = 2', '   bucket = "x"', ' }', '' }, '\n')
  local RP = rv.parse_diff(RD)
  local function RV(line, opts) return rv.verify_findings(line, RP, {}, opts) end
  local COLLIDE = ' | when applied -> two buckets with one name collide'
  local ro, _, rk = RV('- [high] infra/main.tf:2 | "+  count  = 2"' .. COLLIDE)
  check('review: a quote copied with the diff\'s + marker is that line', #rk == 1 and rk[1].file == 'infra/main.tf' and vim.deep_equal(rk[1].lines, { 2 }), { ro, rk })
  ro = RV('- [high] infra/main.tf:2 | "count = 1 count = 2"' .. COLLIDE)
  check('review: a quote spliced from a removed and an added line is not in the diff', ro:find('^No findings%.') and ro:find('(1 line dropped by code: no quoted diff line', 1, true), ro)
  ro = RV('- [high] infra/main.tf:3 | `bucket = "x"` | when applied -> name x is taken globally')
  check('review: a quote of unchanged lines only is dropped and counted', ro:find('^No findings%.') and ro:find('(1 line dropped by code: the quote is only unchanged lines', 1, true), ro)
  ro, _, rk = RV('- [high] infra/main.tf:2 | `resource "aws_s3_bucket" "b" { count  = 2`' .. COLLIDE)
  check('review: context plus an added line is fine; only the added line is checked', #rk == 1 and vim.deep_equal(rk[1].lines, { 2 }), { ro, rk })
  ro, _, rk = RV('- [high] infra/main.tf:2 | "count  = 1" | when applied -> the old count is lost')
  check('review: a removed line is a valid quote, with no added line to check', #rk == 1 and vim.deep_equal(rk[1].lines, {}), { ro, rk })
  check('review: ... and its tool verdict says so (not a surviving copy elsewhere)', rk[1] and rv.tool_verdict(rk[1], { ['infra/main.tf'] = { ran = { 'terraform validate' }, issues = { { line = 2, msg = 'x', text = 'count old lost' } }, whole = {}, skipped = {} } }) == 'not checkable: the quoted line was removed')
  ro, _, rk = RV('- [high] infra/main.tf:2 | "count  = 2" | when applied => two buckets collide')
  check('review: "=>" as the arrow', #rk == 1, ro)
  ro, _, rk = RV('- [high] infra/main.tf:2 | “count  = 2”' .. COLLIDE)
  check('review: curly quotes', #rk == 1, ro)
  ro, _, rk = RV('- [high] infra/main.tf:2 | "count  = 2" |\n  when applied -> two buckets with one name collide')
  check('review: a condition wrapped onto the next line belongs to its finding', #rk == 1 and #vim.split(ro, '\n') == 1, ro)
  ro, _, rk = RV('- [high] infra/main.tf:2 | "count  = 2" |\nwhen applied -> two buckets with one name collide')
  check('review: ... also when the wrapped line starts at column 0 with "when"', #rk == 1 and #vim.split(ro, '\n') == 1, ro)
  ro, _, rk = RV('- [high] infra/main.tf:2 | "count  = 2" |\nif applied twice -> two buckets with one name collide')
  check('review: ... or with "if"', #rk == 1 and #vim.split(ro, '\n') == 1, ro)
  ro = RV('- [high] infra/main.tf:2 | "count  = 2" |\nLet me know if you want more.\nwhen applied -> two buckets collide')
  check('review: other text never leaks into the findings', ro == 'No findings.\n(1 line dropped by code: no failing condition (when <input or state> -> <wrong result>))', ro)
  ro, _, rk = RV('- [low] infra/main.tf:2 | "count  = 2" | when load is high -> two buckets collide')
  check('review: the severity is the one before the quote, not a word in the note', rk[1] and rk[1].sev == 'low' and ro:find('^%- %[low%]') ~= nil, rk)
  check('review: tidy ranks by the severity before the quote', vim.split(rv.tidy_findings('- [low] a | "x = 1" | when load is high -> y\n- [medium] b | "y = 2" | when z -> w'), '\n')[1]:find('[medium]', 1, true) ~= nil)
  ro, _, rk = RV('- [high] infra/main.tf:2 | "count  = 2" | when a token has no issuer -> two buckets collide')
  check('review: "no issuer" is not "no issue"', #rk == 1, ro)
  -- (live run) Two findings about one line: the second only repeats it; the more serious one stays.
  ro, _, rk = RV('- [medium] infra/main.tf:2 | "count  = 2" | when applied -> two buckets collide\n- [medium] infra/main.tf:2 | "count  = 2" | when applied twice -> the names clash')
  check('review: a second finding on the same line is a repeat, kept once', #rk == 1 and rk[1].note:find('two buckets collide', 1, true)
    and ro:find('(1 line dropped by code: repeated a line already reported (the more serious finding is kept))', 1, true) ~= nil, ro)
  ro, _, rk = RV('- [low] infra/main.tf:2 | "count  = 2" | when applied -> two buckets collide\n- [high] infra/main.tf:2 | "count  = 2" | when applied twice -> the names clash')
  check('review: ... and a more serious repeat replaces the first', #rk == 1 and rk[1].sev == 'high' and rk[1].note:find('names clash', 1, true) and ro:find('^%- %[high%]') ~= nil, ro)
  ro, _, rk = RV('- [high] infra/main.tf:2 | "count  = 2" | when applied -> two buckets collide\n- [high] infra/main.tf:2 | "count  = 2" | when applied -> two buckets collide', {
    verdict = function() return 'confirmed by x (line 2)' end })
  check('review: a dropped repeat leaves the tool tally', #rk == 1 and ro:find('(tool check: 1 confirmed)', 1, true) ~= nil, ro)
  -- The prompt wording of the live5 run (the narrower Correctness line and the "documented behaviour is
  -- intended" line were tried and rolled back: more misses live, no fewer false alarms).
  local std_user = rv.pass_messages('standards', { source = 'x', text = '+a = 1', omitted = {} }, { label = 'built-in', text = rv.DEFAULT_STANDARDS })[2].content
  check('prompt: the built-in Correctness standard is the live5 wording', rv.DEFAULT_STANDARDS:find(
    '- Correctness: the change does what it claims; empty input, missing values and errors are handled.', 1, true) ~= nil)
  check('prompt: no "documented behaviour is intended" rule in the standards pass', not std_user:find('Behaviour the change documents', 1, true), std_user)
  check('prompt: the rules name no particular error or value', not (std_user:find('Error%f[%W]') or std_user:find('%f[%a]nil%f[%A]') or std_user:find('%f[%a]None%f[%A]')), std_user)
  -- Escaped inner quote marks (JSON-style), common in HCL lines.
  local EP = rv.parse_diff('diff --git a/infra/main.tf b/infra/main.tf\n--- a/infra/main.tf\n+++ b/infra/main.tf\n@@ -9,0 +10,3 @@\n+output "log_group" {\n+  value = "/svc/${var.nmae}/logs"\n+}\n')
  ro, _, rk = rv.verify_findings('- [high] infra/main.tf:11 | "value = \\"/svc/${var.nmae}/logs\\"" | when planned -> fails: var.nmae is not declared', EP, {})
  check('review: escaped quote marks in a quote are read as quote marks', #rk == 1 and rk[1].quote == 'value = "/svc/${var.nmae}/logs"' and vim.deep_equal(rk[1].lines, { 11 }), { ro, rk })
  check('review: the spec pass reads them too', rv.quote_in('value = \\"/svc/${var.nmae}/logs\\"', rv.diff_body('+  value = "/svc/${var.nmae}/logs"')))
  -- An undeclared name in Terraform is for validate to check, not dropped as an "import" finding.
  for _, note in ipairs({ 'when planned -> fails: var.nmae is not defined', 'when planned -> plan fails with an undefined variable var.nmae' }) do
    ro, _, rk = rv.verify_findings('- [high] infra/main.tf:11 | `value = "/svc/${var.nmae}/logs"` | ' .. note, EP, {})
    check('review: a Terraform finding about an undefined name is kept: ' .. note, #rk == 1, ro)
  end
  ro = rv.verify_findings('- [high] app/x.py:4 | "return helper(value)" | when called -> helper is not defined',
    rv.parse_diff('diff --git a/app/x.py b/app/x.py\n--- a/app/x.py\n+++ b/app/x.py\n@@ -3,0 +4 @@\n+    return helper(value)\n'), {})
  check('review: in a partly shown Python file it is still dropped', ro:find('about imports or names defined outside', 1, true) ~= nil, ro)
  local BP = rv.parse_diff('diff --git a/x b/y.tf b/x b/y.tf\n--- a/x b/y.tf\n+++ b/x b/y.tf\n@@ -0,0 +1 @@\n+a = 1\n')
  check('review: a path with " b/" in it comes from the +++ line', BP.files[1].path == 'x b/y.tf', BP.files[1].path)
  local NP = rv.parse_diff('diff --git a/n.sh b/n.sh\nnew file\n--- /dev/null\n+++ b/n.sh\n+#!/bin/bash\n+rm -rf "$tmp"\n\n')
  check('review: a new file without @@ is numbered from 1', NP.files[1].hunks[1].new[2].n == 2 and NP.files[1].hunks[1].new[2].changed, NP.files[1].hunks[1].new)
  check('review: "-> use of ..." and "-> change of ..." are results, "-> use a guard" a fix', rv.failing_condition('when x is unset -> use of an undefined value crashes the plan') ~= nil
    and rv.failing_condition('when applied -> change of bucket name destroys data') ~= nil and rv.failing_condition('when x is unset -> use a guard') == nil)
  -- A multi-line quote: a tool's defect on a line the finding is not about is "flagged", not "confirmed".
  local TWO = { ['two.sh'] = { abs = '/nonexistent/two.sh', ran = { 'shellcheck' }, whole = {}, skipped = {},
    issues = { { line = 2, msg = 'shellcheck SC2154 (warning): src is referenced but not assigned.', text = 'src is referenced but not assigned.' } } } }
  check('review: a defect about src does not confirm a finding about count', rv.tool_verdict({ file = 'two.sh', lines = { 2, 3 }, cond = C('when count is 0', 'the loop never runs') }, TWO):find('^flagged by shellcheck SC2154') ~= nil)
  check('review: it confirms a finding that names src', rv.tool_verdict({ file = 'two.sh', lines = { 2, 3 }, cond = C('when src is unset', 'cp copies nothing') }, TWO):find('^confirmed by shellcheck SC2154') ~= nil)
  check('review: a defect on a context line of the quote is not counted', rv.tool_verdict({ file = 'two.sh', lines = { 3 }, cond = C('when src is unset', 'cp copies nothing') }, TWO) == 'not reproduced: shellcheck reports nothing on these lines')

  -- The seeded set (tests/review_seeds.lua, measured by tests/review-precision.sh): sound by itself.
  local seeds = dofile(HERE .. '/review_seeds.lua')
  local ids, langs, nk = {}, {}, { correct = 0, buggy = 0 }
  for _, c in ipairs(seeds.cases) do
    check('seed ' .. c.id .. ': unique id and a known kind', not ids[c.id] and nk[c.kind] ~= nil, c.kind)
    ids[c.id] = true
    langs[c.lang] = true
    nk[c.kind] = (nk[c.kind] or 0) + 1
    if c.kind == 'correct' then
      check('seed ' .. c.id .. ': a correct case expects no findings', c.ideal == 'No findings.' and c.bug == nil)
    else
      local text, base = c.change[c.bug_file] or '', (c.base or {})[c.bug_file] or ''
      for _, b in ipairs(c.bug or {}) do
        check('seed ' .. c.id .. ': bug line in the change, not in the base', rv.quote_in(b, text) and not rv.quote_in(b, base), b)
      end
      local ev = rv.evidence(text)
      local _, _, k = rv.verify_findings(c.ideal, ev, {}, { files = { [c.bug_file] = ev } })
      check('seed ' .. c.id .. ': its ideal finding passes code\'s checks and hits the bug', #k == 1 and seeds.hits_bug(c, k[1].quote) and k[1].file == c.bug_file, k)
    end
  end
  check('seeds: at least 8 correct and 8 buggy, in Terraform, shell, Python and Lua', nk.correct >= 8 and nk.buggy >= 8 and langs.terraform and langs.shell and langs.python and langs.lua, { nk, langs })
  -- Scoring.
  local cc = seeds.cases[1]
  local bc = vim.iter(seeds.cases):find(function(c) return c.id == 'sh-unquoted-rm' end)
  local s1 = seeds.score(cc, { kept = { standards = {} }, raw = { standards = 'No findings.' } })
  local s2 = seeds.score(cc, { kept = { standards = { { quote = 'output "env" {', verdict = 'not reproduced: x' } } }, raw = { standards = '- [high] a | "b" | c\n- [low] d' } })
  local s3 = seeds.score(bc, { kept = { standards = { { quote = 'rm -rf $BUILD_DIR/*', file = 'scripts/clean.sh', verdict = 'confirmed by shellcheck' },
    { quote = 'echo "cleaning"', file = 'scripts/clean.sh' } } }, raw = { standards = '- [high] scripts/clean.sh:4 | "rm -rf $BUILD_DIR/*" | x' } })
  local s4 = seeds.score(bc, { kept = { standards = { { quote = 'rm -rf $BUILD_DIR/*', file = 'other.sh' } } }, raw = { standards = 'No findings.' } })
  local s5 = seeds.score(bc, { error = 'boom' })
  check('score: correct with no findings is fine', s1.false_alarm == false and s1.raw_false_alarm == false)
  check('score: correct with a kept finding is a false alarm, whatever its verdict; raw counted', s2.false_alarm and s2.raw_false_alarm and s2.raw == 2 and s2.unrefuted == nil, s2)
  check('score: buggy hit, its verdict, and an extra finding', s3.hit and s3.extra == 1 and s3.raw_hit and (s3.hit_verdict or ''):find('^confirmed'), s3)
  check('score: the right line in the wrong file is not a hit', s4.hit == false and s4.extra == 1 and s4.raw_hit == false, s4)
  local tt = seeds.summarize({ s1, s2, s3, s4, s5 })
  check('summarize: rates after and before code\'s checks', tt.correct == 2 and tt.fa == 1 and tt.fa_rate == 50 and tt.raw_fa_rate == 50 and tt.buggy == 2
    and tt.miss == 1 and tt.miss_rate == 50 and tt.raw_miss == 1 and tt.errors == 1 and tt.extra == 2, tt)
  check('summarize: verdicts split between false alarms and hits ("not reproduced" clears nothing)', vim.deep_equal(tt.fa_verdicts, { ['not reproduced'] = 1 })
    and vim.deep_equal(tt.hit_verdicts, { confirmed = 1 }) and tt.unrefuted_fa == nil, tt)
  check('summarize: precision = findings about a bug / all kept (false alarms and extras count against)', tt.findings == 4 and tt.hit_findings == 1 and tt.precision == 25, tt)
  local s6 = seeds.score(cc, { kept = { standards = { { quote = 'output "env" {', verdict = 'not checkable: only terraform fmt ran, which checks syntax only; not run: '
    .. 'terraform validate: the directory needs `terraform init` (Missing required provider); tflint: tflint did not run: Failed to initialize plugins; Unrecognized remote plugin message:' } } },
    raw = { standards = '- [high] a | "b" | c' } })
  local t6 = seeds.summarize({ s6 })
  check('summarize: a tool that failed to run is told apart from "not checkable"', vim.deep_equal(t6.fa_verdicts, { ['not checkable (tool failed)'] = 1 })
    and t6.tool_failures.tflint and t6.tool_failures.tflint.n == 1 and t6.tool_failures.tflint.why == 'Failed to initialize plugins' and t6.tool_failures.validate == nil, t6)
  check('summarize: no checker, or a directory that needs init, is plain "not checkable"', seeds.verdict_label('not checkable: no checker for this file type') == 'not checkable'
    and seeds.verdict_label('not checkable: only terraform fmt ran, which checks syntax only; not run: terraform validate: the directory needs `terraform init`') == 'not checkable')
  -- Two cases end to end through /review with the fake server (no tools): scored as expected.
  for _, id in ipairs({ 'py-average-ok', 'py-first-n' }) do
    local c = vim.iter(seeds.cases):find(function(x) return x.id == id end)
    local sdir = seeds.materialize(c)
    local cd = rv.collect_diff(sdir)
    check('seed ' .. id .. ': materialized as uncommitted changes', cd.source == 'uncommitted changes' and cd.text:find(next(c.change), 1, true) ~= nil, cd.source)
    wf(reply_file, c.ideal)
    vim.cmd.cd(vim.fn.fnameescape(sdir))
    local sres = run_review({ test_cmd = false, open_chat = false, tool_checks = false })
    vim.cmd.cd(vim.fn.fnameescape(root))
    local sc = seeds.score(c, sres)
    check('seed ' .. id .. ': scored end to end', not sc.error and (c.kind == 'correct' and sc.false_alarm == false or sc.hit == true), sc)
    vim.fn.delete(sdir, 'rf')
  end
  check('seeds: back in the test repo', vim.fn.getcwd() == root, vim.fn.getcwd())
  wf(reply_file, '- [high] a.py:2 | "return a + b + 0" | when b is None -> adds without checking None and raises TypeError')

  -- 6b. (review) Each pass fits slot 1's reserve by tokens: docs shortened first, then the diff by whole
  -- files and hunks (most changed lines kept), never mid-line, and what is left out is said.
  local slots = require('local_ai.lib.slots')
  local BUDGET = rv.pass_budget()
  check('budget: slot 1 reserve less margin and reply', BUDGET == slots.SIDE_TOKENS - rv.SIDE_MARGIN_TOKENS - rv.MAX_REPLY_TOKENS, BUDGET)
  local function hunk_text(path, start, n)
    local l = { string.format('@@ -%d,2 +%d,%d @@', start, start, n + 2), ' context ' .. path .. ' ' .. start }
    for i = 1, n do table.insert(l, '+  ' .. path .. '_' .. start .. '_' .. i .. ' = "' .. string.rep('v', 70) .. '"') end
    table.insert(l, ' end ' .. path .. ' ' .. start)
    return table.concat(l, '\n')
  end
  local function file_text(path, hunks, per)
    local p = { 'diff --git a/' .. path .. ' b/' .. path, 'index 1111111..2222222 100644', '--- a/' .. path, '+++ b/' .. path }
    for h = 1, hunks do table.insert(p, hunk_text(path, h * 100, per)) end
    return table.concat(p, '\n')
  end
  local spec_files = { { 'f1.tf', 12, 14 }, { 'f2.tf', 10, 12 }, { 'f3.sh', 8, 10 }, { 'f4.py', 6, 8 }, { 'f5.py', 4, 6 }, { 'f6.md', 2, 4 } }
  local fparts = {}
  for _, s in ipairs(spec_files) do table.insert(fparts, file_text(s[1], s[2], s[3])) end
  local big_text = table.concat(fparts, '\n')
  while #big_text < rv.DIFF_CHARS and #big_text < 48000 do big_text = big_text .. '\n' .. file_text('pad' .. #big_text .. '.txt', 1, 1) end
  local orig_lines = {}
  for _, l in ipairs(vim.split(big_text, '\n', { plain = true })) do orig_lines[l] = true end
  local function all_whole_lines(t)
    for _, l in ipairs(vim.split(t, '\n', { plain = true })) do if not orig_lines[l] then return false, l end end
    return true
  end
  local big = { source = 'uncommitted changes', text = big_text, omitted = {}, files = {} }
  local function doc_part(name)
    local l = { '### ' .. name }
    while #table.concat(l, '\n') < 5000 - 60 do table.insert(l, '- ' .. name .. ' requirement ' .. #l .. ': ' .. string.rep('w', 40)) end
    return table.concat(l, '\n')
  end
  local dparts = { doc_part('.ai/specs/a.md'), doc_part('.ai/tickets/001-b.md'), doc_part('.ai/specs/c.md') }
  local docs3 = { label = 'a + b + c', text = table.concat(dparts, '\n\n'), parts = dparts, items = { { id = '1', text = 'Do a' }, { id = '2', text = 'Do b' } } }
  local fit = rv.fit_pass('spec', big, docs3)
  print(string.format('info review budget: %d-char diff + 3 x %d-char docs: ~%d prompt tokens before, ~%d after (budget %d; + %d reply = %d of slot 1\'s %d)',
    #big_text, #dparts[1], fit.before, fit.after, BUDGET, rv.MAX_REPLY_TOKENS, fit.after + rv.MAX_REPLY_TOKENS, slots.SIDE_TOKENS))
  check('budget: a 48,000-char diff and three 5,000-char docs were over slot 1', #big_text >= 48000 and fit.before > BUDGET, { #big_text, fit.before })
  check('budget: ... and fit under SIDE_TOKENS - margin, reply included', fit.after <= BUDGET and rv.messages_tokens(fit.messages) == fit.after
    and fit.after + rv.MAX_REPLY_TOKENS <= slots.SIDE_TOKENS - rv.SIDE_MARGIN_TOKENS, { fit.after, BUDGET })
  local fnote = rv.fit_note(fit) or ''
  check('budget: the omission note says what was left out', fnote:find('^not reviewed: ') and fnote:find('changed line', 1, true)
    and fnote:find('run /review on a narrower range', 1, true) and fnote:find('shortened to fit: .ai/specs/a.md (', 1, true), fnote)
  check('budget: the model is told what it does not see', fit.messages[2].content:find('(Not shown, to fit the request: ', 1, true) ~= nil)
  local min_doc = math.huge
  for _, p in ipairs(fit.doc.parts) do min_doc = math.min(min_doc, #p) end
  check('budget: docs are shortened, not dropped (each keeps its first ~1,500 chars, whole lines)', fit.docs_cut ~= nil and min_doc >= rv.DOC_FLOOR_CHARS - 100
    and fit.doc.parts[1]:sub(1, 300) == dparts[1]:sub(1, 300) and fit.doc.parts[1]:find('more line(s) left out to fit the request]', 1, true), min_doc)
  local whole_ok, bad_line = all_whole_lines(fit.diff.text)
  check('budget: the diff is cut between lines only', whole_ok, bad_line)
  check('budget: the file with the most changed lines is kept whole', fit.diff.text:find(file_text('f1.tf', 12, 14), 1, true) ~= nil)
  check('budget: kept + left-out changed lines = all changed lines', fit.fd and rv.changed_lines(fit.diff.text) + fit.fd.left_lines == rv.changed_lines(big_text),
    fit.fd and { rv.changed_lines(fit.diff.text), fit.fd.left_lines, rv.changed_lines(big_text) })
  check('budget: the cut uses most of the room (>= 90% of the budget by the estimate)', fit.after >= 0.9 * BUDGET, { fit.after, BUDGET })
  do
    -- The budget probe of review-precision.sh: five new Terraform files, one hunk each, ~50k chars in all.
    local pfiles = {}
    for f = 1, 5 do
      local l = { 'diff --git a/infra/buckets' .. f .. '.tf b/infra/buckets' .. f .. '.tf', 'new file', '--- /dev/null', '+++ b/infra/buckets' .. f .. '.tf' }
      for r = 1, 80 do
        local n = (f - 1) * 80 + r
        for line in (string.format('resource "aws_s3_bucket" "b%d" {\n  bucket = "example-bucket-%d"\n  tags = {\n    Name = "bucket %d"\n    Env  = var.env\n  }\n}\n', n, n, n)):gmatch('[^\n]*\n') do
          table.insert(l, '+' .. line:sub(1, -2))
        end
      end
      table.insert(pfiles, table.concat(l, '\n'))
    end
    local probe_diff = { source = 'uncommitted changes', text = table.concat(pfiles, '\n'), omitted = {} }
    local pfit = rv.fit_pass('standards', probe_diff, { label = 'built-in', text = rv.DEFAULT_STANDARDS })
    print(string.format('info review budget probe: %d-char diff: ~%d estimated tokens before, ~%d after (budget %d)', #probe_diff.text, pfit.before, pfit.after, BUDGET))
    check('budget: the probe (~50k chars of new Terraform files) is cut to within the budget by the estimate', #probe_diff.text >= 45000 and pfit.before > BUDGET
      and pfit.after <= BUDGET and rv.messages_tokens(pfit.messages) == pfit.after, { #probe_diff.text, pfit.before, pfit.after })
    check('budget: ... and uses most of it (>= 90%), cut between lines only', pfit.after >= 0.9 * BUDGET and pfit.fd ~= nil
      and (function()
        local orig = {}
        for _, l in ipairs(vim.split(probe_diff.text, '\n', { plain = true })) do orig[l] = true end
        for _, l in ipairs(vim.split(pfit.diff.text, '\n', { plain = true })) do if not orig[l] then return false end end
        return true
      end)(), { pfit.after, pfit.fd and pfit.fd.partial })
    -- Real tokens: the estimate is never below the real count on any measured sample (tests/token_fixtures.lua,
    -- with the /review prompts and the probe), so real <= estimate / (lowest estimate/real ratio) <= the budget.
    local tk = require('local_ai.lib.tokens')
    local FKEYS = { 'word', 'long_letter', 'upper', 'digit', 'punct_run', 'space_run', 'newline_run', 'tab', 'non_ascii', 'astral', 'control', 'space_wrap', 'blob_char', 'hex_char', 'tab_extra' }
    local r_min, n_fx = math.huge, 0
    for _, fx in ipairs(dofile(HERE .. '/token_fixtures.lua')) do
      local f = {}
      for i, k in ipairs(FKEYS) do f[k] = fx[5][i] end
      r_min, n_fx = math.min(r_min, tk.from_features(f) / fx[3]), n_fx + 1
    end
    check(('budget: on the %d measured samples the estimate is never below the real count'):format(n_fx), n_fx > 0 and r_min >= 1.0, r_min)
    check('budget: so no cut prompt can exceed 17,980 real tokens (the 48k case, the probe)', fit.after / r_min <= BUDGET and pfit.after / r_min <= BUDGET
      and BUDGET <= 17980, { r_min = r_min, big = fit.after, probe = pfit.after })
  end
  local sfit = rv.fit_pass('standards', big, { label = '.ai/standards.md', text = doc_part('standards') })
  check('budget: the standards pass fits too', sfit.after <= BUDGET and sfit.left_out ~= nil, { sfit.before, sfit.after })
  -- A small diff is sent as it is.
  local small = { source = 'x', text = '+a = 1', omitted = {} }
  local sdoc = { label = 'built-in', text = rv.DEFAULT_STANDARDS }
  local small_fit = rv.fit_pass('standards', small, sdoc)
  check('budget: a small diff is untouched', vim.deep_equal(small_fit.messages, rv.pass_messages('standards', small, sdoc)) and small_fit.before == small_fit.after
    and rv.fit_note(small_fit) == nil and small_fit.docs_cut == nil)
  -- One huge file: cut by hunks, each kept hunk whole, line numbers intact.
  local huge = file_text('big.tf', 60, 10)
  local fd = rv.fit_diff(huge, 20000)
  local orig_hunks = {}
  for _, h in ipairs(rv.split_diff(huge)[1].hunks) do orig_hunks[table.concat(h, '\n')] = true end
  local kept_hunks = rv.split_diff(fd.text)[1].hunks
  local hunks_whole = #kept_hunks > 0
  for _, h in ipairs(kept_hunks) do hunks_whole = hunks_whole and orig_hunks[table.concat(h, '\n')] == true end
  check('budget: one huge file is cut by whole hunks', #fd.text <= 20000 and hunks_whole and #kept_hunks < 60 and fd.partial[1]
    and fd.partial[1].of == 60 and fd.partial[1].hunks == 60 - #kept_hunks and fd.partial[1].lines == 10 * (60 - #kept_hunks), { #fd.text, #kept_hunks, fd.partial })
  check('budget: its note names the hunks left out', (rv.left_out_note({ omitted = {} }, fd) or ''):find((60 - #kept_hunks) .. ' of 60 hunk(s) of big.tf (', 1, true) ~= nil,
    rv.left_out_note({ omitted = {} }, fd))
  -- One hunk bigger than the room (a new file shown without @@): cut at a line end, never mid-line.
  local nf = { 'diff --git a/new.txt b/new.txt', 'new file', '--- /dev/null', '+++ b/new.txt' }
  for i = 1, 400 do table.insert(nf, '+line ' .. i .. ' ' .. string.rep('z', 30)) end
  local nf_text = table.concat(nf, '\n')
  local fd1 = rv.fit_diff(nf_text, 3000)
  local nf_lines = {}
  for _, l in ipairs(nf) do nf_lines[l] = true end
  local nf_whole = true
  for _, l in ipairs(vim.split(fd1.text, '\n', { plain = true })) do nf_whole = nf_whole and nf_lines[l] == true end
  check('budget: one oversized hunk is cut at a line end', #fd1.text <= 3000 and #fd1.text > 2000 and nf_whole and fd1.partial[1] and fd1.partial[1].cut
    and (rv.left_out_note({ omitted = {} }, fd1) or ''):find('the end of 1 hunk of new.txt', 1, true), { #fd1.text, fd1.partial })
  -- Big new files (one hunk each, none fits whole beside the others): the room left is filled with
  -- the next file's lines, up to a line end, instead of being wasted.
  local eq = {}
  for f = 1, 3 do
    local l = { 'diff --git a/e' .. f .. '.tf b/e' .. f .. '.tf', 'new file', '--- /dev/null', '+++ b/e' .. f .. '.tf' }
    for i = 1, 250 do table.insert(l, '+e' .. f .. '_' .. i .. ' = "' .. string.rep('k', 70) .. '"') end
    table.insert(eq, table.concat(l, '\n'))
  end
  local eq_text = table.concat(eq, '\n')
  local fde = rv.fit_diff(eq_text, 30000)
  check('budget: the room left beside whole files is filled up to a line end', #fde.text > 0.9 * 30000 and #fde.text <= 30000
    and #fde.partial == 1 and fde.partial[1].cut and #fde.left_files == 1
    and rv.changed_lines(fde.text) + fde.left_lines == rv.changed_lines(eq_text), { #fde.text, fde.partial, fde.left_files })
  check('budget: split_diff gives the text back unchanged', (function()
    local out = {}
    for _, f in ipairs(rv.split_diff(big_text)) do vim.list_extend(out, f.head); for _, h in ipairs(f.hunks) do vim.list_extend(out, h) end end
    return table.concat(out, '\n') == big_text
  end)())
  -- End to end: the fake server receives a request under the budget; report and chat say what was left out.
  local bdir = vim.fn.tempname()
  vim.fn.mkdir(bdir .. '/.ai', 'p')
  sh('cd ' .. vim.fn.shellescape(bdir) .. ' && git init -q && ' .. G .. 'commit --allow-empty -qm init')
  wf(bdir .. '/.ai/standards.md', doc_part('standards'))
  for i = 1, 6 do
    local l = {}
    for j = 1, 80 + i * 20 do table.insert(l, 'value_' .. i .. '_' .. j .. ' = "' .. string.rep('q', 60) .. '"') end
    wf(bdir .. '/m' .. i .. '.tf', table.concat(l, '\n') .. '\n')
  end
  vim.cmd.cd(vim.fn.fnameescape(bdir))
  local bres, breqs = run_review({ test_cmd = false, tool_checks = false })
  vim.cmd.cd(vim.fn.fnameescape(root))
  local breq = breqs[1]
  -- Re-estimated from the bytes the server received (lib/tokens.lua's estimate, ~1.1x the real count).
  local raw_est = breq and rv.messages_tokens(breq.messages) or math.huge
  check('budget: the request the server gets is under the budget (re-estimated from what it received)', breq and raw_est <= BUDGET and breq.max_tokens == rv.MAX_REPLY_TOKENS
    and raw_est + breq.max_tokens <= slots.SIDE_TOKENS - rv.SIDE_MARGIN_TOKENS, { raw_est, BUDGET })
  local brep = bres.id and rd(bdir .. '/.ai/reviews/' .. bres.id .. '-standards.md') or ''
  check('budget: the report says what was not reviewed', brep:find('Not reviewed / shortened: not reviewed: ', 1, true) and brep:find('Request: ~%d+ tokens estimated, budget ' .. BUDGET .. ' %(slot 1%), cut from ~%d+'), brep:sub(1, 600))
  local bshown = bres.chat and table.concat(vim.api.nvim_buf_get_lines(bres.chat.bufnr, 0, -1, false), '\n') or ''
  check('budget: the follow-up chat says what was not reviewed', bshown:find('standards pass: not reviewed: ', 1, true) ~= nil
    and bshown:find('run /review on a narrower range', 1, true) ~= nil, bshown:sub(1, 600))
  check('budget: the most-changed new file is in the request, the least is not', user_of(breq):find('+value_6_1 = ', 1, true) ~= nil
    and user_of(breq):find('+value_1_1 = ', 1, true) == nil)
  vim.fn.delete(bdir, 'rf')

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
