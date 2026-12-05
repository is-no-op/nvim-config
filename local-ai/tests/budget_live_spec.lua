-- Live token budget of each skill's FIRST request, and of each /review pass, measured on the real
-- llama-server with realistic project files. Each request is captured exactly as the skill sends
-- it (through tests/fake_llama.py), then sent to the real server with max_tokens=1 to read its
-- prompt_tokens. Run via `tests/run.sh --live` (throwaway git repo on branch feat/foo).
local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local REAL = 'http://127.0.0.1:' .. (vim.env.NVIM_LOCAL_PORT or '8484') .. '/v1/chat/completions'
-- Ceilings (tokens), set from the first measurement (2026-11-28, realistic plan/spec/ticket):
--   read-only skills 3.6-3.7k -> 4000 (the plan's ~4k first-request budget);
--   /to-tickets (carries the spec text) 3.9k, /implement (agent tools + ticket) 4.2k and /to-spec (carries the
--   /grill record, since 3.2) -> 4500;
--   /review passes at the 24k-character diff cap 7.5-7.9k -> 11000 (+1000 reply, inside 16k).
-- 2026-12-02: diff cap doubled to 48k characters for Gemma 4 12B (the side slot's 20,480-token share) -> review 19000 (re-measure with --live).
-- 4.1 (2026-11-29): /implement now carries its ticket (with the spec's examples; capped at 1,500
--   characters), which the model used to read with a tool call: 4.45k with a realistic ticket -> its
--   own ceiling of 5000 (a ticket at the cap adds ~200). /to-spec 4.0k, /to-tickets 4.0k.
-- 2026-12-03 (Gemma 4 12B, --live): read-only skills 4.10-4.17k (7 tools), /to-spec and /to-tickets
--   4.47-4.48k, /implement 4.42k (12 tools), /retro 2.1k -> read_only 4500, document 5000 (~8-10% over
--   what was measured; the chat's 53,248-token share makes a ~4k opening prompt no longer tight).
--   /review is now measured through fit_pass, the cut /review itself sends: the uncut prompt for this
--   110k-character diff was ~42k tokens, which no pass ever sends.
local CEILING = { read_only = 4500, document = 5000, implement = 5000, review = 19000 }

local results = { mech = { 0, 0 } }
local function check(name, cond, extra)
  local r = results.mech
  r[cond and 1 or 2] = r[cond and 1 or 2] + 1
  print(string.format('%s MECH  %s %s', cond and 'ok  ' or 'FAIL', name, (not cond and extra ~= nil) and vim.inspect(extra) or ''))
end
local function info(s) print('info ' .. s) end
vim.notify = function() end
local function rd(p) local f = io.open(p); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function wf(p, s) vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p'); local f = io.open(p, 'w'); f:write(s); f:close() end
local root = vim.fn.getcwd()

-- Realistic project files (sizes like a real feature: a 6-step plan with a handoff, a spec, a ticket).
wf(root .. '/.ai/plans/feat-foo.md', table.concat({
  '# Plan: Inventory CSV export and stock value', '', '## Goal',
  'Let store managers export the inventory to CSV safely (names with commas and quotes) and see the total stock value in the table footer, without breaking the existing low-stock report.', '',
  '## Active Decisions', '- Use the csv module for quoting; no hand-built CSV.', '- Round money to 2 decimals at display time only.',
  '- Keep render_table() output stable except for the new footer line.', '- Tests go in tests/test_store.py next to the existing ones.', '',
  '## Checklist',
  '- [x] **1** 001-negative-stock: Inventory.remove() raises InsufficientStock instead of going negative',
  '- [x] **2** 002-total-value: Inventory.total_value() sums quantity x unit_price, rounded to 2 decimals',
  '- [ ] **3** 003-table-footer: render_table() ends with a "Total value: <amount>" footer line',
  '- [ ] **4** 004-csv-quoting: to_csv() uses the csv module so names with commas/quotes round-trip',
  '- [ ] **5** 005-csv-header: to_csv() keeps the existing header row and \\n line endings',
  '- [ ] **6** 006-docs: README describes the export and the footer', '',
  '## Current Status', '- **Active step:** 3 003-table-footer: render_table() ends with a "Total value: <amount>" footer line',
  '- **Latest Handoff:** Done: total_value() in inventory/store.py with tests test_total_value and test_total_value_empty (both pass). Files: inventory/store.py, tests/test_store.py. Next: add the footer line in render_table() (inventory/report.py) and a test that the last line is "Total value: 225.60" for sample().',
  '- **Facts (auto, 2026-11-28 12:00):** Files changed: inventory/store.py, tests/test_store.py. Commands: `python3 -m unittest -q` ok. Steps marked in this chat: 2 002-total-value. Last request: "Do ticket 002.". Tests: `python3 -m unittest -q` passing (OK).', '',
}, '\n'))
wf(root .. '/.ai/specs/inventory-export.md', table.concat({
  '# Spec: Inventory export and stock value', '', '## Problem',
  'Managers copy the inventory into spreadsheets by hand; names with commas or quotes break the current CSV. They also cannot see the total stock value.', '',
  '## Behaviour', '1. Inventory.total_value() returns the sum of quantity x unit_price over all items, rounded to 2 decimals; 0.00 for an empty inventory.',
  '2. render_table() ends with a line "Total value: <amount>" with exactly 2 decimals.', '3. to_csv() quotes fields with the csv module; a name like Bolt, M6 "zinc" round-trips through csv.reader.',
  '4. to_csv() keeps the header row sku,name,category,quantity,unit_price and uses \\n line endings.', '5. Existing behaviour (low-stock marks, sorting) is unchanged.', '',
  '## Examples',
  '- 1: sample() (8 items) → total_value() == 225.60; an empty inventory → 0.00',
  '- 2: render_table(sample()) → last line "Total value: 225.60"',
  '- 3: an item named Bolt, M6 "zinc" → csv.reader reads back the same name',
  '- 4: to_csv(sample()) → first line "sku,name,category,quantity,unit_price", lines end with \\n',
  '- 5: render_table(sample()) → low-stock rows still marked with *, rows sorted by SKU', '',
  '## Test seams', '- Inventory.total_value() and render_table() called directly with sample().', '- to_csv() output parsed with csv.reader in tests.', '',
  '## Out of scope', '- Currency symbols and locales.', '- Excel-specific formats.', '', '## Open questions', '- none', '',
}, '\n'))
wf(root .. '/.ai/tickets/003-table-footer.md', table.concat({
  '# 003: Table footer with total value', 'depends_on: [002]', 'spec: .ai/specs/inventory-export.md (items 2)', '', '## Goal',
  'render_table() ends with a "Total value: <amount>" line using Inventory.total_value(), formatted with exactly 2 decimals.', '',
  '## Acceptance', '- test_render_table_ends_with_total_value: the last line of render_table(sample()) is "Total value: 225.60".',
  '- test_render_table_total_value_empty: an empty inventory ends with "Total value: 0.00".', '- Existing tests in tests/test_store.py still pass.', '',
  'Examples from the spec (use these exact values in the tests):', '- Spec item 2: render_table(sample()) → last line "Total value: 225.60"', '',
  '## Files', '- inventory/report.py (render_table)', '- tests/test_store.py', '',
}, '\n'))
wf(root .. '/.ai/glossary.md', '- **SKU**: stock keeping unit, the item id\n- **Low stock**: quantity at or below reorder_level\n- **Stock value**: quantity x unit_price\n')
wf(root .. '/.ai/test-command', 'python3 -m unittest -q\n')
wf(root .. '/.ai/grill/feat-foo.md', '# Grill: inventory export\n\nAgreed with the user in /grill (2026-11-28 12:00):\n\n'
  .. string.rep('- **Q:** What should the export include?\n  **A:** Every item with sku, name, category, quantity and unit price; names with commas and quotes must round-trip; no Excel formats.\n', 6))

-- A diff at /review's size cap: several edited Python files.
local lines = {}
for i = 1, 160 do table.insert(lines, string.format('def helper_%03d(items):\n    """Return the total for batch %d."""\n    return sum(i.quantity * i.unit_price for i in items if i.batch == %d)\n', i, i, i)) end
local base = table.concat(lines, '\n')
for _, name in ipairs({ 'inventory/a.py', 'inventory/b.py', 'inventory/c.py' }) do wf(root .. '/' .. name, base) end
vim.fn.system('git add -A . ":(exclude).ai" && git -c user.email=t@e.invalid -c user.name=t commit -qm base')
for _, name in ipairs({ 'inventory/a.py', 'inventory/b.py', 'inventory/c.py' }) do wf(root .. '/' .. name, (base:gsub('return sum', 'return round(sum', 200):gsub('== (%d+)%)', '== %1), 2)'))) end

-- Fake server to capture the exact first requests.
local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
local port_file, reply_file, log_file = dir .. '/port', dir .. '/reply', dir .. '/requests.log'
wf(reply_file, 'OK')
local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
local FAKE = 'http://127.0.0.1:' .. rd(port_file)
vim.wait(5000, function() return package.loaded['codecompanion'] ~= nil end)
local cc = require('codecompanion')
vim.api.nvim_create_autocmd('User', { pattern = 'CodeCompanionChatCreated', callback = function(ev)
  local c = ev.data and cc.buf_get_chat(ev.data.bufnr)
  if c then c.adapter.env.url = FAKE end
end })
local function requests()
  local out = {}
  for line in (rd(log_file) or ''):gmatch('[^\n]+') do local ok, b = pcall(vim.json.decode, line); if ok then table.insert(out, b) end end
  return out
end
-- Count a request body's prompt tokens on the real server.
local function real_tokens(body)
  body = vim.deepcopy(body); body.stream = false; body.max_tokens = 1; body.stream_options = nil
  local tmp = vim.fn.tempname(); vim.fn.writefile({ vim.json.encode(body) }, tmp)
  local res = vim.system({ 'curl', '-sS', '--max-time', '600', '-H', 'Content-Type: application/json', '--data-binary', '@' .. tmp, REAL }, { text = true }):wait(620000)
  os.remove(tmp)
  local ok, data = pcall(vim.json.decode, res.stdout or '')
  return ok and type(data) == 'table' and data.usage and data.usage.prompt_tokens or nil
end

local ok, err = xpcall(function()
  for _, s in ipairs({
    { alias = 'ask-matt', kind = 'read_only' }, { alias = 'grill', kind = 'read_only' }, { alias = 'to-spec', kind = 'document' },
    { alias = 'to-tickets', kind = 'document', arg = '.ai/specs/inventory-export.md' }, { alias = 'retro', kind = 'read_only' },
    { alias = 'implement', kind = 'implement', arg = '.ai/tickets/003-table-footer.md' },
  }) do
    local n = #requests()
    vim.cmd('CodeCompanion /' .. s.alias .. (s.arg and (' ' .. s.arg) or ''))
    vim.wait(10000, function() return #requests() > n end, 50)
    local body = requests()[n + 1]
    local t = body and real_tokens(body)
    info(string.format('/%s first request: %s tokens (%d tools)', s.alias, tostring(t), body and #(body.tools or {}) or 0))
    check(string.format('/%s first request within %d tokens', s.alias, CEILING[s.kind]), t ~= nil and t <= CEILING[s.kind], t)
  end
  -- /review passes at the diff cap, with the realistic spec and ticket
  local rv, slots = require('local_ai.lib.review'), require('local_ai.lib.slots')
  local diff = rv.collect_diff(root)
  info(string.format('/review diff: %d chars, %d files shown, %d left out', #diff.text, #diff.files, #diff.omitted))
  local spec = rv.find_spec(root)
  -- 4.4: the spec pass also carries the last test run (worst case: several failing names).
  if spec then
    spec.tests = '`python3 -m unittest -q` failing (FAILED (failures=6)); failing: test_render_empty (tests.test_report.ReportTests.test_render_empty), '
      .. 'test_render_table (tests.test_report.ReportTests.test_render_table), test_sorted (tests.test_store.StoreTests.test_sorted), '
      .. 'test_qty (tests.test_store.StoreTests.test_qty), test_zero (tests.test_store.StoreTests.test_zero), test_neg (tests.test_store.StoreTests.test_neg) and 2 more'
  end
  for _, kind in ipairs({ 'standards', 'spec' }) do
    local doc = kind == 'standards' and { label = 'built-in', text = rv.DEFAULT_STANDARDS } or spec
    local _, model = require('local_ai.lib.llm_request').endpoint(nil)
    -- The messages /review sends: fit_pass cuts docs, then the diff, to the side slot's budget.
    local fit = rv.fit_pass(kind, diff, doc)
    local t = real_tokens({ model = model, messages = fit.messages })
    info(string.format('/review %s pass: %s tokens (estimated ~%d before the cut, ~%d after; budget %d)', kind, tostring(t), fit.before, fit.after, fit.budget))
    check(string.format('/review %s pass within %d tokens (+%d reply)', kind, CEILING.review, rv.MAX_REPLY_TOKENS), t ~= nil and t <= CEILING.review, t)
    check(string.format('/review %s pass + reply fit the side slot (%d)', kind, slots.SIDE_TOKENS), t ~= nil and t + rv.MAX_REPLY_TOKENS <= slots.SIDE_TOKENS, t)
  end
end, debug.traceback)
if not ok then results.mech[2] = results.mech[2] + 1; print('FAIL MECH  script error: ' .. tostring(err)) end

pcall(function() srv:kill(15) end)
vim.fn.delete(dir, 'rf')
print(string.format('RESULT budget_live_spec: mechanics %d passed, %d failed', results.mech[1], results.mech[2]))
vim.cmd('cquit ' .. (results.mech[2] > 0 and 1 or 0))
