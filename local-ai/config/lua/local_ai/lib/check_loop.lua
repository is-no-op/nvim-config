-- The post-turn check loop shared by the language checks (code, not the model, runs them):
-- lib/tf_check.lua (Terraform), lib/go_check.lua (Go), lib/rust_check.lua (Rust).
--
-- After a chat turn that wrote files a checker handles, it runs the checker's commands, and sends the
-- errors back to the model as one message starting with the checker's prefix ("Go check (by code):"),
-- which never counts as your words. Limits, all per message of yours:
--   - at most max_rounds messages per checker;
--   - stop when the same errors come back REPEAT_LIMIT times in a row (numbers ignored). Measured
--     2026-12-03 on Gemma 4 12B: after a round that reproduced the previous error exactly, only 1 of 5
--     next rounds passed, and every round spent 300-900 more tokens;
--   - not near the context limit, not while Context Guard hands off, not when the chat moved on.
-- What isn't sent is shown to you in the chat instead.
--
-- Stays out of the way of /implement's test check (lib/test_gate.lua): not while it is writing or
-- waiting on the test, and not when a test command (.ai/test-command) will run after the turn.
--
-- A checker is a table:
--   name        "Terraform" (headings: "**Terraform check**", notifications "Terraform check: ...")
--   prefix      "Terraform check (by code):"
--   max_rounds  integer or function() -> integer
--   is_path     function(path) -> boolean: files this checker handles
--   disabled    function() -> boolean (optional)
--   jobs        function(edits, ctx) -> { {cmd, cwd, ...}, ... }; edits = { [abs path] = tool name }
--   run         function(cmd, cwd, cb(code, stdout, stderr)) (cb may run off the main loop)
--   collect     function(results, ctx, done(out)): out = { own = {err...}, others = {err...}, info = {string...} }
--               where results[i] = the job plus code/stdout/stderr; an err has .file and .key
--               (and .sig, the key without numbers, by default)
--   message     function(own, others, ctx) -> string starting with the prefix
local M = {}

M.REPEAT_LIMIT = 2 -- the same errors this many times in a row after a round: stop
M.SEND_DELAY_MS = 1500

M.checkers = {} -- in registration order

local state = {
  checked = {}, -- [name][bufnr] = { [tool call id] = true }: write calls already looked at
  rounds = {}, -- [name][bufnr] = { said, n, sig, repeats }
  reported = {}, -- [name][bufnr] = { said, keys = { [error key] = true } }: other-file errors already sent
}

local function ps()
  return require("local_ai.lib.plan_store")
end

local function tg()
  return require("local_ai.lib.test_gate")
end

local function slot(tbl, name)
  tbl[name] = tbl[name] or {}
  return tbl[name]
end

---@param spec table
function M.register(spec)
  for i, c in ipairs(M.checkers) do
    if c.name == spec.name then
      M.checkers[i] = spec
      return spec
    end
  end
  table.insert(M.checkers, spec)
  return spec
end

---Every prefix a check message starts with (plan_store: such a message is never your words).
---@return string[]
function M.prefixes()
  local out = {}
  for _, c in ipairs(M.checkers) do
    table.insert(out, c.prefix)
  end
  return out
end

local function get_chat(bufnr)
  local ok, cc = pcall(require, "codecompanion")
  local chat = ok and bufnr and cc.buf_get_chat and cc.buf_get_chat(bufnr) or nil
  return type(chat) == "table" and chat or nil
end

function M.display(path)
  return vim.fn.fnamemodify(path, ":~:.")
end

function M.clip(s, n)
  s = tostring(s or "")
  return #s > n and (s:sub(1, n - 3) .. "...") or s
end

---Files `spec` handles that the model wrote in tool calls not checked before. Marks those calls as
---checked unless `peek` (a turn that is skipped keeps its edits for the next check).
---@return table<string, string> abs path -> tool name
function M.new_edits(spec, chat, peek)
  local by = slot(state.checked, spec.name)
  local seen = by[chat.bufnr] or {}
  by[chat.bufnr] = seen
  local out = {}
  for i, c in ipairs(ps()._write_calls(chat)) do
    local key = c.id or ("#" .. i)
    if not seen[key] then
      if not peek then
        seen[key] = true
      end
      if c.outcome == "ok" and spec.is_path(c.path) then
        -- CodeCompanion's file tools take paths relative to the editor's working directory.
        out[vim.fs.normalize(vim.fn.fnamemodify(c.path, ":p"))] = c.name
      end
    end
  end
  return out
end

---Should this turn be left to /implement's test check?
function M.test_gate_owns(bufnr)
  local meta = ps().skill_meta(bufnr)
  if type(meta) ~= "table" or not meta.phase then
    return false
  end
  if meta.phase ~= "implement" then
    return true -- writing the test or waiting for your approval of it
  end
  local ok, root = pcall(function()
    return ps().get_plan_info().root
  end)
  return ok and root and ps().test_command(root) ~= nil or false
end

local function max_rounds(spec)
  return type(spec.max_rounds) == "function" and spec.max_rounds() or spec.max_rounds or 3
end

local function err_sig(e)
  return e.sig or tostring(e.key or ""):gsub("%d+", "N")
end

---The errors' signature: the same errors (numbers ignored, any order) give the same string.
function M.signature(errs)
  local s = vim.tbl_map(err_sig, errs)
  table.sort(s)
  return table.concat(s, "\n")
end

local function show(chat, text)
  if type(chat.add_buf_message) == "function" then
    pcall(chat.add_buf_message, chat, { role = "llm", content = text })
  end
end

local function handing_off(bufnr)
  local okg, guard = pcall(require, "local_ai.lib.context_guard")
  return okg and guard.handoff_active and guard.handoff_active(bufnr) or false
end

---Decide what to do with one check's errors.
---@return string "clean"|"sent"|"shown"|"spent"|"stale"|"repeated"
local function decide(spec, chat, ctx, out)
  local bufnr = chat.bufnr
  local label = spec.name .. " check"
  local reps = slot(state.reported, spec.name)
  local rep = reps[bufnr]
  -- Errors in other files are sent once per message of yours, then shown again after your next one.
  if not rep or rep.said ~= ctx.said_idx then
    rep = { said = ctx.said_idx, keys = {} }
    reps[bufnr] = rep
  end
  local own = out.own or {}
  local others = vim.tbl_filter(function(e)
    return not rep.keys[e.key]
  end, out.others or {})
  if out.info and #out.info > 0 then
    vim.notify(label .. ": " .. table.concat(out.info, " "), vim.log.levels.INFO)
  end
  if #own + #others == 0 then
    return "clean"
  end
  local text = spec.message(own, others, ctx)
  local visible = text:gsub("^" .. vim.pesc(spec.prefix) .. "%s*", "")
  local _, said = ps()._latest_user_text(chat)
  local c = get_chat(bufnr) or chat
  if ps().turn_stopped(bufnr) or (said or 0) ~= ctx.said_idx or c.current_request or c._turn_in_progress or handing_off(bufnr) then
    show(c, "**" .. label .. "** (by code; not sent back to the model: the chat moved on while it ran).\n\n" .. visible)
    return "stale"
  end
  local r = slot(state.rounds, spec.name)[bufnr]
  local limit = max_rounds(spec)
  if r.n >= limit then
    show(c, ("**%s** (by code; not sent back: %d rounds already for your last message).\n\n"):format(label, limit) .. visible)
    return "spent"
  end
  local sig = M.signature(vim.list_extend(vim.list_extend({}, own), others))
  local repeats = (r.sig == sig) and (r.repeats + 1) or 0
  if repeats >= M.REPEAT_LIMIT then
    show(c, ("**%s** (by code; not sent back: the same errors came back %d times in a row, so another round is "
      .. "unlikely to fix them).\n\n"):format(label, repeats + 1) .. visible)
    vim.notify(label .. ": the same errors again; not sent back.", vim.log.levels.WARN)
    return "repeated"
  end
  if tg()._near_limit(bufnr) then
    show(c, "**" .. label .. "** (by code; not sent back: the chat is near its context limit).\n\n" .. visible)
    return "shown"
  end
  local before = { n = r.n, sig = r.sig, repeats = r.repeats }
  r.n, r.sig, r.repeats = r.n + 1, sig, repeats
  for _, e in ipairs(others) do
    rep.keys[e.key] = true
  end
  local function give_back()
    r.n, r.sig, r.repeats = before.n, before.sig, before.repeats
  end
  vim.defer_fn(function()
    local cc = get_chat(bufnr) or chat
    if handing_off(bufnr) then
      give_back()
      show(cc, "**" .. label .. "** (by code; not sent back: Context Guard is handing this chat off).\n\n" .. visible)
      return
    end
    if cc.current_request or cc._turn_in_progress or not tg()._send(cc, text) then
      give_back()
      show(cc, "**" .. label .. "** (by code; not sent back: the chat was busy or you were typing).\n\n" .. visible)
    end
  end, spec.send_delay_ms and spec.send_delay_ms() or M.SEND_DELAY_MS)
  vim.notify(("%s: %d error(s) after this turn; sent back to the model (round %d of %d)."):format(label, #own + #others, r.n, limit),
    vim.log.levels.WARN)
  return "sent"
end

---Check the files of `spec`'s kind this turn wrote. Returns what it did ("running" when checks were
---started; opts.done(result) is called with the final outcome).
---@param spec table
---@param chat table
---@param opts? { run?: fun(cmd: string[], cwd: string, cb: fun(code: integer, stdout: string, stderr: string)), done?: fun(result: string) }
---@return string?
function M.after_turn(spec, chat, opts)
  opts = opts or {}
  if type(chat) ~= "table" or not chat.bufnr or type(chat.messages) ~= "table" then
    return nil
  end
  if spec.disabled and spec.disabled() then
    return "disabled"
  end
  local bufnr = chat.bufnr
  if next(M.new_edits(spec, chat, true)) == nil then
    return nil
  end
  if ps().turn_stopped(bufnr) or handing_off(bufnr) or M.test_gate_owns(bufnr) then
    return "skipped"
  end
  local edits = M.new_edits(spec, chat)
  local _, said = ps()._latest_user_text(chat)
  said = said or 0
  local rounds = slot(state.rounds, spec.name)
  local r = rounds[bufnr]
  if not r or r.said ~= said then
    rounds[bufnr] = { said = said, n = 0, sig = nil, repeats = 0 }
  end
  local run = opts.run or spec.run
  local ctx = { edits = edits, said_idx = said, bufnr = bufnr, run = run }
  local jobs = spec.jobs(edits, ctx) or {}
  local function finish(results)
    local ok_c, err_c = pcall(spec.collect, results, ctx, function(out)
      local c = get_chat(bufnr) or chat
      local ok, res = pcall(decide, spec, c, ctx, out or {})
      if not ok then
        vim.notify(spec.name .. " check failed: " .. tostring(res), vim.log.levels.WARN)
        res = "error"
      end
      if opts.done then
        opts.done(res)
      end
    end)
    if not ok_c then
      vim.notify(spec.name .. " check failed: " .. tostring(err_c), vim.log.levels.WARN)
      if opts.done then
        opts.done("error")
      end
    end
  end
  if #jobs == 0 then
    vim.schedule(function()
      finish({})
    end)
    return "running"
  end
  local results, pending = {}, #jobs
  for i, job in ipairs(jobs) do
    run(job.cmd, job.cwd or job.dir, function(code, stdout, stderr)
      vim.schedule(function()
        results[i] = vim.tbl_extend("force", job, { code = code, stdout = stdout or "", stderr = stderr or "" })
        pending = pending - 1
        if pending == 0 then
          finish(results)
        end
      end)
    end)
  end
  return "running"
end

---Run `cmds` one after another with `run` (each cb on the main loop), then done(results).
function M.run_all(run, cmds, done)
  local results = {}
  local function step(i)
    if i > #cmds then
      return done(results)
    end
    run(cmds[i].cmd, cmds[i].cwd, function(code, stdout, stderr)
      vim.schedule(function()
        results[i] = vim.tbl_extend("force", cmds[i], { code = code, stdout = stdout or "", stderr = stderr or "" })
        step(i + 1)
      end)
    end)
  end
  step(1)
end

---Forget `name`'s state for `bufnr` (all buffers when nil; every checker when `name` is nil).
function M._reset(name, bufnr)
  for _, tbl in pairs(state) do
    for n, by in pairs(tbl) do
      if name == nil or n == name then
        if bufnr then
          by[bufnr] = nil
        else
          tbl[n] = {}
        end
      end
    end
  end
end

---Load the built-in checkers.
function M.load()
  for _, mod in ipairs({ "local_ai.lib.tf_check", "local_ai.lib.go_check", "local_ai.lib.rust_check" }) do
    local ok, err = pcall(require, mod)
    if not ok then
      vim.notify("check loop: " .. mod .. " did not load: " .. tostring(err), vim.log.levels.WARN)
    end
  end
  return M.checkers
end

function M.setup()
  M.load()
  local group = vim.api.nvim_create_augroup("LocalAiCheckLoop", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatDone",
    callback = function(ev)
      local chat = get_chat(ev.data and ev.data.bufnr)
      if not chat then
        return
      end
      for _, spec in ipairs(M.checkers) do
        local ok, err = pcall(spec.after_turn or function(c)
          return M.after_turn(spec, c)
        end, chat)
        if not ok then
          vim.notify(spec.name .. " check failed: " .. tostring(err), vim.log.levels.WARN)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      M._reset(nil, ev.buf)
    end,
  })
end

return M
