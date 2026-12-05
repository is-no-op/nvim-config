-- Automatic context guard & handoff rollover state machine for local chats.
-- Defaults match Gemma 4 12B with a 53,248-token chat share (lib/slots.lua); codecompanion.lua passes the
-- model's own thresholds (MODELS[id].guard), checked there against ctx-size and the reply cap:
--   * >= 28,000 tokens: automatic rollover after a plan step is marked [x] (post_step_tokens)
--   * >= 39,000 tokens: UI soft warning (winbar highlight + one-time notify) (warn_tokens)
--   * 45,000 tokens: one cap, checked at two points:
--       - after a turn ends, from the server's token count: hard rollover (hard_tokens);
--       - during a turn, before each request, from an estimate: the agent is stopped and the
--         handoff runs at once (emergency_tokens), so a long tool loop can't pass the context.
--     45,000 + one full reply (max_tokens 8,192) = 53,192 fits the chat's 53,248; the handoff request runs
--     in the side slot. Measured 2026-12-03: 8 settings stated early in a chat (2 corrected later) were
--     all recalled at 28k, 39k, 44k and 49k (12 of 12 runs).
-- Token counts: the server's count for the last request (prompt + reply, including any thinking tokens
-- and tool results; usage.total_tokens, or llama-server's timings when usage is missing), plus an
-- estimate for messages added since (lib/tokens.lua: from the text's words, digits, punctuation and
-- whitespace, calibrated to 1.0-1.17x the server's count; flat chars/token ratios were off 0.6-2.3x).

local plan_store = require("local_ai.lib.plan_store")

local M = {}

local DEFAULT_OPTS = {
  enabled = true,
  post_step_tokens = 28000,
  warn_tokens = 39000,
  hard_tokens = 45000,
  settle_delay_ms = 150, -- wait briefly after ChatDone so tool loops & token metadata settle
  lock_timeout_ms = 120000, -- auto-expire stale rollover lock if a request hangs/crashes
  cooldown_ms = 5000, -- minimum interval between automatic rollovers
  close_old_chat = false, -- keep old chat buffer accessible in background by default
  auto_continue = true, -- automatically submit continuation turn when rollover fires mid-work
  -- Mid-turn emergency limit. An agent turn can be dozens of requests (read, edit, run tests...) and
  -- the limits above are only checked once a turn finishes, so a long turn can grow past the context
  -- (seen live at 16k: 10.5k -> 16.4k in one turn). Past this estimate, the agent is stopped and the
  -- handoff runs at once. The check runs before each request, and that request's reply can add up to
  -- max_tokens (8,192, codecompanion.lua), so the limit must stay at or below ctx-size - max_tokens
  -- for the chat's share (53,248 - 8,192 = 45,056); codecompanion.lua enforces that at startup.
  emergency_tokens = 45000,
  test_timeout_ms = 60000, -- the project's `.ai/test-command` (opt-in) is given this long at each handoff
  handoff_timeout_ms = 90000, -- give up on the handoff request after this long; the rollover still happens, with code-gathered facts
}

local config = vim.deepcopy(DEFAULT_OPTS)

local state = {
  turns = {}, -- [bufnr] = completed non-handoff turns
  tools_running = {}, -- [bufnr] = boolean
  submitting = {}, -- [bufnr] = boolean
  warned_soft = {}, -- [bufnr] = boolean (one-time warn_tokens notify per chat)
  warned_baseline = {}, -- [bufnr] = boolean (one-time turn-1 loop-guard notify)
  turn1_tool_rounds = {}, -- [bufnr] = tool rounds during the chat's first turn
  rolled_over = {}, -- [bufnr] = boolean (each chat rolls over at most once automatically)
  phase = {}, -- [bufnr] = "handoff_running" | "opening_fresh" | nil
  handoff_reason = {}, -- [bufnr] = string
  handoff_manual = {}, -- [bufnr] = boolean
  handoff_id = {}, -- [bufnr] = id of the current handoff (so a stale timeout can't fire on a later one)
  handoff_job = {}, -- [bufnr] = the running handoff request or test run (vim.system object)
  warned_test_cmd = {}, -- [root] = true once a refused .ai/test-command was reported
  test_summary = {}, -- [bufnr] = one-line result of the test run at this handoff (for the Facts line)
  stopped_at = {}, -- [bufnr] = when the chat was last stopped (`q`, watchdog, emergency)
  stop_next_submit = {}, -- [bufnr] = emergency fired between tool rounds: stop the automatic resend
  emergency = {}, -- [bufnr] = estimated tokens when the mid-turn emergency stop fired
  emergency_skipped = {}, -- [bufnr] = why the last emergency check over the limit did nothing (diagnostics)
  opening_tokens = {}, -- [bufnr] = the server's count for the chat's first request (system prompt, tools, first message)
  warned_opening = {}, -- [bufnr] = boolean (one-time "emergency limit below the opening size" notify)
  lock = nil, -- { bufnr = integer, started_at = integer }
  last_rollover_at = 0,
}

local function fmt_tokens(n)
  if n >= 1000 then
    return string.format("%.1fk", n / 1000)
  end
  return tostring(n)
end

local function get_chat(bufnr)
  local ok, cc = pcall(require, "codecompanion")
  if not ok or not cc.buf_get_chat then
    return nil
  end
  return cc.buf_get_chat(bufnr)
end

local function refresh_winbar(bufnr)
  vim.schedule(function()
    local chat = get_chat(bufnr)
    if chat and chat.ui then
      pcall(require("codecompanion.interactions.chat.ui.title").refresh, chat.ui)
    end
  end)
end

---Find the most relevant chat buffer when `bufnr` is omitted.
---@param bufnr? integer
---@return integer?
local function resolve_chat_bufnr(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) and get_chat(bufnr) then
    return bufnr
  end

  local cur = vim.api.nvim_get_current_buf()
  if get_chat(cur) then
    return cur
  end

  -- Check visible windows in current tabpage first.
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local b = vim.api.nvim_win_get_buf(win)
    if vim.bo[b].filetype == "codecompanion" and get_chat(b) then
      return b
    end
  end

  -- Fallback: any open chat buffer.
  local ok, chat_mod = pcall(require, "codecompanion.interactions.chat")
  if ok and chat_mod.buf_get_chat then
    local chats = chat_mod.buf_get_chat()
    if type(chats) == "table" and chats[#chats] and chats[#chats].bufnr then
      return chats[#chats].bufnr
    end
  end
  return nil
end

---Return the latest tracked token count for `bufnr`: the server's count for the chat's last request.
---chat.tokens first: CodeCompanion sets it from each response's usage as it streams, while its copy in
---_G.codecompanion_chat_metadata is refreshed only in ready_for_input, after the tool rounds. Read first,
---the copy was one request behind for the whole tool loop (0 on a chat's first tool round), so the
---mid-turn estimate missed the last tool result and reply (seen live 2026-12-03: an emergency limit armed
---at "the chat's size" came out at 300 tokens).
---@param bufnr integer
---@return integer
function M.get_tokens(bufnr)
  local chat = get_chat(bufnr)
  if chat and type(chat.tokens) == "number" and chat.tokens > 0 then
    return chat.tokens
  end
  local meta = _G.codecompanion_chat_metadata and _G.codecompanion_chat_metadata[bufnr]
  if meta and type(meta.tokens) == "number" then
    return meta.tokens
  end
  return 0
end

---Token estimate that includes what the next request will add: the server's count for the last request
---(get_tokens) plus the messages appended since the model's last reply (tool results, user text), at
---lib/tokens.lua's estimate (1.0-1.17x the server's count). A tool result counts
---at most tokens.TOOL_RESULT_TOKENS, the size codecompanion_guardrails.lua cuts it to before sending.
---@param bufnr integer
---@return integer
function M.estimate_tokens(bufnr)
  local tokens = M.get_tokens(bufnr)
  local chat = get_chat(bufnr)
  if not chat or type(chat.messages) ~= "table" then
    return tokens
  end
  local tk = require("local_ai.lib.tokens")
  local added = 0
  for i = #chat.messages, 1, -1 do
    local msg = chat.messages[i]
    if msg.role == "llm" or msg.role == "assistant" then
      break
    end
    if type(msg.content) == "string" and not (msg.opts and msg.opts.tag == "local_ai_plan") then
      local n = tk.estimate(msg.content)
      if msg.role == "tool" then
        n = math.min(n, tk.TOOL_RESULT_TOKENS)
      end
      added = added + n
    end
  end
  return tokens + added
end

---Expose active thresholds for UI/winbar integration.
---@return table
function M.config()
  return config
end

---Fit a model's thresholds to its context. Fails closed: an emergency limit that leaves no room for one
---full reply is lowered to ctx - reply_cap, hard is kept at or below emergency, and warn/post-step at or
---below the limit above them. Missing values default to fractions of the context.
---@param guard { post_step?: integer, warn?: integer, hard?: integer, emergency?: integer }
---@param ctx integer the server's ctx-size (tokens)
---@param reply_cap integer max_tokens of one reply
---@return { post_step_tokens: integer, warn_tokens: integer, hard_tokens: integer, emergency_tokens: integer } opts
---@return string[] problems what had to be lowered (empty when the thresholds fit as given)
function M.fit_thresholds(guard, ctx, reply_cap)
  guard = guard or {}
  local problems = {}
  local ceiling = math.max(0, ctx - reply_cap)
  local hard = guard.hard or math.floor(ctx * 0.6)
  local emergency = guard.emergency or hard
  if emergency > ceiling then
    table.insert(problems, ("emergency %d + reply cap %d > context %d"):format(emergency, reply_cap, ctx))
    emergency = ceiling
  end
  if hard > emergency then
    table.insert(problems, ("hard %d > emergency %d"):format(hard, emergency))
    hard = emergency
  end
  local warn = guard.warn or math.floor(hard * 0.85)
  if warn > hard then
    table.insert(problems, ("warn %d > hard %d"):format(warn, hard))
    warn = hard
  end
  local post_step = guard.post_step or math.floor(hard * 0.7)
  if post_step > warn then
    table.insert(problems, ("post-step %d > warn %d"):format(post_step, warn))
    post_step = warn
  end
  return { post_step_tokens = post_step, warn_tokens = warn, hard_tokens = hard, emergency_tokens = emergency }, problems
end

---Return structured status for winbar / diagnostics.
---@param bufnr integer
---@return table
function M.get_status(bufnr)
  local tokens = M.get_tokens(bufnr)
  local level = "ok"
  if tokens >= config.hard_tokens then
    level = "hard"
  elseif tokens >= config.warn_tokens then
    level = "warn"
  end

  return {
    tokens = tokens,
    level = level,
    phase = state.phase[bufnr],
    rolling = state.phase[bufnr] ~= nil,
    turns = state.turns[bufnr] or 0,
  }
end

---Optional live status text for `codecompanion.lua` winbar.
---@param bufnr integer
---@return string?
function M.status_label(bufnr)
  local phase = state.phase[bufnr]
  if phase == "handoff_running" then
    return "handoff…"
  elseif phase == "opening_fresh" then
    return "rolling over…"
  end
  return nil
end

local function is_locked()
  if not state.lock then
    return false
  end
  if (vim.uv.now() - state.lock.started_at) > config.lock_timeout_ms then
    -- Recover from a stale lock (e.g. server crash / dropped request).
    local stale_buf = state.lock.bufnr
    state.lock = nil
    if stale_buf then
      state.phase[stale_buf] = nil
      refresh_winbar(stale_buf)
    end
    return false
  end
  return true
end

local function release_lock(bufnr)
  if state.lock and (not bufnr or state.lock.bufnr == bufnr) then
    state.lock = nil
  end
  if bufnr then
    -- Whatever ended the handoff (done, stopped with q, failed, stale), a later emergency check must be
    -- able to fire again; a rolled-over chat is skipped by its rolled_over flag anyway.
    state.emergency[bufnr] = nil
    state.phase[bufnr] = nil
    state.handoff_reason[bufnr] = nil
    state.handoff_manual[bufnr] = nil
    state.handoff_id[bufnr] = nil
    state.test_summary[bufnr] = nil
    local job = state.handoff_job[bufnr]
    state.handoff_job[bufnr] = nil
    if job then
      pcall(job.kill, job, 15)
    end
    refresh_winbar(bufnr)
  end
end

local function clear_buf_state(bufnr)
  state.turns[bufnr] = nil
  state.tools_running[bufnr] = nil
  state.submitting[bufnr] = nil
  state.warned_soft[bufnr] = nil
  state.warned_baseline[bufnr] = nil
  state.turn1_tool_rounds[bufnr] = nil
  state.rolled_over[bufnr] = nil
  state.emergency[bufnr] = nil
  state.emergency_skipped[bufnr] = nil
  state.opening_tokens[bufnr] = nil
  state.warned_opening[bufnr] = nil
  state.stopped_at[bufnr] = nil
  state.stop_next_submit[bufnr] = nil
  release_lock(bufnr)
end

-- ---------------------------------------------------------------------------------------------
-- Handoff: a separate, small request, not a turn in the long chat. At the end of a 13-16k chat the
-- 14B model often wrote no handoff, looped on tools or ran into the 90 s watchdog. The handoff
-- request carries only the plan, the code-gathered facts and the end of the conversation (~2-3k
-- tokens) and asks for the Done/Files/Next lines, or for a whole plan when there is none yet.
-- Steps are marked elsewhere: by the model during normal turns, from the user's own "step N is
-- done" (plan_store.mark_from_user_message), or with :LocalDone.

local SUBMIT_WAIT_MS = 5000 -- longest wait for a stopped turn to close before the handoff starts
-- After a stop, the killed request still reports an (empty) error a moment later; wait it out.
local STOP_SETTLE_MS = 1500
local TRANSCRIPT_CHARS = 16000 -- how much of the end of the conversation the handoff request sees (~4-5k tokens)
local PLAN_CHARS = 5000

local function read_text(path)
  local f = path and io.open(path, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function clip(s, max)
  s = tostring(s or "")
  if #s > max then
    return s:sub(1, max - 1) .. "…"
  end
  return s
end

---The end of the conversation as plain text, oldest first: user and model messages, tool calls
---and shortened tool output. Skips the attached plan and Context Guard's own prompts.
---@param chat table
---@param max_chars integer
---@return string
local function build_transcript(chat, max_chars)
  local parts, total = {}, 0
  local msgs = (chat and chat.messages) or {}
  for i = #msgs, 1, -1 do
    local m = msgs[i]
    local content = type(m.content) == "string" and vim.trim(m.content) or ""
    local line
    if m.opts and m.opts.tag == "local_ai_plan" then
      line = nil
    elseif m.role == "user" then
      if content ~= "" and not content:find("^%[Context Guard")
        and not (require("local_ai.lib.plan_store").ROLLOVER_PROMPT_PREFIX and vim.startswith(content, require("local_ai.lib.plan_store").ROLLOVER_PROMPT_PREFIX)) then
        line = "[user] " .. clip(content, 700)
      end
    elseif m.role == "llm" or m.role == "assistant" then
      local bits = {}
      if content ~= "" then
        table.insert(bits, clip(content, 700))
      end
      local calls = m.tools and m.tools.calls
      if type(calls) == "table" then
        for _, c in ipairs(calls) do
          local fn = c["function"] or {}
          table.insert(bits, "[called " .. tostring(fn.name) .. " " .. clip((tostring(fn.arguments or ""):gsub("%s+", " ")), 120) .. "]")
        end
      end
      if #bits > 0 then
        line = "[assistant] " .. table.concat(bits, " ")
      end
    elseif m.role == "tool" then
      if content ~= "" then
        line = "[tool output] " .. clip((content:gsub("%s+", " ")), 300)
      end
    end
    if line then
      if total + #line > max_chars then
        break
      end
      table.insert(parts, 1, line)
      total = total + #line
    end
  end
  return table.concat(parts, "\n")
end
M._build_transcript = build_transcript -- exposed for tests

---Messages for the handoff request and the longest reply allowed.
---@return table messages, integer max_tokens
local function handoff_request_messages(chat, info, facts)
  local transcript = build_transcript(chat, TRANSCRIPT_CHARS)
  if transcript == "" then
    transcript = "(empty)"
  end
  local system = "You write short handoff notes so a fresh chat of a coding assistant can continue the work. "
    .. "Use only the information given; never claim work that isn't shown."
  if info.exists then
    return {
      { role = "system", content = system },
      {
        role = "user",
        content = table.concat({
          "The project plan:",
          "```markdown",
          clip(read_text(info.plan_path) or "", PLAN_CHARS),
          "```",
          "",
          "Facts gathered by code from the chat: " .. facts,
          "",
          "The end of the chat, oldest first:",
          transcript,
          "",
          "Write exactly these three lines and nothing else:",
          'Done: <what was actually done in this chat; "nothing yet" if nothing>',
          'Files: <files and symbols touched, or "none">',
          "Next: <the immediate next action>",
        }, "\n"),
      },
    }, 300
  end
  return {
    { role = "system", content = system },
    {
      role = "user",
      content = table.concat({
        "There is no project plan yet. From the chat below, write one in exactly this markdown format. "
          .. "Number the checklist items **1**, **2**, ... and leave every one unchecked (`- [ ]`): nothing counts as done yet. "
          .. "In Latest Handoff write one line: Done: ... Files: ... Next: ...",
        "```markdown",
        plan_store.PLAN_TEMPLATE,
        "```",
        "",
        "Facts gathered by code from the chat: " .. facts,
        "",
        "The chat, oldest first:",
        transcript,
        "",
        "Reply with only the plan markdown.",
      }, "\n"),
    },
  }, 1200
end

---POST a non-streaming request to the chat's own server (same URL and model as the chat).
---@param cb fun(text?: string, err?: string)
---@return table? handle vim.system object (has :kill())
local function side_request(chat, messages, max_tokens, timeout_ms, cb)
  local llm = require("local_ai.lib.llm_request")
  local url, model = llm.endpoint(chat)
  return llm.send({ url = url, model = model, messages = messages, max_tokens = max_tokens, timeout_ms = timeout_ms, purpose = "handoff" }, cb)
end

local WRITE_TOOL_NAMES = {
  create_file = true,
  edit_file = true,
  overwrite_file = true,
  delete_file = true,
  run_command = true,
}

local function read_plan_file(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or type(lines) ~= "table" then
    return nil
  end
  return table.concat(lines, "\n")
end

---Detect whether `old_chat` had write/agent tools enabled (`implement` or `agent` group).
local function detect_tool_group(ps, old_chat, old_bufnr)
  if old_bufnr and ps.skill_chat and ps.skill_chat(old_bufnr) == "implement" then
    return "implement"
  end
  if type(old_chat) ~= "table" then
    return nil
  end
  local groups = old_chat.tool_registry and old_chat.tool_registry.groups
  if type(groups) == "table" then
    if groups.implement or vim.tbl_contains(groups, "implement") then
      return "implement"
    end
    if groups.agent or vim.tbl_contains(groups, "agent") then
      return "agent"
    end
  end
  local ctx_items = old_chat.context and old_chat.context.items
  if type(ctx_items) == "table" then
    for _, item in ipairs(ctx_items) do
      local id = type(item) == "table" and tostring(item.id or item.name or "") or ""
      if id:find("implement", 1, true) then
        return "implement"
      elseif id:find("agent", 1, true) then
        return "agent"
      end
    end
  end
  for _, m in ipairs(old_chat.messages or {}) do
    if m.role == "user" and type(m.content) == "string" then
      if m.content:find("@{implement}", 1, true) then
        return "implement"
      elseif m.content:find("@{agent}", 1, true) then
        return "agent"
      end
    end
    local calls = m.tools and m.tools.calls
    if type(calls) == "table" then
      for _, c in ipairs(calls) do
        local fn = c["function"] and c["function"].name
        if fn and WRITE_TOOL_NAMES[fn] then
          return "agent"
        end
      end
    end
  end
  return nil
end

local function clear_intro_extmarks(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  for name, ns in pairs(vim.api.nvim_get_namespaces()) do
    if name:lower():find("intro", 1, true) then
      pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns, 0, -1)
    end
  end
end

local function build_continuation_prompt(ps, opts)
  local prefix = (ps.ROLLOVER_PROMPT_PREFIX or "Context rollover (gathered by code):")
    .. (opts.tool_group and (" @{" .. opts.tool_group .. "}") or "")
  local lines = { prefix }
  if opts.plan_exists then
    table.insert(
      lines,
      "This is a fresh chat opened automatically because the previous chat reached its context limit ("
        .. opts.reason
        .. "). The updated branch plan (`"
        .. opts.rel_plan_path
        .. "`) is attached in system context."
    )
    if opts.active_step and opts.active_step ~= "" then
      table.insert(lines, "Active step: " .. opts.active_step)
    end
    if opts.handoff and opts.handoff ~= "" then
      table.insert(lines, "Latest handoff: " .. opts.handoff)
    end
    if opts.request and opts.request ~= "" then
      table.insert(lines, 'Original user request: "' .. opts.request .. '"')
    end
    table.insert(
      lines,
      "Continue directly from the Latest handoff and Active step without repeating completed work. Mark a step `[x]` with `update_plan` only once finished."
    )
  else
    table.insert(
      lines,
      "This is a fresh chat opened automatically because the previous chat reached its context limit ("
        .. opts.reason
        .. "), before a plan file was saved."
    )
    if opts.request and opts.request ~= "" then
      table.insert(lines, 'Original user request: "' .. opts.request .. '"')
    end
    if opts.facts and opts.facts ~= "" then
      table.insert(lines, "Facts from previous chat: " .. opts.facts)
    end
    table.insert(
      lines,
      "First create `" .. opts.rel_plan_path .. "` with `update_plan` (mode='replace', all steps `[ ]`), then continue the work."
    )
  end
  return table.concat(lines, "\n")
end

local function should_auto_continue(opts)
  if not config.auto_continue or opts.manual then
    return false
  end
  if type(opts.reason) == "string" and opts.reason:find(":LocalDone", 1, true) then
    return false
  end
  if opts.old_skill == "grill" or opts.old_skill == "retro" or opts.old_skill == "design" or opts.old_skill == "design-review" then
    return false
  end
  if opts.old_skill == "to-tickets" and opts.awaiting_ticket_approval then
    return false
  end
  if opts.new_skill == "implement" and type(opts.skill_meta) == "table" then
    local phase = opts.skill_meta.phase
    if phase == "awaiting" or phase == "test" or phase == "blocked" then
      return false
    end
    if phase == "implement" and opts.skill_meta.repair_pending then
      return false
    end
  end
  if opts.plan_exists then
    return not (opts.total_steps > 0 and opts.unchecked_steps == 0)
  end
  return opts.had_messages == true
end

local function is_submitting(chat)
  local b = chat and chat.bufnr
  return (b and state.submitting and state.submitting[b] == true)
    or (chat and chat.current_request ~= nil)
    or (chat and chat._turn_in_progress == true)
end

---Submit `prompt` into `new_chat`, handling both split-input UI and direct chat objects
---without leaving stranded text in the `Message` input buffer.
local function submit_continuation(ps, new_chat, prompt)
  if not new_chat or not new_chat.bufnr or not vim.api.nvim_buf_is_valid(new_chat.bufnr) then
    return false
  end
  clear_intro_extmarks(new_chat.bufnr)

  local in_obj = new_chat.ui and new_chat.ui.input or nil
  local in_buf = in_obj and in_obj.bufnr or nil
  if in_buf and vim.api.nvim_buf_is_valid(in_buf) then
    local orig_lines = vim.api.nvim_buf_get_lines(in_buf, 0, -1, false)
    local staged = vim.deepcopy(orig_lines)
    while #staged > 0 and vim.trim(staged[#staged]) == "" do
      table.remove(staged)
    end
    if #staged > 0 then
      table.insert(staged, "")
    end
    vim.list_extend(staged, vim.split(prompt, "\n", { plain = true }))

    pcall(vim.api.nvim_buf_set_lines, in_buf, 0, -1, false, staged)
    if type(in_obj.submit) == "function" then
      pcall(in_obj.submit, in_obj)
    end
    if not is_submitting(new_chat) and type(new_chat.submit) == "function" then
      pcall(new_chat.submit, new_chat)
    end
    if is_submitting(new_chat) then
      local after = table.concat(vim.api.nvim_buf_get_lines(in_buf, 0, -1, false), "\n")
      if ps.ROLLOVER_PROMPT_PREFIX and after:find(ps.ROLLOVER_PROMPT_PREFIX, 1, true) then
        pcall(vim.api.nvim_buf_set_lines, in_buf, 0, -1, false, orig_lines)
      end
      return true
    end
    pcall(vim.api.nvim_buf_set_lines, in_buf, 0, -1, false, orig_lines)
  end

  if type(new_chat.add_buf_message) == "function" then
    pcall(new_chat.add_buf_message, new_chat, { role = "user", content = prompt })
  end
  if type(new_chat.add_message) == "function" then
    pcall(new_chat.add_message, new_chat, { role = "user", content = prompt })
  end
  if type(new_chat.submit) == "function" then
    pcall(new_chat.submit, new_chat)
  end
  clear_intro_extmarks(new_chat.bufnr)
  return is_submitting(new_chat)
end

---Open a fresh CodeCompanion chat pre-seeded with the updated active plan.
---@param old_bufnr integer
---@param reason string
---@param source? "model_text"|"auto" who wrote Latest Handoff
---@param open_opts? { manual?: boolean }
local function open_fresh_chat(old_bufnr, reason, source, open_opts)
  local ps = require("local_ai.lib.plan_store")
  source = (source == "model_text") and "model_text" or "auto"
  local is_manual = (open_opts and open_opts.manual ~= nil) and open_opts.manual
    or (state.handoff_manual and state.handoff_manual[old_bufnr] ~= nil and state.handoff_manual[old_bufnr])
    or (reason == "manual handoff")
  if state.phase then
    state.phase[old_bufnr] = "opening_fresh"
  end
  refresh_winbar(old_bufnr)

  -- Any error while opening the fresh chat must still release the lock and clear the phase,
  -- otherwise the old chat stays "rolling over" and every later handoff is refused.
  local function run()
    local old_chat = vim.api.nvim_buf_is_valid(old_bufnr) and get_chat(old_bufnr) or nil
    local old_skill = ps.skill_chat and ps.skill_chat(old_bufnr) or nil
    local awaiting_tickets = (old_skill == "to-tickets")
      and ps._proposal_shown
      and old_chat ~= nil
      and ps._proposal_shown(old_chat)
      and not ps.user_approves(ps._latest_user_text and ps._latest_user_text(old_chat))
    local tool_group = detect_tool_group(ps, old_chat, old_bufnr)
    local test_summary = state.test_summary and state.test_summary[old_bufnr] or nil
    if state.test_summary then
      state.test_summary[old_bufnr] = nil
    end

    -- Write Facts BEFORE opening new_chat so CodeCompanionChatCreated's auto-attach sees the final plan.
    ps.handoff_stats[source] = (ps.handoff_stats[source] or 0) + 1
    pcall(ps.write_facts, old_chat, { tests = test_summary })

    local info = ps.get_plan_info()
    local raw_facts = ps.collect_facts(old_chat, info.root, { tests = test_summary })
    local facts_line = ps.format_facts(raw_facts)
    local old_transcript = old_chat and build_transcript(old_chat, 2500) or ""
    local had_messages = old_transcript ~= ""

    local ok_cc, cc = pcall(require, "codecompanion")
    local new_chat = nil

    -- Ensure normal editor focus and cleanly hide old split+input before opening
    -- a new chat (avoids CodeCompanion split-input on_closed re-entrancy).
    local cur_win = vim.api.nvim_get_current_win()
    local cur_ft = vim.bo[vim.api.nvim_win_get_buf(cur_win)].filetype
    local was_in_chat = cur_ft:match("^codecompanion") ~= nil

    local function find_normal_win()
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local cfg = vim.api.nvim_win_get_config(win)
        if cfg.relative == "" then
          local b = vim.api.nvim_win_get_buf(win)
          local ft = vim.bo[b].filetype
          if ft ~= "neo-tree" and not ft:match("^codecompanion") and vim.bo[b].buftype ~= "terminal" then
            return win
          end
        end
      end
      return nil
    end

    if not config.close_old_chat and old_chat and old_chat.ui and old_chat.ui:is_visible() then
      local main_win = find_normal_win()
      if not main_win then
        pcall(vim.cmd, "topleft vsplit | enew")
        main_win = find_normal_win()
      end
      if main_win and vim.api.nvim_win_is_valid(main_win) then
        pcall(vim.api.nvim_set_current_win, main_win)
      end
      if old_chat.ui.input then
        pcall(old_chat.ui.input.hide, old_chat.ui.input)
      end
      if old_chat.ui:is_visible() then
        pcall(old_chat.ui.hide, old_chat.ui)
      end
    else
      local main_win = find_normal_win()
      if main_win and was_in_chat then
        pcall(vim.api.nvim_set_current_win, main_win)
      end
    end

    -- An /implement chat's ticket and test-check state carry over to the fresh chat.
    pcall(ps.inherit_skill, old_bufnr)
    local open_err = nil
    if ok_cc and type(cc.chat) == "function" then
      local ok_open, res = pcall(cc.chat)
      if ok_open and res then
        new_chat = res
      else
        open_err = res
      end
    end
    if not new_chat then
      pcall(vim.cmd, "CodeCompanionChat")
      if ok_cc and type(cc.last_chat) == "function" then
        new_chat = cc.last_chat()
      end
    end
    if new_chat and new_chat.bufnr == old_bufnr then
      new_chat = nil
    end
    if new_chat and new_chat.ui and not new_chat.ui:is_visible() then
      pcall(new_chat.ui.open, new_chat.ui)
    end

    -- Refresh attached plan with force=true so Facts & Latest Handoff are guaranteed up to date.
    info = ps.get_plan_info()
    if new_chat and new_chat.bufnr then
      ps.attach_to_chat(new_chat, { force = true })
      if not info.exists and (facts_line ~= "" or old_transcript ~= "") and type(new_chat.add_message) == "function" then
        pcall(new_chat.add_message, new_chat, {
          role = "system",
          content = table.concat({
            "Previous chat rollover context (no plan file existed yet):",
            "Facts: " .. facts_line,
            "",
            "Recent transcript (oldest first):",
            old_transcript ~= "" and old_transcript or "(empty)",
          }, "\n"),
        }, { visible = false, tag = "local_ai_rollover_fallback" })
      end
    end

    if config.close_old_chat and old_chat and old_chat.close then
      pcall(old_chat.close, old_chat)
    end

    local plan_text = info.exists and (read_plan_file(info.plan_path) or "") or ""
    local unchecked = ps.unchecked_steps()
    local all_items = info.exists and ps.checklist_items(plan_text) or {}
    local new_skill = (new_chat and ps.skill_chat) and ps.skill_chat(new_chat.bufnr) or nil
    local skill_meta = (new_chat and ps.skill_meta) and ps.skill_meta(new_chat.bufnr) or nil

    local continuing = new_chat ~= nil
      and should_auto_continue({
        manual = is_manual,
        reason = reason,
        old_skill = old_skill,
        new_skill = new_skill,
        skill_meta = skill_meta,
        awaiting_ticket_approval = awaiting_tickets,
        plan_exists = info.exists,
        total_steps = #all_items,
        unchecked_steps = #unchecked,
        had_messages = had_messages,
      })

    -- Render the visible handoff summary card into Local chat (`new_chat.bufnr`).
    if new_chat and new_chat.bufnr then
      clear_intro_extmarks(new_chat.bufnr)
      if type(new_chat.add_buf_message) == "function" and type(ps.build_rollover_card) == "function" then
        local card = ps.build_rollover_card({
          reason = reason,
          facts = facts_line,
          continuing = continuing,
        })
        pcall(new_chat.add_buf_message, new_chat, { role = "llm", content = card })
        clear_intro_extmarks(new_chat.bufnr)
      end
    end

    state.last_rollover_at = vim.uv.now()
    if state.rolled_over then
      state.rolled_over[old_bufnr] = true
    end
    release_lock(old_bufnr)

    if not new_chat or vim.fn.bufwinid(new_chat.bufnr) == -1 then
      vim.notify(
        "Context guard: rollover completed handoff, but failed to open fresh chat"
          .. (open_err and (": " .. tostring(open_err)) or "."),
        vim.log.levels.ERROR
      )
      return
    end

    local active_step = info.exists and ps._field_value and ps._field_value(plan_text, "Active step") or nil
    local handoff_line = info.exists and ps.get_handoff() or nil
    local cont_prompt = continuing
      and build_continuation_prompt(ps, {
        reason = reason,
        rel_plan_path = info.rel_plan_path,
        plan_exists = info.exists,
        active_step = active_step,
        handoff = handoff_line,
        request = raw_facts.request,
        facts = facts_line,
        tool_group = tool_group,
      })
      or nil

    vim.schedule(function()
      if new_chat.ui and not new_chat.ui:is_visible() then
        pcall(new_chat.ui.open, new_chat.ui)
      end
      clear_intro_extmarks(new_chat.bufnr)
      if cont_prompt then
        submit_continuation(ps, new_chat, cont_prompt)
      end
      if was_in_chat then
        local in_win = new_chat.ui and new_chat.ui.input and new_chat.ui.input.winnr or nil
        if in_win and vim.api.nvim_win_is_valid(in_win) then
          pcall(vim.api.nvim_set_current_win, in_win)
        elseif new_chat.ui and new_chat.ui.winnr and vim.api.nvim_win_is_valid(new_chat.ui.winnr) then
          pcall(vim.api.nvim_set_current_win, new_chat.ui.winnr)
        end
      elseif vim.api.nvim_win_is_valid(cur_win) then
        pcall(vim.api.nvim_set_current_win, cur_win)
      end
    end)

    local cont_note = continuing and "; continuing automatically." or "."
    if not info.exists then
      vim.notify(
        string.format("Context rollover (%s) -> fresh chat opened, but there is no plan yet (%s)%s", reason, info.rel_plan_path, cont_note),
        vim.log.levels.WARN
      )
    elseif source == "auto" then
      vim.notify(
        string.format(
          "Context rollover (%s) -> fresh chat seeded with %s; the model wrote no handoff, so it was built from facts (auto)%s",
          reason,
          info.rel_plan_path,
          cont_note
        ),
        vim.log.levels.WARN
      )
    else
      vim.notify(
        string.format("Context rollover (%s) -> fresh chat seeded with %s; handoff written by the model%s", reason, info.rel_plan_path, cont_note),
        vim.log.levels.INFO
      )
    end
  end

  vim.schedule(function()
    local ok, err = pcall(run)
    if not ok then
      release_lock(old_bufnr)
      vim.notify("Context guard: rollover failed: " .. tostring(err), vim.log.levels.ERROR)
    end
  end)
end
M._open_fresh_chat = open_fresh_chat -- exposed for tests

---Save what the handoff request returned (or a facts-built handoff) and roll over.
---@param bufnr integer
---@param handoff_id integer
---@param text? string the model's reply
---@param err? string why there is no usable reply (timeout, stopped, failed)
local function finish_handoff(bufnr, handoff_id, text, err)
  if state.handoff_id[bufnr] ~= handoff_id or state.phase[bufnr] ~= "handoff_running" then
    return -- cancelled or superseded
  end
  state.handoff_job[bufnr] = nil
  state.handoff_id[bufnr] = nil -- the watchdog can't fire on this handoff any more
  local chat = get_chat(bufnr)
  local info = plan_store.get_plan_info()
  local source = "auto"
  pcall(function()
    if info.exists then
      local parsed = text and plan_store.parse_handoff_reply(text)
      if parsed then
        plan_store.set_handoff(parsed)
        source = "model_text"
      else
        plan_store.set_handoff(plan_store.build_auto_handoff(plan_store.collect_facts(chat, info.root)))
      end
    elseif text then
      -- No plan yet: the reply is a whole plan. Saved through update_plan's own checks (sections,
      -- path, one-line fields); every box forced unchecked, since a handoff never finishes a step.
      local md = vim.trim(text):gsub("^```%w*%s*\n", ""):gsub("\n```%s*$", ""):gsub("%[[xX]%]", "[ ]")
      local res = plan_store.tool_def().cmds[1]({}, { mode = "replace", content = md })
      if type(res) == "table" and res.status == "success" then
        source = "model_text"
        plan_store.set_handoff(plan_store.get_handoff() or "") -- also points Active step at step 1
      end
    end
  end)
  local reason = state.handoff_reason[bufnr] or "handoff"
  if err then
    reason = reason .. "; handoff cut short: " .. err
  end
  open_fresh_chat(bufnr, reason, source)
end

---Give up on a handoff request that hangs, and roll over with a facts-built handoff.
---@param bufnr integer
---@param why string
local function cut_short(bufnr, why)
  if state.phase[bufnr] ~= "handoff_running" then
    return
  end
  local id = state.handoff_id[bufnr]
  local job = state.handoff_job[bufnr]
  state.handoff_job[bufnr] = nil
  if job then
    pcall(job.kill, job, 15)
  end
  finish_handoff(bufnr, id, nil, why)
end

---Trigger the handoff for `bufnr` (manual or automatic): write Latest Handoff with a small
---separate request, then roll over to a fresh chat.
---@param bufnr? integer
---@param opts? { manual?: boolean, reason?: string }
---@return boolean started
function M.handoff(bufnr, opts)
  opts = opts or {}
  local target_buf = resolve_chat_bufnr(bufnr)
  if not target_buf then
    if opts.manual then
      vim.notify("Context guard: no active local chat found for handoff.", vim.log.levels.WARN)
    end
    return false
  end

  if is_locked() then
    if opts.manual then
      vim.notify("Context guard: a handoff rollover is already in progress.", vim.log.levels.WARN)
    end
    return false
  end

  if state.tools_running[target_buf] or state.submitting[target_buf] then
    if opts.manual then
      vim.notify("Context guard: wait for the current turn/tools to finish before handoff.", vim.log.levels.WARN)
    end
    return false
  end

  local chat = get_chat(target_buf)
  if not chat then
    return false
  end

  local reason = opts.reason or "manual handoff"
  state.lock = { bufnr = target_buf, started_at = vim.uv.now() }
  state.phase[target_buf] = "handoff_running"
  state.handoff_reason[target_buf] = reason
  state.handoff_manual[target_buf] = (opts and opts.manual) == true
  local handoff_id = vim.uv.now()
  state.handoff_id[target_buf] = handoff_id
  state.test_summary[target_buf] = nil
  local test_root = plan_store.get_plan_info().root
  local test_cmd, test_refused = plan_store.test_command(test_root)
  if test_refused and not state.warned_test_cmd[test_root] then
    state.warned_test_cmd[test_root] = true
    vim.notify("Context guard: " .. test_refused .. ".", vim.log.levels.WARN)
  end
  -- Backstop: curl and the test run have their own time limits; this catches anything that never
  -- calls back.
  vim.defer_fn(function()
    if state.handoff_id[target_buf] == handoff_id then
      cut_short(target_buf, string.format("took longer than %ds", math.floor(config.handoff_timeout_ms / 1000)))
    end
  end, config.handoff_timeout_ms + (test_cmd and config.test_timeout_ms or 0) + 5000)
  refresh_winbar(target_buf)

  vim.notify("Context guard: running handoff (" .. reason .. ")…", vim.log.levels.INFO)
  -- Daily-use record for sizing ctx-size (lib/tokens.lua log): when chats hand off, at what size and why.
  pcall(require("local_ai.lib.tokens").log_event, "handoff", {
    tokens = M.get_tokens(target_buf),
    manual = state.handoff_manual[target_buf],
    reason = reason,
    hard = config.hard_tokens,
    emergency = config.emergency_tokens,
  })

  -- Right after a stop (`q`) CodeCompanion keeps the turn open for a moment, and the killed request
  -- still reports an error; let that settle so the transcript is final.
  local waited = 0
  local function chat_idle()
    return not chat.current_request and not chat._turn_in_progress
      and (vim.uv.now() - (state.stopped_at[target_buf] or 0)) >= STOP_SETTLE_MS
  end
  local function start()
    if state.handoff_id[target_buf] ~= handoff_id then
      return -- cancelled or superseded meanwhile
    end
    if not chat_idle() and waited < SUBMIT_WAIT_MS then
      waited = waited + 100
      return vim.defer_fn(start, 100)
    end
    local info = plan_store.get_plan_info()
    local function send(tests)
      if state.handoff_id[target_buf] ~= handoff_id then
        return
      end
      state.test_summary[target_buf] = tests
      local facts = plan_store.format_facts(plan_store.collect_facts(chat, info.root, { tests = tests }))
      local messages, max_tokens = handoff_request_messages(chat, info, facts)
      state.handoff_job[target_buf] = side_request(chat, messages, max_tokens, config.handoff_timeout_ms, function(text, err)
        finish_handoff(target_buf, handoff_id, text, err)
      end)
    end
    if not test_cmd then
      return send(nil)
    end
    -- Opt-in (`.ai/test-command`): run the project's tests first, so the handoff, the Facts line and
    -- the next chat all see whether they pass. A step can be [x] on the user's say-so while its
    -- tests fail; this makes that visible.
    vim.notify("Context guard: running the project tests (" .. test_cmd .. ")…", vim.log.levels.INFO)
    local ok, job = pcall(vim.system, { "sh", "-c", test_cmd }, { cwd = info.root, text = true, timeout = config.test_timeout_ms }, function(res)
      vim.schedule(function()
        send(plan_store.summarize_test_run(test_cmd, res))
      end)
    end)
    if ok then
      state.handoff_job[target_buf] = job
    else
      send("`" .. test_cmd .. "` could not be started")
    end
  end
  if chat_idle() then
    start()
  else
    vim.defer_fn(start, 100)
  end
  return true
end

---Is a handoff running (anywhere), or has `bufnr` already been rolled over? Then other code must not
---send `bufnr` anything (/implement's repair round, plan 4.3).
---@param bufnr? integer
---@return boolean
function M.handoff_active(bufnr)
  return is_locked() or (bufnr ~= nil and (state.phase[bufnr] ~= nil or state.rolled_over[bufnr] == true))
end

---Mid-turn emergency: stop the agent loop and hand off before the chat overflows the context.
---Runs after every request and tool round, not only when a turn finishes.
---@param bufnr integer
local function emergency_check(bufnr)
  if not config.enabled or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if not state.opening_tokens[bufnr] then
    local first = M.get_tokens(bufnr)
    state.opening_tokens[bufnr] = first > 0 and first or nil
  end
  local estimate = M.estimate_tokens(bufnr)
  if estimate < config.emergency_tokens then
    return
  end
  -- A chat that started at or over the limit can't be helped by a handoff: the fresh chat starts at
  -- about the same size (system prompt, tool schemas, the continuation prompt) and is over the limit at
  -- its first tool round, so every chat rolls over again (seen with a 2,000-token limit below the
  -- ~3.4k opening prompt: a new chat every ~2.3 s). Same loop guard as the turn-1 baseline check in
  -- evaluate_post_turn.
  local opening = state.opening_tokens[bufnr]
  local opening_why = opening
      and opening >= config.emergency_tokens
      and string.format(
        "the emergency limit (%s) is at or below this chat's opening size (~%s)",
        fmt_tokens(config.emergency_tokens),
        fmt_tokens(opening)
      )
    or nil
  -- Over the limit but nothing to do now: say why (seen live in --session: a chat went from ~12k to
  -- 16.2k mid-turn with no emergency stop, and nothing showed why).
  local skip = (state.emergency[bufnr] and "an emergency handoff is already under way")
    or opening_why
    or (state.phase[bufnr] and ("this chat is in handoff phase " .. tostring(state.phase[bufnr])))
    or (state.rolled_over[bufnr] and "this chat was already rolled over")
    or (is_locked() and "another handoff holds the lock")
  if skip then
    state.emergency_skipped[bufnr] = { estimate = estimate, why = skip, at = vim.uv.now() }
    if skip == opening_why and not state.warned_opening[bufnr] then
      state.warned_opening[bufnr] = true
      vim.notify(
        "Context guard: " .. skip .. ". Skipping the mid-turn emergency handoff to avoid a rollover loop; raise the limit or run :LocalHandoff manually.",
        vim.log.levels.WARN
      )
    end
    return
  end
  state.emergency[bufnr] = estimate
  vim.notify(
    string.format(
      "Context guard: ~%s tokens mid-turn (emergency limit %s). Stopping the agent and handing off now.",
      fmt_tokens(estimate),
      fmt_tokens(config.emergency_tokens)
    ),
    vim.log.levels.WARN
  )
  local chat = get_chat(bufnr)
  if chat and chat.current_request then
    pcall(chat.stop, chat)
  else
    -- Between tool rounds: CodeCompanion has already scheduled the request that sends the tool
    -- results back, and stopping now doesn't cancel it (the agent just carried on to 16k). Stop
    -- that request as soon as it is sent instead.
    state.stop_next_submit[bufnr] = true
  end
  -- Give the stop a moment to land, then run the handoff even though the turn never "finished".
  -- M.handoff itself waits until the stopped turn has really closed before sending its prompt.
  vim.defer_fn(function()
    state.stop_next_submit[bufnr] = nil
    if not vim.api.nvim_buf_is_valid(bufnr) or state.phase[bufnr] then
      return
    end
    state.submitting[bufnr] = false
    state.tools_running[bufnr] = false
    plan_store.consume_step_completed(bufnr)
    local started = M.handoff(bufnr, { manual = false, reason = string.format("emergency @ ~%s mid-turn", fmt_tokens(estimate)) })
    if not started then
      -- The handoff didn't start (e.g. another handoff held the lock). Clear the flag, or this chat
      -- is never checked again and grows to the context limit; the next tool round or turn end
      -- checks again.
      state.emergency[bufnr] = nil
      state.emergency_skipped[bufnr] = { estimate = estimate, why = "the emergency handoff didn't start", at = vim.uv.now() }
    end
  end, 1500)
end
M._emergency_check = emergency_check -- exposed for tests

---Diagnostics for one chat: the emergency flag and why the last check over the limit did nothing.
---@param bufnr integer
---@return { emergency?: integer, skipped?: { estimate: integer, why: string, at: integer }, phase?: string, locked: boolean }
function M.debug_state(bufnr)
  return { emergency = state.emergency[bufnr], skipped = state.emergency_skipped[bufnr], phase = state.phase[bufnr], locked = is_locked() }
end

---Called after the user marks a step done outside the chat (:LocalDone). If the chat is idle and
---already past post_step_tokens, start the post-step handoff now; otherwise the step flag waits
---for the next finished turn.
---@param bufnr? integer
---@return boolean started
function M.after_manual_step(bufnr)
  local target = resolve_chat_bufnr(bufnr)
  if not config.enabled or not target or is_locked() then
    return false
  end
  if state.tools_running[target] or state.submitting[target] or state.rolled_over[target] then
    return false
  end
  local tokens = M.get_tokens(target)
  if (state.turns[target] or 0) < 1 or tokens < config.post_step_tokens then
    return false
  end
  plan_store.consume_step_completed(target)
  return M.handoff(target, { manual = false, reason = string.format("post-step @ %s (:LocalDone)", fmt_tokens(tokens)) })
end

---Evaluate token thresholds after a turn fully completes.
---@param bufnr integer
local function evaluate_post_turn(bufnr)
  if not config.enabled or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end

  -- Guard: wait until tools and submission are completely idle.
  if state.tools_running[bufnr] or state.submitting[bufnr] then
    return
  end

  -- A handoff is running for this chat: its own request finishes it. ChatDone events now are late
  -- ones from a turn that was just stopped (`q` fires one, and the killed request another).
  if state.phase[bufnr] then
    return
  end

  -- Normal turn finished.
  state.turns[bufnr] = (state.turns[bufnr] or 0) + 1
  local turns = state.turns[bufnr]
  local tokens = M.get_tokens(bufnr)
  if tokens <= 0 then
    return
  end

  -- Soft warning at >= 10k tokens (winbar highlight is automatic; notify once per chat).
  if tokens >= config.warn_tokens and not state.warned_soft[bufnr] then
    state.warned_soft[bufnr] = true
    vim.notify(
      string.format(
        "Context guard: %s tokens (soft warning at %s, auto-rollover at %s).",
        fmt_tokens(tokens),
        fmt_tokens(config.warn_tokens),
        fmt_tokens(config.hard_tokens)
      ),
      vim.log.levels.WARN
    )
  end

  -- Safety guards against infinite rollover loops or concurrent rollovers.
  if is_locked() or state.rolled_over[bufnr] then
    return
  end
  if (vim.uv.now() - state.last_rollover_at) < config.cooldown_ms then
    return
  end

  local step_done = plan_store.has_step_completed(bufnr)
  local should_hard = tokens >= config.hard_tokens
  local should_post_step = (step_done ~= nil) and (tokens >= config.post_step_tokens)

  if not should_hard and not should_post_step then
    -- Clear stale step flag if below 8k so an old step doesn't fire turns later.
    if step_done then
      plan_store.consume_step_completed(bufnr)
    end
    return
  end

  -- Turn-1 baseline loop guard: if a brand-new chat exceeds the threshold on its very first turn
  -- from its starting context alone, auto-rolling over would trigger again in the next chat. Warn
  -- instead. A first turn that grew through tool rounds (a skill such as /implement is one long
  -- turn; seen live: 11-13k with no rollover) is not a baseline problem, so it may roll over.
  if turns <= 1 and (state.turn1_tool_rounds[bufnr] or 0) == 0 then
    if step_done then
      plan_store.consume_step_completed(bufnr)
    end
    if not state.warned_baseline[bufnr] then
      state.warned_baseline[bufnr] = true
      vim.notify(
        string.format(
          "Context guard: turn 1 already at %s tokens (baseline exceeds threshold). Skipping auto-rollover to avoid a loop; trim attached context or run :LocalHandoff manually.",
          fmt_tokens(tokens)
        ),
        vim.log.levels.WARN
      )
    end
    return
  end

  if step_done then
    plan_store.consume_step_completed(bufnr)
  end

  local reason
  if should_post_step then
    reason = string.format("post-step @ %s", fmt_tokens(tokens))
  else
    reason = string.format("hard limit @ %s", fmt_tokens(tokens))
  end

  M.handoff(bufnr, { manual = false, reason = reason })
end

---Register lifecycle autocmds for token monitoring and automated handoff rollovers.
---@param opts? table
function M.setup(opts)
  config = vim.tbl_deep_extend("force", vim.deepcopy(DEFAULT_OPTS), opts or {})

  local group = vim.api.nvim_create_augroup("LocalAiContextGuard", { clear = true })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatSubmitted",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if bufnr then
        state.submitting[bufnr] = true
        if state.stop_next_submit[bufnr] and not state.phase[bufnr] then
          state.stop_next_submit[bufnr] = nil
          vim.schedule(function() -- after CodeCompanion's own submit bookkeeping has finished
            local chat = get_chat(bufnr)
            if chat and chat.current_request and not state.phase[bufnr] then
              pcall(chat.stop, chat)
            end
          end)
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionToolsStarted",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if bufnr then
        state.tools_running[bufnr] = true
      end
    end,
  })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionToolsFinished",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if bufnr then
        state.tools_running[bufnr] = false
        if (state.turns[bufnr] or 0) == 0 then
          state.turn1_tool_rounds[bufnr] = (state.turn1_tool_rounds[bufnr] or 0) + 1
        end
        emergency_check(bufnr)
      end
    end,
  })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LocalAiPlanUpdated",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if bufnr then
        refresh_winbar(bufnr)
      end
    end,
  })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatDone",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if not bufnr then
        return
      end
      state.submitting[bufnr] = false
      vim.defer_fn(function()
        emergency_check(bufnr)
        evaluate_post_turn(bufnr)
      end, config.settle_delay_ms)
    end,
  })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatStopped",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if not bufnr then
        return
      end
      state.submitting[bufnr] = false
      state.tools_running[bufnr] = false
      state.stopped_at[bufnr] = vim.uv.now()
      -- Stopping the chat (`q`) while its handoff runs cancels the handoff (and its request).
      if state.phase[bufnr] == "handoff_running" then
        release_lock(bufnr)
        vim.notify("Context guard: handoff cancelled (chat stopped).", vim.log.levels.WARN)
      end
    end,
  })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatClosed",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if bufnr then
        clear_buf_state(bufnr)
      end
    end,
  })
end

return M
