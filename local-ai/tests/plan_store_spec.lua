-- Deterministic tests for local_ai.lib.plan_store (no model, no server). Run via tests/run.sh,
-- which starts this in a throwaway git repo on branch feat/foo.
local ps = require('local_ai.lib.plan_store')
local cmd = ps.tool_def().cmds[1]
local pass, fail = 0, 0
local function check(name, cond, extra) if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra and vim.inspect(extra) or '') end end
local function rd(p) local f = io.open(p); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local root = vim.fn.getcwd()
local plan = root .. '/.ai/plans/feat-foo.md'
local function chat(msgs) return { chat = { bufnr = 1, messages = msgs or {} } } end

-- ---- plan location, branch names, sandbox ----
check('branch plan path', ps.get_plan_info().rel_plan_path == '.ai/plans/feat-foo.md', ps.get_plan_info().rel_plan_path)
for b, want in pairs({ ['feat/foo'] = 'feat-foo', ['ABC-1/me/x y'] = 'ABC-1-me-x-y', ['../evil'] = 'evil', [''] = 'plan' }) do
  check('sanitize ' .. b, ps.sanitize_branch(b) == want, ps.sanitize_branch(b))
end
check('sanitized names never contain a slash', not ps.sanitize_branch('a/../../b'):find('/'))
vim.fn.system({ 'git', 'checkout', '-q', '--detach' })
check('detached HEAD gets its own plan', ps.get_plan_info().rel_plan_path:match('^%.ai/plans/detached%-') ~= nil, ps.get_plan_info().rel_plan_path)
vim.fn.system({ 'git', 'checkout', '-q', 'feat/foo' })
local outside = vim.fn.tempname(); vim.fn.mkdir(outside, 'p'); vim.cmd.cd(outside)
check('outside git uses .ai/plan.md', ps.get_plan_info().rel_plan_path == '.ai/plan.md', ps.get_plan_info().rel_plan_path)
vim.cmd.cd(root)
check('looking up the plan creates nothing', vim.fn.isdirectory(root .. '/.ai') == 0)
for _, p in ipairs({ '../x.md', '.ai/../x.md', '/etc/passwd', '.ai/plans/../../x', '~/.ai/x', 'plans/x.md', '.ai' }) do
  local a = ps.resolve_sandboxed_path(root, p); check('sandbox denies ' .. p, a == nil)
end
check('sandbox allows .ai/specs/x.md', ps.resolve_sandboxed_path(root, '.ai/specs/x.md') ~= nil)
vim.fn.mkdir(root .. '/.ai/plans', 'p')
vim.uv.fs_symlink('/etc', root .. '/.ai/plans/evil')
check('sandbox denies symlink escape inside .ai', ps.resolve_sandboxed_path(root, '.ai/plans/evil/x.md') == nil)
os.remove(root .. '/.ai/plans/evil'); vim.fn.delete(root .. '/.ai', 'rf')

-- ---- update_plan tool ----
local GOOD = ps.PLAN_TEMPLATE:gsub('<Short Title>', 'Greet'):gsub('<1%-2 sentences>', 'CLI'):gsub('<First step>', 'write greet'):gsub('<Second step>', 'add tests')
local GOOD_X = GOOD:gsub('%- %[ %] %*%*1%*%*', '- [x] **1**')

local r = cmd(chat(), { mode = 'replace', content = 'just text' })
check('missing sections refused', r.status == 'error' and r.data:find('missing') and r.data:find('## Goal'), r)
check('nothing written', rd(plan) == nil)
r = cmd(chat(), { mode = 'replace', content = GOOD_X })
check('create with [x] and no evidence refused', r.status == 'error' and r.data:find('A new plan starts with every step [ ]', 1, true), r)
-- 4.6 (seen live in --session): scratch files created while planning are not a reason to start the plan with a step done.
local SCRATCH = { { role = 'llm', content = '', tools = { calls = { { id = 'c1', ['function'] = { name = 'create_file', arguments = '{"filepath":"run_test.py"}' } } } } },
  { role = 'tool', tools = { call_id = 'c1', id = 'c1', name = 'create_file' }, content = 'Created run_test.py' } }
r = cmd(chat(SCRATCH), { mode = 'replace', content = GOOD_X })
check('create with [x] refused even after the chat created files', r.status == 'error' and r.data:find('A new plan starts with every step [ ]', 1, true) and rd(plan) == nil, r)
r = cmd(chat({ { role = 'user', content = 'I already finished step 1 myself; make the plan.' } }), { mode = 'replace', content = GOOD_X })
check('create with [x] allowed when the user said it is done', r.status == 'success' and ps.checklist_items(rd(plan) or '')[1].checked, r)
os.remove(plan)
r = cmd(chat(), { mode = 'replace', path = '.ai/plans/default.md', content = GOOD })
check('wrong plan path redirected', r.status == 'success' and r.data:find('redirected'), r)
check('redirect wrote active plan', rd(plan) ~= nil)
check('default.md not created', vim.fn.filereadable(vim.fn.getcwd() .. '/.ai/plans/default.md') == 0)
r = cmd(chat(), { mode = 'replace', path = '.ai/plan.md', content = GOOD })
check('.ai/plan.md also redirected', r.status == 'success' and r.data:find('redirected'), r)
r = cmd(chat(), { mode = 'append', content = '- [ ] **3** extra' })
check('append on plan refused', r.status == 'error' and r.data:find('append'), r)
r = cmd(chat(), { mode = 'check_step', step_match = 'write greet' })
check('check_step without evidence refused', r.status == 'error', r)
check('plan unchanged after refusal', not rd(plan):find('%[x%]'))
r = cmd(chat(), { mode = 'check_step', handoff = 'Nothing finished yet; next: write greet.', active_step = '1' })
check('handoff-only update allowed', r.status == 'success', r)
check('handoff text saved', rd(plan):find('Nothing finished yet', 1, true) ~= nil)
r = cmd(chat(), { mode = 'check_step' })
check('check_step with nothing to do refused', r.status == 'error', r)
r = cmd(chat({ { role = 'user', content = "[Context Guard: manual handoff]\nMark it only if the user saying it is done" } }), { mode = 'check_step', step_match = 'write greet' })
check('Context Guard prompt is not evidence', r.status == 'error', r)
r = cmd(chat({ { role = 'user', content = 'greet is not done yet' } }), { mode = 'check_step', step_match = 'write greet' })
check('negated user message is not evidence', r.status == 'error', r)
r = cmd(chat({ { role = 'llm', content = '', tools = { calls = { { ['function'] = { name = 'read_file' } } } } } }), { mode = 'check_step', step_match = 'write greet' })
check('read-only tool is not evidence', r.status == 'error', r)
r = cmd(chat({ { role = 'llm', content = '', tools = { calls = { { ['function'] = { name = 'edit_file' } } } } } }), { mode = 'check_step', step_match = 'write greet' })
check('edit_file call is evidence', r.status == 'success' and r.data:find('%+1 completed'), r)
r = cmd(chat({ { role = 'user', content = 'Tests are finished and passing.' } }), { mode = 'check_step', step_match = 'add tests' })
check('user saying done is evidence', r.status == 'success', r)

-- ---- evidence must be finished work: commands need real changes; a failed last test blocks ----
-- Each call is { name, cmd-or-path, tool result }. Results use run_command's real output prefixes.
local saved_plan = rd(plan)
local next_buf = 7000
local function calls_chat(list, extra)
  local msgs = {}
  for i, c in ipairs(list) do
    local id = 'w' .. i
    local args = c[1] == 'run_command' and { cmd = c[2] } or { filepath = c[2] }
    table.insert(msgs, { role = 'llm', content = '', tools = { calls = { { id = id, ['function'] = { name = c[1], arguments = vim.json.encode(args) } } } } })
    if c[3] then table.insert(msgs, { role = 'tool', tools = { call_id = id, id = id, name = c[1] }, content = c[3] }) end
  end
  for _, m in ipairs(extra or {}) do table.insert(msgs, m) end
  next_buf = next_buf + 1 -- each case is its own chat, so the 3-failures cap doesn't carry over
  return { chat = { bufnr = next_buf, messages = msgs } }
end
local FAILED = 'There was an error running the `python3 -m unittest -v` command:\nFAILED (failures=1)'
local PASSED = 'Ran 3 tests in 0.001s\n\nOK'
local function wf(p, s) local f = io.open(p, 'w'); f:write(s); f:close() end
local function reset_plan() wf(plan, GOOD) end
local function first_unchecked() local u = ps.unchecked_steps(); return #u > 0 and u[1].number or nil end

reset_plan()
check('evidence tests start with step 1 unchecked', first_unchecked() == 1, ps.unchecked_steps())
r = cmd(calls_chat({ { 'run_command', 'python3 -m unittest -v', PASSED } }), { mode = 'check_step', step_match = '1' })
check('a command on a clean tree is not evidence (planning-only test run)', r.status == 'error' and r.data:find('no finished work'), r)
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'User rejected the changes for `greet.py`, with the reason ""' } }), { mode = 'check_step', step_match = '1' })
check('a rejected edit is not evidence', r.status == 'error' and r.data:find('no finished work'), r)
r = cmd(calls_chat({ { 'run_command', 'python3 -m unittest -v', 'The user rejected the execution of the `python3 -m unittest -v` command' } }), { mode = 'check_step', step_match = '1' })
check('a rejected command is not evidence', r.status == 'error', r)
wf(root .. '/greet.py', 'def greet(n): return n\n')
r = cmd(calls_chat({ { 'run_command', 'python3 -m unittest -v', PASSED } }), { mode = 'check_step', step_match = '1' })
check('a command plus working-tree changes is evidence', r.status == 'success', r)
reset_plan()
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'Edited greet.py' }, { 'run_command', 'python3 -m unittest -v', FAILED } }), { mode = 'check_step', step_match = '1' })
check('a failed last test blocks [x] even after an edit', r.status == 'error' and r.data:find('failed') and r.data:find('python3 -m unittest -v', 1, true), r)
check('plan unchanged after a failed-test refusal', first_unchecked() == 1, ps.unchecked_steps())
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'Edited greet.py' }, { 'run_command', 'python3 -m unittest -v', FAILED }, { 'run_command', 'python3 -m unittest -v', PASSED } }), { mode = 'check_step', step_match = '1' })
check('a later passing test run clears the block', r.status == 'success', r)
reset_plan()
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'Edited greet.py' }, { 'run_command', 'grep -n missing greet.py', 'There was an error running the `grep -n missing greet.py` command' } }), { mode = 'check_step', step_match = '1' })
check('a failing non-test command does not block', r.status == 'success', r)
reset_plan()
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'Edited greet.py' }, { 'run_command', 'pytest -q', 'There was an error running the `pytest -q` command' } }, { { role = 'user', content = 'The failing test is expected; step 1 is done.' } }), { mode = 'check_step', step_match = '1' })
check('the user saying done overrides a failed test', r.status == 'success', r)
reset_plan()
r = cmd(calls_chat({ { 'run_command', 'python3 -m unittest -v', FAILED }, { 'run_command', 'python3 -m unittest -v', 'The user rejected the execution of the `python3 -m unittest -v` command' } }), { mode = 'check_step', step_match = '1' })
check('a rejected rerun does not hide the earlier failure', r.status == 'error' and r.data:find('failed'), r)
os.remove(root .. '/greet.py')
for c, want in pairs({ ['python3 -m unittest -v'] = true, ['pytest -q'] = true, ['npm test'] = true, ['go test ./...'] = true,
  ['make check'] = true, ['bundle exec rspec'] = true, ['npx jest'] = true, ['tox -e py312'] = true,
  ['git checkout main'] = false, ['ls -la'] = false, ['grep -n foo bar.py'] = false, ['python3 greet.py'] = false }) do
  check('is_test_command ' .. c, ps._is_test_command(c) == want)
end

-- ---- in a project with tests, a code edit needs a passing test run after it ----
check('no test setup in the bare test repo', not ps._has_test_setup(root))
vim.fn.mkdir(root .. '/tests', 'p')
check('a tests/ folder counts as a test setup', ps._has_test_setup(root))
reset_plan()
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'Edited greet.py' } }), { mode = 'check_step', step_match = '1' })
check('code edit with no test run since is refused', r.status == 'error' and r.data:find('no test command has passed', 1, true), r)
r = cmd(calls_chat({ { 'run_command', 'python3 -m unittest -v', PASSED }, { 'edit_file', 'greet.py', 'Edited greet.py' } }), { mode = 'check_step', step_match = '1' })
check('code edit after the last passing run is refused', r.status == 'error' and r.data:find('after the last passing test run', 1, true), r)
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'Edited greet.py' }, { 'run_command', 'python3 -m unittest -v', PASSED } }), { mode = 'check_step', step_match = '1' })
check('passing test run after the last code edit is accepted', r.status == 'success', r)
reset_plan()
r = cmd(calls_chat({ { 'edit_file', 'README.md', 'Edited README.md' } }), { mode = 'check_step', step_match = '1' })
check('a docs-only edit needs no test run', r.status == 'success', r)
reset_plan()
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'Edited greet.py' } }, { { role = 'user', content = 'Step 1 is done, no tests needed.' } }), { mode = 'check_step', step_match = '1' })
check('the user saying done overrides the missing test run', r.status == 'success', r)
reset_plan()
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'User rejected the changes for `greet.py`, with the reason ""' }, { 'edit_file', 'README.md', 'Edited README.md' } }), { mode = 'check_step', step_match = '1' })
check('a rejected code edit does not need a test run', r.status == 'success', r)
-- ---- failures that were there before the first edit don't block [x] (seen live: a project's own
--      failing test blocked every step, though the new work passed its tests) ----
local function ran(out) return 'There was an error running the `python3 -m unittest -v` command:\n' .. out end
local OLD = ran('FAIL: test_old (tests.T.test_old)\n----\nRan 3 tests\n\nFAILED (failures=1)')
local NEW = ran('FAIL: test_old (tests.T.test_old)\nFAIL: test_new (tests.T.test_new)\n\nFAILED (failures=2)')
reset_plan()
r = cmd(calls_chat({ { 'run_command', 'python3 -m unittest -v', OLD }, { 'edit_file', 'greet.py', 'Edited greet.py' }, { 'run_command', 'python3 -m unittest -v', OLD } }), { mode = 'check_step', step_match = '1' })
check('a failure already there before the first edit does not block [x]', r.status == 'success', r)
reset_plan()
r = cmd(calls_chat({ { 'run_command', 'python3 -m unittest -v', OLD }, { 'edit_file', 'greet.py', 'Edited greet.py' }, { 'run_command', 'python3 -m unittest -v', NEW } }), { mode = 'check_step', step_match = '1' })
check('a new failure still blocks [x], and is named', r.status == 'error' and r.data:find('test_new', 1, true) and not r.data:find('test_old', 1, true), r)
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'Edited greet.py' }, { 'run_command', 'python3 -m unittest -v', OLD } }), { mode = 'check_step', step_match = '1' })
check('without a test run before the first edit, any failure blocks', r.status == 'error', r)
local fs, fn = ps._test_failures('FAIL: a (x)\nERROR: b (y)\nFAILED tests/t.py::c - boom\n--- FAIL: TestD (0.00s)\nnot ok 4 - e works\nFAILED (failures=1, errors=1)')
check('failure parser: unittest, pytest, go, TAP; not the summary line', fn == 5 and fs['a (x)'] and fs['b (y)'] and fs['tests/t.py::c'] and fs.TestD and fs['e works'], fs)
local fq = ps._test_failures('FAIL: test_empty (tests.test_a.T.test_empty)\nFAIL: test_empty (tests.test_b.T.test_empty)\nFAIL: bare')
check('failure parser: unittest names keep their module (same method name in two files)', fq['test_empty (tests.test_a.T.test_empty)'] and fq['test_empty (tests.test_b.T.test_empty)'] and fq.bare, fq)
check('a hidden user-role context message (a watched file\'s diff) is not typed by the user',
  not ps._is_typed_message({ role = 'user', content = '<attachment filepath="a.py">The file `a.py` has been modified.</attachment>', opts = { visible = false }, context = { id = 'w' } })
  and ps._is_typed_message({ role = 'user', content = 'approve', opts = { visible = true } }))
check('latest user text skips hidden context messages', ps._latest_user_text({ messages = { { role = 'user', content = 'approve' },
  { role = 'user', content = '<attachment>The file changed</attachment>', opts = { visible = false }, context = { id = 'w' } } } }) == 'approve')

vim.fn.delete(root .. '/tests', 'rf')
reset_plan()
r = cmd(calls_chat({ { 'edit_file', 'greet.py', 'Edited greet.py' } }), { mode = 'check_step', step_match = '1' })
check('without a test setup a code edit is enough', r.status == 'success', r)

-- ---- Latest Handoff stays on one line (a multi-line handoff left orphan lines in a live repro) ----
local function handoff_block(text)
  local after, out = false, {}
  for l in (text .. '\n'):gmatch('([^\n]*)\n') do
    if l:match('Latest Handoff:') then after = true elseif after then table.insert(out, l); if #out == 2 then break end end
  end
  return out
end
reset_plan()
r = cmd(calls_chat({}), { mode = 'check_step', handoff = 'Done: nothing yet\nFiles: none\nNext: write greet', active_step = '1\nwrite greet' })
local pt = rd(plan) or ''
check('multi-line handoff via check_step saved as one line', r.status == 'success' and ps.get_handoff() == 'Done: nothing yet Files: none Next: write greet', { r, ps.get_handoff() })
check('no orphan handoff lines left after check_step', not vim.iter(handoff_block(pt)):any(function(l) return l:match('^Files:') or l:match('^Next:') end), handoff_block(pt))
check('multi-line active step saved as one line', pt:find('%*%*Active step:%*%* 1 write greet\n') ~= nil, pt)
local GOOD_ML = GOOD:gsub('(%- %*%*Latest Handoff:%*%*)[^\n]*', '%1 Done: planned\n- Files: none\n  Next: write greet')
r = cmd(calls_chat({}), { mode = 'replace', content = GOOD_ML })
check('multi-line handoff via replace saved as one line', r.status == 'success' and ps.get_handoff() == 'Done: planned Files: none Next: write greet', { r, ps.get_handoff(), rd(plan) })
local J = ps._join_handoff_lines('## Current Status\n- **Active step:** 1\n- **Latest Handoff:** Done: a\nFiles: b\n- **Facts (auto, x):** y\nNext: orphan from an old file\n\n## Notes\nkeep')
check('join stops at the next field and keeps everything else', J == '## Current Status\n- **Active step:** 1\n- **Latest Handoff:** Done: a Files: b\n- **Facts (auto, x):** y\nNext: orphan from an old file\n\n## Notes\nkeep', J)
check('join leaves a one-line handoff untouched', ps._join_handoff_lines('- **Latest Handoff:** x\n\n## A') == '- **Latest Handoff:** x\n\n## A')

-- ---- "step N is done" in a user message marks it in code (the model often doesn't) ----
local P3 = '# Plan: G\n\n## Goal\ng\n\n## Active Decisions\n- none\n\n## Checklist\n- [x] **1** Draft greet.py with the greet(name) function.\n'
  .. '- [ ] **2** Add the argparse CLI entry point.\n- [ ] **3** Write pytest tests for greet.\n\n## Current Status\n- **Active step:** 2 Add the argparse CLI entry point.\n- **Latest Handoff:** x\n'
local function named(msg) return table.concat(ps.steps_named_done(msg, P3), ',') end
for msg, want in pairs({
  ['Step 2 is done.'] = '2',
  ['Steps 2 and 3 are finished.'] = '2,3',
  ['step #3 is complete'] = '3',
  ['Step 2 is done but step 3 isn\'t finished.'] = '2',
  ['Step 3 is not done yet.'] = '',
  ['Is step 2 done?'] = '',
  ['Step 1 is done.'] = '', -- already [x]
  ['I wrote the CLI myself; that step is finished.'] = '2', -- "that step" = Active step
  ['Add the argparse CLI entry point is done.'] = '2', -- full step text
  ['Write pytest tests for greet.py: finished'] = '3', -- "greet.py" doesn't split the sentence
  ['Task 2 is done.'] = '', -- tasks aren't plan steps
  ['The tests pass now.'] = '',
  ['[Context Guard: manual handoff] step 2 is done'] = '',
}) do
  check('steps_named_done: ' .. msg, named(msg) == want, named(msg))
end
wf(plan, P3)
local uc = { bufnr = 9100, messages = { { role = 'user', content = 'Step 3 is finished.' } } }
local um = ps.mark_from_user_message(uc)
check('mark_from_user_message marks the named step', #um == 1 and um[1] == 3 and not vim.iter(ps.unchecked_steps()):any(function(it) return it.number == 3 end), { um, rd(plan) })
check('each user message is checked only once', #ps.mark_from_user_message(uc) == 0)
r = cmd({ chat = uc }, { mode = 'check_step', handoff = 'Done: step 3. Files: none. Next: step 2.', active_step = '2' })
check('no done-but-not-marked nudge after code marked the step', r.status == 'success', r)
check('a message naming no step marks nothing', #ps.mark_from_user_message({ bufnr = 9101, messages = { { role = 'user', content = 'Everything works.' } } }) == 0)
-- A rewrite must not un-mark finished steps (seen live: the model rewrote the plan right after code
-- marked the step the user said was done).
local before_rewrite = rd(plan)
r = cmd({ chat = { bufnr = 9102, messages = {} } }, { mode = 'replace', content = P3 })
check('a rewrite that un-marks a finished step is refused', r.status == 'error' and r.data:find('already are', 1, true) and r.data:find('3 Write pytest tests', 1, true), r)
check('plan unchanged after the refused rewrite', rd(plan) == before_rewrite)
local P3_kept = P3:gsub('%- %[ %] %*%*3%*%*', '- [x] **3**')
r = cmd({ chat = { bufnr = 9103, messages = {} } }, { mode = 'replace', content = P3_kept })
check('a rewrite that keeps finished steps is allowed', r.status == 'success', r)

-- ---- "2 Add the CLI": a number plus the step's text (seen live from /implement and /to-spec) ----
wf(plan, P3)
r = cmd(chat({ { role = 'user', content = 'that is finished' } }), { mode = 'check_step', step_match = '2 Add the argparse CLI entry point.' })
check('step_match "N text" marks step N', r.status == 'success' and not vim.iter(ps.unchecked_steps()):any(function(it) return it.number == 2 end), r)
r = cmd(chat({ { role = 'user', content = 'that is finished' } }), { mode = 'check_step', step_match = '**3** Write pytest tests' })
check('step_match "**N** start of text" marks step N', r.status == 'success' and #ps.unchecked_steps() == 0, r)
wf(plan, P3)
r = cmd(chat({ { role = 'user', content = 'that is finished' } }), { mode = 'check_step', step_match = '3 Add the argparse CLI entry point.' })
check('a number that disagrees with the text marks nothing (ambiguous)', r.status == 'error' and #ps.unchecked_steps() == 2, { r, ps.unchecked_steps() })

-- ---- only the Checklist section holds steps (seen live: the model put "- [x]" boxes under Active
--      Decisions; they were counted as steps and shifted every step number) ----
local DEC = table.concat({ '# Plan: G', '', '## Goal', 'g', '', '## Active Decisions', '- [x] Use argparse', '- [ ] Handle edge cases in tests', '',
  '## Checklist', '- [ ] **1** Draft greet.py', '- [ ] **2** Add argparse integration', '', '## Current Status', '- **Active step:** 1 Draft greet.py', '- **Latest Handoff:** x', '' }, '\n')
wf(plan, DEC)
local items = ps.checklist_items(DEC)
check('decision checkboxes are not steps', #items == 2 and items[1].text == 'Draft greet.py' and items[2].number == 2, items)
check('winbar counts only checklist steps', ps.plan_status_label() == 'plan:0/2', ps.plan_status_label())
check('"the first unfinished step" is a real step', ps.unchecked_steps()[1].text == 'Draft greet.py', ps.unchecked_steps())
r = cmd(chat({ { role = 'user', content = 'that is finished' } }), { mode = 'check_step', step_match = 'Handle edge cases in tests' })
check('step_match text in a decision line matches nothing', r.status == 'error' and not (rd(plan) or ''):find('%- %[x%] Handle edge'), r)
r = cmd(chat({ { role = 'user', content = 'that is finished' } }), { mode = 'check_step', step_match = '2' })
check('step 2 means the checklist step 2', r.status == 'success' and (rd(plan) or ''):find('%- %[x%] %*%*2%*%* Add argparse') ~= nil, rd(plan))
wf(plan, DEC)
ps.sync_ticket_to_plan('.ai/tickets/050-x.md', '# 050: X\n')
local synced_plan = rd(plan) or ''
check('a synced ticket lands in the checklist, numbered after its steps', synced_plan:find('%*%*2%*%* Add argparse integration\n%- %[ %] %*%*3%*%* 050%-x: X') ~= nil, synced_plan)

-- ---- Active step never points at a finished step (seen live: the model set it back to a done step) ----
local function active_of(t) return (t:match('%*%*Active step:%*%*%s*([^\n]*)') or '') end
local FA = '## Checklist\n- [x] **1** one\n- [ ] **2** two\n- [ ] **3** three\n\n## Current Status\n- **Active step:** %s\n- **Latest Handoff:** x\n'
check('Active step on a finished step moves to the first unfinished one', active_of(ps._fix_active_step(FA:format('1 one'))) == '2 two')
check('Active step on a missing step moves too', active_of(ps._fix_active_step(FA:format('7 seven'))) == '2 two')
check('Active step on an unfinished step is kept (even if not the first)', active_of(ps._fix_active_step(FA:format('3 three, starting now'))) == '3 three, starting now')
check('free-text Active step is kept while steps remain', active_of(ps._fix_active_step(FA:format('reviewing the plan'))) == 'reviewing the plan')
local FA_done = FA:gsub('%[ %]', '[x]')
check('all done: Active step says so', active_of(ps._fix_active_step(FA_done:format('3 three'))) == 'all steps done')
wf(plan, P3)
r = cmd({ chat = { bufnr = 9104, messages = { { role = 'user', content = 'that one is finished' } } } }, { mode = 'check_step', step_match = '2', active_step = '2 Add the argparse CLI entry point.' })
check('marking a step while naming it as Active step moves Active step on', r.status == 'success' and active_of(rd(plan) or '') == '3 Write pytest tests for greet.', active_of(rd(plan) or ''))

-- ---- opt-in test command and its one-line summary ----
check('no .ai/test-command: no test run', ps.test_command(root) == nil)
vim.fn.mkdir(root .. '/.ai', 'p')
wf(root .. '/.ai/test-command', '# run by Context Guard at each handoff\n\n  python3 -m unittest  \n')
check('.ai/test-command: first non-comment line', ps.test_command(root) == 'python3 -m unittest', ps.test_command(root))
-- A test command tracked by git came with the repo: refused (it would run without asking).
vim.fn.system({ 'git', '-C', root, 'add', '-f', '.ai/test-command' })
local tc, why = ps.test_command(root)
check('a git-tracked .ai/test-command is refused', tc == nil and why and why:find('tracked by git', 1, true) and why:find('git rm --cached', 1, true), { tc, why })
local snap_refused = ps.repo_snapshot(root, { suggest = false })
check('the snapshot shows the refusal', snap_refused:find('Test command: refused:', 1, true) ~= nil, snap_refused)
vim.fn.system({ 'git', '-C', root, 'rm', '-q', '--cached', '.ai/test-command' })
check('untracked again: it runs', ps.test_command(root) == 'python3 -m unittest')
local outside_tc = vim.fn.tempname(); vim.fn.mkdir(outside_tc .. '/.ai', 'p')
wf(outside_tc .. '/.ai/test-command', 'make check\n')
check('outside git: it runs (the file can only be yours)', ps.test_command(outside_tc) == 'make check', { ps.test_command(outside_tc) })
vim.fn.delete(outside_tc, 'rf')
os.remove(root .. '/.ai/test-command')
local sum = ps.summarize_test_run('python3 -m unittest', { code = 1, stdout = '', stderr = 'F.\n----\nRan 2 tests in 0.001s\n\nFAILED (failures=1)\n' })
check('summary: unittest failure', sum == '`python3 -m unittest` failing (FAILED (failures=1))', sum)
sum = ps.summarize_test_run('pytest -q', { code = 0, stdout = '..\n2 passed in 0.01s\n' })
check('summary: pytest pass', sum == '`pytest -q` passing (2 passed in 0.01s)', sum)
sum = ps.summarize_test_run('make check', { code = 124, stdout = 'building...\n' })
check('summary: timeout', sum:find('timed out', 1, true) ~= nil, sum)
check('Facts line includes the test result', ps.format_facts({ files = {}, commands = {}, marked = {}, tests = '`x` failing' }):find('Tests: `x` failing.', 1, true) ~= nil)
check('Facts line without a test run is unchanged', not ps.format_facts({ files = {}, commands = {}, marked = {} }):find('Tests:', 1, true))
wf(plan, saved_plan)
ps.invalidate_status_label()

r = cmd(chat(), { mode = 'append', path = '.ai/specs/greet.md', content = 'spec text' })
check('append to a non-plan .ai file allowed', r.status == 'success', r)
r = cmd(chat(), { mode = 'replace', path = '../evil.md', content = GOOD })
check('sandbox still rejects traversal', r.status == 'error', r)
for text, want in pairs({ ['step 1 is done'] = true, ['I finished it'] = true, ["it isn't finished"] = false, ['not yet complete'] = false,
  ['Do not write any code yet'] = false, ['tests are passing now'] = true, ['never merged'] = false, ['abandoned plan'] = false, ['the work is completed.'] = true }) do
  check('says_done ' .. text, ps._says_done(text) == want, ps._says_done(text))
end

-- ---- stale handoff (option 1 + single retry) ----
local CG = "[Context Guard: manual handoff]\nUpdate the plan"
local function hchat(buf, msgs) local m = msgs or {} ; table.insert(m, { role = 'user', content = CG }) ; return { chat = { bufnr = buf, messages = m } } end
-- Steps unchecked so Active step can legitimately move (it can't sit on a finished step any more).
wf(plan, (rd(plan):gsub('%[[xX]%]', '[ ]')))
local before = rd(plan)
local old_handoff = ps._field_value(before, 'Latest Handoff')
check('field_value reads handoff', old_handoff == 'Nothing finished yet; next: write greet.', old_handoff)
-- nothing changed + same handoff during a handoff turn -> accepted (honest no-op)
r = cmd(hchat(10), { mode = 'check_step', handoff = old_handoff })
check('unchanged handoff accepted when nothing changed', r.status == 'success', r)
-- Active step moved, handoff same -> rejected once, then accepted on retry (cap)
r = cmd(hchat(11), { mode = 'check_step', active_step = '2 add tests', handoff = old_handoff })
check('stale handoff rejected when Active step moved', r.status == 'error' and r.data:find('Active step changed'), r)
check('plan untouched by the rejection', rd(plan) == before)
r = cmd(hchat(11), { mode = 'check_step', active_step = '2 add tests', handoff = old_handoff })
check('second identical attempt accepted (single-retry cap)', r.status == 'success', r)
-- a fresh retry with a new handoff is accepted first time
r = cmd(hchat(12), { mode = 'check_step', active_step = '2', handoff = 'Moved back to step 2 after review.' })
check('changed handoff accepted', r.status == 'success', r)
-- write tool ran + handoff unchanged -> rejected
local h2 = ps._field_value(rd(plan), 'Latest Handoff')
r = cmd(hchat(13, { { role = 'llm', content = '', tools = { calls = { { ['function'] = { name = 'create_file' } } } } } }), { mode = 'check_step', handoff = h2 })
check('stale handoff rejected after file edits', r.status == 'error' and r.data:find('create_file'), r)
-- outside a handoff turn the same thing is allowed (no extra turns mid-work)
r = cmd(chat({ { role = 'llm', content = '', tools = { calls = { { ['function'] = { name = 'create_file' } } } } } }), { mode = 'check_step', active_step = '1', handoff = h2 })
check('no stale check outside handoff turns', r.status == 'success', r)
-- marking a step during a handoff without a new handoff -> rejected once
wf(plan, GOOD)  -- reset: all steps unchecked
local h3 = ps._field_value(rd(plan), 'Latest Handoff')
r = cmd(hchat(14, { { role = 'user', content = 'the step is finished' } }), { mode = 'check_step', step_match = 'write greet', handoff = h3 })
check('stale handoff rejected when a step was marked', r.status == 'error' and r.data:find('marked'), r)
r = cmd(hchat(14, { { role = 'user', content = 'the step is finished' } }), { mode = 'check_step', step_match = 'write greet', handoff = 'Wrote greet() in greet.py; next: argparse.' })
check('mark plus new handoff accepted', r.status == 'success', r)

-- step_match ignores markdown decoration
wf(plan, (GOOD:gsub('write greet', 'Draft `greet.py` with `greet(name)`')))
r = cmd(chat({ { role = 'user', content = 'that is finished' } }), { mode = 'check_step', step_match = 'Draft greet.py with greet(name)' })
check('step_match ignores backticks', r.status == 'success' and rd(plan):find('%- %[x%] %*%*1%*%* Draft'), r)
r = cmd(chat({ { role = 'user', content = 'that is finished' } }), { mode = 'check_step', step_match = '**2** add tests' })
check('step_match ignores bold step numbers', r.status == 'success', r)
r = cmd(chat({ { role = 'user', content = 'that is finished' } }), { mode = 'check_step', step_match = '``' })
check('empty-after-cleanup step_match does not match everything', r.status == 'error', r)

-- omitted mode is inferred
r = cmd(chat(), { handoff = 'Inferred-mode handoff.' })
check('omitted mode with handoff -> check_step', r.status == 'success' and r.data:find('mode=check_step') and rd(plan):find('Inferred%-mode handoff'), r)
wf(plan, GOOD) -- no finished steps, so a full rewrite is allowed
r = cmd(chat(), { content = GOOD })
check('omitted mode with content -> replace', r.status == 'success' and r.data:find('mode=replace'), r)

-- ---- miss 1, fix 1: step numbers ----
for input, want in pairs({ ['2'] = 2, ['**2**'] = 2, ['step 2'] = 2, ['#2.'] = 2, ['Step 2)'] = 2, [' 10 '] = 10 }) do
  check('step_number ' .. input, ps.step_number(input) == want, ps.step_number(input))
end
for _, input in ipairs({ '2 add tests', 'abc', '', 'v2' }) do
  check('not a step number: ' .. input, ps.step_number(input) == nil, ps.step_number(input))
end
local NUMBERED = GOOD:gsub('add tests', 'add tests\n- [ ] **3** ship it')
wf(plan, NUMBERED)
local DONE_MSG = { { role = 'user', content = 'that is finished' } }
r = cmd(chat(DONE_MSG), { mode = 'check_step', step_match = '2' })
check('step_match "2" marks step 2', r.status == 'success' and rd(plan):find('%- %[x%] %*%*2%*%* add tests'), r)
r = cmd(chat(DONE_MSG), { mode = 'check_step', step_match = 'step 2' })
check('marking an already-done step by number fails clearly', r.status == 'error' and r.data:find('already'), r)
r = cmd(chat(DONE_MSG), { mode = 'check_step', step_match = '9' })
check('a step number that does not exist fails clearly', r.status == 'error' and r.data:find('no step 9'), r)
local unnumbered = ps.checklist_items('- [ ] first\n- [x] second\n* [ ] third')
check('unnumbered items are numbered by position', #unnumbered == 3 and unnumbered[3].number == 3 and unnumbered[2].checked, unnumbered)

-- ---- miss 1, fix 2: one nudge when the user said done but nothing gets marked ----
wf(plan, NUMBERED)
local said = { { role = 'user', content = 'I wrote greet myself; step 1 is finished.' } }
local nchat = { chat = { bufnr = 21, messages = said } }
r = cmd(nchat, { mode = 'check_step', handoff = 'Handoff without marking anything.' })
check('nudged once when the user said done but nothing is marked', r.status == 'error' and r.data:find('Unfinished steps: 1 = write greet'), r)
r = cmd(nchat, { mode = 'check_step', handoff = 'Handoff without marking anything.' })
check('same call accepted after the nudge (one per message)', r.status == 'success', r)
table.insert(said, { role = 'user', content = 'And step 3 is finished too.' })
r = cmd(nchat, { mode = 'check_step', handoff = 'Another handoff.' })
check('a new done message gets its own nudge', r.status == 'error', r)
r = cmd({ chat = { bufnr = 22, messages = { { role = 'user', content = 'Please start on step 1.' } } } }, { mode = 'check_step', handoff = 'Starting step 1.' })
check('no nudge when the user did not say done', r.status == 'success', r)
r = cmd({ chat = { bufnr = 23, messages = { { role = 'user', content = 'step 1 is finished' } } } }, { mode = 'check_step', step_match = '1' })
check('no nudge when the call marks the step', r.status == 'success', r)

-- ---- miss 1, fix 3: :LocalDone (mark_step_done) ----
wf(plan, NUMBERED)
ps.consume_step_completed(30)
local okd, msgd = ps.mark_step_done(2, 30)
check('mark_step_done marks the step', okd and rd(plan):find('%- %[x%] %*%*2%*%*'), msgd)
check('mark_step_done moves Active step to the next unfinished step', ps._field_value(rd(plan), 'Active step') == '1 write greet', ps._field_value(rd(plan), 'Active step'))
check('mark_step_done flags the chat for a post-step rollover', ps.has_step_completed(30) ~= nil)
okd, msgd = ps.mark_step_done(2, 30)
check('mark_step_done refuses an already-done step', not okd and msgd:find('already'), msgd)
okd, msgd = ps.mark_step_done(9, 30)
check('mark_step_done refuses a missing step', not okd, msgd)
check('unchecked_steps lists what is left', #ps.unchecked_steps() == 2 and ps.unchecked_steps()[1].number == 1, ps.unchecked_steps())

-- ---- miss 2, fix 1: facts gathered in code ----
local fh = io.open(root .. '/greet.py', 'w'); fh:write('def greet(n):\n    return n\n'); fh:close()
local fchat = { bufnr = 30, messages = {
  { role = 'user', content = 'Write greet and run the tests.' },
  { role = 'llm', content = '', tools = { calls = {
    { id = 'c1', ['function'] = { name = 'run_command', arguments = '{"cmd":"python3 -m unittest","flag":null}' } },
    { id = 'c2', ['function'] = { name = 'run_command', arguments = '{"cmd":"make lint"}' } },
    { id = 'c3', ['function'] = { name = 'run_command', arguments = '{"cmd":"rm -rf build"}' } },
  } } },
  { role = 'tool', tools = { call_id = 'c1', id = 'c1' }, content = '`python3 -m unittest`\n```\nOK\n```' },
  { role = 'tool', tools = { call_id = 'c2', id = 'c2' }, content = 'There was an error running the `make lint` command:' },
  { role = 'tool', tools = { call_id = 'c3', id = 'c3' }, content = 'The user rejected the execution of the `rm -rf build` command' },
  { role = 'user', content = '[Context Guard: manual handoff]\nUpdate the plan' },
} }
local facts = ps.collect_facts(fchat, root)
check('facts list changed files', vim.tbl_contains(facts.files, 'greet.py'), facts.files)
check('facts leave out .ai/ files', not vim.iter(facts.files):any(function(f) return f:find('^%.ai/') end), facts.files)
check('facts list command outcomes', table.concat(facts.commands, ' | ') == '`python3 -m unittest` ok | `make lint` failed | `rm -rf build` rejected', facts.commands)
check('facts list steps marked in this chat', facts.marked[1] == '2 add tests', facts.marked)
check('facts skip the Context Guard prompt for the last request', facts.request == 'Write greet and run the tests.', facts.request)
local line = ps.format_facts(facts)
check('format_facts is one line with every part', not line:find('\n') and line:find('Files changed: greet.py') and line:find('Last request: "Write greet'), line)
check('format_facts says none for empty parts', ps.format_facts({ files = {}, commands = {}, marked = {} }):find('Files changed: none%. Commands: none%.'))
check('write_facts writes the plan', ps.write_facts(fchat))
check('Facts line sits right after Latest Handoff', rd(plan):find('Latest Handoff:[^\n]*\n%- %*%*Facts %(auto'), rd(plan))
ps.write_facts(fchat)
local _, nfacts = rd(plan):gsub('%*%*Facts %(auto', '')
check('write_facts replaces instead of duplicating', nfacts == 1, nfacts)

-- ---- miss 2, fix 2: the stale-handoff retry message carries the facts ----
local h4 = ps._field_value(rd(plan), 'Latest Handoff')
fchat.bufnr = 31
r = cmd({ chat = fchat }, { mode = 'check_step', active_step = '3', handoff = h4 })
check('stale retry message includes the gathered facts', r.status == 'error' and r.data:find('Files changed: greet.py') and r.data:find('make lint` failed'), r)

-- ---- tool-loop guard: failure cap ----
local loopchat = { chat = { bufnr = 40, messages = { { role = 'user', content = 'Please plan the next step.' } } } }
for i = 1, 3 do
  r = cmd(loopchat, { mode = 'check_step' })
  check('failing call ' .. i .. ' returns its own error', r.status == 'error' and r.data:find('Nothing to update'), r)
end
r = cmd(loopchat, { mode = 'check_step' })
check('a 4th failing call gets its error plus the stop note', r.status == 'error' and r.data:find('Nothing to update') and r.data:find('failed 4 times in a row', 1, true), r)
r = cmd(loopchat, { mode = 'check_step', handoff = 'A valid handoff.' })
check('past the cap, a call that works is still run (4.3 runs: a correct call was refused unrun)', r.status == 'success' and rd(plan):find('A valid handoff', 1, true) ~= nil, r)
for _ = 1, 4 do cmd(loopchat, { mode = 'check_step' }) end
table.insert(loopchat.chat.messages, { role = 'user', content = 'Try again please.' })
r = cmd(loopchat, { mode = 'check_step' })
check('a new user message lifts the cap (its own error, no stop note)', r.status == 'error' and not r.data:find('times in a row', 1, true), r)
r = cmd(loopchat, { mode = 'check_step', handoff = 'A valid handoff again.' })
check('... and the next valid call works', r.status == 'success', r)
for _ = 1, 2 do cmd(loopchat, { mode = 'check_step' }) end
r = cmd(loopchat, { mode = 'check_step', handoff = 'Second valid handoff.' })
check('a success in between resets the count', r.status == 'success', r)
r = cmd({ chat = { bufnr = 41, messages = {} } }, { mode = 'check_step', step_match = '2' })
check('already-done error tells the model what to do instead', r.status == 'error' and r.data:find("don't mark it again"), r)

-- ---- tool result says when no step was marked ----
wf(plan, NUMBERED)
r = cmd(chat(), { mode = 'check_step', handoff = 'Just a handoff.' })
check('no-mark success says so and names the next step', r.status == 'success' and r.data:find('No step was marked %[x%] in this call%. Next unfinished: 1 write greet%.'), r)
r = cmd(chat({ { role = 'user', content = 'step 1 is finished' } }), { mode = 'check_step', step_match = '1' })
check('a marking call does not get the no-mark note', r.status == 'success' and not r.data:find('No step was marked'), r)
local ALL_DONE = NUMBERED:gsub('%- %[ %]', '- [x]')
r = cmd(chat({ { role = 'llm', content = '', tools = { calls = { { ['function'] = { name = 'edit_file' } } } } } }), { mode = 'replace', content = ALL_DONE })
r = cmd(chat(), { mode = 'check_step', handoff = 'Wrapping up.' })
check('no-mark note says when all steps are done', r.status == 'success' and r.data:find('All steps are done'), r)

-- ---- cached winbar label ----
ps.setup({ auto_attach = false })
wf(plan, NUMBERED)
vim.wait(200, function() return false end) -- let LocalAiPlanUpdated fire
check('winbar label shows plan progress', ps.cached_status_label() == 'plan:0/3', ps.cached_status_label())
vim.fn.writefile(vim.split((NUMBERED:gsub('%- %[ %] %*%*1%*%*', '- [x] **1**')), '\n'), plan)
check('label is cached (no file read or git per redraw)', ps.cached_status_label() == 'plan:0/3', ps.cached_status_label())
vim.api.nvim_exec_autocmds('FocusGained', {})
check('FocusGained refreshes the label', ps.cached_status_label() == 'plan:1/3', ps.cached_status_label())
for _, ev in ipairs({ 'TermLeave', 'TermClose' }) do
  vim.fn.writefile(vim.split(rd(plan):gsub('%- %[x%] %*%*1%*%*', '- [ ] **1**'), '\n'), plan)
  vim.api.nvim_exec_autocmds('FocusGained', {})
  check(ev .. ': label reset to 0/3 first', ps.cached_status_label() == 'plan:0/3', ps.cached_status_label())
  vim.fn.writefile(vim.split(rd(plan):gsub('%- %[ %] %*%*1%*%*', '- [x] **1**'), '\n'), plan)
  check(ev .. ': label still cached before the event', ps.cached_status_label() == 'plan:0/3', ps.cached_status_label())
  vim.api.nvim_exec_autocmds(ev, {})
  check(ev .. ' refreshes the label (branch switch in a :terminal split)', ps.cached_status_label() == 'plan:1/3', ps.cached_status_label())
end
r = cmd(chat({ { role = 'user', content = 'step 2 is finished' } }), { mode = 'check_step', step_match = '2' })
vim.wait(200, function() return false end)
check('update_plan refreshes the label', ps.cached_status_label() == 'plan:2/3', ps.cached_status_label())
os.remove(plan); vim.api.nvim_exec_autocmds('DirChanged', {})
check('no label when there is no plan', ps.cached_status_label() == nil, ps.cached_status_label())

-- ---- facts: modified tracked file listed first (regression: first path lost its first letter) ----
vim.fn.writefile({ 'x = 1' }, root .. '/tracked.py')
vim.fn.system({ 'git', '-C', root, 'add', 'tracked.py' })
vim.fn.system({ 'git', '-C', root, '-c', 'user.email=t@t', '-c', 'user.name=t', 'commit', '-qm', 'add tracked' })
vim.fn.writefile({ 'x = 2' }, root .. '/tracked.py')
local f2 = ps.collect_facts({ bufnr = 50, messages = {} }, root)
check('modified tracked file keeps its full path (" M" first line)', vim.tbl_contains(f2.files, 'tracked.py'), f2.files)
check('no path is missing its first letter', not vim.tbl_contains(f2.files, 'racked.py'), f2.files)

-- ---- plain-text handoff: parse, auto fallback, set_handoff ----
check('parses a plain Done/Files/Next reply', ps.parse_handoff_reply('Done: fixed remove()\nFiles: inventory/store.py\nNext: task 2') == 'Done: fixed remove() Files: inventory/store.py Next: task 2', ps.parse_handoff_reply('Done: fixed remove()\nFiles: inventory/store.py\nNext: task 2'))
check('parses bullets and bold', ps.parse_handoff_reply('- **Done:** a\n- **Files:** b\n- **Next:** c') == 'Done: a Files: b Next: c', ps.parse_handoff_reply('- **Done:** a\n- **Files:** b\n- **Next:** c'))
check('Files is optional', ps.parse_handoff_reply('Done: a\nNext: c') == 'Done: a Files: none Next: c')
check('rejects a reply without Next', ps.parse_handoff_reply('Done: a\nFiles: b') == nil)
check('rejects free text', ps.parse_handoff_reply('Handoff saved.') == nil)
check('rejects nil', ps.parse_handoff_reply(nil) == nil)
-- The value is kept as written: only markdown around the label is stripped (seen live: total_value()
-- was saved as totalvalue(), render_table() as rendertable(), "quantity * unit_price" lost its `*`).
local snake = ps.parse_handoff_reply('Done: added `total_value()` and render_table() footer\nFiles: inventory/store.py, inventory/report.py\nNext: sum quantity * unit_price in __init__.py')
check('keeps snake_case, backticks and * in values', snake == 'Done: added `total_value()` and render_table() footer Files: inventory/store.py, inventory/report.py Next: sum quantity * unit_price in __init__.py', snake)
check('label decorations: **Done**: and `Next`:', ps.parse_handoff_reply('**Done**: a_b\n`Next`: c_d') == 'Done: a_b Files: none Next: c_d', ps.parse_handoff_reply('**Done**: a_b\n`Next`: c_d'))
check('• bullets', ps.parse_handoff_reply('• Done: a\n• Next: b') == 'Done: a Files: none Next: b', ps.parse_handoff_reply('• Done: a\n• Next: b'))
check('a value wrapped in bold loses only the wrapping', ps.parse_handoff_reply('Done: **fixed my_func()**\nNext: x') == 'Done: fixed my_func() Files: none Next: x', ps.parse_handoff_reply('Done: **fixed my_func()**\nNext: x'))
wf(plan, NUMBERED)
local auto = ps.build_auto_handoff({ files = { 'a.py' }, commands = { '`pytest` failed' }, marked = { '1 write greet' }, request = 'do step 1' })
check('auto handoff is labelled and built from facts', auto:find('^%(auto') and auto:find('a%.py') and auto:find('`pytest` failed') and auto:find('Next: 1 write greet'), auto)
check('set_handoff writes the handoff', ps.set_handoff('Done: x Files: y Next: z') and ps.get_handoff() == 'Done: x Files: y Next: z', ps.get_handoff())
ps.mark_step_done(1, 60)
ps.set_handoff('Done: step 1 Files: a Next: step 2')
check('set_handoff points Active step at the first unfinished step', ps._field_value(rd(plan), 'Active step') == '2 add tests', ps._field_value(rd(plan), 'Active step'))
local hc = { chat = { bufnr = 61, messages = { { role = 'user', content = 'step 2 is finished' }, { role = 'user', content = '[Context Guard: manual handoff]\nhand off' } } } }
r = cmd(hc, { mode = 'check_step', step_match = '2' })
check('handoff turn may mark a step without passing a handoff', r.status == 'success', r)
-- ---- 4.5: plans for branches that no longer exist (listed; deleted only on request) ----
do
  local pd = root .. '/.ai/plans/'
  local function touch(name) local f = io.open(pd .. name, 'w'); f:write('# Plan: x\n'); f:close() end
  touch('old-branch.md'); touch('feat-bar.md'); touch('feat-remote.md'); touch('notes.txt')
  vim.fn.system({ 'git', 'branch', 'feat/bar' })
  vim.fn.system({ 'git', 'update-ref', 'refs/remotes/origin/feat/remote', 'HEAD' })
  local stale = ps.stale_plans()
  check('stale plans: a plan whose branch is gone', vim.tbl_contains(stale, '.ai/plans/old-branch.md'), stale)
  check('stale plans: a local branch keeps its plan', not vim.tbl_contains(stale, '.ai/plans/feat-bar.md'), stale)
  check('stale plans: a branch only on the remote keeps its plan', not vim.tbl_contains(stale, '.ai/plans/feat-remote.md'), stale)
  check('stale plans: never the active plan, never other files', not vim.tbl_contains(stale, '.ai/plans/feat-foo.md') and not vim.tbl_contains(stale, '.ai/plans/notes.txt') and not vim.tbl_contains(stale, '.ai/plans/evil'), stale)
  check('stale plans: listing deletes nothing', vim.fn.filereadable(pd .. 'old-branch.md') == 1)
  local deleted = ps.clean_stale_plans()
  check('stale plans: cleaning deletes only the stale ones', vim.deep_equal(deleted, { '.ai/plans/old-branch.md' }) and vim.fn.filereadable(pd .. 'old-branch.md') == 0
    and vim.fn.filereadable(pd .. 'feat-bar.md') == 1 and vim.fn.filereadable(plan) == 1, deleted)
  -- A remote whose name has a slash; the plan for its branch is not stale.
  vim.fn.system({ 'git', 'remote', 'add', 'my/fork', '/nonexistent' })
  vim.fn.system({ 'git', 'update-ref', 'refs/remotes/my/fork/topic', 'HEAD' })
  touch('topic.md')
  check('stale plans: a remote name with a slash', not vim.tbl_contains(ps.stale_plans(), '.ai/plans/topic.md'), ps.stale_plans())
  -- Only what you confirmed is deleted, and only while still stale.
  touch('gone1.md'); touch('gone2.md')
  local confirmed = { '.ai/plans/gone1.md', '.ai/plans/feat-bar.md' }
  local del2 = ps.clean_stale_plans(nil, confirmed)
  check('stale plans: cleaning deletes exactly the confirmed list, still stale', vim.deep_equal(del2, { '.ai/plans/gone1.md' }) and vim.fn.filereadable(pd .. 'gone2.md') == 1 and vim.fn.filereadable(pd .. 'feat-bar.md') == 1, del2)
  os.remove(pd .. 'gone2.md'); os.remove(pd .. 'topic.md')
  -- Detached HEAD: its own plan is the active one, never stale.
  vim.fn.system({ 'git', 'checkout', '-q', '--detach' })
  local dinfo = ps.get_plan_info()
  local df = io.open(dinfo.plan_path, 'w'); df:write('# Plan: d\n'); df:close()
  check('stale plans: the active plan on a detached HEAD is not listed', not vim.tbl_contains(ps.stale_plans(), dinfo.rel_plan_path), { ps.stale_plans(), dinfo.rel_plan_path })
  vim.fn.system({ 'git', 'checkout', '-q', 'feat/foo' })
  os.remove(dinfo.plan_path)
  vim.fn.system({ 'git', 'branch', '-D', 'feat/bar' })
  check('stale plans: a deleted branch makes its plan stale', vim.tbl_contains(ps.stale_plans(), '.ai/plans/feat-bar.md'))
  local o2 = vim.fn.tempname(); vim.fn.mkdir(o2 .. '/.ai/plans', 'p'); vim.cmd.cd(o2)
  local f = io.open(o2 .. '/.ai/plans/x.md', 'w'); f:write('x'); f:close()
  check('stale plans: nothing outside git', #ps.stale_plans() == 0)
  vim.cmd.cd(root)
  os.remove(pd .. 'feat-bar.md'); os.remove(pd .. 'feat-remote.md'); os.remove(pd .. 'notes.txt')
end
-- ---- 4.10: the Claude Code SessionStart hook prints the same plan file nvim-local uses ----
do
  local HOOK = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h') .. '/claude/hooks/plan-context.sh'
  -- cwd: where Claude Code runs it; CLAUDE_PROJECT_DIR: the project root it passes (may not exist).
  local function hook(dir, cwd)
    local ok, res = pcall(function()
      return vim.system({ HOOK }, { cwd = cwd or dir, env = { CLAUDE_PROJECT_DIR = dir }, text = true }):wait(10000)
    end)
    if not ok then return -1, tostring(res) end
    return res.code, res.stdout or ''
  end
  check('hook: the script exists and is executable', vim.fn.executable(HOOK) == 1, HOOK)
  local start = vim.trim(vim.fn.system({ 'git', 'rev-parse', '--abbrev-ref', 'HEAD' }))
  for _, b in ipairs({ 'feat/foo', 'release/v1.2', 'a+b@c', 'café/ünï', 'x__y--z', 'UPPER/Case_1' }) do
    vim.fn.system({ 'git', 'checkout', '-q', '-b', b })
    local info = ps.get_plan_info()
    local marker = 'plan for ' .. b
    vim.fn.mkdir(vim.fn.fnamemodify(info.plan_path, ':h'), 'p')
    local f = io.open(info.plan_path, 'w'); f:write('# Plan: x\n' .. marker .. '\n'); f:close()
    local code, out = hook(root)
    check('hook: branch ' .. b .. ' -> ' .. info.rel_plan_path, code == 0 and out:find('(' .. info.rel_plan_path .. ')', 1, true) ~= nil and out:find(marker, 1, true) ~= nil, out:sub(1, 200))
    os.remove(info.plan_path)
    vim.fn.system({ 'git', 'checkout', '-q', start })
    vim.fn.system({ 'git', 'branch', '-q', '-D', b })
  end
  vim.fn.system({ 'git', 'checkout', '-q', '--detach' })
  local dinfo = ps.get_plan_info()
  local df = io.open(dinfo.plan_path, 'w'); df:write('# Plan: detached\n'); df:close()
  local dcode, dout = hook(root)
  check('hook: a detached HEAD gets its own plan', dcode == 0 and dout:find('(' .. dinfo.rel_plan_path .. ')', 1, true) ~= nil, { dout:sub(1, 120), dinfo.rel_plan_path })
  os.remove(dinfo.plan_path)
  vim.fn.system({ 'git', 'checkout', '-q', start })
  -- No plan: nothing printed, exit 0.
  local saved = rd(plan)
  if saved then os.remove(plan) end
  local ncode, nout = hook(root)
  check('hook: no plan prints nothing and exits 0', ncode == 0 and nout == '', nout)
  -- A huge plan is cut.
  local hf = io.open(plan, 'w'); hf:write('# Plan: big\n' .. string.rep('x', 20000) .. '\n'); hf:close()
  local hcode, hout = hook(root)
  check('hook: a huge plan is cut under Claude Code\'s 10,000-character limit', hcode == 0 and #hout < 10000 and hout:find('cut at 9000 of', 1, true) ~= nil, #hout)
  os.remove(plan)
  if saved then local sf = io.open(plan, 'w'); sf:write(saved); sf:close() end
  -- Outside git: .ai/plan.md in the folder; a missing folder is fine too.
  local og = vim.fn.tempname(); vim.fn.mkdir(og .. '/.ai', 'p')
  local of = io.open(og .. '/.ai/plan.md', 'w'); of:write('# Plan: no git\n'); of:close()
  local ocode, oout = hook(og)
  check('hook: outside git it prints .ai/plan.md', ocode == 0 and oout:find('(.ai/plan.md)', 1, true) ~= nil and oout:find('# Plan: no git', 1, true) ~= nil, oout)
  -- A repository with no commits yet: nvim-local and the hook both use .ai/plan.md.
  local nc = vim.fn.tempname(); vim.fn.mkdir(nc .. '/.ai', 'p'); vim.fn.system({ 'git', '-C', nc, 'init', '-q' })
  local nf = io.open(nc .. '/.ai/plan.md', 'w'); nf:write('# Plan: unborn\n'); nf:close()
  vim.cmd.cd(nc); local nrel = ps.get_plan_info().rel_plan_path; vim.cmd.cd(root)
  local ucode, uout = hook(nc)
  check('hook: a repository with no commits uses the plan nvim-local uses', nrel == '.ai/plan.md' and ucode == 0 and uout:find('# Plan: unborn', 1, true) ~= nil, { nrel, uout })
  vim.fn.delete(nc, 'rf')
  -- A plan (or .ai/, .ai/plans/) that is a symlink is never printed: a cloned repo could point it at any file.
  local sl = vim.fn.tempname(); vim.fn.mkdir(sl .. '/.ai/plans', 'p'); vim.fn.system({ 'git', '-C', sl, 'init', '-q' })
  vim.fn.system({ 'git', '-C', sl, '-c', 'user.email=t@e.invalid', '-c', 'user.name=t', 'commit', '-q', '--allow-empty', '-m', 'i' })
  local sbr = ps.sanitize_branch(vim.trim(vim.fn.system({ 'git', '-C', sl, 'rev-parse', '--abbrev-ref', 'HEAD' })))
  local secret = vim.fn.tempname(); local sf = io.open(secret, 'w'); sf:write('TOP SECRET\n'); sf:close()
  vim.uv.fs_symlink(secret, sl .. '/.ai/plans/' .. sbr .. '.md')
  local scode, sout = hook(sl)
  check('hook: a plan that is a symlink is not printed', scode == 0 and not sout:find('TOP SECRET', 1, true), sout)
  vim.fn.delete(sl .. '/.ai', 'rf'); vim.fn.mkdir(sl .. '/elsewhere/plans', 'p')
  local ef = io.open(sl .. '/elsewhere/plans/' .. sbr .. '.md', 'w'); ef:write('TOP SECRET\n'); ef:close()
  vim.uv.fs_symlink(sl .. '/elsewhere', sl .. '/.ai')
  local s2code, s2out = hook(sl)
  check('hook: an .ai folder that is a symlink is not followed', s2code == 0 and not s2out:find('TOP SECRET', 1, true), s2out)
  vim.fn.delete(sl, 'rf'); os.remove(secret)
  local mcode, mout = hook(og .. '/does-not-exist', og)
  check('hook: a folder that does not exist is a quiet no-op', mcode == 0 and mout == '', mout)
  vim.fn.delete(og, 'rf')
end
-- ---- 4.11: the shared plan helpers (lua/workflow/plan.lua), used by nvim and nvim-local ----
do
  local wp = require('workflow.plan')
  check('shared: plan_store uses the shared module', ps.shared == wp and ps.checklist_items == ps.checklist_items and ps.sanitize_branch('a/b') == wp.sanitize_branch('a/b'))
  check('shared: locate matches nvim-local', wp.locate().rel == ps.get_plan_info().rel_plan_path and wp.locate().path == ps.get_plan_info().plan_path, { wp.locate(), ps.get_plan_info().rel_plan_path })
  local T = GOOD:gsub('add tests', 'add tests\n- [ ] **3** ship it')
  local done, total = wp.progress(T)
  check('shared: progress counts checklist steps only', done == 0 and total == 3, { done, total })
  local m1 = wp.mark_done(T, 2)
  check('shared: mark_done marks the step', m1 and m1:find('%- %[x%] %*%*2%*%* add tests') ~= nil and select(1, wp.progress(m1)) == 1, m1)
  check('shared: Active step moves to the first unfinished step', wp.field_value(m1, 'Active step') == '1 write greet', wp.field_value(m1, 'Active step'))
  check('shared: nothing else changes', (m1:gsub('%[x%] %*%*2%*%*', '[ ] **2**'):gsub('Active step:%*%* [^\n]*', 'X')) == (T:gsub('Active step:%*%* [^\n]*', 'X')))
  check('shared: an already-done step is refused', select(2, wp.mark_done(m1, 2)) == 'step 2 is already done')
  check('shared: a missing step is refused', select(2, wp.mark_done(T, 9)) == 'no step 9 in the checklist')
  local all = wp.mark_done(wp.mark_done(m1, 1), 3)
  check('shared: the last step leaves "all steps done"', wp.field_value(all, 'Active step') == 'all steps done', wp.field_value(all, 'Active step'))
  -- Same result as nvim-local's own marking (:LocalDone), so a plan marked in either setup reads the same.
  wf(plan, T)
  wp.pick_done(2)
  local from_nvim = rd(plan)
  wf(plan, T)
  ps.mark_step_done(2)
  check('shared: marking a step in nvim writes the same file as nvim-local\'s :LocalDone', from_nvim ~= nil and rd(plan) == from_nvim, { rd(plan), from_nvim })
  -- The label for headers: from the current folder's plan, cached briefly.
  wf(plan, T)
  vim.wait(2100, function() return false end)
  check('shared: label shows progress', wp.label() == 'plan:0/3', wp.label())
  wf(plan, m1)
  check('shared: label is cached for a moment', wp.label() == 'plan:0/3')
  vim.wait(2100, function() return false end)
  check('shared: then reads the plan again', wp.label() == 'plan:1/3', wp.label())
  os.remove(plan)
  vim.wait(2100, function() return false end)
  check('shared: no plan, no label', wp.label() == nil)
  -- open() from a chat or other special window opens the plan elsewhere, never in that window.
  wf(plan, T)
  vim.cmd('enew'); vim.bo.buftype = 'nofile'; vim.bo.filetype = 'AgenticChat'
  local chatwin, chatbuf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  local only = #vim.api.nvim_tabpage_list_wins(0) == 1
  check('shared: open() works from a chat window', wp.open() == true and vim.api.nvim_buf_get_name(0) == plan, vim.api.nvim_buf_get_name(0))
  check('shared: ...and leaves the chat window showing the chat', vim.api.nvim_win_get_buf(chatwin) == chatbuf and vim.api.nvim_get_current_win() ~= chatwin, { only = only })
  vim.cmd('only')
  os.remove(plan)
  check('shared: open() without a plan says so and opens nothing', wp.open() == false)
  -- Unsaved edits in an open plan: <leader>aP shows that buffer; <leader>ak refuses (a later :w would undo it).
  wf(plan, T)
  vim.cmd('edit ' .. vim.fn.fnameescape(plan))
  local pbuf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(pbuf, 0, 1, false, { '# Plan: edited, not saved' })
  vim.cmd('enew')
  check('shared: open() with unsaved edits shows that buffer (no E37)', wp.open() == true and vim.api.nvim_get_current_buf() == pbuf)
  wp.pick_done(3)
  check('shared: pick_done refuses while the plan has unsaved edits', not (rd(plan) or ''):find('%[x%] %*%*3%*%*'), rd(plan))
  vim.cmd('edit! ' .. vim.fn.fnameescape(plan))
  wp.pick_done(3)
  check('shared: ...and once saved, marks it and reloads the open buffer', (rd(plan) or ''):find('%[x%] %*%*3%*%*') ~= nil
    and table.concat(vim.api.nvim_buf_get_lines(pbuf, 0, -1, false), '\n'):find('%[x%] %*%*3%*%*') ~= nil)
  vim.cmd('bwipeout! ' .. pbuf)
  os.remove(plan)
  -- pick_done with a number marks without the picker and writes the file.
  wf(plan, T)
  wp.pick_done(3)
  check('shared: pick_done(3) marks step 3 in the file', (rd(plan) or ''):find('%- %[x%] %*%*3%*%* ship it') ~= nil, rd(plan))
  os.remove(plan)
end
-- ---- 4.12: claude/conventions.md (what the Claude Code skills write) parses with nvim-local's code ----
do
  local repo = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h')
  local conv = rd(repo .. '/claude/conventions.md') or ''
  local blocks = {}
  for body in conv:gmatch('```markdown\n(.-)\n%s*```') do table.insert(blocks, (body:gsub('\n  ', '\n'))) end
  local function block(prefix) for _, b in ipairs(blocks) do if vim.trim(b):find('^' .. vim.pesc(prefix)) then return vim.trim(b) end end end
  local P, S, T, ST, G = block('# Plan:'), block('# Spec:'), block('# NNN:'), block('## Status'), block('# Grill:')
  check('conventions: every example block found', P and S and T and ST and G, #blocks)
  -- The plan.
  local items = ps.checklist_items(P or '')
  check('conventions plan: two steps, numbered, the ticket step named by its file', #items == 2 and items[1].number == 1 and items[1].text == '001-<slug>: <title>' and not items[1].checked, items)
  check('conventions plan: Active step and Latest Handoff read', ps._field_value(P or '', 'Active step') == '1 001-<slug>: <title>' and (ps._field_value(P or '', 'Latest Handoff') or ''):find('^Done: ') ~= nil)
  local saved_plan = rd(plan)
  local pr = cmd(chat(), { mode = 'replace', content = P or '' })
  check('conventions plan: the plan tool accepts it as a plan', pr.status == 'success', pr)
  if saved_plan then wf(plan, saved_plan) else os.remove(plan) end
  -- The spec.
  local ex = ps.spec_examples(S or '')
  check('conventions spec: Behaviour items and one example each', vim.deep_equal(ex.items, { 1, 2 }) and #ex.missing == 0 and ex.examples[1] ~= nil, ex)
  local rv = require('local_ai.lib.review')
  check("conventions spec: /review's item list", #rv.check_items({ { rel = '.ai/specs/x.md', text = S or '' } }) == 2)
  -- The ticket.
  local spec_rel, scope = rv.linked_spec(T or '')
  check("conventions ticket: its spec line and items", spec_rel == '.ai/specs/<slug>.md' and scope and scope['2'] and scope['3'], { spec_rel, scope })
  local acc = rv.check_items({ { rel = '.ai/tickets/x.md', text = T or '' } })
  check('conventions ticket: one acceptance item, not the examples', #acc == 1 and acc[1].id == 'A1', acc)
  check('conventions ticket: the approval line /implement reads', require('local_ai.lib.test_gate').approved_in((T or '') .. '\n\n' .. (ST or '')) == '<test file>, <test file>')
  -- The grill record matches what nvim-local saves.
  check('conventions grill: header as nvim-local writes it', (G or ''):find('^# Grill: <topic>\n\nAgreed with the user in /grill %(') ~= nil, G)
  -- Words the skills quote must match the code.
  check('conventions: the branch file name example', ps.sanitize_branch('feat/foo') == 'feat-foo' and conv:find('`feat/foo` → `feat-foo`', 1, true) ~= nil)
  local tt = rd(repo .. '/claude/skills/to-tickets/SKILL.md') or ''
  check('/to-tickets skill names the approval words code accepts', vim.iter(ps.APPROVAL_WORDS):all(function(w) return tt:find(w, 1, true) ~= nil end)
    and vim.iter(ps.APPROVAL_WORDS):all(function(w) return ps.user_approves(w) end), ps.APPROVAL_WORDS)
  check('/implement skill writes the approval line test_gate reads', (rd(repo .. '/claude/skills/implement/SKILL.md') or ''):find(require('local_ai.lib.test_gate').APPROVED_LINE, 1, true) ~= nil)
end
print(string.format('RESULT plan_store_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
