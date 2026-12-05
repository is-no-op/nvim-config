-- /implement checks the test before the code (plan 4.2). Phase 1: the model writes the acceptance
-- test only and stops. Code then runs the tests and checks the new test fails for the right reason:
-- an assertion failure or a missing symbol (the code doesn't exist yet) is a proper red; a test
-- that already passes, a syntax error or no tests run is not, and goes back to the model once.
-- Code then shows you the test and its failure and waits: approving starts phase 2 (implement),
-- anything else is a request to change the test. Seen live: model-written tests with wrong expected
-- values (asserting 8 where its own comment computed 18) failed every later check.
--
-- Plan 4.3: /implement first runs your `.ai/test-command`. Tests already failing are named in the
-- first message as not this ticket's (and left out of the checks); a suite that can't run at all
-- (syntax or collection error) stops /implement before it starts. A phase-2 turn that ends with new
-- failures gets them sent back once ("fix the code, not the test"), unless the chat is near its
-- context limit: then Context Guard hands off first and the fresh chat gets the round.
local M = {}

local function ps()
  return require("local_ai.lib.plan_store")
end

M.PREFIX = "Test check (by code):"
M.TEST_TIMEOUT_MS = 60000
M.DIFF_CHARS = 3000
M.SEND_DELAY_MS = 1500
M.START_TIMEOUT_MS = 20000 -- the run before /implement starts blocks the editor, so it gets less time
M.REPAIR_CHARS = 1800 -- the failure output sent back in a repair round (tail; tracebacks end there)

-- Paths of test files: test folders and the usual file-name conventions.
local TEST_DIRS = { "/tests/", "/test/", "/spec/", "/__tests__/" }
local TEST_NAMES = {
  "^test_.+%.py$", "_test%.py$", "_test%.go$", "%.test%.[jt]sx?$", "%.spec%.[jt]sx?$", "%.test%.mjs$",
  "_spec%.lua$", "_spec%.rb$", "^Test.+%.java$", ".+Tests?%.java$", ".+Tests?%.kt$", "_test%.rs$",
}

---@param path? string
---@return boolean
function M.is_test_path(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local p = "/" .. path:gsub("\\", "/"):gsub("^%./", "")
  for _, d in ipairs(TEST_DIRS) do
    if p:find(d, 1, true) then
      return true
    end
  end
  local base = p:match("([^/]+)$") or p
  for _, pat in ipairs(TEST_NAMES) do
    if base:find(pat) then
      return true
    end
  end
  return false
end

local SYNTAX = { "SyntaxError", "IndentationError", "TabError", "syntax error",
  -- rustc's parse errors (type errors carry a code, "error[E0308]", so they never match these)
  "unclosed delimiter", "unexpected closing delimiter", "mismatched closing delimiter", "error: expected one of",
  "error: expected item", "error: unknown start of token" }
local MISSING = {
  "ImportError", "ModuleNotFoundError", "cannot import name", "has no attribute", "NameError", "is not defined",
  "undefined: ", "cannot find value", "cannot find function", "unresolved import", "Cannot find module",
  "is not a function", "attempt to call a nil value", "no field ",
}
local ASSERTION = { "AssertionError", "assert", "FAIL:", "FAILED", "--- FAIL", "not ok ", "expected", "Expected" }
local NO_TESTS = { "Ran 0 tests", "NO TESTS RAN", "collected 0 items", "no tests ran", "[no test files]", "no tests to run", "No tests found" }

local function has_any(out, list, ci)
  local hay = ci and out:lower() or out
  for _, p in ipairs(list) do
    if hay:find(ci and p:lower() or p, 1, true) then
      return true
    end
  end
  return false
end

---How a test run right after writing the test (before the code) went.
---  accepted: "assertion" | "missing" (the code under test doesn't exist yet) | "other" (fails, reason unclear)
---  refused:  "passes" | "syntax" | "no_tests" | "not_run"
---@param out? string the run's output
---@param code? integer exit code (0 = passed); nil = no run
---@return string kind, boolean accepted
function M.classify(out, code)
  if code == nil then
    return "not_run", false
  end
  out = out or ""
  if code == 0 then
    return "passes", false
  end
  if has_any(out, SYNTAX, false) or out:lower():find("syntax error", 1, true) then
    return "syntax", false
  end
  if has_any(out, MISSING, false) then
    return "missing", true
  end
  if has_any(out, ASSERTION, false) then
    return "assertion", true
  end
  if has_any(out, NO_TESTS, true) then
    return "no_tests", false
  end
  return "other", true
end

local WHY_REFUSED = {
  passes = "the new test already passes before any code was written, so it doesn't check the new behaviour",
  syntax = "the test run stopped on a syntax error",
  no_tests = "the test command ran no tests",
  not_run = "no test run was seen after the test was written",
}
local ACCEPTED = {
  assertion = "fails on an assertion, as it should before the code exists",
  missing = "fails because the code under test doesn't exist yet, as expected",
  other = "fails, but not on an assertion: check it fails for the right reason",
}

local run_async -- defined below

local function get_chat(bufnr)
  local ok, cc = pcall(require, "codecompanion")
  local chat = ok and bufnr and cc.buf_get_chat and cc.buf_get_chat(bufnr) or nil
  return type(chat) == "table" and chat or nil
end

---The diff of the test files (tracked: git diff; new: the file itself), capped.
local function test_diff(root, files)
  local parts = {}
  for _, f in ipairs(files) do
    local res = vim.system({ "git", "-C", root, "diff", "--", f }, { text = true }):wait(5000)
    local d = res.code == 0 and res.stdout or ""
    if vim.trim(d) == "" then
      local fh = io.open(root .. "/" .. f, "r")
      local body = fh and fh:read("*a") or ""
      if fh then
        fh:close()
      end
      d = body ~= "" and ("+++ " .. f .. " (new file)\n" .. body) or ""
    end
    if d ~= "" then
      table.insert(parts, d)
    end
  end
  local text = table.concat(parts, "\n")
  if #text > M.DIFF_CHARS then
    text = text:sub(1, M.DIFF_CHARS) .. "\n[... cut; open the file to see the rest]"
  end
  return text
end

---Put `text` in the chat's input (keeping its `> Context:` block, which carries the tools) and send
---it. Not when you have typed something there.
---@return boolean sent
local function send(chat, text)
  local ib = chat.ui and (chat.ui.input_bufnr or (chat.ui.input and chat.ui.input.bufnr))
  if not ib or not vim.api.nvim_buf_is_valid(ib) then
    return false
  end
  local keep, typed = {}, false
  for _, l in ipairs(vim.api.nvim_buf_get_lines(ib, 0, -1, false)) do
    if l:match("^>") and not typed then
      table.insert(keep, l)
    elseif vim.trim(l) ~= "" then
      typed = true
    end
  end
  if typed then
    return false
  end
  table.insert(keep, "")
  vim.list_extend(keep, vim.split(text, "\n"))
  vim.api.nvim_buf_set_lines(ib, 0, -1, false, keep)
  chat:submit()
  return true
end
M._send = send

---Show `msg` to you in the chat, and give the model `hidden` as context for its next turn.
local function show(chat, msg, hidden)
  if hidden and type(chat.add_message) == "function" then
    pcall(chat.add_message, chat, { role = "system", content = hidden }, { visible = false, tag = "local_ai_test_gate" })
  end
  if type(chat.add_buf_message) == "function" then
    pcall(chat.add_buf_message, chat, { role = "llm", content = msg })
  end
end

local HIDDEN_AWAITING = "The user is checking the acceptance test shown above. If they approve it, start phase 2 now: "
  .. "make the smallest change that passes, then run the full test command. If they ask for changes, change only "
  .. "the test, run it, see it fail, and stop again."

---Build and show the message asking you to approve the test.
local function ask_approval(chat, meta, r)
  local root = ps().get_plan_info().root
  local lines = {
    "**Test check before the code** (by code). Check the test's values against the ticket's examples.",
    "",
    "- Test file(s): " .. table.concat(meta.test_files, ", "),
  }
  if r.kind == "not_run" then
    table.insert(lines, "- Not run: " .. WHY_REFUSED.not_run .. ".")
  elseif r.accepted then
    table.insert(lines, "- `" .. r.cmd .. "`: " .. ACCEPTED[r.kind] .. ".")
  else
    table.insert(lines, "- `" .. r.cmd .. "`: " .. WHY_REFUSED[r.kind]
      .. (r.no_room and " (not sent back to the model: the chat is near its context limit)." or " (still, after one retry)."))
  end
  if r.failing and #r.failing > 0 then
    table.insert(lines, "- Failing: " .. table.concat(vim.list_slice(r.failing, 1, 6), ", "))
  end
  if r.already and #r.already > 0 then
    table.insert(lines, "- Already failing before this ticket (left out of the check): " .. table.concat(vim.list_slice(r.already, 1, 6), ", "))
  end
  if r.excerpt and r.excerpt ~= "" then
    vim.list_extend(lines, { "", "```", r.excerpt, "```" })
  end
  if #meta.other_files > 0 then
    table.insert(lines, "- Also changed outside the tests before approval: " .. table.concat(meta.other_files, ", "))
  end
  local diff = test_diff(root, meta.test_files)
  if diff ~= "" then
    vim.list_extend(lines, { "", "```diff", diff, "```" })
  end
  vim.list_extend(lines, { "", "Reply **approve** (or \"looks good\") to have it write the code, or say what to change in the test." })
  local msg = table.concat(lines, "\n")
  meta.phase, meta.gate_msg, meta.answered_for = "awaiting", msg, nil
  show(chat, msg, HIDDEN_AWAITING)
  vim.notify("/implement: the test is ready for your check (" .. table.concat(meta.test_files, ", ") .. "); reply approve to write the code.",
    r.accepted and vim.log.levels.INFO or vim.log.levels.WARN)
  return msg
end

---Last few output lines that say why the run failed, for the message.
local function excerpt(out)
  local keep = {}
  for line in (out or ""):gmatch("[^\n]+") do
    if has_any(line, SYNTAX, false) or has_any(line, MISSING, false) or has_any(line, ASSERTION, false) or line:find("Error") then
      table.insert(keep, vim.trim(line):sub(1, 200))
    end
  end
  return table.concat(vim.list_slice(keep, math.max(1, #keep - 5), #keep), "\n")
end

---A run's failing tests, split into new ones and ones already failing when /implement started
---(`meta.baseline`, not this ticket's).
---@return string[] new, string[] already, integer count of named failures
local function split_failures(out, meta)
  local set, n = ps()._test_failures_of(out)
  local old = (meta and meta.baseline and meta.baseline.unrelated_set) or {}
  local new, already = {}, {}
  for name in pairs(set) do
    table.insert(old[name] and already or new, name)
  end
  table.sort(new)
  table.sort(already)
  return new, already, n
end

---Is `bufnr` too close to its context limit for code to send it another round (4.3: a message sent
---into a chat past warn_tokens can run into the emergency stop on its first tool round)?
---@return boolean full, integer tokens
local function near_limit(bufnr)
  local ok, guard = pcall(require, "local_ai.lib.context_guard")
  if not ok or not bufnr then
    return false, 0
  end
  local tokens = guard.get_tokens(bufnr)
  local cfg = guard.config and guard.config() or {}
  return tokens >= (cfg.warn_tokens or 39000), tokens
end
M._near_limit = near_limit

---Decide on a finished test run.
local function decide(chat, meta, cmd, out, code)
  local kind, accepted = M.classify(out, code)
  local failing, already, named = split_failures(out, meta)
  if accepted and code ~= 0 and named > 0 and #failing == 0 then
    -- Only tests that failed before this ticket fail: the new test passes (or never ran).
    kind, accepted = "passes", false
  end
  local r = { kind = kind, accepted = accepted, cmd = cmd or "?", failing = failing, already = already, excerpt = excerpt(out) }
  meta.last_check = { kind = kind, accepted = accepted }
  meta.checks = (meta.checks or 0) + 1
  if not accepted and not meta.sent_back and near_limit(meta.bufnr or chat.bufnr) then
    r.no_room = true
  end
  if accepted or meta.sent_back or r.no_room then
    return ask_approval(chat, meta, r), r
  end
  -- Refused for the first time: back to the model once.
  meta.sent_back = true
  local text = M.PREFIX .. " " .. WHY_REFUSED[kind] .. (cmd and (" (`" .. cmd .. "`)") or "") .. ". Fix the test only"
    .. (kind == "passes" and ": make it check the ticket's examples, which the current code doesn't do yet" or "")
    .. ", run it, see it fail for the right reason (an assertion, or the new function missing), then stop."
  vim.defer_fn(function()
    local c = get_chat(meta.bufnr) or chat
    if c.current_request or not send(c, text) then
      -- Busy, or you typed something: tell you instead.
      ask_approval(c, meta, r)
    end
  end, M.SEND_DELAY_MS)
  vim.notify("/implement: " .. WHY_REFUSED[kind] .. "; sent back to the model once.", vim.log.levels.WARN)
  return text, r
end

---A tool call's path relative to the project root: the model writes "./x", "x" or an absolute
---path (and on macOS the root may be reached as /var/... or /private/var/...). Paths outside the
---root are returned unchanged.
---@param path string
---@param root string
---@return string
function M.relpath(path, root)
  path = path:gsub("^%./+", "")
  if path:sub(1, 1) ~= "/" or not root or root == "" then
    return path
  end
  local function strip(p, r)
    r = r:gsub("/+$", "")
    if r ~= "" and p:sub(1, #r + 1) == r .. "/" then
      return p:sub(#r + 2)
    end
  end
  local real_root = vim.uv.fs_realpath(root) or root
  local norm = vim.fs.normalize(path)
  local rel = strip(norm, root) or strip(norm, real_root)
  if not rel then
    -- The file's directory may be reached through a symlink (/var -> /private/var).
    local real_dir = vim.uv.fs_realpath(vim.fs.dirname(norm))
    if real_dir then
      rel = strip(real_dir .. "/" .. vim.fs.basename(norm), real_root)
    end
  end
  return rel or path
end

---Run `cmd` in `root` without blocking; `cb(out, code)` on the main loop.
run_async = function(cmd, root, cb)
  vim.system({ "sh", "-c", cmd }, { cwd = root, text = true, timeout = M.TEST_TIMEOUT_MS }, function(res)
    vim.schedule(function()
      cb((res.stdout or "") .. "\n" .. (res.stderr or ""), res.code)
    end)
  end)
end

M.run_tests = run_async -- replaced in tests

---Note the test files and other code files written in `chat` in `meta`, keeping earlier rounds'
---and earlier chats' files (a send-back turn may touch only one of them; a rollover moves the work to
---a fresh chat, where the test was written in the old one).
---@param meta table
---@param chat table
---@return table calls, integer? last_test_edit (index into calls)
function M.collect_files(meta, chat)
  local calls = ps()._write_calls(chat)
  local root = ps().get_plan_info().root
  local test_files, other_files, seen, last_test_edit = {}, {}, {}, nil
  for i, c in ipairs(calls) do
    if c.outcome ~= "rejected" and c.name ~= "run_command" and c.path then
      local rel = M.relpath(c.path, root)
      if M.is_test_path(rel) then
        last_test_edit = i
        if not seen[rel] then
          seen[rel] = true
          table.insert(test_files, rel)
        end
      elseif ps()._is_code_path(rel) and not seen[rel] then
        seen[rel] = true
        table.insert(other_files, rel)
      end
    end
  end
  for _, f in ipairs(meta.test_files or {}) do
    if not seen[f] then
      seen[f] = true
      table.insert(test_files, f)
    end
  end
  for _, f in ipairs(meta.other_files or {}) do
    if not seen[f] then
      seen[f] = true
      table.insert(other_files, f)
    end
  end
  meta.test_files, meta.other_files = test_files, other_files
  return calls, last_test_edit
end

local HIDDEN_PHASE1 = "This chat continues /implement phase 1 for %s: the acceptance test only. Finish the test "
  .. "(use the ticket's example values), run it, see it fail, and stop. Don't write the code yet."

---A rollover moved a phase-1 /implement into the fresh chat `bufnr`: remind the model (and you)
---that only the test is being written.
---@param bufnr integer
function M.continue_phase1(bufnr)
  local meta = ps().skill_meta(bufnr)
  local chat = get_chat(bufnr)
  if not (chat and meta and meta.phase == "test") then
    return
  end
  local files = (meta.test_files and #meta.test_files > 0) and (" (" .. table.concat(meta.test_files, ", ") .. ")") or ""
  show(chat, "**/implement continues: phase 1, the acceptance test only**" .. files .. ". Code checks the test before the code is written.",
    string.format(HIDDEN_PHASE1, meta.ticket or "the ticket"))
end

---A rollover moved a phase-1 /implement into the fresh chat `bufnr`. Seen live: the emergency stop
---came right after the model wrote the test and ran it (red, as it should be), so the turn never
---ended and the check never ran; the fresh chat then wandered. When a test was written, check it
---now and show the result here; otherwise remind the model that only the test is being written.
---@param bufnr integer
---@param opts? table passed on to after_turn (tests)
---@return string? "running" | "decided" | "continue"
function M.after_rollover(bufnr, opts)
  local meta = ps().skill_meta(bufnr)
  local fresh = get_chat(bufnr)
  if not (fresh and type(meta) == "table" and meta.phase == "test") then
    return nil
  end
  if meta.test_files and #meta.test_files > 0 then
    local old = get_chat(meta.prev_bufnr) or { bufnr = meta.prev_bufnr, messages = {} }
    local r = M.after_turn(old, vim.tbl_extend("force", opts or {}, { meta = meta, target = fresh, stopped_ok = true }))
    if r == "running" or r == "decided" then
      return r
    end
  end
  M.continue_phase1(bufnr)
  return "continue"
end

---After a phase-1 turn: find the test files written, run the tests (your `.ai/test-command`, else
---the model's own last run after the test was written) and decide.
---@param chat table
---@param opts? { run?: fun(cmd: string, root: string, cb: fun(out: string, code: integer)), meta?: table, target?: table, stopped_ok?: boolean }
---  run: test runner (tests); meta/target/stopped_ok: check a stopped chat's work and show the result
---  in another chat (after a rollover)
---@return string? what happened ("no_test" | "running" | "decided")
function M.after_turn(chat, opts)
  opts = opts or {}
  local meta = opts.meta or (chat and ps().skill_meta(chat.bufnr))
  if type(meta) ~= "table" or meta.phase ~= "test" or (not opts.stopped_ok and ps().turn_stopped(chat.bufnr)) then
    return nil
  end
  meta.bufnr = meta.bufnr or chat.bufnr
  local target = opts.target or chat
  local calls, last_test_edit = M.collect_files(meta, chat)
  local test_files, root = meta.test_files, ps().get_plan_info().root
  if #test_files == 0 then
    show(target, "**Test check before the code** (by code): no test file was written in this turn, so there is nothing to "
      .. "check yet. Ask it to write the acceptance test (only the test) and stop.")
    vim.notify("/implement: no test was written yet.", vim.log.levels.WARN)
    return "no_test"
  end
  local cmd = ps().test_command(root)
  if cmd then
    local run = opts.run or M.run_tests
    run(cmd, root, function(out, code)
      decide(get_chat(meta.bufnr) or target, meta, cmd, out, code)
    end)
    return "running"
  end
  local t = ps()._analyse_tests(calls)
  -- No test edit in this chat means the test was written in an earlier one (a rollover): any run here
  -- comes after it.
  if t.last_test and (not last_test_edit or t.last_i > last_test_edit) then
    decide(target, meta, t.last_test.cmd, t.last_test.out, t.last_test.outcome == "ok" and 0 or 1)
  else
    decide(target, meta, nil, nil, nil)
  end
  return "decided"
end

---Your message in a chat whose test is waiting for approval: approving starts phase 2 (and is
---recorded in the ticket, so a later /implement of it starts at phase 2); anything else is a
---request to change the test (phase 1 again, with one more send-back allowed).
---@param chat table
---@return string? "approved" | "revise"
function M.on_submit(chat)
  local meta = chat and ps().skill_meta(chat.bufnr)
  if type(meta) ~= "table" then
    return nil
  end
  M.note_user_message(chat, meta)
  if meta.phase == "blocked" then
    return M.stop_blocked(chat, meta)
  end
  if meta.phase ~= "awaiting" then
    return nil
  end
  local said = ps()._latest_user_text(chat)
  if not said or meta.answered_for == said then
    return nil
  end
  meta.answered_for = said
  if not ps().user_approves(said) then
    meta.phase, meta.sent_back = "test", false
    return "revise"
  end
  meta.phase = "implement"
  meta.approved = vim.deepcopy(meta.test_files or {})
  M.record_approval(meta)
  return "approved"
end

M.APPROVED_LINE = "Test written and approved"

---Note the approval in the ticket (`## Status`), so a new /implement of it skips phase 1.
---@param meta table
---@return boolean written
function M.record_approval(meta)
  if type(meta.ticket) ~= "string" then
    return false
  end
  local path = ps().get_plan_info().root .. "/" .. meta.ticket
  local f = io.open(path, "r")
  local body = f and f:read("*a") or nil
  if f then
    f:close()
  end
  if not body then
    return false
  end
  local line = "- " .. M.APPROVED_LINE .. " (" .. os.date("%Y-%m-%d %H:%M") .. "): " .. table.concat(meta.approved or {}, ", ")
  body = body:gsub("%s*$", "")
  if body:find("\n## Status", 1, true) then
    body = body .. "\n" .. line .. "\n"
  else
    body = body .. "\n\n## Status\n" .. line .. "\n"
  end
  local w = io.open(path, "w")
  if not w then
    return false
  end
  w:write(body)
  w:close()
  return true
end

---Does the ticket text say its test was already approved?
---@param text? string
---@return string? the approved test files
function M.approved_in(text)
  return text and text:match("%- " .. M.APPROVED_LINE .. " %([^)]*%): ([^\n]+)") or nil
end

---Show the waiting approval again (in the fresh chat after a rollover).
---@param bufnr integer
function M.reshow(bufnr)
  local meta = ps().skill_meta(bufnr)
  local chat = get_chat(bufnr)
  if chat and meta and meta.phase == "awaiting" and meta.gate_msg then
    show(chat, meta.gate_msg, HIDDEN_AWAITING)
  end
end

-- ---- 4.3: the tests before /implement starts, and one repair round ----

---The last `n` characters of `out`, cut at a line start.
---@param out? string
---@param n integer
---@return string
local function tail(out, n)
  out = vim.trim(out or "")
  if #out <= n then
    return out
  end
  local t = out:sub(-n)
  local nl = t:find("\n", 1, true)
  return "[...]\n" .. (nl and t:sub(nl + 1) or t)
end
M._tail = tail

---Test output without compiler warning blocks (cargo prints them ahead of the test results; seen in
---the 2026-12-03 eval: warnings filled the repair message and pushed the failing tests' panics out).
---@param out? string
---@return string
function M.trim_output(out)
  out = out or ""
  if not out:find("warning", 1, true) then
    return out
  end
  local keep, skipping = {}, false
  for line in (out .. "\n"):gmatch("([^\n]*)\n") do
    if line:match("^warning: .- generated %d+ warnings?") then
      skipping = false -- a one-line count: drop just this line
    elseif line:match("^warning:") or line:match("^%S+%.rs:%d+:%d+: warning:") then
      skipping = true -- a warning block runs to the next blank line
    elseif skipping then
      skipping = not line:match("^%s*$")
    else
      table.insert(keep, line)
    end
  end
  return table.concat(keep, "\n")
end

---Run `cmd` in `root` and wait (at most START_TIMEOUT_MS). The run gets its own process group
---(detach), and a run past the limit is killed as a group: `vim.system`'s own timeout kills only
---`sh`, so a child holding the pipes (`cd x && pytest`) kept the editor waiting twice as long and
---ran on afterwards (4.3 review). Replaced in tests.
---@return string out, integer? code (nil: timed out or couldn't start)
function M.run_now(cmd, root)
  local res
  local ok, obj = pcall(vim.system, { "sh", "-c", cmd }, { cwd = root, text = true, detach = true }, function(r)
    res = r
  end)
  if not ok or type(obj) ~= "table" then
    return "", nil
  end
  if not vim.wait(M.START_TIMEOUT_MS, function() return res ~= nil end, 20, true) then
    if obj.pid then
      pcall(vim.uv.kill, -obj.pid, "sigkill")
    end
    vim.wait(2000, function() return res ~= nil end, 20, true)
    return res and ((res.stdout or "") .. "\n" .. (res.stderr or "")) or "", nil
  end
  local out = (res.stdout or "") .. "\n" .. (res.stderr or "")
  if res.signal and res.signal ~= 0 then
    return out, nil
  end
  return out, res.code
end

local function stem(path)
  return ((path:match("([^/]+)$") or path):gsub("%.[^.]*$", ""))
end

---Run the tests before /implement starts (only with your `.ai/test-command`). Failures from before
---the ticket are recorded so the checks after it leave them out; failures in the ticket's own
---approved test files (`approved`) are its target, not "before". A suite that can't run at all
---(syntax error, pytest collection error) is `blocked`: no test of the ticket could be checked.
---A failure is the ticket's own when its line names an approved test file, or its test name is in
---the ticket. When the ticket has approved test files but the output never names a file (go, TAP,
---jest), code can't tell, so every failure counts as its own: telling the model to leave its own
---test alone is worse than showing it an old failure (4.3 review).
---@param root string
---@param approved? string[] the ticket's approved test files (phase 2)
---@param ticket? string the ticket's text
---@return table? baseline { cmd, code?, timed_out?, blocked?, excerpt?, unrelated: string[], unrelated_set, own: string[], unknown? }
function M.start_check(root, approved, ticket)
  local cmd = ps().test_command(root)
  if not cmd then
    return nil
  end
  local out, code = M.run_now(cmd, root)
  local b = { cmd = cmd, code = code, unrelated = {}, unrelated_set = {}, own = {} }
  if code == nil then
    b.timed_out = true
    return b
  end
  if code == 0 then
    return b
  end
  local kind = M.classify(out, code)
  if kind == "no_tests" then
    return b
  end
  local lower = out:lower()
  local stems = vim.tbl_filter(function(x) return x ~= "" end, vim.tbl_map(stem, approved or {}))
  local names_approved = false
  for _, st in ipairs(stems) do
    if out:find(st, 1, true) then
      names_approved = true
    end
  end
  if kind == "syntax" or lower:find("errors? during collection") or out:find("Interrupted:", 1, true) then
    -- The approved test importing what doesn't exist yet stops pytest's collection too: that is
    -- the ticket's expected red, not a broken suite.
    if not (kind == "missing" and names_approved) then
      b.blocked = kind == "syntax" and "a syntax error" or "a collection error"
      b.excerpt = tail(out, 800)
      return b
    end
  end
  local set, n = ps()._test_failures_of(out)
  -- unittest ("name (module.Class.name)") and pytest ("path::name") names say where they live.
  local located = false
  for name in pairs(set) do
    if name:find(" %b()$") or name:find("::", 1, true) then
      located = true
    end
  end
  local cant_tell = #stems > 0 and not located
  for name, line in pairs(set) do
    local own = cant_tell
    for _, st in ipairs(stems) do
      if type(line) == "string" and line:find(st, 1, true) then
        own = true
      end
    end
    local short = name:match("^(%S+) %b()$") or name:match("::([^:]+)$") or name
    if not own and type(ticket) == "string" and ticket:find("%f[%w_]" .. vim.pesc(short) .. "%f[^%w_]") then
      own = true
    end
    if own then
      table.insert(b.own, name)
    else
      table.insert(b.unrelated, name)
      b.unrelated_set[name] = true
    end
  end
  table.sort(b.unrelated)
  table.sort(b.own)
  -- Unnamed failures with approved test files may be the ticket's own: don't call them old.
  b.unknown = (n == 0 and #stems == 0) or nil
  return b
end

---What the first /implement message says about tests already failing ("" when none).
---@param b? table from start_check
---@return string
function M.start_note(b)
  if type(b) ~= "table" or b.blocked or b.timed_out then
    return ""
  end
  if #b.unrelated > 0 then
    local names = table.concat(vim.list_slice(b.unrelated, 1, 8), ", ") .. (#b.unrelated > 8 and ", ..." or "")
    return "\n\nAlready failing before this ticket (not yours; leave them alone, code leaves them out of the checks): " .. names .. "."
  end
  if b.unknown then
    return "\n\nThe tests already fail before this ticket (`" .. b.cmd .. "`); those failures are not yours, leave them alone."
  end
  return ""
end

---The first /implement message's last line when the suite can't run.
---@param b table from start_check (blocked)
---@return string
function M.blocked_line(b)
  return "Stopped by code before starting: `" .. b.cmd .. "` can't run the tests (" .. b.blocked .. "), so no test of this "
    .. "ticket can be checked. Don't edit anything; reply in one line that the tests have to be fixed first."
end

---Your newest message in `chat` (code's messages don't count) starts a new repair allowance.
---@param chat table
---@param meta table
function M.note_user_message(chat, meta)
  for i = #(chat.messages or {}), 1, -1 do
    local m = chat.messages[i]
    if ps()._is_typed_message(m) then
      local key = chat.bufnr .. ":" .. i
      if meta.user_seen ~= key then
        -- (and a round waiting for a rollover that never came is dropped: your message supersedes it)
        meta.user_seen, meta.repair_budget, meta.room_handoffs, meta.repair_pending = key, 1, 0, nil
      end
      return
    end
  end
end

---/implement started on a suite that can't run: stop the request and tell you.
---@param chat table
---@param meta table
---@return string? "blocked" (first time only)
function M.stop_blocked(chat, meta)
  if meta.block_shown then
    return nil
  end
  meta.block_shown = true
  local b = meta.baseline or {}
  local lines = {
    "**/implement stopped before starting** (by code): `" .. (b.cmd or "?") .. "` can't run the tests (" .. (b.blocked or "?")
      .. "), so this ticket's test couldn't be checked.",
  }
  if b.excerpt and b.excerpt ~= "" then
    vim.list_extend(lines, { "", "```", b.excerpt, "```" })
  end
  vim.list_extend(lines, { "", "Fix that first (yourself, or ask for the fix in this chat), then run `/implement "
    .. (meta.ticket or "<ticket>") .. "` again." })
  local msg = table.concat(lines, "\n")
  meta.block_msg = msg
  vim.schedule(function()
    local c = get_chat(meta.bufnr) or chat
    if c.current_request then
      pcall(c.stop, c)
    end
    local waited = 0
    local function later()
      if (c.current_request or c._turn_in_progress) and waited < 3000 then
        waited = waited + 100
        return vim.defer_fn(later, 100)
      end
      show(c, msg)
    end
    later()
  end)
  vim.notify("/implement stopped: `" .. (b.cmd or "?") .. "` can't run the tests (" .. (b.blocked or "?") .. "). Fix that first.", vim.log.levels.WARN)
  return "blocked"
end

---Does a finished run need a repair round? Not when it passes, or when only tests that failed
---before the ticket fail; a suite that stops on a syntax error always does.
---@param out string
---@param code integer
---@param meta table
---@return table? { new: string[], already: string[], kind: string }
function M.repair_needed(out, code, meta)
  if code == 0 then
    return nil
  end
  local kind = M.classify(out, code)
  if kind == "no_tests" then
    return nil
  end
  local new, already, named = split_failures(out, meta)
  if kind ~= "syntax" then
    if named > 0 and #new == 0 then
      return nil
    end
    -- Failures before the ticket that code couldn't name: it can't tell old from new, so leave them.
    if named == 0 and meta.baseline and meta.baseline.unknown then
      return nil
    end
  end
  return { new = new, already = already, kind = kind }
end

---Send the failures back once (or hand off first when the chat is near its limit).
local function repair(chat, meta, cmd, out, need)
  local bufnr = meta.bufnr or chat.bufnr
  local lines = { M.PREFIX .. " the tests fail after this turn (`" .. (cmd or "?") .. "`)." }
  if #need.new > 0 then
    table.insert(lines, "New failures: " .. table.concat(vim.list_slice(need.new, 1, 8), ", ") .. ".")
  elseif need.kind == "syntax" then
    table.insert(lines, "The run stops on a syntax error.")
  end
  if #need.already > 0 then
    table.insert(lines, "Already failing before this ticket (leave them): " .. table.concat(vim.list_slice(need.already, 1, 8), ", ") .. ".")
  end
  vim.list_extend(lines, { "```", tail(M.trim_output(out), M.REPAIR_CHARS), "```",
    "Fix the code, not the test, unless the test contradicts the ticket's examples. Then run the full test command again and stop." })
  local text = table.concat(lines, "\n")
  local full, tokens = near_limit(bufnr)
  if full then
    local ok, guard = pcall(require, "local_ai.lib.context_guard")
    -- The fresh chat waits for you after a rollover, so code sends it the round (send_pending).
    meta.repair_pending = text
    if ok and (meta.room_handoffs or 0) < 1 and guard.handoff(bufnr, { manual = false, reason = string.format("repair round needs room @ %.1fk", tokens / 1000) }) then
      meta.room_handoffs = (meta.room_handoffs or 0) + 1
      meta.last_repair = "handoff"
      vim.notify("/implement: the tests fail, and the chat is near its context limit; handing off so the fresh chat can fix them.", vim.log.levels.WARN)
      return "handoff"
    end
    meta.repair_pending = nil
    meta.last_repair = "shown"
    show(chat, "**The tests fail after this turn** (by code; not sent back to the model: the chat is near its context limit).\n\n```\n"
      .. tail(M.trim_output(out), M.REPAIR_CHARS) .. "\n```\n\nSay \"fix the failing tests\" to have it try, or hand off first (`:LocalHandoff`).")
    vim.notify("/implement: the tests fail; not sent back, the chat is near its context limit.", vim.log.levels.WARN)
    return "shown"
  end
  meta.repair_budget = (meta.repair_budget or 1) - 1
  meta.repairs = (meta.repairs or 0) + 1
  meta.last_repair = "sent"
  vim.defer_fn(function()
    local c = get_chat(bufnr) or chat
    if c.current_request or c._turn_in_progress then
      -- You (or something else) started a turn meanwhile: leave it alone, and keep the round.
      meta.repair_budget, meta.repairs, meta.last_repair = (meta.repair_budget or 0) + 1, meta.repairs - 1, "busy"
      return
    end
    if not send(c, text) then
      meta.last_repair = "shown"
      show(c, "**The tests fail after this turn** (by code; not sent back: you were typing).\n\n```\n"
        .. tail(M.trim_output(out), M.REPAIR_CHARS) .. "\n```")
    end
  end, M.SEND_DELAY_MS)
  vim.notify("/implement: the tests fail after this turn; sent back to the model once.", vim.log.levels.WARN)
  return "sent"
end

---A rollover made room for a repair round (repair, near the limit): send it in the fresh chat `bufnr`.
---@param bufnr integer
---@return boolean sent
function M.send_pending(bufnr)
  local meta = ps().skill_meta(bufnr)
  local chat = get_chat(bufnr)
  if not (chat and type(meta) == "table" and meta.phase == "implement" and meta.repair_pending) then
    return false
  end
  local text = meta.repair_pending
  meta.repair_pending = nil
  if chat.current_request or chat._turn_in_progress then
    meta.last_repair = "busy"
    return false
  end
  if not send(chat, text) then
    meta.last_repair = "shown"
    show(chat, "**The tests failed before the rollover** (by code; not sent: the chat was busy or you were typing).\n\n"
      .. text:gsub("^" .. vim.pesc(M.PREFIX) .. "%s*", ""))
    return false
  end
  meta.repair_budget = (meta.repair_budget or 1) - 1
  meta.repairs = (meta.repairs or 0) + 1
  meta.last_repair = "sent"
  vim.notify("/implement: sent the failing tests to the fresh chat (repair round).", vim.log.levels.WARN)
  return true
end

---After a phase-2 /implement turn that didn't finish the ticket: run the tests (your
---`.ai/test-command`, else the model's own last run after its last edit) and, when they fail anew,
---send the failures back once per message of yours. Never after a stopped turn or during a handoff.
---@param chat table
---@param opts? { run?: fun(cmd: string, root: string, cb: fun(out: string, code: integer)) }
---@return string? "running" | "sent" | "handoff" | "shown" | "clean" | "spent"
function M.repair_after_turn(chat, opts)
  opts = opts or {}
  local meta = chat and ps().skill_meta(chat.bufnr)
  if type(meta) ~= "table" or meta.phase ~= "implement" or ps().turn_stopped(chat.bufnr) then
    return nil
  end
  if (meta.repair_budget or 1) < 1 then
    return "spent"
  end
  local function handing_off()
    local ok, guard = pcall(require, "local_ai.lib.context_guard")
    return ok and guard.handoff_active and guard.handoff_active(chat.bufnr)
  end
  if handing_off() then
    return nil
  end
  local root = ps().get_plan_info().root
  local cmd = ps().test_command(root)
  if cmd then
    local run = opts.run or M.run_tests
    local seen = meta.user_seen
    run(cmd, root, function(out, code)
      -- Things may have moved on while the tests ran: a new message of yours (its turn gets its own
      -- check), a turn in progress, a handoff.
      local c = get_chat(meta.bufnr) or chat
      if meta.phase ~= "implement" or ps().turn_stopped(chat.bufnr) or handing_off() or (meta.repair_budget or 1) < 1
        or meta.user_seen ~= seen or c.current_request or c._turn_in_progress then
        meta.last_repair = "stale"
        return
      end
      local need = M.repair_needed(out, code, meta)
      if not need then
        meta.last_repair = "clean"
        return
      end
      repair(get_chat(meta.bufnr) or chat, meta, cmd, out, need)
    end)
    return "running"
  end
  local t = ps()._analyse_tests(ps()._write_calls(chat))
  if not (t.last_test and t.last_code_edit and t.last_i > t.last_code_edit) then
    return nil
  end
  local passing, new = t.passing(t.last_test, t.last_i)
  if passing then
    meta.last_repair = "clean"
    return "clean"
  end
  local out = t.last_test.out or ""
  return repair(chat, meta, t.last_test.cmd, out, { new = new or {}, already = {}, kind = M.classify(out, 1) })
end

return M
