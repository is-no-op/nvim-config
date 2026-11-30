-- Startup check: nvim-local loads with no warnings or errors, and a new chat offers all six tools,
-- including update_plan, in its `> Context:` block. No model call is made.
local issues = {}
vim.notify = function(msg, level) if (level or 0) >= vim.log.levels.WARN then table.insert(issues, tostring(msg):sub(1, 200)) end end
vim.cmd('CodeCompanionChat Toggle')
vim.wait(5000, function() return package.loaded['local_ai.lib.context_guard'] ~= nil end)
local pass, fail = 0, 0
local function check(name, cond, extra) if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra and vim.inspect(extra) or '') end end
local chat = require('codecompanion').last_chat()
check('a chat opened', chat ~= nil)
local want = { 'read_file', 'grep_search', 'file_search', 'get_changed_files', 'get_diagnostics', 'update_plan' }
for _, t in ipairs(want) do check('tool in use: ' .. t, chat and chat.tool_registry.in_use[t]) end
local ib = chat and chat.ui and (chat.ui.input_bufnr or (chat.ui.input and chat.ui.input.bufnr))
local lines = ib and vim.api.nvim_buf_get_lines(ib, 0, -1, false) or {}
check('input box starts with the context block', lines[1] == '> Context:', lines)
check('context block lists update_plan', table.concat(lines, '\n'):find('<tool>update_plan</tool>', 1, true) ~= nil, lines)
for _, c in ipairs({ 'LocalPlan', 'LocalPlanAttach', 'LocalHandoff', 'LocalDone', 'LocalModel', 'LocalReview', 'LocalPlanClean' }) do check('command :' .. c, vim.fn.exists(':' .. c) == 2) end
-- 4.11: the same <leader>a keys as nvim where both have the action (<leader>ah is history there).
local function rhs(lhs) local m = vim.fn.maparg(vim.g.mapleader .. lhs:gsub('^<leader>', ''), 'n', false, true); return m end
local aH, ah, ax = rhs('<leader>aH'), rhs('<leader>ah'), rhs('<leader>ax')
check('<leader>aH is the handoff', aH and (aH.desc or ''):find('handoff', 1, true) ~= nil, aH)
check('<leader>ah is not the handoff any more', not (ah and (ah.desc or ''):find('handoff', 1, true)), ah)
check('<leader>ax stops the reply', ax and (ax.desc or ''):find('stop', 1, true) ~= nil, ax)
check('<leader>aP and <leader>ak keep the plan keys', (rhs('<leader>aP').desc or ''):find('plan', 1, true) ~= nil and (rhs('<leader>ak').desc or ''):find('done', 1, true) ~= nil)
local title = require('codecompanion.interactions.chat.ui.title')
local ok_wb, wb = pcall(title.render, chat.bufnr)
check('chat winbar renders without error', ok_wb and tostring(wb):find('Local chat', 1, true) ~= nil, wb)
check('winbar shows no plan label when there is no plan', ok_wb and not tostring(wb):find('plan:', 1, true), wb)
local ps = require('local_ai.lib.plan_store')
ps.tool_def().cmds[1]({ chat = { bufnr = 0, messages = {} } }, { mode = 'replace', content = ps.PLAN_TEMPLATE })
vim.wait(300, function() return false end)
ok_wb, wb = pcall(title.render, chat.bufnr)
check('winbar shows plan progress once a plan exists', ok_wb and tostring(wb):find('ministral · plan:0/2', 1, true) ~= nil, wb)
local cg = require('local_ai.lib.context_guard')
_G.codecompanion_chat_metadata[chat.bufnr] = vim.tbl_extend('force', _G.codecompanion_chat_metadata[chat.bufnr] or {}, { tokens = 1000 })
table.insert(chat.messages, { role = 'llm', content = 'calling a tool' })
table.insert(chat.messages, { role = 'tool', content = string.rep('x', 350) })
check('token estimate adds tool output since the last reply', cg.estimate_tokens(chat.bufnr) == 1100, cg.estimate_tokens(chat.bufnr))
table.remove(chat.messages); table.remove(chat.messages)
check('emergency limit leaves room for a full reply (16,384 - 4,096 max_tokens)', cg.config().emergency_tokens == 12000 and cg.config().emergency_tokens + 4096 <= 16384, cg.config().emergency_tokens)
local ok_p, params = pcall(function() return chat.adapter:map_schema_to_params(chat.adapter:make_from_schema()).parameters end)
check('each reply is capped at 4096 tokens (a runaway reply cannot fill the context)', ok_p and params.max_tokens == 4096, params)
check('no warnings or errors at startup', #issues == 0, issues)

-- Only models with a presets.ini section are offered: Gemma's is commented out, so picking it would
-- send the server a model it doesn't have.
local comp = vim.fn.getcompletion('LocalModel ', 'cmdline')
check(':LocalModel completes only the models in presets.ini', vim.deep_equal(comp, { 'ministral' }), comp)
issues = {}
vim.cmd('LocalModel gemma')
check(':LocalModel gemma (no preset) is refused with where models come from', #issues == 1 and issues[1]:find('presets.ini', 1, true) ~= nil, issues)

-- A rollover that errors part-way must still clear "rolling over": a stuck phase blocks every later
-- handoff (and stalled the automated session for 28 minutes on 2026-11-28).
issues = {}
local orig_attach = ps.attach_to_chat
-- Fail only the rollover's own attach call. Order inside the rollover: opening the fresh chat
-- fires ChatCreated, whose auto-attach runs first (synchronously); the rollover's call is second.
local attach_calls = 0
ps.attach_to_chat = function(...)
  attach_calls = attach_calls + 1
  if attach_calls == 2 then error('boom (test)') end
  return orig_attach(...)
end
cg._open_fresh_chat(chat.bufnr, 'test', false)
check('rolling state set while the rollover runs', cg.get_status(chat.bufnr).rolling == true)
vim.wait(3000, function() return not cg.get_status(chat.bufnr).rolling end, 50)
ps.attach_to_chat = orig_attach
check('a rollover that errors still clears the rolling state', not cg.get_status(chat.bufnr).rolling, cg.get_status(chat.bufnr))
check('a rollover that errors is reported', #issues > 0 and issues[#issues]:find('rollover failed', 1, true) ~= nil, issues)

-- Right after `q`, the stopped turn is still open and its late ChatDone events arrive after the
-- handoff has started. They must not end the handoff before its prompt was even sent.
issues = {}
chat._turn_in_progress = true
local started = cg.handoff(chat.bufnr, { manual = true, reason = 'test' })
vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatDone', data = { bufnr = chat.bufnr } })
vim.wait(800, function() return false end)
check('handoff waits while the previous turn is still open', started and cg.get_status(chat.bufnr).phase == 'handoff_running', cg.get_status(chat.bufnr))
check('a stale ChatDone before the handoff prompt is sent does not roll over', not vim.iter(issues):any(function(m) return m:find('Context rollover', 1, true) end), issues)
chat._turn_in_progress = false
vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatStopped', data = { bufnr = chat.bufnr } })
vim.wait(300, function() return false end)
check('stopping the waiting handoff cancels it without sending', not cg.get_status(chat.bufnr).rolling, cg.get_status(chat.bufnr))
print(string.format('RESULT startup_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
