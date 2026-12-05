-- Deterministic tests for the thinking switch (lib/thinking.lua): which chat_template_kwargs a request carries.
-- Uses tests/fake_llama.py instead of the model. Run via tests/run.sh, which starts this in a throwaway git repo.
local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra and vim.inspect(extra) or '') end
end
local notes = {}
vim.notify = function(msg) table.insert(notes, tostring(msg)) end
local function rd(p) local f = io.open(p); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function wf(p, s) local f = io.open(p, 'w'); f:write(s); f:close() end

local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
local port_file, reply_file, log_file = dir .. '/port', dir .. '/reply', dir .. '/requests.log'
wf(reply_file, 'Done: x')
local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
local port = rd(port_file)
check('fake server started', port ~= nil and port ~= '', port)

local ok, err = xpcall(function()
  local T = require('local_ai.lib.thinking')
  local llm = require('local_ai.lib.llm_request')
  local url = 'http://127.0.0.1:' .. port .. '/v1/chat/completions'
  local count = 0
  -- Send one request and return the body the fake server saw.
  local function sent(model, purpose)
    local before = #vim.split(vim.trim(rd(log_file) or ''), '\n', { trimempty = true })
    local done = false
    llm.send({ url = url, model = model, messages = { { role = 'user', content = 'hi' } }, max_tokens = 50, timeout_ms = 5000, purpose = purpose },
      function() done = true end)
    vim.wait(5000, function() return done end, 20)
    local lines = vim.split(vim.trim(rd(log_file) or ''), '\n', { trimempty = true })
    check('request #' .. (count + 1) .. ' reached the server', #lines == before + 1)
    count = count + 1
    return vim.json.decode(lines[#lines])
  end

  T.register('granite-4.2-8b', true)
  T.register('ministral-3-14b', false)
  T.register('gemma-4-12b', 'toggle')
  T.set('auto')

  -- The pure policy.
  check('default mode is auto', T.get() == 'auto')
  check('auto: handoff is off', T.effective('handoff') == 'off')
  check('auto: review is low', T.effective('review') == 'low')
  check('auto: chat is low', T.effective('chat') == 'low' and T.effective(nil) == 'low')
  check('low mode wins for the handoff too', (function() T.set('low'); local r = T.effective('handoff'); T.set('auto'); return r end)() == 'low')
  check('off mode wins for chat too', (function() T.set('off'); local r = T.effective('chat'); T.set('auto'); return r end)() == 'off')
  check('an unknown mode is refused and changes nothing', T.set('medium') == false and T.get() == 'auto')
  check('kwargs: low', vim.deep_equal(T.kwargs('granite-4.2-8b', 'chat'), { enable_thinking = true, reasoning_effort = 'low' }))
  check('kwargs: off', vim.deep_equal(T.kwargs('granite-4.2-8b', 'handoff'), { enable_thinking = false }))
  check('kwargs: a model without the switch gets nil', T.kwargs('ministral-3-14b', 'handoff') == nil and T.kwargs('unknown', 'chat') == nil and T.kwargs(nil, 'chat') == nil)
  local k = T.kwargs('granite-4.2-8b', 'chat'); k.enable_thinking = false
  check('kwargs returns a copy, not the shared table', T.kwargs('granite-4.2-8b', 'chat').enable_thinking == true)

  -- Toggle style (Gemma 4: enable_thinking only, off by default, never for the handoff).
  check('style: Granite registered with true is "effort", Gemma is "toggle", Ministral none',
    T.style('granite-4.2-8b') == 'effort' and T.style('gemma-4-12b') == 'toggle' and T.style('ministral-3-14b') == nil)
  check('toggle auto: chat, review and handoff are off', T.effective('chat', 'gemma-4-12b') == 'off' and T.effective('review', 'gemma-4-12b') == 'off' and T.effective('handoff', 'gemma-4-12b') == 'off')
  T.set('on')
  check('toggle on: chat and review on, handoff still off', T.effective('chat', 'gemma-4-12b') == 'on' and T.effective('review', 'gemma-4-12b') == 'on' and T.effective('handoff', 'gemma-4-12b') == 'off')
  check('toggle on: kwargs carry no reasoning_effort', vim.deep_equal(T.kwargs('gemma-4-12b', 'chat'), { enable_thinking = true }), T.kwargs('gemma-4-12b', 'chat'))
  check('effort on: Granite thinks at the template default', vim.deep_equal(T.kwargs('granite-4.2-8b', 'chat'), { enable_thinking = true }))
  T.set('low')
  check('toggle low: same as on (no effort levels), handoff off', vim.deep_equal(T.kwargs('gemma-4-12b', 'review'), { enable_thinking = true }) and vim.deep_equal(T.kwargs('gemma-4-12b', 'handoff'), { enable_thinking = false }))
  T.set('off')
  check('toggle off: off everywhere', vim.deep_equal(T.kwargs('gemma-4-12b', 'chat'), { enable_thinking = false }))
  T.set('auto')
  check('toggle auto kwargs: explicit off', vim.deep_equal(T.kwargs('gemma-4-12b', 'chat'), { enable_thinking = false }))
  check('an unregistered style is ignored', (function() T.register('x-model', 'sometimes'); return T.supports('x-model') end)() == false)

  -- On the wire.
  local g = sent('gemma-4-12b', 'review')
  check('wire: review pass to Gemma is off in auto', vim.deep_equal(g.chat_template_kwargs, { enable_thinking = false }), g)
  T.set('on')
  g = sent('gemma-4-12b', 'review')
  check('wire: review pass to Gemma is on with :LocalThinking on', vim.deep_equal(g.chat_template_kwargs, { enable_thinking = true }), g)
  g = sent('gemma-4-12b', 'handoff')
  check('wire: handoff to Gemma stays off with :LocalThinking on', vim.deep_equal(g.chat_template_kwargs, { enable_thinking = false }), g)
  T.set('auto')
  local b = sent('granite-4.2-8b', 'handoff')
  check('wire: handoff to Granite is off', vim.deep_equal(b.chat_template_kwargs, { enable_thinking = false }), b)
  b = sent('granite-4.2-8b', 'review')
  check('wire: review pass to Granite is low', vim.deep_equal(b.chat_template_kwargs, { enable_thinking = true, reasoning_effort = 'low' }), b)
  b = sent('ministral-3-14b', 'handoff')
  check('wire: Ministral gets no chat_template_kwargs key', b.chat_template_kwargs == nil, b)
  b = sent('granite-4.2-8b', nil)
  check('wire: no purpose means chat (low)', b.chat_template_kwargs and b.chat_template_kwargs.reasoning_effort == 'low', b)
  T.set('off')
  b = sent('granite-4.2-8b', 'review')
  check('wire: off mode overrides the review default', vim.deep_equal(b.chat_template_kwargs, { enable_thinking = false }), b)
  T.set('low')
  b = sent('granite-4.2-8b', 'handoff')
  check('wire: low mode overrides the handoff default', b.chat_template_kwargs and b.chat_template_kwargs.enable_thinking == true, b)
  check('wire: temperature and max_tokens are untouched', b.temperature == 0.2 and b.max_tokens == 50 and b.stream == false, b)
  T.set('auto')

  -- The callers pass their purpose (the call sites, not just the module).
  local function src(mod, fn) local f = require('local_ai.lib.' .. mod)[fn]; return type(f) == 'function' and rd(debug.getinfo(f, 'S').source:sub(2)) or nil end
  check('context_guard sends its side request with purpose = "handoff"', (src('context_guard', 'handoff') or ''):find('purpose = "handoff"', 1, true) ~= nil)
  check('review passes send purpose = "review"', (src('review', 'pass_messages') or ''):find('purpose = "review"', 1, true) ~= nil)

  -- Chat adapter: the schema parameter follows the model and the mode.
  vim.cmd('CodeCompanionChat Toggle')
  vim.wait(5000, function() return require('codecompanion').last_chat() ~= nil end)
  local chat = require('codecompanion').last_chat()
  local sch = chat and chat.adapter and chat.adapter.schema and chat.adapter.schema.chat_template_kwargs
  check('adapter has the chat_template_kwargs parameter', sch ~= nil and sch.mapping == 'parameters', sch)
  if sch then
    local function cur() local d = sch.default; if type(d) == 'function' then return d(chat.adapter) end return d end
    vim.cmd('LocalThinking auto')
    local shown = chat.settings and chat.settings.model
    check('adapter: Gemma is the active chat model', shown == 'gemma-4-12b', shown)
    check('adapter: Gemma chat is off in auto', vim.deep_equal(cur(), { enable_thinking = false }), cur())
    vim.cmd('LocalThinking on')
    check('adapter: Gemma chat follows :LocalThinking on', vim.deep_equal(cur(), { enable_thinking = true }), cur())
    check('adapter: open chat settings refresh on :LocalThinking on',
      chat.settings and vim.deep_equal(chat.settings.chat_template_kwargs, { enable_thinking = true }),
      chat.settings and chat.settings.chat_template_kwargs)
    vim.cmd('LocalThinking off')
    check('adapter: Gemma chat follows :LocalThinking off', vim.deep_equal(cur(), { enable_thinking = false }), cur())
    if chat.adapter and chat.adapter.handlers and chat.adapter.handlers.form_parameters then
      local stale = vim.tbl_deep_extend('force', vim.deepcopy(chat.adapter.parameters or {}), {
        model = 'gemma-4-12b',
        chat_template_kwargs = { enable_thinking = true, reasoning_effort = 'low' },
      })
      local wire = chat.adapter.handlers.form_parameters(chat.adapter, stale, chat.messages or {})
      check('adapter: form_parameters replaces stale kwargs (no reasoning_effort) when off',
        wire and vim.deep_equal(wire.chat_template_kwargs, { enable_thinking = false }),
        wire and wire.chat_template_kwargs)
      local mini_wire = chat.adapter.handlers.form_parameters(chat.adapter, {
        model = 'ministral-3-14b',
        chat_template_kwargs = { enable_thinking = true, reasoning_effort = 'low' },
      }, chat.messages or {})
      check('adapter: form_parameters strips chat_template_kwargs for non-thinking models',
        mini_wire and mini_wire.chat_template_kwargs == nil,
        mini_wire and mini_wire.chat_template_kwargs)
    end
    vim.cmd('LocalThinking auto')
  end

  -- :LocalThinking
  local n = #notes
  vim.cmd('LocalThinking low')
  check(':LocalThinking low sets and reports it', T.get() == 'low' and (notes[#notes] or ''):find('Local thinking: low', 1, true) ~= nil, notes)
  vim.cmd('LocalThinking bogus')
  check(':LocalThinking rejects an unknown mode', T.get() == 'low' and (notes[#notes] or ''):find('Unknown thinking mode', 1, true) ~= nil, notes)
  vim.cmd('LocalThinking auto')
  vim.cmd('LocalThinking')
  check(':LocalThinking alone reports the effective modes', (notes[#notes] or ''):find('handoff off', 1, true) ~= nil and (notes[#notes] or ''):find('chat off', 1, true) ~= nil, notes[#notes])
  check('notifications were produced', #notes > n)
end, debug.traceback)
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end

pcall(function() srv:kill(15) end)
vim.fn.delete(dir, 'rf')
print(string.format('RESULT thinking_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
