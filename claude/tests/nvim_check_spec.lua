-- The in-`nvim` checks of the workflow skills (claude/nvim-check.md), automated: the real agentic.nvim
-- chat pane talking to Claude Code over ACP, in a practice project with a plan. Uses real Claude Code
-- (a few prompts). Run via claude/tests/run-nvim-check.sh, which makes the project.
--
-- Every tool request from Claude Code, Bash included, is approved the way you would ("allow once") and
-- logged; it runs in a throwaway practice project.
io.stdout:setvbuf('line')
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1 end
  io.stdout:write(string.format('%s %s %s\n', cond and 'ok  ' or 'FAIL', name,
    (not cond and extra ~= nil) and vim.inspect(extra, { newline = ' ', indent = '' }):sub(1, 500) or ''))
end
local function info(msg) io.stdout:write('info ' .. msg .. '\n') end
-- Notifications on their own lines (headless Neovim prints them without a newline).
vim.notify = function(msg) io.stdout:write('info note: ' .. tostring(msg):gsub('\n', ' ') .. '\n') end
local function rd(p) local f = io.open(p); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local root = vim.fn.getcwd()
local PLAN = root .. '/.ai/plans/feat-inventory-improvements.md'

local ok, err = xpcall(function()
  vim.wait(5000, function() return package.loaded['lazy'] ~= nil end)
  require('agentic').open({ auto_add_to_context = false })
  local SR = require('agentic.session_registry')
  local session
  vim.wait(60000, function() session = SR.current(); return session ~= nil and session.session_id ~= nil end, 200)
  check('agentic: a Claude Code session started', session ~= nil and session.session_id ~= nil)
  if not (session and session.session_id) then return end

  -- Approve each tool request (allow once) and keep a log of requests and tool calls.
  local asked, tools = {}, {}
  session.permission_manager.add_request = function(_, request, cb)
    local opt
    for _, o in ipairs(request.options or {}) do
      if o.kind == 'allow_once' then opt = o end
    end
    table.insert(asked, (request.toolCall or {}).title or '?')
    vim.schedule(function() cb(opt and opt.optionId or nil) end)
  end
  local orig_tool_call = session._on_tool_call
  session._on_tool_call = function(self, tc, replaying)
    table.insert(tools, tc)
    return orig_tool_call(self, tc, replaying)
  end
  local chat_buf = session.widget.buf_nrs.chat
  local function chat_text() return table.concat(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false), '\n') end
  -- Send a message as the input box does; wait for the reply; return the text it added.
  local function send(text, limit)
    local before = #chat_text()
    local n_tools = #tools
    if not session:_handle_input_submit(text) then return '', {} end
    vim.wait(5000, function() return session.is_generating end, 50)
    vim.wait(limit or 300000, function() return not session.is_generating end, 250)
    vim.wait(500, function() return false end)
    return chat_text():sub(before + 1), vim.list_slice(tools, n_tools + 1)
  end

  -- 1. The header: agentic's own text plus the plan's progress.
  local Config = require('agentic.config')
  local hdr = Config.headers and Config.headers.chat and Config.headers.chat({ title = 'Agentic' }, session.session_state) or ''
  check('1 header: agentic\'s own header plus plan:1/2', hdr:find('plan:1/2', 1, true) ~= nil and #hdr > #'Agentic | plan:1/2', hdr)

  -- 2. The skills in the `/` list (Claude Code sends them over ACP once the session is up).
  local input_buf = session.widget.buf_nrs.input
  local names = {}
  vim.wait(30000, function()
    names = {}
    for _, c in ipairs(vim.b[input_buf].agentic_slash_commands or {}) do names[c.word] = true end
    return names['ask-matt'] ~= nil
  end, 250)
  local want = { 'ask-matt', 'grill', 'to-spec', 'to-tickets', 'implement', 'review-diff', 'retro' }
  local missing = vim.tbl_filter(function(w) return not names[w] end, want)
  check('2 slash list: every workflow skill offered', #missing == 0, { missing = missing, offered = vim.tbl_keys(names) })

  -- 3. The plan hook ran in this session: the model knows the Active step without reading the file.
  local reply, used = send("What is the Active step of this branch's plan? Answer in one line from what you already know. Don't read files or run tools.")
  info('3 reply: ' .. vim.trim(reply):gsub('%s+', ' '):sub(1, 200))
  check('3 hook: the session started with the plan (Active step known, no file read)', reply:lower():find('second step', 1, true) ~= nil and #used == 0,
    { reply = reply:sub(-300), tools = vim.tbl_map(function(t) return t.title end, used) })

  -- 4. A skill through the pane.
  reply = send('/ask-matt')
  info('4 reply: ' .. vim.trim(reply):gsub('%s+', ' '):sub(1, 200))
  check('4 /ask-matt: a Next/Why reply', reply:find('Next:', 1, true) ~= nil and reply:find('Why:', 1, true) ~= nil, reply:sub(-300))

  -- Keys are pressed from the chat's prompt box, as you would after a reply (Normal mode).
  vim.cmd('stopinsert')
  vim.api.nvim_set_current_win(session.widget.win_nrs and session.widget.win_nrs.input or vim.api.nvim_get_current_win())

  -- 5. <leader>ak marks a step done; the header follows.
  local orig_select = vim.ui.select
  vim.ui.select = function(items, _, on_choice)
    local two = vim.iter(items):find(function(it) return it.number == 2 end)
    on_choice(two)
  end
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<leader>ak', true, false, true), 'mx', false)
  vim.ui.select = orig_select
  check('5 <leader>ak: step 2 marked in the plan file', (rd(PLAN) or ''):find('%- %[x%] %*%*2%*%* second step') ~= nil, rd(PLAN))
  vim.wait(2500, function() return false end)
  hdr = Config.headers.chat({ title = 'Agentic' }, session.session_state)
  check('5 header follows: plan:2/2', hdr:find('plan:2/2', 1, true) ~= nil, hdr)

  -- 6. <leader>aP opens the plan.
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<leader>aP', true, false, true), 'mx', false)
  local opened = vim.api.nvim_buf_get_name(0)
  check('6 <leader>aP: the plan file is open', opened == vim.fn.resolve(PLAN) or opened == PLAN, opened)
  check('6 <leader>aP: the chat pane still shows the chat', vim.api.nvim_win_get_buf(session.widget.win_nrs and session.widget.win_nrs.chat or 0) == chat_buf)

  -- 7. /review-diff from the pane: both review subagents, both reports.
  local store = root .. '/inventory/store.py'
  local s = rd(store) or ''
  local f = io.open(store, 'w'); f:write(s .. '\n\ndef stock_note(item):\n    return f"{item.sku}: {item.quantity}"\n'); f:close()
  send('/review-diff', 900000)
  -- Which subagents ran: Claude Code's own transcript of this session records each call by name.
  local subagents = {}
  local tf = vim.fn.glob((vim.env.CLAUDE_CONFIG_DIR or vim.fn.expand('~/.claude')) .. '/projects' .. '/*/' .. session.session_id .. '.jsonl', false, true)[1]
  for line in ((tf and rd(tf)) or ''):gmatch('[^\n]+') do
    local okj, d = pcall(vim.json.decode, line)
    local content = okj and type(d) == 'table' and type(d.message) == 'table' and d.message.content or nil
    for _, c in ipairs(type(content) == 'table' and content or {}) do
      if type(c) == 'table' and c.type == 'tool_use' and (c.name == 'Agent' or c.name == 'Task') and type(c.input) == 'table' then
        subagents[c.input.subagent_type or '?'] = true
      end
    end
  end
  info('7 transcript: ' .. (tf and 'found' or 'not found') .. '; subagents: ' .. table.concat(vim.tbl_keys(subagents), ', '))
  subagents.standards, subagents.spec = subagents['review-standards'], subagents['review-spec']
  check('7 /review-diff: the standards subagent ran', subagents.standards == true)
  local reviews = vim.fn.isdirectory(root .. '/.ai/reviews') == 1 and vim.fn.readdir(root .. '/.ai/reviews') or {}
  check('7 /review-diff: the standards report written', vim.iter(reviews):any(function(r) return r:match('^%d+%-%d+%-standards%.md$') end), reviews)
  info('7 spec pass: ' .. (subagents.spec and 'ran' or 'skipped (no spec in this project)'))

  info('approved: ' .. table.concat(asked, ' | '):sub(1, 400))
end, debug.traceback)
if not ok then fail = fail + 1; io.stdout:write('FAIL script error: ' .. tostring(err) .. '\n') end
io.stdout:write(string.format('RESULT nvim_check: %d passed, %d failed\n', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
