-- Live handoff tests against the running llama-server (the model nvim-local actually uses).
-- Run via `tests/run.sh --live`, which starts this in a throwaway git repo on branch feat/foo.
-- Thresholds are lowered per case so nothing needs tens of thousands of tokens of chat.
--
-- MECH checks test Context Guard / plan_store mechanics and fail the run.
-- MODEL checks record how well the model behaves; they are reported but never fail the run.
local results = { mech = { pass = 0, fail = 0 }, model = { pass = 0, fail = 0 } }
local function check(kind, name, cond, extra)
  local r = results[kind]
  if cond then
    r.pass = r.pass + 1
    print(string.format('ok   %-5s %s', kind:upper(), name))
  else
    r.fail = r.fail + 1
    print(string.format('FAIL %-5s %s %s', kind:upper(), name, extra and vim.inspect(extra, { newline = ' ', indent = '' }) or ''))
  end
end

local notes = {}
vim.notify = function(msg) table.insert(notes, tostring(msg)) end
local done = {}
vim.api.nvim_create_autocmd('User', {
  pattern = 'CodeCompanionChatDone',
  callback = function(ev)
    local b = ev.data and ev.data.bufnr
    if b then done[b] = (done[b] or 0) + 1 end
  end,
})

vim.cmd('CodeCompanionChat Toggle')
vim.wait(5000, function() return package.loaded['local_ai.lib.context_guard'] ~= nil end)
local cc = require('codecompanion')
local cg = require('local_ai.lib.context_guard')
local ps = require('local_ai.lib.plan_store')

-- Diagnostics (info lines): every update_plan call the model makes, and the plan after each case,
-- so a plan that loses its [x] marks shows who changed it.
local function info(msg) print('info ' .. msg) end
local function plan_state()
  local f = io.open(ps.get_plan_info().plan_path); if not f then return 'no plan' end
  local t = f:read('*a'); f:close()
  local items, done = ps.checklist_items(t), {}
  for _, it in ipairs(items) do if it.checked then table.insert(done, it.number) end end
  return string.format('%d steps, done=[%s], active=%s', #items, table.concat(done, ','), (t:match('%*%*Active step:%*%*%s*([^\n]*)') or '?'):sub(1, 40))
end
local orig_tool_def = ps.tool_def
ps.tool_def = function()
  local def = orig_tool_def()
  local run = def.cmds[1]
  def.cmds[1] = function(self, args)
    local before = plan_state()
    local res = run(self, args)
    local a = type(args) == 'table' and args or {}
    info(string.format('update_plan mode=%s step=%s path=%s -> %s | before: %s | after: %s', tostring(a.mode), tostring(a.step_match), tostring(a.path),
      type(res) == 'table' and (tostring(res.status) .. ' ' .. tostring(res.data):gsub('\n', ' '):sub(1, 90)) or '?', before, plan_state()))
    return res
  end
  return def
end
local DEFAULTS = { post_step_tokens = 28000, warn_tokens = 39000, hard_tokens = 45000, emergency_tokens = 45000, cooldown_ms = 0 }
local NEVER = { post_step_tokens = 1e9, warn_tokens = 1e9, hard_tokens = 2e9, cooldown_ms = 0 }

local function plan_text()
  local f = io.open(ps.get_plan_info().plan_path)
  if not f then return nil end
  local s = f:read('*a'); f:close(); return s
end
local function input_buf(chat) return chat.ui and (chat.ui.input_bufnr or (chat.ui.input and chat.ui.input.bufnr)) end
-- Type into the input box the way a user does: keep the `> Context:` block (it carries the tools).
local function type_message(chat, text)
  local ib = input_buf(chat)
  local keep = {}
  for _, l in ipairs(vim.api.nvim_buf_get_lines(ib, 0, -1, false)) do
    if l:match('^>') then table.insert(keep, l) else break end
  end
  if #keep > 0 then table.insert(keep, '') end
  vim.list_extend(keep, vim.split(text, '\n'))
  vim.api.nvim_buf_set_lines(ib, 0, -1, false, keep)
end
local function send(chat, text)
  local before = done[chat.bufnr] or 0
  type_message(chat, text); chat:submit()
  vim.wait(300000, function() return (done[chat.bufnr] or 0) > before end, 100)
  vim.wait(1000, function() return false end) -- let Context Guard's post-turn check settle
end
local function notes_since(n) return vim.list_slice(notes, n + 1) end
local function any_since(n, pattern)
  for _, m in ipairs(notes_since(n)) do if m:find(pattern) then return m end end
end
local function wait_rollover(n, timeout)
  vim.wait(timeout or 300000, function() return any_since(n, 'Context rollover') ~= nil end, 200)
  return any_since(n, 'Context rollover')
end
local function next_step_text()
  local active = (plan_text() or ''):match('%*%*Active step:%*%*%s*([^\n]*)') or ''
  return active
end

local ok, err = xpcall(function()
  cg.setup(NEVER)
  local A = cc.last_chat()
  check('mech', 'new chat offers update_plan', A.tool_registry.in_use.update_plan)

  info('plan before case 1: ' .. plan_state())
  -- 1. Discussion only, no plan yet: the handoff must create the plan with every step unchecked.
  send(A, "Let's plan a tiny Python CLI greet.py: a greet(name) function, argparse, and pytest tests. Discuss the approach in 3 sentences; don't create anything yet.")
  local n = #notes
  local d0 = done[A.bufnr] or 0
  type_message(A, 'In one sentence, which part is riskiest?'); A:submit()
  vim.wait(1500, function() return false end)
  check('mech', 'handoff refused while a reply is streaming', not cg.handoff(A.bufnr, { manual = true }) and any_since(n, 'wait for the current turn'))
  vim.wait(300000, function() return (done[A.bufnr] or 0) > d0 end, 100); vim.wait(1000, function() return false end)
  n = #notes
  check('mech', 'manual handoff starts', cg.handoff(A.bufnr, { manual = true }))
  check('mech', 'second handoff refused while one runs', not cg.handoff(A.bufnr, { manual = true }) and any_since(n, 'already in progress'))
  local turns_a = 0
  for _, m in ipairs(A.messages) do if m.role == 'user' or m.role == 'llm' then turns_a = turns_a + 1 end end
  local rolled = wait_rollover(n)
  check('mech', 'manual handoff rolls over to a fresh chat', rolled and cc.last_chat().bufnr ~= A.bufnr, notes_since(n))
  local turns_after = 0
  for _, m in ipairs(A.messages) do if m.role == 'user' or m.role == 'llm' then turns_after = turns_after + 1 end end
  check('mech', 'the handoff is a separate request (no turn added to the chat)', turns_after == turns_a, { turns_a, turns_after })
  check('model', 'model wrote the handoff itself', rolled and rolled:find('written by the model'), rolled)
  local p = plan_text() or ''
  check('model', 'plan created in the branch file', p ~= '', ps.get_plan_info().rel_plan_path)
  check('model', 'plan has every section', p:find('## Goal') and p:find('%*%*Active step:%*%*') and p:find('%*%*Latest Handoff:%*%*'))
  check('model', 'no step marked done after discussion only', p ~= '' and not p:find('%[[xX]%]'), p)
  check('mech', 'rollover wrote the auto Facts line', p:find('%*%*Facts %(auto') ~= nil, p)

  info('plan before case 2: ' .. plan_state())
  -- 2. The fresh chat continues from the plan alone.
  local B = cc.last_chat()
  check('mech', 'fresh chat offers update_plan', B.tool_registry.in_use.update_plan)
  send(B, 'Without reading any files, what is the next step according to the plan? Answer in one line.')
  local reply = ''
  for i = #B.messages, 1, -1 do if B.messages[i].role == 'llm' then reply = B.messages[i].content or ''; break end end
  check('model', 'fresh chat names a plan step', reply:lower():find('greet') ~= nil, reply:sub(1, 200))

  info('plan before case 3: ' .. plan_state())
  -- 3. You say step 1 is finished: code marks it from your message; the handoff refreshes Latest Handoff.
  local before_handoff = p:match('%*%*Latest Handoff:%*%*%s*([^\n]*)')
  send(B, 'I wrote the greet(name) function myself; that step is finished.')
  n = #notes
  cg.handoff(B.bufnr, { manual = true })
  wait_rollover(n)
  p = plan_text() or ''
  check('mech', 'the step you said is finished is marked (from your message)', p:find('%[[xX]%]') ~= nil, p)
  local after_handoff = p:match('%*%*Latest Handoff:%*%*%s*([^\n]*)')
  check('mech', 'Latest Handoff never left stale (model or auto)', after_handoff ~= nil and after_handoff ~= before_handoff, after_handoff)
  check('model', 'model wrote the refreshed handoff (not the auto fallback)', after_handoff ~= nil and not after_handoff:find('^%(auto'), after_handoff)
  local nxt = ps.unchecked_steps()[1]
  check('mech', 'Active step points at the first unfinished step', nxt == nil or (p:match('%*%*Active step:%*%*%s*([^\n]*)') or ''):find('^' .. nxt.number .. ' ') ~= nil, p:match('%*%*Active step:%*%*%s*([^\n]*)'))

  info('plan before case 4: ' .. plan_state())
  -- 4. Hard limit: a chat whose second turn crosses hard_tokens rolls over by itself.
  local C = cc.chat()
  send(C, 'Reply with just OK.')
  local t = cg.get_tokens(C.bufnr)
  cg.setup(vim.tbl_extend('force', NEVER, { warn_tokens = t + 1, hard_tokens = t + 2 }))
  n = #notes
  send(C, 'Reply with just OK again.')
  check('mech', 'soft warning shown', any_since(n, 'soft warning'))
  check('mech', 'hard limit triggers an automatic rollover', wait_rollover(n) ~= nil, notes_since(n))

  info('plan before case 5: ' .. plan_state())
  -- 5. Post-step: a step marked done past post_step_tokens rolls over after the turn. Saying the
  --    step is finished marks it in code; :LocalDone is the fallback if that ever didn't match.
  cg.setup(NEVER)
  local D = cc.chat()
  send(D, 'Reply with just OK.')
  local first = ps.unchecked_steps()[1]
  check('mech', 'plan has an unfinished step to mark', first ~= nil, plan_text())
  local item = first and first.text or ''
  cg.setup(vim.tbl_extend('force', NEVER, { post_step_tokens = 1 }))
  n = #notes
  send(D, 'The step "' .. item .. '" is finished. Mark it done in the plan with update_plan and reply with one line.')
  check('mech', 'the step named in your message is marked by code', first ~= nil and not vim.iter(ps.unchecked_steps()):any(function(it) return it.number == first.number end), plan_text())
  local post = wait_rollover(n, 120000)
  if not post and first then
    -- Fallback the user has: mark it yourself with :LocalDone, which rolls over at once when past
    -- post_step_tokens.
    vim.api.nvim_set_current_buf(D.bufnr)
    vim.cmd('LocalDone ' .. first.number)
    check('mech', ':LocalDone marks the step', ps.unchecked_steps()[1] == nil or ps.unchecked_steps()[1].number ~= first.number, plan_text())
    post = wait_rollover(n, 240000)
  end
  check('mech', 'post-step rollover after a step is marked', post and post:find('post%-step'), notes_since(n))

  info('plan before case 6: ' .. plan_state())
  -- 6. Turn-1 loop guard: a new chat already over the limit warns instead of rolling over.
  cg.setup(vim.tbl_extend('force', NEVER, { post_step_tokens = 1, warn_tokens = 2, hard_tokens = 3 }))
  local E = cc.chat()
  n = #notes
  send(E, 'Reply with just OK.')
  vim.wait(3000, function() return false end)
  check('mech', 'turn-1 guard warns', any_since(n, 'turn 1 already'))
  check('mech', 'turn-1 guard does not roll over', not any_since(n, 'Context rollover') and cc.last_chat().bufnr == E.bufnr)

  info('plan before case 7: ' .. plan_state())
  -- 7. Stopping a handoff mid-way releases the lock at once.
  cg.setup(NEVER)
  local F = cc.chat()
  send(F, 'Reply with just OK.')
  n = #notes
  cg.handoff(F.bufnr, { manual = true })
  vim.wait(1500, function() return false end)
  pcall(function() F:stop() end)
  vim.wait(3000, function() return false end)
  check('mech', 'stopping a handoff cancels it', any_since(n, 'handoff cancelled'))
  check('mech', 'lock released: a new handoff starts immediately', cg.handoff(F.bufnr, { manual = true }))
  wait_rollover(n)

  info('plan before case 9: ' .. plan_state())
  -- 9. Watchdog: a handoff request that runs past handoff_timeout_ms is given up; the rollover still happens.
  cg.setup(vim.tbl_extend('force', NEVER, { handoff_timeout_ms = 1000 }))
  local H = cc.chat()
  send(H, 'Reply with just OK.')
  n = #notes
  cg.handoff(H.bufnr, { manual = true })
  local timed = wait_rollover(n, 60000)
  check('mech', 'timeout watchdog cuts the handoff short and still rolls over', timed and timed:find('took longer than 1s'), notes_since(n))
  vim.wait(5000, function() return false end) -- let the stopped request settle

  info('plan before case 10: ' .. plan_state())
  -- 10. Mid-turn emergency: a tool round pushes the estimate past emergency_tokens while the turn
  --     is still going; the agent is stopped and the handoff runs without waiting for the turn to end.
  local I = cc.chat()
  cg.setup(NEVER)
  send(I, 'Reply with just OK.')
  cg.setup(vim.tbl_extend('force', NEVER, { emergency_tokens = cg.get_tokens(I.bufnr) + 50 }))
  n = #notes
  table.insert(I.messages, { role = 'tool', content = string.rep('tool output ', 60) })
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionToolsFinished', data = { bufnr = I.bufnr } })
  check('mech', 'emergency warning fires mid-turn', any_since(n, 'mid%-turn %(emergency limit'), notes_since(n))
  local em = wait_rollover(n, 120000)
  check('mech', 'emergency handoff rolls over to a fresh chat', em and em:find('emergency @'), notes_since(n))
  check('mech', 'fresh chat after an emergency starts small', cg.get_tokens(cc.last_chat().bufnr) < 5000, cg.get_tokens(cc.last_chat().bufnr))

  info('plan before case 11: ' .. plan_state())
  -- 11. Mid-turn emergency on a REAL tool round. Stopping the chat when ToolsFinished fires doesn't
  --     cancel the request CodeCompanion has already scheduled to send the tool results back, so in a
  --     real session the agent carried on to 16k and the handoff gave up ("chat is still busy").
  vim.wait(5000, function() return false end)
  for i = 1, 3 do
    local f = io.open('notes' .. i .. '.txt', 'w')
    f:write(string.rep('Inventory note ' .. i .. ': restock widgets before Friday. ', 70)); f:close()
  end
  local J = cc.chat()
  -- The limit is armed at the first tool round, just above the chat's size then, so the first tool
  -- result crosses it. A fixed limit (2,000) was below the ~3.4k opening prompt (system prompt + tool
  -- schemas): it fired before any tool ran, and every fresh chat was over it again at once.
  cg.setup(vim.tbl_extend('force', NEVER, { emergency_tokens = 2e9 }))
  local rounds_before_em, em_seen, sent_after_em, armed_at = 0, false, 0, nil
  local grp = vim.api.nvim_create_augroup('live_spec_case11', { clear = true })
  -- ToolsStarted, not ToolsFinished: Context Guard's own ToolsFinished handler runs first and may
  -- already have fired the emergency, so counting there would miss the round that triggered it.
  vim.api.nvim_create_autocmd('User', { group = grp, pattern = 'CodeCompanionToolsStarted', callback = function(ev)
    if ev.data and ev.data.bufnr == J.bufnr and not em_seen then
      rounds_before_em = rounds_before_em + 1
      if not armed_at then
        armed_at = cg.estimate_tokens(J.bufnr) + 300 -- one notes file is ~800 tokens
        cg.config().emergency_tokens = armed_at
      end
    end
  end })
  vim.api.nvim_create_autocmd('User', { group = grp, pattern = 'CodeCompanionChatSubmitted', callback = function(ev)
    if ev.data and ev.data.bufnr == J.bufnr and em_seen and not cg.get_status(J.bufnr).phase then sent_after_em = sent_after_em + 1 end
  end })
  n = #notes
  local orig_notify = vim.notify
  vim.notify = function(msg, ...)
    if tostring(msg):find('mid%-turn %(emergency limit') and not em_seen then
      em_seen = true
      cg.config().emergency_tokens = 2e9 -- one emergency only: the fresh chat's own tool rounds must not roll over again
    end
    return orig_notify(msg, ...)
  end
  type_message(J, 'Use read_file to read notes1.txt, then notes2.txt, then notes3.txt, one file per tool call. Then summarize them in one sentence.')
  J:submit()
  local em2 = wait_rollover(n, 300000)
  vim.notify = orig_notify
  vim.api.nvim_del_augroup_by_id(grp)
  info('case 11: emergency limit armed at ' .. tostring(armed_at) .. ' tokens')
  check('model', 'model ran a tool round before the emergency (needed for case 11)', rounds_before_em > 0, rounds_before_em)
  check('mech', 'emergency on a real tool round rolls over as an emergency', em2 and em2:find('emergency @'), notes_since(n))
  check('mech', 'emergency handoff prompt was sent (not "chat is still busy")', not any_since(n, 'failed to submit handoff'), notes_since(n))
  check('mech', 'the agent did not carry on after the emergency (at most the one resend, stopped)', sent_after_em <= 1, sent_after_em)
  -- The stopped chat must end its turn: a chat left "in progress" (current_request or
  -- _turn_in_progress) after an emergency looks busy forever (the workflow run's waits all timed out).
  local j_idle = vim.wait(30000, function() return not J.current_request and not J._turn_in_progress end, 200)
  check('mech', 'the old chat is idle after the emergency rollover', j_idle, { current_request = J.current_request ~= nil, turn = J._turn_in_progress })
  cg.setup(DEFAULTS)
end, debug.traceback)

if not ok then
  results.mech.fail = results.mech.fail + 1
  print('FAIL MECH  script error: ' .. tostring(err))
end
print(string.format('RESULT handoff_live_spec: mechanics %d passed, %d failed; model behaviour %d of %d',
  results.mech.pass, results.mech.fail, results.model.pass, results.model.pass + results.model.fail))
vim.cmd('cquit ' .. (results.mech.fail > 0 and 1 or 0))
