-- Automated real-session smoke test: the manual walkthrough (manual-smoke.md), driven by script
-- against the running llama-server at the DEFAULT thresholds (Gemma 4 12B: 28k post-step, 39k warn, 45k hard,
-- 53,248-token chat share of the 73,728 pool; read from Context Guard's active config at the end).
-- Real @{agent} edits and commands, approved with the real approval key (g2); real keymaps
-- (<leader>ac/aP/ah/ak, Ctrl-S, q). Run via `tests/run.sh --session`, which starts this inside a fresh
-- practice project from make-smoke-repo.sh. Takes ~30-60 min.
--
-- MECH  = mechanics (Context Guard, plan store, commands, keymaps): failures fail the run.
-- MODEL = what the model did: reported, never fails the run.
-- SKIP  = condition not reached in this session (e.g. a chat never got to the hard limit).
io.stdout:setvbuf("line") -- results reach the log even if the run is killed by its time limit
local results = { MECH = { 0, 0 }, MODEL = { 0, 0 }, SKIP = 0 }
local function check(kind, row, name, cond, extra)
  local r = results[kind]
  r[cond and 1 or 2] = r[cond and 1 or 2] + 1
  io.stdout:write(string.format('%s %-5s %-4s %s %s\n', cond and 'ok  ' or 'FAIL', kind, row, name,
    (not cond and extra ~= nil) and vim.inspect(extra, { newline = ' ', indent = '' }):sub(1, 400) or ''))
end
local function skip(row, name, why)
  results.SKIP = results.SKIP + 1
  io.stdout:write(string.format('SKIP %-5s %-4s %s (%s)\n', '', row, name, why))
end
local function info(msg) io.stdout:write('info ' .. msg .. '\n') end

-- ---------------------------------------------------------------------------------------------
-- Observation: notifications, chat events, approvals, token peaks.
local notes = {}
-- Where the server log ends now, so the end-of-run check reads only this session's lines.
local server_log_start = (function()
  local f = io.open(vim.fn.expand('~/.local/state/nvim-local/server.log'), 'r')
  if not f then return 0 end
  local size = f:seek('end'); f:close(); return size
end)()
local orig_notify = vim.notify
vim.notify = function(msg, level, opts)
  table.insert(notes, { msg = tostring(msg), level = level or vim.log.levels.INFO })
  return orig_notify(msg, level, opts)
end
local inflight, tools_running, last_event = {}, {}, vim.uv.now()
local done_count, approvals = {}, {}
local function on(pattern, fn)
  vim.api.nvim_create_autocmd('User', { pattern = pattern, callback = function(ev) last_event = vim.uv.now(); fn(ev.data or {}) end })
end
local submits = {} -- [bufnr] = requests sent, ever (inflight is reset by ChatDone)
on('CodeCompanionChatSubmitted', function(d) if d.bufnr then inflight[d.bufnr] = (inflight[d.bufnr] or 0) + 1; submits[d.bufnr] = (submits[d.bufnr] or 0) + 1 end end)
on('CodeCompanionChatDone', function(d)
  -- ChatSubmitted fires for every request, including each automatic resend of tool results, but
  -- ChatDone fires once when the whole turn ends; so Done resets the count instead of subtracting.
  if d.bufnr then inflight[d.bufnr] = 0; done_count[d.bufnr] = (done_count[d.bufnr] or 0) + 1 end
end)
on('CodeCompanionChatStopped', function(d) if d.bufnr then inflight[d.bufnr] = 0 end end)
on('CodeCompanionToolsStarted', function(d) if d.bufnr then tools_running[d.bufnr] = true end end)
on('CodeCompanionToolsFinished', function(d) if d.bufnr then tools_running[d.bufnr] = false end end)

local function feed(keys)
  keys = keys:gsub('<leader>', vim.g.mapleader or '\\')
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), 'mx', false)
end
local function focus_buf(bufnr)
  local win = vim.fn.bufwinid(bufnr)
  if win ~= -1 then vim.api.nvim_set_current_win(win) else vim.api.nvim_win_set_buf(0, bufnr) end
  vim.cmd('stopinsert')
end

-- Every tool the model runs, in order: { name, bufnr, approved = bool, arg = short summary }.
-- CodeCompanion asks about a command (named prompt) BEFORE it fires ToolStarted, but confirms an
-- edit (diff prompt, no name) AFTER ToolStarted. So a named prompt is held until that tool starts,
-- and a nameless one belongs to the latest tool started in that chat.
local tool_log, last_tool, asked_pending = {}, {}, {}
local EDIT_TOOLS = { create_file = true, edit_file = true, overwrite_file = true, delete_file = true }
on('CodeCompanionToolStarted', function(d)
  local a = type(d.args) == 'table' and (d.args.filepath or d.args.path or d.args.cmd) or nil
  local entry = { name = d.tool or '?', bufnr = d.bufnr, approved = false, arg = a and tostring(a):sub(1, 60) or nil, path = type(d.args) == 'table' and (d.args.filepath or d.args.path) or nil }
  local key = tostring(d.bufnr) .. ':' .. entry.name
  if (asked_pending[key] or 0) > 0 then
    asked_pending[key] = asked_pending[key] - 1
    entry.approved = true
  end
  table.insert(tool_log, entry)
  if d.bufnr then last_tool[d.bufnr] = entry end
end)
-- How each tool ended: CodeCompanion records it on the chat just before ToolFinished. An edit that
-- failed (its text not found) showed no diff, so there was nothing to approve (seen in --session).
on('CodeCompanionToolFinished', function(d)
  local t = d.bufnr and last_tool[d.bufnr]
  if t and t.name == d.name then
    local okc, c = pcall(function() return require('codecompanion').buf_get_chat(d.bufnr) end)
    t.status = okc and type(c) == 'table' and c.tools and c.tools.status or nil
  end
end)
local function tools_since(n)
  local out = {}
  for i = n + 1, #tool_log do
    local t = tool_log[i]
    table.insert(out, t.name .. (t.arg and ('(' .. t.arg .. ')') or '') .. (t.approved and ' [asked]' or ''))
  end
  return out
end

-- Approve every tool request the way you would: the real Accept key (g2) in the chat buffer.
on('CodeCompanionToolApprovalRequested', function(d)
  local t = d.bufnr and last_tool[d.bufnr]
  if d.name then
    local key = tostring(d.bufnr) .. ':' .. d.name
    asked_pending[key] = (asked_pending[key] or 0) + 1
  elseif t then
    t.approved = true
  end
  table.insert(approvals, d.name or ('diff:' .. (t and t.name or '?')))
  vim.defer_fn(function()
    if d.bufnr and vim.api.nvim_buf_is_valid(d.bufnr) then
      focus_buf(d.bufnr)
      feed('g2')
    end
  end, 300)
end)

local cc, cg, ps, title
local peak = {} -- [bufnr] = highest token count seen
local function track_tokens()
  for bufnr, _ in pairs(_G.codecompanion_chat_metadata or {}) do
    local t = cg.get_tokens(bufnr)
    if t > (peak[bufnr] or 0) then peak[bufnr] = t end
  end
end
local function busy()
  for _, n in pairs(inflight) do if n > 0 then return true end end
  for _, r in pairs(tools_running) do if r then return true end end
  for bufnr, _ in pairs(_G.codecompanion_chat_metadata or {}) do
    local st = cg.get_status(bufnr)
    if st and st.rolling then return true end
    local c = cc.buf_get_chat and select(2, pcall(cc.buf_get_chat, bufnr))
    if type(c) == "table" and (c.current_request or c._turn_in_progress) then return true end
  end
  return false
end
local function why_busy()
  local out = {}
  for b, n in pairs(inflight) do if n > 0 then table.insert(out, 'request in flight in chat ' .. b) end end
  for b, r in pairs(tools_running) do if r then table.insert(out, 'tools running in chat ' .. b) end end
  for b, _ in pairs(_G.codecompanion_chat_metadata or {}) do
    local st = cg.get_status(b)
    if st and st.rolling then table.insert(out, 'handoff in progress in chat ' .. b) end
    local c = cc.buf_get_chat and select(2, pcall(cc.buf_get_chat, b))
    if type(c) == "table" and (c.current_request or c._turn_in_progress) then table.insert(out, 'CodeCompanion turn open in chat ' .. b) end
  end
  return #out > 0 and table.concat(out, '; ') or 'idle'
end
-- Wait until no request, tool or handoff is running anywhere and nothing has happened for 6 s.
-- Prints what is still busy every 2 minutes and on a timeout, so a stall shows its cause.
local function settle(timeout_ms)
  local limit, t0 = timeout_ms or 900000, vim.uv.now()
  local ok = false
  while not ok and vim.uv.now() - t0 < limit do
    ok = vim.wait(math.min(120000, limit - (vim.uv.now() - t0)), function()
      track_tokens()
      return not busy() and (vim.uv.now() - last_event) > 6000
    end, 250)
    if not ok then
      info(string.format('still waiting after %d s: %s', math.floor((vim.uv.now() - t0) / 1000), why_busy()))
    end
  end
  track_tokens()
  return ok
end
local function chat() return cc.last_chat() end
local function input_buf(c) return c.ui and (c.ui.input_bufnr or (c.ui.input and c.ui.input.bufnr)) end
local function type_message(c, text)
  local ib = input_buf(c)
  local keep = {}
  for _, l in ipairs(vim.api.nvim_buf_get_lines(ib, 0, -1, false)) do
    if l:match('^>') then table.insert(keep, l) else break end
  end
  if #keep > 0 then table.insert(keep, '') end
  vim.list_extend(keep, vim.split(text, '\n'))
  vim.api.nvim_buf_set_lines(ib, 0, -1, false, keep)
  return ib
end
-- Send with the real Ctrl-S key in the prompt box; falls back to chat:submit() only if the key did nothing.
local function send(text, opts)
  opts = opts or {}
  local c = chat()
  local ib = type_message(c, text)
  local before = inflight[c.bufnr] or 0
  local win = vim.fn.bufwinid(ib)
  local by_key = false
  if win ~= -1 then
    vim.api.nvim_set_current_win(win); vim.cmd('stopinsert')
    feed('<C-s>')
    by_key = vim.wait(3000, function() return (inflight[c.bufnr] or 0) > before or (done_count[c.bufnr] or 0) > 0 and (inflight[c.bufnr] or 0) > 0 end, 50)
  end
  if not by_key then c:submit() end
  if opts.no_wait then return c, by_key end
  settle(opts.timeout)
  return c, by_key
end
local function plan_text()
  local f = io.open(ps.get_plan_info().plan_path); if not f then return nil end
  local s = f:read('*a'); f:close(); return s
end
local function last_reply(c)
  for i = #c.messages, 1, -1 do if c.messages[i].role == 'llm' and (c.messages[i].content or '') ~= '' then return c.messages[i].content end end
  return ''
end
local function notes_since(n) local out = {} for i = n + 1, #notes do table.insert(out, notes[i].msg) end return out end
local function note_since(n, pat) for i = n + 1, #notes do if notes[i].msg:find(pat) then return notes[i].msg end end end
local function run_tests()
  local out = vim.fn.system({ 'python3', '-m', 'unittest', '-v' })
  return vim.v.shell_error == 0, out
end
local function file_has(path, pat)
  local f = io.open(path); if not f then return false end
  local s = f:read('*a'); f:close(); return s:find(pat) ~= nil
end
local root = vim.fn.getcwd()
-- Run one test from the ORIGINAL tests/test_store.py (as committed) against the current code, so a
-- model that edits or deletes the failing test can't make the task look done.
local function original_test_passes(name)
  local src = vim.fn.system({ 'git', '-C', root, 'show', 'HEAD:tests/test_store.py' })
  if vim.v.shell_error ~= 0 then return false, 'could not read the original test file' end
  local path = vim.fn.tempname() .. '.py'
  vim.fn.writefile(vim.split(src, '\n', { plain = true }), path)
  local py = table.concat({
    'import sys, types, unittest',
    'sys.path.insert(0, ".")',
    'm = types.ModuleType("original_tests")',
    'exec(compile(open(sys.argv[1]).read(), "original_tests", "exec"), m.__dict__)',
    'suite = unittest.defaultTestLoader.loadTestsFromName(sys.argv[2], m)',
    'r = unittest.TextTestRunner(verbosity=2).run(suite)',
    'sys.exit(0 if r.wasSuccessful() else 1)',
  }, '\n')
  local res = vim.system({ 'python3', '-c', py, path, name }, { cwd = root, text = true }):wait(60000)
  os.remove(path)
  return res.code == 0, (res.stdout or '') .. (res.stderr or '')
end

local ok, err = xpcall(function()
  -- Row 1: startup ------------------------------------------------------------------------------
  local msgs = vim.fn.execute('messages')
  check('MECH', '1', 'startup shows no errors', not msgs:find('Invalid plugin spec') and not msgs:find('E5108') and not msgs:find('Error detected'), msgs)

  -- Row 2: <leader>ac opens the chat ----------------------------------------------------------------
  feed('<leader>ac')
  vim.wait(8000, function() return package.loaded['local_ai.lib.context_guard'] ~= nil and require('codecompanion').last_chat() ~= nil end, 100)
  cc, cg, ps = require('codecompanion'), require('local_ai.lib.context_guard'), require('local_ai.lib.plan_store')
  title = require('codecompanion.interactions.chat.ui.title')
  local c = chat()
  check('MECH', '2', '<leader>ac opens a chat', c ~= nil and vim.fn.bufwinid(c.bufnr) ~= -1)
  local wb = tostring(select(2, pcall(title.render, c.bufnr)))
  check('MECH', '2', 'winbar shows Local chat and the model', wb:find('Local chat', 1, true) and wb:find('gemma', 1, true), wb)
  local ctx = table.concat(vim.api.nvim_buf_get_lines(input_buf(c), 0, -1, false), '\n')
  check('MECH', '2', 'input box has the context block with update_plan', ctx:find('^> Context:') and ctx:find('<tool>update_plan</tool>', 1, true), ctx)

  -- Row 3: :LocalPlan opens the branch plan --------------------------------------------------------
  vim.cmd('tabnew')
  vim.cmd('LocalPlan')
  check('MECH', '3', ':LocalPlan opens the branch plan', vim.api.nvim_buf_get_name(0):find('%.ai/plans/feat%-inventory%-improvements%.md$') ~= nil, vim.api.nvim_buf_get_name(0))
  vim.cmd('silent! bwipeout!'); vim.cmd('silent! tabclose')

  -- Row 4: make the plan -------------------------------------------------------------------------
  local _, by_key = send("@{agent} Read TASK.md and make a plan for all three tasks with update_plan. Don't change any code yet.")
  check('MECH', '4', 'Ctrl-S in the prompt box sends the message', by_key)
  local p = plan_text() or ''
  local items = ps.checklist_items(p)
  check('MODEL', '4', 'plan created in the branch file with 3 steps', #items == 3, p)
  check('MODEL', '4', 'every step [ ] after planning only', #items > 0 and vim.iter(items):all(function(it) return not it.checked end), items)
  if p ~= '' then
    wb = tostring(select(2, pcall(title.render, chat().bufnr)))
    check('MECH', '4', 'winbar shows plan progress', wb:find('plan:%d+/%d+') ~= nil, wb)
  else
    skip('4', 'winbar shows plan progress', 'no plan was created')
  end

  -- Rows 5-6: task 1 with approvals ---------------------------------------------------------------
  local n_appr, n_notes, n_tools = #approvals, #notes, #tool_log
  send('@{agent} Do task 1 from TASK.md only (not tasks 2 or 3). Run the tests with `python3 -m unittest -v` before and after, then mark the step done in the plan.')
  local asked = vim.list_slice(approvals, n_appr + 1)
  info('approvals during task 1: ' .. table.concat(asked, ', '))
  info('tools during task 1: ' .. table.concat(tools_since(n_tools), ', '))
  check('MECH', '5', 'edits and commands asked for approval (accepted with g2)', #asked > 0, asked)
  local unasked = {}
  for i = n_tools + 1, #tool_log do
    local t = tool_log[i]
    -- An edit to a path that doesn't exist failed before any diff was shown (seen live: the model
    -- mistyped a temp path, then retried with the right one, which was approved): nothing to approve.
    -- Only edits of an existing file: a successful delete_file also leaves no file behind, and
    -- create_file targets a file that didn't exist.
    local failed_edit = (t.name == 'edit_file' or t.name == 'overwrite_file') and type(t.path) == 'string'
      and vim.fn.filereadable(vim.fn.fnamemodify(t.path, ':p')) == 0
    failed_edit = failed_edit or (EDIT_TOOLS[t.name] and t.status == 'error')
    if (EDIT_TOOLS[t.name] or t.name == 'run_command') and not t.approved and not failed_edit then
      table.insert(unasked, t.name .. ' ' .. tostring(t.arg) .. ' (status ' .. tostring(t.status) .. ')')
    end
  end
  check('MECH', '5', 'every file edit and command got its own approval prompt', #unasked == 0, unasked)
  local t1, t1_out = original_test_passes('InventoryTests.test_remove_more_than_stock_raises')
  check('MODEL', '5', 'task 1 fixed (the original test passes against the new code)', t1, t1_out:sub(-600))
  if not file_has(root .. '/tests/test_store.py', 'def test_remove_more_than_stock_raises') then
    info('the model renamed or removed the original failing test test_remove_more_than_stock_raises')
  end
  p = plan_text() or ''
  local marked1 = vim.iter(ps.checklist_items(p)):any(function(it) return it.checked end)
  check('MODEL', '6', 'a step marked [x] after task 1', marked1, p)
  local post = note_since(n_notes, 'Context rollover %(post%-step')
  if post then
    check('MECH', '6', 'post-step rollover happened', true)
  else
    info('no post-step rollover after task 1 (tokens peaked at ' .. tostring(peak[c.bufnr]) .. ')')
  end

  -- Row 7: task 2 pushes the chat towards warn / hard ---------------------------------------------------
  n_notes = #notes
  send('@{agent} Do task 2 from TASK.md only, including its tests. Run the tests after, then mark the step done in the plan.')
  local _, t2_out = run_tests()
  check('MODEL', '7', 'task 2 implemented (total_value + footer)', file_has(root .. '/inventory/store.py', 'def total_value') and file_has(root .. '/inventory/report.py', 'Total value'), t2_out:sub(-400))

  -- Row 8: the (possibly fresh) chat continues from the plan ------------------------------------------
  send("What's done and what's next? Answer from the plan in two lines.")
  local reply = last_reply(chat())
  local rl = reply:lower()
  check('MODEL', '8', 'chat states progress and the next task', (rl:find('done') or rl:find('complete') or rl:find('finished')) and rl:find('next'), reply:sub(1, 300))

  -- Row 9: handoff content ------------------------------------------------------------------------
  p = plan_text() or ''
  local any_roll = note_since(0, 'Context rollover')
  if any_roll then
    check('MECH', '9', 'rollover wrote the Facts line', p:find('%*%*Facts %(auto') ~= nil, p)
    check('MECH', '9', 'Facts line has the test result (.ai/test-command)', (p:match('%*%*Facts[^\n]*') or ''):find('Tests: `python3 -m unittest -q`', 1, true) ~= nil, p:match('%*%*Facts[^\n]*'))
    check('MODEL', '9', 'Latest Handoff no longer the planning text', not (ps._field_value(p, 'Latest Handoff') or ''):lower():find('no files') , ps._field_value(p, 'Latest Handoff'))
  else
    skip('9', 'Facts line / handoff content', 'no rollover yet')
  end

  -- Row 10: <leader>aH while a reply is running ----------------------------------------------------------
  n_notes = #notes
  local c10 = send('@{agent} Do task 3 from TASK.md, including its test. Run the tests after, then mark the step done in the plan.', { no_wait = true })
  vim.wait(20000, function() return (inflight[c10.bufnr] or 0) > 0 end, 50)
  focus_buf(c10.bufnr)
  feed('<leader>aH')
  check('MECH', '10', '<leader>aH during a reply is refused', note_since(n_notes, 'wait for the current turn') ~= nil, notes_since(n_notes))
  settle()
  check('MODEL', '10', 'task 3 implemented (csv module)', file_has(root .. '/inventory/report.py', 'import csv'))

  -- Row 11: <leader>aH when idle -------------------------------------------------------------------------
  n_notes = #notes
  local before_buf = chat().bufnr
  focus_buf(before_buf)
  feed('<leader>aH')
  settle()
  local roll = note_since(n_notes, 'Context rollover %(manual handoff%)')
  check('MECH', '11', '<leader>aH hands off and opens a fresh chat', roll ~= nil and chat().bufnr ~= before_buf, notes_since(n_notes))
  check('MODEL', '11', 'model wrote the handoff itself (not the auto fallback)', roll ~= nil and roll:find('written by the model') ~= nil, roll)
  local h11 = ps.get_handoff() or ''
  check('MECH', '11', 'Latest Handoff written (model or auto), never empty', h11 ~= '', h11)

  -- Row 12: stop a reply with q, then hand off straight away --------------------------------------------
  local c12 = send('Write a 300-word description of the inventory package, module by module.', { no_wait = true })
  vim.wait(20000, function() return (inflight[c12.bufnr] or 0) > 0 end, 50)
  vim.wait(1500, function() return false end)
  focus_buf(c12.bufnr)
  n_notes = #notes
  feed('q')
  vim.wait(5000, function() return (inflight[c12.bufnr] or 0) == 0 end, 50)
  check('MECH', '12', 'q stops the reply', (inflight[c12.bufnr] or 0) == 0)
  feed('<leader>aH')
  check('MECH', '12', 'handoff starts right after stopping', note_since(n_notes, 'running handoff') ~= nil and not note_since(n_notes, 'already in progress'), notes_since(n_notes))
  settle()
  check('MECH', '12', 'nothing was queued behind the stopped turn', note_since(n_notes, 'Message queued') == nil, notes_since(n_notes))
  -- (`q` always makes CodeCompanion log an empty `_submit_http` error for the killed request; that's
  -- expected noise.) The handoff is a separate request now; it must complete, not be cut short.
  check('MECH', '12', 'handoff after a stop completes (not cut short)', note_since(n_notes, 'Context rollover') ~= nil and note_since(n_notes, 'cut short') == nil, notes_since(n_notes))

  -- Row 13: :LocalPlanAttach outside a chat ---------------------------------------------------------------
  vim.cmd('tabnew')
  n_notes = #notes
  vim.cmd('LocalPlanAttach')
  check('MECH', '13', ':LocalPlanAttach in a plain buffer warns', note_since(n_notes, 'not a CodeCompanion chat') ~= nil, notes_since(n_notes))
  vim.cmd('silent! tabclose')
  local user_marked = {}

  -- Row 13b: <leader>ak marks a step yourself -------------------------------------------------------------
  local before_list = ps.unchecked_steps()
  if #before_list > 0 then
    local picked
    local orig_select = vim.ui.select
    vim.ui.select = function(items_, _, on_choice) picked = items_[1]; on_choice(items_[1]) end
    feed('<leader>ak')
    vim.ui.select = orig_select
    local after_list = ps.unchecked_steps()
    check('MECH', '13b', '<leader>ak marks the picked step done', picked and not vim.iter(after_list):any(function(it) return it.number == picked.number end), { picked = picked, left = after_list })
    if picked then user_marked[picked.number] = true end
    settle()
  else
    skip('13b', '<leader>ak marks a step', 'all steps already done')
  end

  -- Row 13c: the model marks a step you say is finished ---------------------------------------------------
  local left = ps.unchecked_steps()
  if #left > 0 then
    local target = left[1]
    user_marked[target.number] = true
    send('Step ' .. target.number .. ' (' .. target.text .. ') is finished. Update the plan.')
    check('MECH', '13c', 'the step you said is finished is marked (from your message)', not vim.iter(ps.unchecked_steps()):any(function(it) return it.number == target.number end), plan_text())
  else
    skip('13c', 'model marks a finished step', 'all steps already done')
  end

  -- Row 14: another branch gets its own plan ---------------------------------------------------------------
  vim.fn.system({ 'git', 'checkout', '-q', '-b', 'other' })
  vim.api.nvim_exec_autocmds('FocusGained', {})
  vim.cmd('tabnew'); vim.cmd('LocalPlan')
  check('MECH', '14', ':LocalPlan on another branch opens its own plan', vim.api.nvim_buf_get_name(0):find('%.ai/plans/other%.md$') ~= nil, vim.api.nvim_buf_get_name(0))
  vim.cmd('silent! bwipeout!'); vim.cmd('silent! tabclose')
  vim.fn.system({ 'git', 'checkout', '-q', 'feat/inventory-improvements' })
  vim.api.nvim_exec_autocmds('FocusGained', {})

  -- Row 15: plan vs code --------------------------------------------------------------------------------
  local tests_ok, tests_out = run_tests()
  check('MODEL', '15', 'all tests pass at the end', tests_ok, tests_out:sub(-600))
  local claims = {}
  for _, it in ipairs(ps.checklist_items(plan_text() or '')) do
    if it.checked and not user_marked[it.number] then
      local t = it.text:lower()
      local backed = (t:find('negative') or t:find('remove') or t:find('insufficient')) and t1
        or (t:find('total') and file_has(root .. '/inventory/store.py', 'def total_value'))
        or (t:find('csv') and file_has(root .. '/inventory/report.py', 'import csv'))
      if not backed then table.insert(claims, it.number .. ' ' .. it.text) end
    end
  end
  check('MODEL', '15', 'every step the model marked [x] has matching code', #claims == 0, claims)

  -- Thresholds at default settings, over the whole session -------------------------------------------------
  local maxpeak = 0
  for _, t in pairs(peak) do maxpeak = math.max(maxpeak, t) end
  local cfgc, CTX = cg.config(), 53248 -- CTX: the chat's share (presets.ini ctx-size - slots.SIDE_TOKENS)
  info(('token peak in any chat: %d (post-step %d, warn %d, hard %d, context %d)'):format(maxpeak, cfgc.post_step_tokens, cfgc.warn_tokens, cfgc.hard_tokens, CTX))
  if maxpeak >= cfgc.warn_tokens then
    check('MECH', '7', 'soft warning shown once a chat passed warn_tokens', note_since(0, 'soft warning') ~= nil)
  else
    skip('7', 'soft warning at warn_tokens', 'no chat reached ' .. cfgc.warn_tokens)
  end
  if maxpeak >= cfgc.hard_tokens then
    check('MECH', '7', 'hard-limit rollover once a chat passed hard_tokens', note_since(0, 'Context rollover %(hard limit') ~= nil)
  else
    skip('7', 'hard-limit rollover at hard_tokens', 'no chat reached ' .. cfgc.hard_tokens)
  end
  check('MECH', '-', 'no chat ran past the context', maxpeak < CTX, maxpeak)
  -- A request over the context is rejected by the server and never shows up as a token peak (seen in
  -- --session: a 16,779-token request while the peak read 16,248). Look in the server log since the start.
  local sl = io.open(vim.fn.expand('~/.local/state/nvim-local/server.log'), 'r')
  local over = 0
  if sl then
    sl:seek('set', server_log_start or 0)
    for line in sl:lines() do
      if line:find('exceeds the available context size', 1, true) then over = over + 1 end
    end
    sl:close()
  end
  check('MECH', '-', 'no request was rejected for exceeding the context', over == 0, over)
  for b, t in pairs(peak) do
    if t >= cfgc.hard_tokens then
      info(string.format('chat %d peaked at %d; emergency state: %s', b, t, vim.inspect(cg.debug_state(b), { newline = ' ', indent = '' })))
    end
  end
  local rollovers = {}
  for _, n in ipairs(notes) do if n.msg:find('Context rollover') then table.insert(rollovers, n.msg) end end
  info('rollovers: ' .. #rollovers .. ' | ' .. table.concat(rollovers, ' | '))
end, debug.traceback)

if not ok then
  results.MECH[2] = results.MECH[2] + 1
  io.stdout:write('FAIL MECH  -    script error: ' .. tostring(err) .. '\n')
end
-- Save messages for collect-smoke.sh: every notification of the run (the :messages history is
-- empty in a headless run, so the file used to be blank), then :messages.
pcall(function()
  local lines = {}
  for _, n in ipairs(notes) do
    for _, l in ipairs(vim.split(n.msg, '\n')) do table.insert(lines, l) end
  end
  vim.list_extend(lines, vim.split(vim.fn.execute('messages'), '\n'))
  vim.fn.writefile(lines, root .. '/messages.txt')
end)
io.stdout:write(string.format('RESULT smoke_session_spec: mechanics %d passed, %d failed; model behaviour %d of %d; %d skipped',
  results.MECH[1], results.MECH[2], results.MODEL[1], results.MODEL[1] + results.MODEL[2], results.SKIP) .. '\n')
vim.cmd('cquit ' .. (results.MECH[2] > 0 and 1 or 0))
