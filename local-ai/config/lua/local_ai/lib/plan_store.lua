-- Branch-scoped tactical plan storage (.ai/plans/<branch>.md, fallback .ai/plan.md),
-- sandboxed `update_plan` tool (restricted strictly to .ai/), and automatic chat context seeding.

local M = {}

local DEFAULT_OPTS = {
  ai_dir = ".ai",
  glossary_file = "glossary.md",
  max_glossary_chars = 6000, -- guard against oversized glossaries eating local 14B context
  auto_attach = true,
}

local config = vim.deepcopy(DEFAULT_OPTS)

-- Per-chat-buffer state (consumed by context_guard.lua in Step 1.2)
local state = {
  attached = {}, -- [bufnr] = true
  step_completed = {}, -- [bufnr] = { count = n, path = str, at = ms }
  stale_handoff_rejected = {}, -- [bufnr] = true after one stale-handoff rejection (single-retry cap)
  done_nudged = {}, -- [bufnr] = text of the user message already nudged about (one nudge per message)
  marked_steps = {}, -- [bufnr] = { "1 write greet", ... } steps marked [x] while this chat was active
  user_marked_for = {}, -- [bufnr] = text of the user message already checked for "step N is done"
  fail_streak = {}, -- [bufnr] = consecutive failed update_plan calls (capped, see MAX_FAIL_STREAK)
  skill_chat = {}, -- [bufnr] = "to-tickets" | "to-spec" | "retro": skills whose chats get extra rules in code
  skill_meta = {}, -- [bufnr] = extra data from the skill's prompt (e.g. { path = ".ai/retros/..." })
  pending_skill = nil, -- { name, at, meta }: armed by a skill's prompt; the next chat created takes it
  spec_written = {}, -- [bufnr] = the spec's rel path once a /to-spec chat wrote one
  examples_shown = {}, -- [bufnr] = the spec text whose examples were last shown in that /to-spec chat
  code_tickets = {}, -- [bufnr] = { [rel] = true } tickets code wrote from the approved list
  tickets_written_for = {}, -- [bufnr] = the approving user message whose ticket list code already wrote
  ticket_renames = {}, -- [bufnr] = { [the model's ticket path] = the path code wrote it to (4.5: code numbers tickets) }
  approval_hint_for = {}, -- [bufnr] = the ticket-list reply code already added the approval note to
  turn_stopped = {}, -- [bufnr] = true when the current turn was stopped (q, emergency stop)
}

-- After this many failed update_plan calls in a row, the tool tells the model to stop calling it,
-- so a confused model can't spin in a tool loop (seen live: 70-98 failing calls in one turn).
local MAX_FAIL_STREAK = 3

M.PLAN_TEMPLATE = table.concat({
  "# Plan: <Short Title>",
  "",
  "## Goal",
  "<1-2 sentences>",
  "",
  "## Active Decisions",
  "- <Key constraint or decision>",
  "",
  "## Checklist",
  "- [ ] **1** <First step>",
  "- [ ] **2** <Second step>",
  "",
  "## Current Status",
  "- **Active step:** 1",
  "- **Latest Handoff:** <300-500 token tactical summary for a fresh chat>",
}, "\n")

local function norm(path)
  return vim.fs.normalize(path):gsub("/+$", "")
end

local function read_file(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or type(lines) ~= "table" then
    return nil
  end
  return table.concat(lines, "\n")
end

local function write_file(path, content)
  local dir = vim.fs.dirname(path)
  if dir and dir ~= "" then
    vim.fn.mkdir(dir, "p")
  end
  local lines = vim.split(content or "", "\n", { plain = true })
  local ok, err = pcall(vim.fn.writefile, lines, path)
  if not ok then
    return false, tostring(err)
  end
  return true
end

-- The pure plan helpers are shared with `nvim` (Claude Code): lua/workflow/plan.lua in this repo. An
-- nvim-local set up before that module existed has no lua/workflow link, so load it from the repo
-- this file lives in (<repo>/local-ai/config/lua/local_ai/lib/plan_store.lua).
local shared
do
  local ok, mod = pcall(require, "workflow.plan")
  if not ok then
    local src = debug.getinfo(1, "S").source:sub(2)
    local repo = vim.fn.fnamemodify(vim.uv.fs_realpath(src) or src, ":h:h:h:h:h:h")
    local okd, loaded = pcall(dofile, repo .. "/lua/workflow/plan.lua")
    if not okd then
      error("nvim-local: can't load lua/workflow/plan.lua (re-run setup-local.sh): " .. tostring(loaded))
    end
    mod = loaded
    package.loaded["workflow.plan"] = mod
  end
  shared = mod
end
M.shared = shared

-- Line range of the "## Checklist" section (only checklist lines are steps: seen live, boxes under
-- Active Decisions shifted every step number).
local checklist_range = shared.checklist_range

local function count_all_steps(text)
  if type(text) ~= "string" or text == "" then
    return 0, 0
  end
  local lines = vim.split(text, "\n", { plain = true })
  local first, last = checklist_range(lines)
  local checked, total = 0, 0
  for i = first, last do
    local mark = lines[i]:match("^%s*[-*]%s*%[([ xX])%]")
    if mark then
      total = total + 1
      if mark ~= " " then
        checked = checked + 1
      end
    end
  end
  return checked, total
end

local function count_checked_steps(text)
  return (count_all_steps(text))
end

---Sanitize a git branch name into a safe filename stem (e.g. "feat/foo" -> "feat-foo").
---@param branch string
---@return string
function M.sanitize_branch(branch)
  return shared.sanitize_branch(branch)
end

---Resolve repo root (git top-level if inside a repo, else cwd).
---@param cwd? string
---@return string root, boolean in_git
function M.resolve_root(cwd)
  return shared.resolve_root(cwd)
end

---Detect current git branch (handles detached HEAD cleanly).
---@param root string
---@return string?
function M.current_branch(root)
  return shared.current_branch(root)
end

---Return resolved workspace paths and existence flags for the active plan.
---@param cwd? string
---@return table
function M.get_plan_info(cwd)
  local root, in_git = M.resolve_root(cwd)
  local branch = in_git and M.current_branch(root) or nil
  local ai_rel = config.ai_dir
  local ai_abs = norm(root .. "/" .. ai_rel)

  local rel_plan
  if in_git and branch then
    rel_plan = ai_rel .. "/plans/" .. M.sanitize_branch(branch) .. ".md"
  else
    rel_plan = ai_rel .. "/plan.md"
  end

  local abs_plan = norm(root .. "/" .. rel_plan)
  local glossary_rel = ai_rel .. "/" .. config.glossary_file
  local glossary_abs = norm(root .. "/" .. glossary_rel)

  return {
    root = root,
    in_git = in_git,
    branch = branch,
    ai_dir = ai_abs,
    rel_plan_path = rel_plan,
    plan_path = abs_plan,
    exists = vim.uv.fs_stat(abs_plan) ~= nil,
    glossary_rel = glossary_rel,
    glossary_path = glossary_abs,
    glossary_exists = vim.uv.fs_stat(glossary_abs) ~= nil,
  }
end

---Validate that `rel_or_abs` resolves strictly inside `<root>/.ai/` (blocks traversal & symlink escape).
---@param root string
---@param rel_or_abs? string
---@return string? abs_path, string? rel_path, string? err
function M.resolve_sandboxed_path(root, rel_or_abs)
  local info = M.get_plan_info(root)
  if not rel_or_abs or vim.trim(rel_or_abs) == "" then
    return info.plan_path, info.rel_plan_path, nil
  end

  local raw = vim.trim(rel_or_abs)
  if raw:find("%z") then
    return nil, nil, "Invalid path: contains NUL byte"
  end

  -- Strip leading root prefix if the model passed an absolute path inside the repo.
  local normalized_raw = norm(raw)
  local root_prefix = info.root .. "/"
  if vim.startswith(normalized_raw, root_prefix) then
    raw = normalized_raw:sub(#root_prefix + 1)
  elseif vim.startswith(raw, "/") or raw:match("^%a:[/\\]") then
    return nil, nil, "Path must be relative to the project root inside " .. config.ai_dir .. "/"
  end

  raw = raw:gsub("^%./", "")

  -- Reject any parent traversal segments before normalization can collapse them.
  for seg in raw:gmatch("[^/\\]+") do
    if seg == ".." then
      return nil, nil, "Path traversal ('..') is not allowed"
    end
  end

  local ai_prefix = config.ai_dir .. "/"
  if not vim.startswith(raw, ai_prefix) then
    return nil, nil, "Writes are restricted strictly to " .. ai_prefix .. " (got: " .. raw .. ")"
  end

  local target = norm(info.root .. "/" .. raw)
  if not vim.startswith(target, info.ai_dir .. "/") then
    return nil, nil, "Resolved path escapes " .. ai_prefix
  end

  -- Symlink escape check: resolve nearest existing ancestor via fs_realpath.
  local real_root = vim.uv.fs_realpath(info.root) or info.root
  local expected_ai_real = norm(real_root .. "/" .. config.ai_dir)

  local probe = target
  while probe and probe ~= "" and probe ~= "/" do
    local rp = vim.uv.fs_realpath(probe)
    if rp then
      local real_probe = norm(rp)
      if real_probe ~= real_root and real_probe ~= expected_ai_real and not vim.startswith(real_probe, expected_ai_real .. "/") then
        return nil, nil, "Symlink target escapes " .. ai_prefix
      end
      break
    end
    local parent = vim.fs.dirname(probe)
    if parent == probe then
      break
    end
    probe = parent
  end

  return target, raw, nil
end

---Apply a surgical `check_step` update to markdown plan text.
---@param text string
local WRITE_TOOLS = {
  create_file = true,
  edit_file = true,
  overwrite_file = true,
  delete_file = true,
  run_command = true,
}

local DONE_WORDS = {
  "done", "finished", "complete", "completed", "implemented", "works", "working",
  "passed", "passes", "passing", "fixed", "merged", "shipped",
}

---Does `text` (a user message) say some work is finished? Skips negated forms such as
---"not done", "isn't finished", "not yet complete".
---@param text string
---@return boolean
-- Every skill prompt (lib/skills.lua) starts with this; such a message is the skill speaking, not
-- the user, so it never counts as the user saying something is done or approving anything (a
-- snapshot line like "1/2 steps done" once passed for the user's word).
M.SKILL_PROMPT_PREFIX = "Project snapshot (gathered by code):"
-- /review seeds its follow-up chat with a message starting with this (lib/review.lua RESULTS_PREFIX).
M.REVIEW_RESULTS_PREFIX = "Review results (gathered by code):"
-- /implement's test check (lib/test_gate.lua) sends the model messages starting with this.
M.TEST_GATE_PREFIX = "Test check (by code):"
-- The Terraform check after a turn that edited .tf files (lib/tf_check.lua) sends messages starting with this.
M.TF_CHECK_PREFIX = "Terraform check (by code):"
-- The Go and Rust checks after a turn that edited .go / .rs files (lib/go_check.lua, lib/rust_check.lua).
M.GO_CHECK_PREFIX = "Go check (by code):"
M.RUST_CHECK_PREFIX = "Rust check (by code):"
-- Context Guard's automatic continuation prompt in a fresh rolled-over chat.
M.ROLLOVER_PROMPT_PREFIX = "Context rollover (gathered by code):"

---Is `text` something the user wrote (not Context Guard's prompt or a skill's prompt)?
---@param text any
---@return boolean
local function is_user_words(text)
  if type(text) ~= "string" then
    return false
  end
  local t = vim.trim(text)
  return not t:find("^%[Context Guard") and not vim.startswith(t, M.SKILL_PROMPT_PREFIX)
    and not vim.startswith(t, M.REVIEW_RESULTS_PREFIX) and not vim.startswith(t, M.TEST_GATE_PREFIX)
    and not vim.startswith(t, M.ROLLOVER_PROMPT_PREFIX) and not vim.startswith(t, M.TF_CHECK_PREFIX)
    and not vim.startswith(t, M.GO_CHECK_PREFIX) and not vim.startswith(t, M.RUST_CHECK_PREFIX)
end
M._is_user_words = is_user_words -- exposed for tests

local function says_done(text)
  local lower = " " .. text:lower():gsub("%s+", " ") .. " "
  for _, word in ipairs(DONE_WORDS) do
    local start = 1
    while true do
      local s, e = lower:find("%f[%a]" .. word .. "%f[^%a]", start)
      if not s then
        break
      end
      local before = lower:sub(math.max(1, s - 16), s - 1)
      local negated = before:find("not ") or before:find("n't ") or before:find(" no ") or before:find("yet to ")
        or before:find("never ")
      if not negated then
        return true
      end
      start = e + 1
    end
  end
  return false
end

---Files changed in the working tree (git status), excluding the `.ai/` folder. Not a trimming git helper: it
---trims the whole output, which strips the first line's leading status space (" M path").
---@param root string
---@return string[]
local function changed_files(root)
  local ok_git, res = pcall(function()
    return vim.system({ "git", "-C", root, "status", "--porcelain", "--untracked-files=all" }, { text = true }):wait(2000)
  end)
  local status = (ok_git and res and res.code == 0) and res.stdout or ""
  local files = {}
  for line in status:gmatch("[^\n]+") do
    local path = vim.trim(line:sub(4)):gsub('^"(.*)"$', "%1")
    path = path:match("-> (.+)$") or path
    if not vim.startswith(path, config.ai_dir .. "/") then
      table.insert(files, path)
    end
  end
  return files
end

---Tool results in `chat` keyed by call id.
---@param chat table
---@return table<string, string>
local function tool_results(chat)
  local results = {}
  for _, msg in ipairs(chat.messages) do
    if msg.role == "tool" and msg.tools and type(msg.content) == "string" then
      if msg.tools.call_id then
        results[msg.tools.call_id] = msg.content
      end
      if msg.tools.id then
        results[msg.tools.id] = msg.content
      end
    end
  end
  return results
end

---Every write/command tool call in `chat`, in order, with its outcome.
---@param chat table
---@return { name: string, cmd?: string, path?: string, outcome: "ok"|"failed"|"rejected"|"no result" }[]
local function write_calls(chat)
  local results = tool_results(chat)
  local out = {}
  for _, msg in ipairs(chat.messages) do
    local calls = msg.tools and msg.tools.calls
    if type(calls) == "table" then
      for _, call in ipairs(calls) do
        local fn = call["function"] or {}
        if fn.name and WRITE_TOOLS[fn.name] then
          local res = results[call.id or ""] or ""
          local outcome
          if res:find("rejected the execution", 1, true) or res:find("User rejected", 1, true)
            or res:find("User cancelled", 1, true) then
            outcome = "rejected"
          elseif res:find("There was an error running", 1, true) then
            outcome = "failed"
          elseif fn.name ~= "run_command" and (res:match("^%s*Could not ") or res:match("^%s*Cannot ")
            or res:find("is required", 1, true) and #res < 200) then
            -- A file tool that failed (e.g. edit_file "Could not edit `main.tf`: ...") changed nothing.
            outcome = "failed"
          elseif res ~= "" then
            outcome = "ok"
          else
            outcome = "no result"
          end
          local cmd, path
          local ok, args = pcall(vim.json.decode, fn.arguments or "")
          args = ok and type(args) == "table" and args or {}
          if fn.name == "run_command" then
            cmd = type(args.cmd) == "string" and args.cmd or "?"
          else
            path = type(args.filepath) == "string" and args.filepath or type(args.path) == "string" and args.path or nil
          end
          table.insert(out, { id = call.id, name = fn.name, cmd = cmd, path = path, outcome = outcome, out = res })
        end
      end
    end
  end
  return out
end

---Does a shell command look like a test or check run (its failure means the work isn't finished)?
---@param cmd string
---@return boolean
local function is_test_command(cmd)
  local lower = cmd:lower()
  for _, pat in ipairs({ "test", "spec", "%f[%a]check%f[%A]", "%f[%a]jest%f[%A]", "%f[%a]tox%f[%A]", "%f[%a]nox%f[%A]" }) do
    if lower:find(pat) then
      return true
    end
  end
  return false
end
M._is_test_command = is_test_command -- exposed for tests

local CODE_EXTENSIONS = {
  py = true, js = true, jsx = true, ts = true, tsx = true, mjs = true, cjs = true, go = true, rs = true,
  rb = true, java = true, kt = true, lua = true, c = true, h = true, cc = true, cpp = true, hpp = true,
  cs = true, php = true, swift = true, scala = true, sh = true,
}
---@param path? string
---@return boolean
local function is_code_path(path)
  if type(path) ~= "string" then
    return false
  end
  local ext = path:match("%.([%w]+)$")
  return ext ~= nil and CODE_EXTENSIONS[ext:lower()] == true
end

---Does the project have tests to run (so "code changed but no passing test since" means something)?
---@param root string
---@return boolean
local function has_test_setup(root)
  for _, d in ipairs({ "tests", "test", "spec", "__tests__" }) do
    if vim.fn.isdirectory(root .. "/" .. d) == 1 then
      return true
    end
  end
  for _, f in ipairs({ "pytest.ini", "tox.ini", "go.mod", "Cargo.toml" }) do
    if vim.fn.filereadable(root .. "/" .. f) == 1 then
      return true
    end
  end
  local pkg = read_file(root .. "/package.json")
  return pkg ~= nil and pkg:find('"test"%s*:') ~= nil
end
M._has_test_setup = has_test_setup -- exposed for tests

---Names of the failing tests in a test run's output (unittest "FAIL:/ERROR: name", pytest
---"FAILED path::name", go "--- FAIL: name", TAP "not ok N name", cargo "test name ... FAILED").
---@param out? string
---@return table<string, string> set name -> the output line naming it (for telling which file it is in), integer count
local function test_failures(out)
  local set, n = {}, 0
  for line in (out or ""):gmatch("[^\n]+") do
    local l = vim.trim(line)
    -- (pytest's "FAILED path::name"; not unittest's summary "FAILED (failures=1)")
    -- unittest names keep their "(module.Class.test)" part: a bare method name is the same in
    -- every file (4.3 review: an old failing test_empty hid a new one elsewhere).
    local name = l:match("^FAIL: (%S+ %b())") or l:match("^ERROR: (%S+ %b())")
      or l:match("^FAIL: (%S+)") or l:match("^ERROR: (%S+)") or l:match("^FAILED ([^%s(]%S*)")
      or l:match("^%-%-%- FAIL: (%S+)") or l:match("^not ok %d+%s*%-?%s*(.+)$")
      -- cargo test: "test path::name ... FAILED", and "name --- FAILED" in -q mode
      or l:match("^test (%S+) %.%.%. FAILED$") or l:match("^([%w_:]+) %-%-%- FAILED$")
    if name and not set[name] then
      set[name] = l
      n = n + 1
    end
  end
  return set, n
end
M._test_failures = test_failures -- exposed for tests

---Test runs in a chat's write/command calls, judged against a baseline: tests that already
---failed before the first code edit (seen live: a project's own failing test blocked every [x],
---though the new work passed its tests). A failing run after the first edit whose failures are all
---in the baseline counts as passing; anything new does not. Without a baseline run, any failure
---counts as failing.
---@param calls table from write_calls()
---@return { passing: fun(c: table, i: integer): boolean, string[], last_test?: table, last_i?: integer, last_code_edit?: integer, last_pass?: integer }
local function analyse_tests(calls)
  local baseline, have_baseline, first_edit = {}, false, nil
  for i, c in ipairs(calls) do
    if c.outcome ~= "rejected" then
      if c.name ~= "run_command" and is_code_path(c.path) then
        first_edit = first_edit or i
      elseif c.cmd and is_test_command(c.cmd) and not first_edit then
        local set, n = test_failures(c.out)
        if c.outcome == "ok" or n > 0 then
          have_baseline = true
          for k in pairs(set) do
            baseline[k] = true
          end
        end
      end
    end
  end
  local function passing(c, i)
    if c.outcome == "ok" then
      return true, {}
    end
    if c.outcome ~= "failed" or not have_baseline or not first_edit or i < first_edit then
      return false, {}
    end
    local set, n = test_failures(c.out)
    if n == 0 then
      return false, {} -- can't tell which tests failed
    end
    local new = {}
    for k in pairs(set) do
      if not baseline[k] then
        table.insert(new, k)
      end
    end
    table.sort(new)
    return #new == 0, new
  end
  local r = { passing = passing }
  for i, c in ipairs(calls) do
    if c.outcome ~= "rejected" then
      if c.name ~= "run_command" and is_code_path(c.path) then
        r.last_code_edit = i
      elseif c.cmd and is_test_command(c.cmd) then
        r.last_test, r.last_i = c, i
        if passing(c, i) then
          r.last_pass = i
        end
      end
    end
  end
  return r
end

---Did this chat change code and then pass its tests (the last test run, after the last code edit,
---passing against the baseline)? /implement's definition of done, checked in code.
---@param chat table
---@return boolean
function M.verified_done(chat)
  if type(chat) ~= "table" or type(chat.messages) ~= "table" then
    return false
  end
  local t = analyse_tests(write_calls(chat))
  -- After a rollover in phase 2 the code may have been written in the previous chat (seen live: the
  -- fresh chat only ran the tests, they passed, and the step was never marked). That earlier edit
  -- counts, but this chat must still run the tests and pass, after any edit of its own.
  local meta = state.skill_meta[chat.bufnr]
  local edited_before = type(meta) == "table" and meta.code_edited_before == true
  if t.last_code_edit == nil and not edited_before then
    return false
  end
  return t.last_pass ~= nil and (t.last_code_edit == nil or t.last_pass > t.last_code_edit) and t.last_i == t.last_pass
end

-- Shared with lib/test_gate.lua.
M._write_calls = write_calls
M._analyse_tests = analyse_tests
M._is_code_path = is_code_path
M._test_failures_of = test_failures

---Is there evidence in `chat` that work was actually finished?
---  * the user said something is done (not negated; Context Guard's own prompts don't count), or
---  * a file was created, edited, overwritten or deleted (not rejected or cancelled), or
---  * a command ran and the working tree has changes outside `.ai/` (a command on a clean tree,
---    such as running the tests while planning, is not finished work).
---Unless the user said so, the chat's most recent test command must not have failed, and in a
---project with tests, a code edit must be followed by a passing test command.
---@param chat? table CodeCompanion chat
---@param root? string project root (for git status)
---@return string? reason nil when there is no evidence
---@return string? blocker why the step can't be marked, when work happened but isn't finished
function M.completion_evidence(chat, root)
  if type(chat) ~= "table" or type(chat.messages) ~= "table" then
    return nil
  end
  for _, msg in ipairs(chat.messages) do
    if msg.role == "user" and type(msg.content) == "string" then
      local content = msg.content
      if is_user_words(content) and says_done(content) then
        return "the user said so"
      end
    end
  end

  local calls = write_calls(chat)
  local t = analyse_tests(calls)
  if t.last_test then
    local ok_run, new = t.passing(t.last_test, t.last_i)
    if not ok_run then
      return nil, "the last test command in this chat (`" .. t.last_test.cmd .. "`) failed"
        .. (#new > 0 and (", with failures that weren't there before your first edit: " .. table.concat(new, ", ")) or "")
        .. ". Fix the problem and run it again until it passes, or tell the user it is still failing"
    end
  end

  -- Code edited after the last passing test run (or with none at all) isn't verified yet. A step
  -- was once marked [x] while its own new test failed, because no test ran after the last edit.
  if t.last_code_edit and (not t.last_pass or t.last_pass < t.last_code_edit) and has_test_setup(root or M.resolve_root()) then
    return nil,
      (t.last_pass and "code was changed after the last passing test run" or "code was changed and no test command has passed in this chat")
        .. ". Run the tests and mark the step once they pass, or tell the user the step still needs testing"
  end

  local ran_command = false
  for _, c in ipairs(calls) do
    if c.outcome ~= "rejected" then
      if c.name ~= "run_command" then
        return "the chat ran " .. c.name
      end
      ran_command = true
    end
  end
  if ran_command and #changed_files(root or M.resolve_root()) > 0 then
    return "the chat ran run_command and the working tree has changes"
  end
  return nil
end

M._says_done = says_done -- exposed for tests

---Did this chat run a tool that changes files or runs commands?
---@param chat? table
---@return string? tool name
local function chat_ran_write_tool(chat)
  if type(chat) ~= "table" or type(chat.messages) ~= "table" then
    return nil
  end
  for _, msg in ipairs(chat.messages) do
    local calls = msg.tools and msg.tools.calls
    if type(calls) == "table" then
      for _, call in ipairs(calls) do
        local name = call["function"] and call["function"].name
        if name and WRITE_TOOLS[name] then
          return name
        end
      end
    end
  end
  return nil
end

---Is the chat's latest user message Context Guard's handoff prompt?
---@param chat? table
---@return boolean
local function in_handoff_turn(chat)
  if type(chat) ~= "table" or type(chat.messages) ~= "table" then
    return false
  end
  for i = #chat.messages, 1, -1 do
    local msg = chat.messages[i]
    if msg.role == "user" and type(msg.content) == "string" then
      return msg.content:find("^%s*%[Context Guard") ~= nil
    end
  end
  return false
end

---Value of a `- **<label>:** ...` line (whitespace-normalized), or nil.
---@param text string
---@param label string e.g. "Latest Handoff"
---@return string?
local field_value = shared.field_value

---During a Context Guard handoff, is the plan's Latest Handoff left unchanged even though something
---changed (a step marked [x], Active step moved, or this chat edited files / ran commands)?
---@return string? what changed, nil when the handoff is acceptable
local function stale_handoff_reason(chat, prev_content, new_content, prev_checked, new_checked)
  if prev_content == "" or not in_handoff_turn(chat) then
    return nil
  end
  if field_value(new_content, "Latest Handoff") ~= field_value(prev_content, "Latest Handoff") then
    return nil
  end
  if new_checked > prev_checked then
    return "a step was just marked [x]"
  end
  if field_value(new_content, "Active step") ~= field_value(prev_content, "Active step") then
    return "Active step changed"
  end
  local tool = chat_ran_write_tool(chat)
  if tool then
    return "this chat ran " .. tool
  end
  return nil
end
M._field_value = field_value -- exposed for tests

---Parse a bare step reference ("2", "**2**", "step 2", "#2.", "Step 2)") into a number.
---@param s any
---@return integer?
function M.step_number(s)
  if type(s) ~= "string" then
    return nil
  end
  local t = s:lower():gsub("step", ""):gsub("[%s%*#%.%):]", "")
  return t:match("^%d+$") and tonumber(t) or nil
end

---Checklist items in plan text, numbered by their `**N**` label or, failing that, by position.
---@param text string
---@return { line: integer, checked: boolean, number: integer, text: string }[]
function M.checklist_items(text)
  return shared.checklist_items(text)
end

---Lowercase, punctuation → spaces, single-spaced, padded with spaces (for whole-phrase matching).
local function norm_words(s)
  local t = tostring(s or ""):lower():gsub("[%p]", " "):gsub("%s+", " ")
  return " " .. vim.trim(t) .. " "
end

---Which unfinished steps does a user message say are finished? Only unambiguous cases, checked
---sentence by sentence (so "step 2 is done but step 3 isn't finished" names only step 2):
---  * by number: "step 2", "steps 1 and 3", "step #2";
---  * by the full text of exactly one unfinished step;
---  * "this step" / "that step" / "the current step" → the plan's Active step.
---Questions ("is step 2 done?") and negations ("step 2 isn't done") name nothing.
---@param text string user message
---@param plan_text string
---@return integer[] step numbers
function M.steps_named_done(text, plan_text)
  if not is_user_words(text) then
    return {}
  end
  local open = {}
  for _, it in ipairs(M.checklist_items(plan_text or "")) do
    if not it.checked then
      open[it.number] = it
    end
  end
  local found, seen = {}, {}
  local function add(n)
    if n and open[n] and not seen[n] then
      seen[n] = true
      table.insert(found, n)
    end
  end
  -- Sentences/clauses: split on ". " (not every ".", so "greet.py" survives), ";", "!", newlines, " but ".
  local clauses = {}
  local split = text:gsub("%s+[Bb]ut%s+", "\n"):gsub("[;!]", "\n"):gsub("%.%s", "\n"):gsub("%.$", "")
  for part in split:gmatch("[^\n]+") do
    if vim.trim(part) ~= "" then
      table.insert(clauses, part)
    end
  end
  for _, clause in ipairs(clauses) do
    if not clause:find("?", 1, true) and says_done(clause) then
      local lower = clause:lower()
      local by_number = false
      for list in lower:gmatch("steps?%s*#?%s*(%d[%d%s,#&and]*)") do
        for d in list:gmatch("%d+") do
          add(tonumber(d))
          by_number = true
        end
      end
      if not by_number then
        local msg, hits = norm_words(clause), {}
        for n, it in pairs(open) do
          local t = norm_words(it.text)
          if #t > 12 and msg:find(t, 1, true) then
            table.insert(hits, n)
          end
        end
        if #hits == 1 then
          add(hits[1])
        elseif #hits == 0 and (lower:find("%f[%a]this step%f[%A]") or lower:find("%f[%a]that step%f[%A]")
          or lower:find("current step", 1, true) or lower:find("active step", 1, true)) then
          add(tonumber(((field_value(plan_text or "", "Active step") or ""):match("^%s*(%d+)"))))
        end
      end
    end
  end
  return found
end

---Unfinished steps of the active plan (for pickers and messages).
---@param cwd? string
---@return { number: integer, text: string }[]
function M.unchecked_steps(cwd)
  local info = M.get_plan_info(cwd)
  local out = {}
  for _, it in ipairs(M.checklist_items(read_file(info.plan_path) or "")) do
    if not it.checked then
      table.insert(out, { number = it.number, text = it.text })
    end
  end
  return out
end

---Is `msg` a message the user typed? Not code's prompts, and not CodeCompanion's hidden user-role
---context (a watched file's diff is added as a hidden user message on every submit; 4.3 review).
---@param msg table
---@return boolean
local function is_typed_message(msg)
  return type(msg) == "table" and msg.role == "user" and is_user_words(msg.content)
    and not (type(msg.opts) == "table" and msg.opts.visible == false) and msg.context == nil
end
M._is_typed_message = is_typed_message

---Latest user message in the chat, skipping Context Guard's own handoff prompt.
---@param chat? table
---@return string?, integer? index
local function latest_user_text(chat)
  if type(chat) ~= "table" or type(chat.messages) ~= "table" then
    return nil
  end
  for i = #chat.messages, 1, -1 do
    local msg = chat.messages[i]
    if is_typed_message(msg) then
      return msg.content, i
    end
  end
  return nil
end

M._latest_user_text = latest_user_text

---Steps that are [x] in `new_text` but were not in `old_text`, as "N text".
local function newly_checked(old_text, new_text)
  local was = {}
  for _, it in ipairs(M.checklist_items(old_text)) do
    was[it.number .. "|" .. it.text] = it.checked
  end
  local out = {}
  for _, it in ipairs(M.checklist_items(new_text)) do
    if it.checked and not was[it.number .. "|" .. it.text] then
      table.insert(out, it.number .. " " .. it.text)
    end
  end
  return out
end

local function one_line(s, max)
  s = vim.trim(tostring(s or ""):gsub("%s+", " "))
  if #s > max then
    s = s:sub(1, max - 1) .. "…"
  end
  return s
end

---Facts about what actually happened in `chat`, gathered in code (not from the model):
---files changed in the repo, commands the chat ran and their outcome, steps marked in this chat,
---and the user's latest request.
---@param chat? table
---@param root? string
---@return { files: string[], commands: string[], marked: string[], request: string? }
function M.collect_facts(chat, root, extra)
  root = root or M.resolve_root()
  local facts = { files = changed_files(root), commands = {}, marked = {}, request = nil, tests = extra and extra.tests or nil }

  if type(chat) == "table" and type(chat.messages) == "table" then
    for _, c in ipairs(write_calls(chat)) do
      if c.cmd then
        table.insert(facts.commands, "`" .. one_line(c.cmd, 60) .. "` " .. c.outcome)
      end
    end
    facts.marked = vim.deepcopy(state.marked_steps[chat.bufnr] or {})
    local req = latest_user_text(chat)
    if not req then
      local plan_text = read_file(M.get_plan_info(root).plan_path) or ""
      req = plan_text:match('%*%*Facts[^*]*%*%*[^\n]*Last request:%s*"([^"\n]+)"')
    end
    facts.request = req and one_line(req, 160) or nil
  end
  return facts
end

---One-line rendering of collect_facts() for the plan and prompts.
---@param facts table
---@return string
function M.format_facts(facts)
  local function list(t, max)
    if #t == 0 then
      return "none"
    end
    local shown = vim.list_slice(t, 1, max)
    local s = table.concat(shown, ", ")
    if #t > max then
      s = s .. string.format(" (+%d more)", #t - max)
    end
    return s
  end
  return string.format(
    "Files changed: %s. Commands: %s. Steps marked in this chat: %s. Last request: %s.",
    list(facts.files, 10),
    list(facts.commands, 6),
    list(facts.marked, 6),
    facts.request and ('"' .. facts.request .. '"') or "none"
  ) .. (facts.tests and (" Tests: " .. facts.tests .. ".") or "")
end

---Facts about the project gathered in code for skills: plan progress, changed files and the `.ai/`
---artifacts that exist.
---@param cwd? string
---@return table
function M.repo_state(cwd)
  local info = M.get_plan_info(cwd)
  local st = {
    info = info,
    plan = false,
    total = 0,
    done = 0,
    active = nil,
    changed = changed_files(info.root),
    test_command = nil,
    test_command_refused = nil,
    glossary = vim.fn.filereadable(info.root .. "/" .. config.ai_dir .. "/glossary.md") == 1,
  }
  st.test_command, st.test_command_refused = M.test_command(info.root)
  local text = read_file(info.plan_path)
  if text and text ~= "" then
    st.plan = true
    for _, it in ipairs(M.checklist_items(text)) do
      st.total = st.total + 1
      if it.checked then
        st.done = st.done + 1
      end
    end
    st.active = field_value(text, "Active step")
  end
  for _, dir in ipairs({ "specs", "tickets", "adrs", "reviews" }) do
    local names = {}
    local path = info.root .. "/" .. config.ai_dir .. "/" .. dir
    if vim.fn.isdirectory(path) == 1 then
      for _, name in ipairs(vim.fn.readdir(path)) do
        if name:match("%.md$") then
          table.insert(names, name)
        end
      end
      table.sort(names)
    end
    st[dir] = names
  end
  return st
end

---The next workflow command, decided in code from repo_state() (a 14B model misread the listings
---when left to decide alone). /ask-matt shows it and the model confirms or overrides it.
---@param st table from repo_state()
---@return string command, string reason
function M.suggest_next(st)
  local ai = config.ai_dir
  local open = st.total - st.done
  if not st.plan and #st.specs == 0 and #st.tickets == 0 then
    return "/grill", "there is no plan, spec or ticket yet, so the goal and terms need pinning down first"
  end
  if #st.tickets == 0 and #st.specs > 0 and (not st.plan or open > 0 or st.total == 0) then
    return "/to-tickets " .. ai .. "/specs/" .. st.specs[#st.specs], "a spec exists but there are no tickets yet"
  end
  if st.plan and open > 0 then
    return "/implement", string.format("%d of %d plan steps are unfinished; the Active step is %s", open, st.total, one_line(st.active or "?", 80))
  end
  if not st.plan and #st.tickets > 0 then
    return "/implement " .. ai .. "/tickets/" .. st.tickets[1], "there are tickets but no plan yet; start with the first ticket"
  end
  if st.plan and st.total == 0 then
    return "/to-spec", "the plan has no checklist steps yet"
  end
  if #st.changed > 0 and #st.reviews == 0 then
    return "/review", "every plan step is done and the changes have not been reviewed"
  end
  return "/retro", "every plan step is done"
end

---A short, capped snapshot of the project for skills (/ask-matt, /implement), so the model doesn't
---spend tool rounds discovering it, ending with the next command suggested by code. ~150-300 tokens.
---@param cwd? string
---@param opts? { suggest?: boolean } suggest=false leaves out the suggested next command
---@return string
function M.repo_snapshot(cwd, opts)
  local st = M.repo_state(cwd)
  local info, ai = st.info, config.ai_dir
  local function list(t, max)
    if #t == 0 then
      return "none"
    end
    local s = table.concat(vim.list_slice(t, 1, max), ", ")
    return #t > max and (s .. string.format(" (+%d more)", #t - max)) or s
  end
  local lines = { "Branch: " .. (info.in_git and (info.branch or "?") or "(not a git repo)") }
  if st.plan then
    table.insert(lines, string.format("Plan: %s (%d/%d steps done; active: %s)", info.rel_plan_path, st.done, st.total, one_line(st.active or "?", 120)))
  else
    table.insert(lines, "Plan: none yet (" .. info.rel_plan_path .. ")")
  end
  table.insert(lines, string.format("Changed files (%d): %s", #st.changed, list(st.changed, 10)))
  for _, dir in ipairs({ "specs", "tickets", "adrs", "reviews" }) do
    table.insert(lines, string.format("%s/%s/ (%d): %s", ai, dir, #st[dir], list(st[dir], 8)))
  end
  table.insert(lines, "Glossary: " .. (st.glossary and (ai .. "/glossary.md") or "none"))
  table.insert(lines, "Test command: " .. (st.test_command or (st.test_command_refused and ("refused: " .. st.test_command_refused) or ("none (" .. ai .. "/test-command)"))))
  if not (opts and opts.suggest == false) then
    local cmd, why = M.suggest_next(st)
    table.insert(lines, "Suggested next (computed by code from these facts): " .. cmd .. " (" .. why .. ")")
  end
  return table.concat(lines, "\n")
end

---The project's test command for handoffs: the first non-empty, non-`#` line of `.ai/test-command`.
---Opt-in per project on purpose: running a project's test command executes its code, so it is never
---guessed (no auto-detected `npm test` / `go test` in an arbitrary repo).
---A command tracked by git is refused: it came with the repo (a clone), and running it at every
---handoff without asking would run whatever the repo's author put there. Only `git ls-files
-----error-unmatch` exit code 1 ("not tracked") lets it run; tracked (0), any other code or a failed
---check refuses it. Outside git it runs (the file can only be yours).
---@param root? string
---@return string? cmd, string? refused why it won't run
function M.test_command(root)
  root = root or M.resolve_root()
  local rel = config.ai_dir .. "/test-command"
  local s = read_file(root .. "/" .. rel)
  local cmd
  for line in (s or ""):gmatch("[^\n]+") do
    local t = vim.trim(line)
    if t ~= "" and not t:find("^#") then
      cmd = t
      break
    end
  end
  if not cmd then
    return nil
  end
  if not M.get_plan_info(root).in_git then
    return cmd
  end
  local ok, res = pcall(function()
    return vim.system({ "git", "-C", root, "ls-files", "--error-unmatch", "--", rel }, { text = true }):wait(5000)
  end)
  local code = ok and res and res.code or nil
  if code == 1 then
    return cmd
  end
  if code == 0 then
    return nil, rel .. " is tracked by git, so it came with the repo and won't be run. To use your own: git rm --cached " .. rel .. " and add it to .gitignore"
  end
  return nil, "couldn't check whether " .. rel .. " is tracked by git, so it won't be run"
end

---One-line summary of a test run for the Facts line, e.g. "`python3 -m unittest` failing (FAILED (failures=2))".
---@param cmd string
---@param res { code?: integer, signal?: integer, stdout?: string, stderr?: string }
---@return string
function M.summarize_test_run(cmd, res)
  local out = (res.stdout or "") .. "\n" .. (res.stderr or "")
  local status
  if res.code == 124 or (res.signal and res.signal ~= 0) then
    status = "timed out"
  elseif res.code == 0 then
    status = "passing"
  else
    status = "failing"
  end
  -- The runner's own summary line if there is one (unittest, pytest, go, cargo, jest), else the last line.
  local detail
  for line in out:gmatch("[^\n]+") do
    local l = vim.trim(line)
    if l:find("^FAILED %(") or l:find("^OK") or l:find("^Ran %d+ test") or l:find("%d+ failed") or l:find("%d+ passed")
      or l:find("^Tests:") or l:find("^test result:") or l:find("^FAIL%s") or l:find("^ok%s") then
      detail = l
    end
  end
  if not detail then
    for line in out:gmatch("[^\n]+") do
      if vim.trim(line) ~= "" then
        detail = vim.trim(line)
      end
    end
  end
  return "`" .. one_line(cmd, 60) .. "` " .. status .. (detail and (" (" .. one_line(detail, 100) .. ")") or "")
end

---Write (or replace) the auto-generated `- **Facts (auto ...):**` line under Latest Handoff.
---@param chat? table
---@param extra? { tests?: string } test-run summary from Context Guard's handoff
---@return boolean written
function M.write_facts(chat, extra)
  local info = M.get_plan_info()
  local text = read_file(info.plan_path)
  if not text or text == "" then
    return false
  end
  local line = "- **Facts (auto, " .. os.date("%Y-%m-%d %H:%M") .. "):** " .. M.format_facts(M.collect_facts(chat, info.root, extra))
  local lines = vim.split(text, "\n", { plain = true })
  local out, placed = {}, false
  for _, l in ipairs(lines) do
    if not l:match("^%s*[-*]%s*%*%*Facts") then
      table.insert(out, l)
      if not placed and l:match("^%s*[-*]%s*%*%*Latest Handoff:%*%*") then
        table.insert(out, line)
        placed = true
      end
    end
  end
  if not placed then
    table.insert(out, line)
  end
  return (write_file(info.plan_path, table.concat(out, "\n")))
end


---Is `rel_path` a plan file (`.ai/plan.md` or anything under `.ai/plans/`)?
---@param rel_path string
---@return boolean
local function is_plan_path(rel_path)
  local ai = config.ai_dir
  return rel_path == ai .. "/plan.md" or vim.startswith(rel_path, ai .. "/plans/")
end

---Which required plan sections are missing from `content`?
---@param content string
---@return string[]
local function missing_plan_sections(content)
  local missing = {}
  if not content:find("##%s*Goal") then
    table.insert(missing, "a '## Goal' section")
  end
  if not content:find("[-*]%s*%[[ xX]%]") then
    table.insert(missing, "checklist items ('- [ ] ...')")
  end
  if not content:find("%*%*Active step:%*%*") then
    table.insert(missing, "an '- **Active step:**' line")
  end
  if not content:find("%*%*Latest Handoff:%*%*") then
    table.insert(missing, "an '- **Latest Handoff:**' line")
  end
  return missing
end

---Keep Latest Handoff on one line: a model that writes it as several lines ("Done: …" / "Files: …" /
---"Next: …") would otherwise leave the extra lines orphaned below the field, where only the first
---line is read back and the Facts line gets inserted in the middle of it.
---@param text string
---@return string
local function join_handoff_lines(text)
  local lines = vim.split(text, "\n", { plain = true })
  local out, i = {}, 1
  while i <= #lines do
    local l = lines[i]
    if l:match("^%s*[-*]%s*%*%*Latest Handoff:%*%*") then
      local parts = { l }
      local j = i + 1
      while j <= #lines do
        local nxt = lines[j]
        if vim.trim(nxt) == "" or nxt:match("^%s*#") or nxt:match("^%s*[-*]%s*%*%*[^*]+:%*%*") then
          break
        end
        table.insert(parts, (nxt:gsub("^%s*[-*]%s+", "")))
        j = j + 1
      end
      local head = parts[1]:match("^(%s*[-*]%s*%*%*Latest Handoff:%*%*)")
      local body = table.concat(parts, " "):sub(#head + 1)
      table.insert(out, "- **Latest Handoff:** " .. one_line(body, 1500))
      i = j
    else
      table.insert(out, l)
      i = i + 1
    end
  end
  return table.concat(out, "\n")
end
M._join_handoff_lines = join_handoff_lines -- exposed for tests

---Keep Active step on an unfinished step. If it names a finished or missing step by number, or
---says something else when every step is done, point it at the first unfinished step ("all steps
---done" when none). Seen live: the model set Active step back to a step that was already [x].
---@param text string plan markdown
---@return string
local function fix_active_step(text)
  local items = M.checklist_items(text)
  if #items == 0 then
    return text
  end
  local first, by_num = nil, {}
  for _, it in ipairs(items) do
    by_num[it.number] = it
    if not it.checked and not first then
      first = it
    end
  end
  local want = first and (first.number .. " " .. first.text) or "all steps done"
  local lines = vim.split(text, "\n", { plain = true })
  for i, l in ipairs(lines) do
    local val = l:match("^%s*[-*]%s*%*%*Active step:%*%*%s*(.*)$")
    if val then
      local n = tonumber(val:match("^%s*(%d+)"))
      local stale = (n ~= nil and (by_num[n] == nil or by_num[n].checked))
        or (first == nil and not val:lower():find("all steps done", 1, true))
      if stale then
        lines[i] = "- **Active step:** " .. want
      end
      return table.concat(lines, "\n")
    end
  end
  return text
end
M._fix_active_step = fix_active_step -- exposed for tests

---@param step_match string
---@param active_step? string
---@param handoff? string
---@return string? updated, boolean matched, string? err
local function apply_check_step(text, step_match, active_step, handoff)
  if not text or text == "" then
    return nil, false, "Target plan file does not exist yet; use mode='replace' to create it first."
  end
  local has_match = type(step_match) == "string" and vim.trim(step_match) ~= ""
  local has_update = (type(active_step) == "string" and vim.trim(active_step) ~= "")
    or (type(handoff) == "string" and vim.trim(handoff) ~= "")
  if not has_match and not has_update then
    return nil, false, "Nothing to update. Pass `handoff` with a short summary of this chat (and `active_step` if it changed), for example handoff=\"No progress in this chat; next: step 2.\". Only pass `step_match` to mark a finished step."
  end

  local lines = vim.split(text, "\n", { plain = true })
  local matched = false

  if has_match then
    -- Compare without markdown decoration (backticks, bold, step numbers like **1**) and with
    -- collapsed whitespace, so "Draft greet.py" matches "- [ ] **1** Draft `greet.py`".
    local function plain(str)
      return (str:lower():gsub("%*%*%d+%*%*", " "):gsub("[`*_]", ""):gsub("%s+", " "))
    end
    -- "2 Add the CLI" / "**2** Add the CLI": the leading number decides when the rest agrees with
    -- that step's text (seen live from /implement and /to-spec; it never matched before).
    local lead, rest = step_match:match("^%s*%**(%d+)%**[%s%.%):]+(.-)%s*$")
    if lead and rest ~= "" then
      for _, it in ipairs(M.checklist_items(text)) do
        if it.number == tonumber(lead) then
          local a, b = vim.trim(plain(it.text)), vim.trim(plain(rest))
          if b ~= "" and (a:find(b, 1, true) or b:find(a, 1, true)) then
            step_match = lead
          end
        end
      end
    end
    local number = M.step_number(step_match)
    if number then
      -- A bare step number ("2", "**2**", "step 2") picks the checklist item with that number.
      for _, it in ipairs(M.checklist_items(table.concat(lines, "\n"))) do
        if it.number == number then
          if it.checked then
            return nil, false, "Step " .. number .. " is already done; don't mark it again. If you only need to save the handoff, pass `handoff` (and `active_step`) without `step_match`."
          end
          lines[it.line] = lines[it.line]:gsub("^(%s*[-*]%s*)%[ %]", "%1[x]", 1)
          matched = true
          break
        end
      end
      if not matched then
        return nil, false, "There is no step " .. number .. " in the checklist."
      end
    else
      local needle = vim.trim(plain(step_match))
      local cfirst, clast = checklist_range(lines)
      for i, line in ipairs(lines) do
        if not matched and i >= cfirst and i <= clast and line:match("^%s*[-*]%s*%[ %]") and needle ~= ""
          and plain(line):find(needle, 1, true) then
          lines[i] = line:gsub("^(%s*[-*]%s*)%[ %]", "%1[x]", 1)
          matched = true
        end
      end
      if not matched then
        return nil, false, "No unchecked step (`- [ ]`) matched: " .. step_match
      end
    end
  end

  if active_step and vim.trim(active_step) ~= "" then
    local replaced = false
    for i, line in ipairs(lines) do
      if line:match("^%s*[-*]%s*%*%*Active step:%*%*") then
        lines[i] = "- **Active step:** " .. one_line(active_step, 300)
        replaced = true
        break
      end
    end
    if not replaced then
      table.insert(lines, "- **Active step:** " .. one_line(active_step, 300))
    end
  end

  if handoff and vim.trim(handoff) ~= "" then
    local replaced = false
    for i, line in ipairs(lines) do
      if line:match("^%s*[-*]%s*%*%*Latest Handoff:%*%*") then
        lines[i] = "- **Latest Handoff:** " .. one_line(handoff, 1500)
        replaced = true
        break
      end
    end
    if not replaced then
      table.insert(lines, "- **Latest Handoff:** " .. one_line(handoff, 1500))
    end
  end

  return table.concat(lines, "\n"), true, nil
end

---Mark that a step was checked off during the current turn for `bufnr`.
---@param bufnr? integer
---@param path string
---@param delta integer
local function notify_step_completed(bufnr, path, delta)
  if bufnr then
    local prev = state.step_completed[bufnr]
    state.step_completed[bufnr] = {
      count = (prev and prev.count or 0) + delta,
      path = path,
      at = vim.uv.now(),
    }
  end
  vim.schedule(function()
    vim.api.nvim_exec_autocmds("User", {
      pattern = "LocalAiPlanStepCompleted",
      data = { bufnr = bufnr, path = path, delta = delta },
    })
  end)
end

-- How each rollover's Latest Handoff was written: by the model as plain text (the normal path),
-- by the model through update_plan, or built in code because the model wrote none.
M.handoff_stats = { model_text = 0, model_tool = 0, auto = 0 }

---Current Latest Handoff text of the active plan (nil when there is no plan or no such line).
---@return string?
function M.get_handoff()
  return field_value(read_file(M.get_plan_info().plan_path) or "", "Latest Handoff")
end

---Parse the model's plain-text handoff reply ("Done: …", "Files: …", "Next: …" lines, bullets and
---bold allowed). Returns one line for the plan, or nil unless both Done and Next are present.
---@param text? string
---@return string?
function M.parse_handoff_reply(text)
  if type(text) ~= "string" then
    return nil
  end
  local parts = {}
  for line in text:gmatch("[^\n]+") do
    -- Strip markdown only around the label ("- **Done:** ...", "`Files`: ..."); the value is kept
    -- as written, so snake_case names, `code` and "a * b" survive (stripping every `_`, `*` and
    -- backtick turned total_value() into totalvalue()).
    local l = line:gsub("^%s*•%s*", "") -- "•" is 3 bytes, so it can't go in a character class
    local key, value = l:match("^%s*[-*]?%s*[*_`]*(%a+)[*_`]*%s*:[*_`]*%s*(.-)%s*$")
    -- A value wrapped whole in bold/italic ("Done: **wrote x**") loses only that wrapping.
    value = value and (value:match("^%*%*(.+)%*%*$") or value)
    key = key and key:lower()
    if (key == "done" or key == "files" or key == "next") and value ~= "" and not parts[key] then
      parts[key] = one_line(value, 400)
    end
  end
  if not parts.done or not parts.next then
    return nil
  end
  return "Done: " .. parts.done .. " Files: " .. (parts.files or "none") .. " Next: " .. parts.next
end

---Latest Handoff built only from code-gathered facts, for when the model wrote none.
---@param facts table from collect_facts()
---@return string
function M.build_auto_handoff(facts)
  local nxt = M.unchecked_steps()[1]
  local last_cmd = facts.commands[#facts.commands]
  return "(auto: the model wrote no handoff) "
    .. "Last request: " .. (facts.request and ('"' .. facts.request .. '"') or "none") .. ". "
    .. "Steps marked in this chat: " .. (#facts.marked > 0 and table.concat(facts.marked, ", ") or "none") .. ". "
    .. "Files changed: " .. (#facts.files > 0 and table.concat(vim.list_slice(facts.files, 1, 8), ", ") or "none") .. ". "
    .. "Last command: " .. (last_cmd or "none") .. ". "
    .. "Next: " .. (nxt and (nxt.number .. " " .. nxt.text) or "all steps are done") .. "."
end

---Write Latest Handoff and point Active step at the first unfinished step (done in code, so a
---model that forgets to advance it can't leave the next chat on a finished step).
---@param text string
---@return boolean written
function M.set_handoff(text)
  local info = M.get_plan_info()
  local plan = read_file(info.plan_path)
  if not plan or plan == "" then
    return false
  end
  local nxt = M.unchecked_steps()[1]
  local active = nxt and (nxt.number .. " " .. nxt.text) or "all steps done"
  local lines = vim.split(plan, "\n", { plain = true })
  local has_handoff, has_active = false, false
  for i, l in ipairs(lines) do
    if l:match("^%s*[-*]%s*%*%*Latest Handoff:%*%*") then
      lines[i] = "- **Latest Handoff:** " .. one_line(text, 1500)
      has_handoff = true
    elseif l:match("^%s*[-*]%s*%*%*Active step:%*%*") then
      lines[i] = "- **Active step:** " .. active
      has_active = true
    end
  end
  if not has_active then
    table.insert(lines, "- **Active step:** " .. active)
  end
  if not has_handoff then
    table.insert(lines, "- **Latest Handoff:** " .. one_line(text, 1500))
  end
  return (write_file(info.plan_path, table.concat(lines, "\n")))
end

---Mark step `number` of the active plan done on the user's say-so (:LocalDone) and move Active
---step to the next unfinished item. Flags the chat so Context Guard can do a post-step rollover.
---@param number integer
---@param bufnr? integer chat buffer to credit
---@return boolean ok, string message
function M.mark_step_done(number, bufnr)
  local info = M.get_plan_info()
  local text = read_file(info.plan_path)
  if not text or text == "" then
    return false, "No plan yet: " .. info.rel_plan_path
  end
  local nxt
  for _, it in ipairs(M.checklist_items(text)) do
    if not it.checked and it.number ~= number then
      nxt = nxt or it
    end
  end
  local active = nxt and (nxt.number .. " " .. nxt.text) or "all steps done"
  local updated, _, err = apply_check_step(text, tostring(number), active, nil)
  if not updated then
    return false, err
  end
  local ok, write_err = write_file(info.plan_path, updated)
  if not ok then
    return false, "Failed writing " .. info.rel_plan_path .. ": " .. tostring(write_err)
  end
  local marked = newly_checked(text, updated)
  if bufnr then
    state.marked_steps[bufnr] = vim.list_extend(state.marked_steps[bufnr] or {}, marked)
  end
  notify_step_completed(bufnr, info.rel_plan_path, 1)
  vim.schedule(function()
    vim.api.nvim_exec_autocmds("User", { pattern = "LocalAiPlanUpdated", data = { bufnr = bufnr, path = info.rel_plan_path } })
  end)
  return true, "Marked step " .. table.concat(marked, ", ") .. " done; active step: " .. active
end

---When the user's latest message says a step is finished (see steps_named_done), mark it in code
---instead of relying on the model (which often doesn't call update_plan for it). Each message is
---checked once; the done-but-not-marked nudge is skipped for it.
---@param chat table CodeCompanion chat
---@return integer[] numbers marked
function M.mark_from_user_message(chat)
  local bufnr = type(chat) == "table" and chat.bufnr or nil
  local said = latest_user_text(chat)
  if not bufnr or not said or state.user_marked_for[bufnr] == said then
    return {}
  end
  state.user_marked_for[bufnr] = said
  local info = M.get_plan_info()
  local text = read_file(info.plan_path)
  if not text or text == "" then
    return {}
  end
  local marked = {}
  for _, n in ipairs(M.steps_named_done(said, text)) do
    if M.mark_step_done(n, bufnr) then
      table.insert(marked, n)
    end
  end
  if #marked > 0 then
    state.done_nudged[bufnr] = said
    local s = #marked == 1 and "step " or "steps "
    vim.notify("Plan: marked " .. s .. table.concat(marked, ", ") .. " done from your message (undo: :LocalPlan and edit the checkbox).", vim.log.levels.INFO)
  end
  return marked
end

---Peek whether a step was marked `[x]` for `bufnr` without clearing the flag.
---@param bufnr integer
---@return table?
function M.has_step_completed(bufnr)
  return state.step_completed[bufnr]
end

---Consume and clear the step-completed flag for `bufnr` (used by context_guard.lua).
---@param bufnr integer
---@return table?
function M.consume_step_completed(bufnr)
  local val = state.step_completed[bufnr]
  state.step_completed[bufnr] = nil
  return val
end

---Compact winbar indicator, e.g. "plan:2/5" or "no plan".
---@param cwd? string
---@return string
function M.plan_status_label(cwd)
  local info = M.get_plan_info(cwd)
  if not info.exists then
    return "no plan"
  end
  local content = read_file(info.plan_path) or ""
  local checked, total = count_all_steps(content)
  if total > 0 then
    return string.format("plan:%d/%d", checked, total)
  end
  return "plan"
end

-- Winbar label cache. The winbar is an expression Neovim re-evaluates on every redraw (including
-- while replies stream), and plan_status_label() reads the plan and runs git, so cache per cwd and
-- invalidate only when the plan, directory or branch may have changed.
local label_cache = {}

---Cached plan progress for the winbar, e.g. "plan:2/5"; nil when there is no plan.
---@param cwd? string
---@return string?
function M.cached_status_label(cwd)
  cwd = cwd or vim.fn.getcwd()
  local label = label_cache[cwd]
  if label == nil then
    label = M.plan_status_label(cwd)
    label_cache[cwd] = label
  end
  return label ~= "no plan" and label or nil
end

---Forget cached winbar labels and redraw so the next draw shows fresh progress.
function M.invalidate_status_label()
  label_cache = {}
  pcall(vim.cmd, "redrawstatus!")
end

---Build the hidden system context block for a newly created chat.
---@param cwd? string
---@return string
function M.build_chat_context(cwd)
  local info = M.get_plan_info(cwd)
  local parts = {}

  if info.exists then
    local plan_text = read_file(info.plan_path) or ""
    table.insert(
      parts,
      table.concat({
        "Active branch plan (`" .. info.rel_plan_path .. "`):",
        "```markdown",
        plan_text,
        "```",
        "Plan rules: Use the `update_plan` tool (auto-approved) to keep `" .. info.rel_plan_path .. "` current, with mode='check_step'. Mark a step `[x]` only when this chat shows it finished: a file edit or command result, or the user saying it is done. Planned or discussed work stays `[ ]`. Keep `Latest Handoff` concise (~300-500 tokens of tactical state only).",
      }, "\n")
    )
  else
    table.insert(
      parts,
      table.concat({
        "No active plan exists yet for this branch (`" .. info.rel_plan_path .. "`).",
        "For multi-step work, create the plan with the `update_plan` tool (auto-approved; mode='replace', no path) using this structure, with every step `[ ]`:\n" .. M.PLAN_TEMPLATE .. "\nSkip creating a plan for quick one-off questions.",
      }, "\n")
    )
  end

  if info.glossary_exists then
    local glossary = read_file(info.glossary_path) or ""
    if glossary ~= "" then
      if #glossary > config.max_glossary_chars then
        glossary = glossary:sub(1, config.max_glossary_chars) .. "\n... (truncated; use read_file on " .. info.glossary_rel .. " for full text)"
      end
      table.insert(
        parts,
        table.concat({
          "Project glossary (`" .. info.glossary_rel .. "`):",
          "```markdown",
          glossary,
          "```",
        }, "\n")
      )
    end
  end

  return table.concat(parts, "\n\n")
end

---Attach active plan (and glossary if present) to a CodeCompanion chat buffer once.
---@param chat table CodeCompanion chat instance
---@param opts? { force?: boolean, cwd?: string }
---@return boolean attached
function M.attach_to_chat(chat, opts)
  if not chat or not chat.bufnr then
    return false
  end
  opts = opts or {}
  if state.attached[chat.bufnr] and not opts.force then
    return false
  end

  local content = M.build_chat_context(opts.cwd)
  if not content or content == "" then
    return false
  end

  if type(chat.messages) == "table" then
    for _, msg in ipairs(chat.messages) do
      if type(msg.opts) == "table" and msg.opts.tag == "local_ai_plan" then
        msg.content = content
        state.attached[chat.bufnr] = true
        return true
      end
    end
  end

  -- Works with your llama adapter's normalize_messages(), which merges all role="system" entries.
  local ok = pcall(function()
    chat:add_message({
      role = "system",
      content = content,
    }, {
      visible = false,
      tag = "local_ai_plan",
    })
  end)

  if ok then
    state.attached[chat.bufnr] = true
  end
  return ok
end

---Build a visible Markdown handoff summary card for the top of a rolled-over chat buffer.
---@param opts? { reason?: string, facts?: string, continuing?: boolean, cwd?: string }
---@return string
function M.build_rollover_card(opts)
  opts = opts or {}
  local info = M.get_plan_info(opts.cwd)
  local reason = opts.reason or "handoff"
  local out = { "### Context rollover (`" .. reason .. "`)" }

  if info.exists then
    local plan_text = read_file(info.plan_path) or ""
    local checked, total = count_all_steps(plan_text)
    local progress = total > 0 and string.format(" (%d/%d steps done)", checked, total) or ""
    table.insert(out, "- **Plan:** `" .. info.rel_plan_path .. "`" .. progress)

    local goal = plan_text:match("##%s*Goal%s*\n+%s*([^\n#]+)")
    if goal and vim.trim(goal) ~= "" then
      table.insert(out, "- **Goal:** " .. one_line(goal, 220))
    end

    local active = field_value(plan_text, "Active step")
    if active and active ~= "" then
      table.insert(out, "- **Active step:** " .. active)
    end

    local handoff = field_value(plan_text, "Latest Handoff")
    if handoff and handoff ~= "" then
      table.insert(out, "")
      table.insert(out, "**Latest Handoff**")
      local done, files, nxt = handoff:match("^Done:%s*(.-)%s+Files:%s*(.-)%s+Next:%s*(.+)$")
      if done and nxt then
        table.insert(out, "- **Done:** " .. done)
        table.insert(out, "- **Files:** " .. files)
        table.insert(out, "- **Next:** " .. nxt)
      else
        table.insert(out, "- " .. handoff)
      end
    end

    local facts_line = opts.facts or plan_text:match("\n%s*[-*]%s*%*%*Facts[^*]*%*%*%s*([^\n]+)")
    if facts_line and vim.trim(facts_line) ~= "" then
      table.insert(out, "- **Facts:** " .. vim.trim(facts_line))
    end

    local items = M.checklist_items(plan_text)
    if #items > 0 then
      table.insert(out, "")
      table.insert(out, "**Checklist**")
      local shown = math.min(#items, 8)
      for i = 1, shown do
        local it = items[i]
        table.insert(out, string.format("- [%s] **%d** %s", it.checked and "x" or " ", it.number, it.text))
      end
      if #items > shown then
        table.insert(out, string.format("- _(+%d more in `%s`)_", #items - shown, info.rel_plan_path))
      end
    end
  else
    table.insert(out, "- **Plan:** none yet (`" .. info.rel_plan_path .. "`)")
    if opts.facts and opts.facts ~= "" then
      table.insert(out, "- **Facts:** " .. opts.facts)
    end
  end

  table.insert(out, "")
  if opts.continuing then
    table.insert(out, "_Continuing automatically from the handoff state…_")
  else
    table.insert(out, "_Type in the Message box (`Ctrl-S` to send) to continue, or run `:LocalPlan` to inspect the plan._")
  end
  return table.concat(out, "\n")
end

-- Extract chat instance across CodeCompanion v20 tool output callback shapes.
local function extract_chat_and_text(arg1, arg2, arg3)
  -- Shape A (standard tool output): function(self, stdout, meta)
  if type(arg2) == "table" and arg2.tools and arg2.tools.chat then
    local text = type(arg1) == "table" and table.concat(vim.tbl_map(tostring, arg1), "\n") or tostring(arg1 or "")
    return arg2.tools.chat, text
  end
  -- Shape B (override shape): function(self, tools, cmd, stdout)
  if type(arg1) == "table" and arg1.chat then
    local text = type(arg3) == "table" and table.concat(vim.tbl_map(tostring, arg3), "\n") or tostring(arg3 or "")
    return arg1.chat, text
  end
  return nil, tostring(arg1 or "")
end

local function emit_tool_output(chat, tool, msg)
  if not chat or not chat.add_tool_output then
    return
  end
  -- CodeCompanion v20 table-arg signature: chat:add_tool_output(tool, { content = msg })
  local ok = pcall(chat.add_tool_output, chat, tool, { content = msg })
  if not ok then
    -- Fallback for older positional signature if ever needed
    pcall(chat.add_tool_output, chat, tool, msg, msg)
  end
end

local APPROVE_PHRASES = {
  "approve", "approved", "lgtm", "looks good", "sounds good", "go ahead", "write them", "write it",
  "ship it", "do it", "yes", "yep", "ok", "okay", "proceed", "confirmed",
}
local REVISION_WORDS = { "but", "change", "instead", "except", "however", "rename", "split", "merge", "drop", "remove", "add", "first" }

---Does a user message approve what was proposed? Questions, negations ("don't", "not yet") and
---revision requests ("change ticket 2", "yes but split 3") don't count.
---@param text? string
---@return boolean
function M.user_approves(text)
  if not is_user_words(text) or text:find("?", 1, true) then
    return false
  end
  local lower = " " .. text:lower():gsub("[%p]", " "):gsub("%s+", " ") .. " "
  for _, neg in ipairs({ " not ", " don t ", " dont ", " no ", " never ", " wait ", " hold ", " stop " }) do
    if lower:find(neg, 1, true) then
      return false
    end
  end
  for _, w in ipairs(REVISION_WORDS) do
    if lower:find(" " .. w .. " ", 1, true) then
      return false
    end
  end
  for _, phrase in ipairs(APPROVE_PHRASES) do
    if lower:find(" " .. phrase .. " ", 1, true) then
      return true
    end
  end
  return false
end

---Has the model shown a ticket list (lines like "003-export: ...") in a reply before the user's
---latest message? Approval only counts after a list was shown.
---@param chat table
---@return boolean
local function proposal_shown(chat)
  local msgs = type(chat) == "table" and chat.messages or {}
  local last_user
  for i = #msgs, 1, -1 do
    if msgs[i].role == "user" and is_user_words(msgs[i].content) then
      last_user = i
      break
    end
  end
  for i = 1, (last_user or 1) - 1 do
    local m = msgs[i]
    if (m.role == "llm" or m.role == "assistant") and type(m.content) == "string" then
      for line in m.content:gmatch("[^\n]+") do
        if line:find("%f[%w]%d%d%d%-[%a][%w%-]*") then
          return true
        end
      end
    end
  end
  return false
end
M._proposal_shown = proposal_shown -- exposed for tests

---The ticket lines of the model's last proposal before the user's latest message, parsed:
---"NNN-slug: title | covers: 1, 2 | depends_on: ... | test: ..." (bullets, numbering and bold allowed;
---`covers` names the spec's Behaviour items, and is optional).
---@param chat table
---@return { id: string, title: string, depends: string, test: string, covers: integer[] }[]
function M.parse_ticket_proposal(chat)
  local msgs = type(chat) == "table" and chat.messages or {}
  local last_user
  for i = #msgs, 1, -1 do
    if msgs[i].role == "user" and is_user_words(msgs[i].content) then
      last_user = i
      break
    end
  end
  for i = (last_user or (#msgs + 1)) - 1, 1, -1 do
    local m = msgs[i]
    if (m.role == "llm" or m.role == "assistant") and type(m.content) == "string" then
      local out = M.parse_ticket_lines(m.content)
      if #out > 0 then
        return out
      end
    end
  end
  return {}
end

---The ticket lines in one reply (see parse_ticket_proposal).
---@param content string
---@return { id: string, title: string, depends: string, test: string, covers: integer[] }[]
function M.parse_ticket_lines(content)
  local out, seen = {}, {}
  for line in (content or ""):gmatch("[^\n]+") do
    local id = line:match("%f[%w](%d%d%d%-[%a][%w%-]*)")
    if id and not seen[id] then
      local after = line:sub((line:find(id, 1, true)) + #id):gsub("^[%*`]*%s*:?%s*[%*`]*%s*", "")
      local title = vim.trim((after:match("^([^|]*)") or after):gsub("[%*`]", ""))
      local depends = vim.trim(line:match("depends_on:%s*([^|]*)") or "none")
      local test = vim.trim((line:match("test:%s*(.-)%s*$") or ""):gsub("`", ""))
      local covers = {}
      for n in (line:match("covers?:%s*([^|]*)") or ""):gmatch("%d+") do
        table.insert(covers, tonumber(n))
      end
      seen[id] = true
      table.insert(out, { id = id, title = title ~= "" and title or id, depends = depends, test = test, covers = covers })
    end
  end
  return out
end

---The ticket numbers code will use for a proposal (4.5: code numbers tickets; seen live: the model's
---list started at 002 with no 001). Each proposed ticket gets the next free number, in order. Only a
---ticket this chat's code already wrote from the same proposed id keeps its file (a second approval
---after a revision doesn't duplicate it); a slug alone never matches, since another spec's "001-cli"
---is a different ticket.
---@param tickets { id: string }[]
---@param bufnr? integer the /to-tickets chat
---@return table<string, string> new id per proposed id, table<string, string|false> new number per proposed number (false: proposed twice), table<string, boolean> proposed ids already written
function M.ticket_numbers(tickets, bufnr)
  local info = M.get_plan_info()
  local renames = bufnr and state.ticket_renames[bufnr] or {}
  local n = tonumber(M.next_number("tickets"))
  local ids, nums, existing = {}, {}, {}
  for _, t in ipairs(tickets) do
    local old_num, slug = t.id:match("^(%d+)%-(.+)$")
    local prev = renames[config.ai_dir .. "/tickets/" .. t.id .. ".md"]
    local new_id
    if prev and vim.fn.filereadable(info.root .. "/" .. prev) == 1 then
      new_id = prev:match("([^/]+)%.md$")
      existing[t.id] = true
    else
      new_id = string.format("%03d", n) .. "-" .. slug
      n = n + 1
    end
    ids[t.id] = new_id
    local new_num = new_id:match("^(%d+)")
    if nums[old_num] == nil then
      nums[old_num] = new_num
    elseif nums[old_num] ~= new_num then
      nums[old_num] = false -- two proposed tickets share this number: a bare reference to it is ambiguous
    end
  end
  return ids, nums, existing
end

---A depends_on text with the proposal's ids and numbers turned into the ones code used: a full id
---("003-calc") by its id, a bare number ("003") only when one proposed ticket had it. Ids that aren't
---in the proposal (an earlier ticket) stay as they are.
---@param text string
---@param ids table<string, string>
---@param nums table<string, string|false>
---@return string
function M.remap_depends(text, ids, nums)
  return (text:gsub("%f[%d](%d%d%d)([%w%-]*)", function(num, rest)
    if rest:match("^%-[%a]") then
      local full = num .. rest
      return ids[full] or full
    elseif rest == "" then
      return nums[num] or num
    end
    return num .. rest
  end))
end

---An /implement chat's turn ended: if it changed code and its tests passed afterwards (see
---verified_done), mark its ticket's plan step in code (seen live: the model marked late or not at
---all, and a rollover could cut in first). Runs before Context Guard's post-turn check, so a
---post-step rollover still follows.
---@param chat table
---@return integer? step number marked
function M.auto_mark_implement(chat)
  local meta = chat and state.skill_meta[chat.bufnr]
  -- Only a turn that finished by itself: a stopped turn (q, Context Guard's emergency stop) also ends
  -- with ChatDone, and a half-done ticket that passed its tests early must not be checked off.
  if not chat or M.skill_chat(chat.bufnr) ~= "implement" or not meta or state.turn_stopped[chat.bufnr]
    or (meta.phase and meta.phase ~= "implement") or not M.verified_done(chat) then
    return nil
  end
  local info = M.get_plan_info()
  local plan = read_file(info.plan_path)
  if not plan or plan == "" then
    return nil
  end
  local want = meta.ticket and meta.ticket:match("([^/]+)%.md$")
  for _, it in ipairs(M.checklist_items(plan)) do
    if not it.checked and ((want and it.text:find(want, 1, true)) or (not want and meta.step == it.number)) then
      local ok = M.mark_step_done(it.number, chat.bufnr)
      if ok then
        vim.notify("/implement: tests pass after the change, so step " .. it.number .. " is marked done.", vim.log.levels.INFO)
        return it.number
      end
      return nil
    end
  end
  return nil
end

---When the user approves a ticket list in a /to-tickets chat, code writes the tickets it showed
---(exactly what was approved) and adds them to the plan. Seen live: after "Looks good, write them."
---the model sometimes wrote nothing. The model may still write fuller versions afterwards.
---@param chat table
---@return string[] rel paths written
function M.write_approved_tickets(chat)
  if not chat or not M.ticket_gate(chat.bufnr) then
    return {}
  end
  local said = latest_user_text(chat)
  if not said or state.tickets_written_for[chat.bufnr] == said or not proposal_shown(chat) or not M.user_approves(said) then
    return {}
  end
  state.tickets_written_for[chat.bufnr] = said
  local info = M.get_plan_info()
  vim.fn.mkdir(info.root .. "/" .. config.ai_dir .. "/tickets", "p")
  -- The spec's examples go into each ticket (4.1), so /implement tests with agreed values.
  local spec_rel = (state.skill_meta[chat.bufnr] or {}).spec
  local spec_text = type(spec_rel) == "string" and read_file(info.root .. "/" .. spec_rel) or nil
  local ex = spec_text and M.spec_examples(spec_text) or nil
  local written = {}
  local proposal = M.parse_ticket_proposal(chat)
  local new_ids, new_nums = M.ticket_numbers(proposal, chat.bufnr)
  state.ticket_renames[chat.bufnr] = state.ticket_renames[chat.bufnr] or {}
  for _, t in ipairs(proposal) do
    local rel = config.ai_dir .. "/tickets/" .. new_ids[t.id] .. ".md"
    local abs = info.root .. "/" .. rel
    -- The model may write "its" ticket afterwards under the number it proposed; code answers for it.
    state.ticket_renames[chat.bufnr][config.ai_dir .. "/tickets/" .. t.id .. ".md"] = rel
    if vim.fn.filereadable(abs) == 0 then
      local num = new_ids[t.id]:match("^(%d+)")
      -- depends_on names the proposed numbers; give them the numbers code used.
      local dep_text = M.remap_depends(t.depends, new_ids, new_nums)
      local deps = (dep_text:lower():find("none", 1, true) or dep_text == "") and "[]" or ("[" .. dep_text .. "]")
      local examples, all = {}, #t.covers == 0
      if ex then
        local nums = all and vim.tbl_keys(ex.examples) or t.covers
        table.sort(nums)
        for _, n in ipairs(nums) do
          for _, e in ipairs(ex.examples[n] or {}) do
            table.insert(examples, "- Spec item " .. n .. ": " .. e)
          end
        end
        if all then
          for _, e in ipairs(ex.unnumbered) do
            table.insert(examples, "- " .. e)
          end
        end
      end
      local lines = { "# " .. num .. ": " .. t.title, "depends_on: " .. deps }
      if spec_text then
        table.insert(lines, "spec: " .. spec_rel .. (#t.covers > 0 and (" (items " .. table.concat(t.covers, ", ") .. ")") or ""))
      end
      -- 4.5: the spec's own words for the items this ticket covers (seen live in run #8: the ticket's
      -- title and test drifted from the spec).
      local goal = { t.title .. "." }
      if ex and #t.covers > 0 then
        local from = {}
        for _, n in ipairs(t.covers) do
          if ex.texts[n] and ex.texts[n] ~= "" then
            table.insert(from, "- " .. n .. ". " .. ex.texts[n])
          end
        end
        if #from > 0 then
          table.insert(goal, "")
          table.insert(goal, "The spec's words for this ticket (" .. spec_rel .. "):")
          vim.list_extend(goal, from)
        end
      end
      vim.list_extend(lines, { "", "## Goal" })
      vim.list_extend(lines, goal)
      vim.list_extend(lines, { "", "## Acceptance", "- " .. (t.test ~= "" and t.test or "(acceptance test to be named)") })
      if #examples > 0 then
        table.insert(lines, "")
        table.insert(lines, all and "Examples from the spec (use the exact values of the ones this ticket covers in its tests):"
          or "Examples from the spec (use these exact values in the tests):")
        vim.list_extend(lines, examples)
      end
      vim.list_extend(lines, { "", "## Files", "- (to be decided by /implement)", "" })
      local body = table.concat(lines, "\n")
      if write_file(abs, body) then
        table.insert(written, rel)
        state.code_tickets[chat.bufnr] = state.code_tickets[chat.bufnr] or {}
        state.code_tickets[chat.bufnr][rel] = true
        M.sync_ticket_to_plan(rel, body)
      end
    end
  end
  if #written > 0 then
    vim.notify("/to-tickets: wrote the " .. #written .. " approved ticket(s) and added them to the plan: " .. table.concat(written, ", "), vim.log.levels.INFO)
  end
  return written
end

M.APPROVAL_WORDS = { "approve", "yes", "looks good", "go ahead", "write them" }

---After a /to-tickets reply with a ticket list: tell the user, in code, what reply writes them and the
---numbers code will give them (4.5; seen live: a reply the matcher didn't take wrote nothing).
---Once per list; not after the list was approved.
---@param chat table
---@return string? the note shown
function M.show_ticket_approval(chat)
  if not chat or not M.ticket_gate(chat.bufnr) or type(chat.messages) ~= "table" then
    return nil
  end
  local reply
  for i = #chat.messages, 1, -1 do
    local m = chat.messages[i]
    if m.role == "user" and is_user_words(m.content) then
      break
    end
    if (m.role == "llm" or m.role == "assistant") and type(m.content) == "string" and m.content ~= "" then
      reply = m.content
      break
    end
  end
  local tickets = M.parse_ticket_lines(reply)
  if #tickets == 0 or state.approval_hint_for[chat.bufnr] == reply or M.user_approves(latest_user_text(chat)) then
    return nil
  end
  -- A reply that only mentions tickets already written (seen in review: "Run /implement 003-q next")
  -- is not a list to approve.
  local root = M.get_plan_info().root
  local renames = state.ticket_renames[chat.bufnr] or {}
  local all_known = vim.iter(tickets):all(function(t)
    local rel = config.ai_dir .. "/tickets/" .. t.id .. ".md"
    return (renames[rel] ~= nil and vim.fn.filereadable(root .. "/" .. renames[rel]) == 1) or vim.fn.filereadable(root .. "/" .. rel) == 1
  end)
  if all_known then
    return nil
  end
  state.approval_hint_for[chat.bufnr] = reply
  local ids = M.ticket_numbers(tickets, chat.bufnr)
  local renumbered = {}
  for _, t in ipairs(tickets) do
    if ids[t.id] ~= t.id then
      table.insert(renumbered, t.id .. " → " .. ids[t.id])
    end
  end
  local words = vim.tbl_map(function(w) return "\"" .. w .. "\"" end, M.APPROVAL_WORDS)
  local msg = "**To write these " .. #tickets .. " ticket(s), reply `approve`** (also: " .. table.concat(words, ", ", 2)
    .. "). A question or a change (\"split 2\", \"drop 3\") revises the list first; nothing is written until you approve."
    .. (#renumbered > 0 and ("\nCode numbers them in order: " .. table.concat(renumbered, ", ") .. ".") or "")
  if type(chat.add_buf_message) == "function" then
    pcall(chat.add_buf_message, chat, { role = "llm", content = msg })
  end
  return msg
end

---Mark the next chat created as a `name` skill chat (called by the skill's prompt, which runs just
---before CodeCompanion creates its chat).
---@param name "to-tickets"|"to-spec"|"retro"|"grill"|"implement"|"design"|"design-review"
---@param meta? table
function M.arm_skill_chat(name, meta)
  state.pending_skill = { name = name, at = vim.uv.now(), meta = meta }
end
function M.arm_ticket_gate()
  M.arm_skill_chat("to-tickets")
end

---Which skill opened `bufnr`, if it is one with extra rules.
---@param bufnr? integer
---@return string?
function M.skill_chat(bufnr)
  return bufnr and state.skill_chat[bufnr] or nil
end

---The extra data a skill chat carries (shared with a chat that inherits it at a rollover).
---@param bufnr? integer
---@return table?
function M.skill_meta(bufnr)
  return bufnr and state.skill_meta[bufnr] or nil
end

---Was `bufnr`'s last turn stopped (q, Context Guard's emergency stop)?
---@param bufnr? integer
---@return boolean
function M.turn_stopped(bufnr)
  return bufnr ~= nil and state.turn_stopped[bufnr] == true
end

---A rollover is opening a fresh chat for `old_bufnr`: an /implement chat's skill carries over (same
---meta table, so its ticket, test-check phase and approval stay with the work), so code still
---checks the test, waits for approval and marks the step after the rollover.
---@param old_bufnr integer
---@return boolean armed
function M.inherit_skill(old_bufnr)
  local name, meta = state.skill_chat[old_bufnr], state.skill_meta[old_bufnr]
  if name ~= "implement" or not meta then
    return false
  end
  meta.prev_bufnr = old_bufnr
  if meta.phase == "implement" then
    -- Code written before the rollover still counts for marking the step (see verified_done).
    local ok_cc, cc = pcall(require, "codecompanion")
    local chat = ok_cc and cc.buf_get_chat and cc.buf_get_chat(old_bufnr) or nil
    if type(chat) == "table" and type(chat.messages) == "table" then
      -- Production code only: a chat that touched only tests carries nothing over.
      local is_test = require("local_ai.lib.test_gate").is_test_path
      for _, c in ipairs(write_calls(chat)) do
        if c.outcome ~= "rejected" and c.name ~= "run_command" and is_code_path(c.path) and not is_test(c.path) then
          meta.code_edited_before = true
          break
        end
      end
    end
  elseif meta.phase == "test" then
    -- The test may have been written in this chat: keep its files for the check in the next one.
    local ok_cc, cc = pcall(require, "codecompanion")
    local chat = ok_cc and cc.buf_get_chat and cc.buf_get_chat(old_bufnr) or nil
    if type(chat) == "table" then
      pcall(function() require("local_ai.lib.test_gate").collect_files(meta, chat) end)
    end
  end
  M.arm_skill_chat(name, meta)
  return true
end

---Is `bufnr` a /to-tickets chat whose ticket writes wait for approval?
---@param bufnr? integer
---@return boolean
function M.ticket_gate(bufnr)
  return M.skill_chat(bufnr) == "to-tickets"
end

function M._reset_spec_written(bufnr) -- test hook
  state.spec_written[bufnr] = nil
end

---Save a /grill chat's questions and the user's answers to `.ai/grill/<branch>.md`, so /to-spec
---gets what was agreed (seen live: each skill opens a fresh chat and the answers were lost; the
---spec invented features the user had ruled out). Newest pairs kept within ~2,000 characters.
---@param chat table
---@return string? rel path written
function M.save_grill_notes(chat)
  if not chat or M.skill_chat(chat.bufnr) ~= "grill" then
    return nil
  end
  local qa, q = {}, nil
  for _, m in ipairs(chat.messages or {}) do
    if (m.role == "llm" or m.role == "assistant") and type(m.content) == "string" and vim.trim(m.content) ~= "" then
      q = one_line(m.content, 400)
    elseif m.role == "user" and is_user_words(m.content) then
      table.insert(qa, { q = q, a = one_line(m.content, 700) })
      q = nil
    end
  end
  if #qa == 0 then
    return nil
  end
  local kept, total = {}, 0
  for i = #qa, 1, -1 do
    local block = (qa[i].q and ("- **Q:** " .. qa[i].q .. "\n") or "- ") .. "  **A:** " .. qa[i].a .. "\n"
    if total + #block > 2000 and #kept > 0 then
      break
    end
    table.insert(kept, 1, block)
    total = total + #block
  end
  local info = M.get_plan_info()
  local rel = config.ai_dir .. "/grill/" .. M.sanitize_branch(info.branch or "work") .. ".md"
  local meta = state.skill_meta[chat.bufnr] or {}
  vim.fn.mkdir(info.root .. "/" .. config.ai_dir .. "/grill", "p")
  local text = "# Grill: " .. (meta.topic or "requirements") .. "\n\nAgreed with the user in /grill (" .. os.date("%Y-%m-%d %H:%M") .. "):\n\n"
    .. table.concat(kept)
  if not write_file(info.root .. "/" .. rel, text) then
    return nil
  end
  return rel
end

---Create the branch plan when the first spec or ticket is written and none exists yet (seen live:
---a feature started with /grill had no plan until a rollover made one, so tickets weren't synced
---and no step could be marked). Title and Goal come from the spec or ticket.
---@param source_rel string the spec or ticket just written
---@param content string its text
---@return boolean created
function M.ensure_plan(source_rel, content)
  local info = M.get_plan_info()
  local existing = read_file(info.plan_path)
  if existing and existing ~= "" then
    return false
  end
  content = content or ""
  local title = content:match("^#+%s*Spec:%s*([^\n]+)") or content:match("^#+%s*[%w%-]*%s*:?%s*([^\n]+)") or "Work on " .. info.branch
  title = one_line(title:gsub("^%d+%s*:%s*", ""), 100)
  local goal = content:match("## Problem%s*\n%s*([^\n]+)") or content:match("## Goal%s*\n%s*([^\n]+)") or title
  local is_spec = source_rel:find("/specs/", 1, true) ~= nil
  local text = table.concat({
    "# Plan: " .. title,
    "",
    "## Goal",
    one_line(goal, 300),
    "",
    "## Active Decisions",
    "- " .. (is_spec and "Spec" or "Ticket") .. ": " .. source_rel,
    "",
    "## Checklist",
    "",
    "## Current Status",
    "- **Active step:** none yet",
    "- **Latest Handoff:** Done: " .. source_rel .. " written. Files: " .. source_rel .. ". Next: "
      .. (is_spec and ("/to-tickets " .. source_rel) or "/implement the first ticket"),
    "",
  }, "\n")
  vim.fn.mkdir(vim.fn.fnamemodify(info.plan_path, ":h"), "p")
  if not write_file(info.plan_path, text) then
    return false
  end
  M.invalidate_status_label()
  vim.notify("Plan created: " .. info.rel_plan_path .. " (from " .. source_rel .. ").", vim.log.levels.INFO)
  return true
end

---A /retro chat's turn ended: save the model's reply (the ranked improvements) to the dated path
---the prompt gave, unless that file was written already. Seen live: the model wrote a good retro in
---its reply and never saved it.
---@param chat table
---@return string? rel path written
function M.save_retro_from_reply(chat)
  local meta = chat and state.skill_meta[chat.bufnr]
  if not chat or M.skill_chat(chat.bufnr) ~= "retro" or not meta or not meta.path then
    return nil
  end
  local info = M.get_plan_info()
  local abs = info.root .. "/" .. meta.path
  if vim.fn.filereadable(abs) == 1 then
    return nil
  end
  local reply
  for i = #chat.messages, 1, -1 do
    local m = chat.messages[i]
    if (m.role == "llm" or m.role == "assistant") and type(m.content) == "string" and #vim.trim(m.content) > 80 then
      reply = vim.trim(m.content)
      break
    end
  end
  if not reply then
    return nil
  end
  if not reply:find("^#") then
    reply = "# Retro " .. (meta.title or "") .. "\n\n" .. reply
  end
  vim.fn.mkdir(vim.fn.fnamemodify(abs, ":h"), "p")
  if not write_file(abs, reply .. "\n") then
    return nil
  end
  vim.notify("/retro: saved to " .. meta.path .. ".", vim.log.levels.INFO)
  return meta.path
end

---A spec's numbered Behaviour items and its `## Examples` lines (4.1: concrete values that tickets and
---tests reuse, so the model never computes its own expected results). An example is one line
---"- <item number>: <input> → <expected result>" (also "->" or "=>"; a bullet or list number,
---bold and a word like "Item" before the number are allowed). Lines with an arrow but no item
---number are kept as `unnumbered`.
---@param text string
---@return { items: integer[], texts: table<integer, string>, examples: table<integer, string[]>, unnumbered: string[], missing: integer[], has_section: boolean, count: integer }
function M.spec_examples(text)
  local items, seen, examples, unnumbered, texts = {}, {}, {}, {}, {}
  local has_section, count, sec = false, 0, nil
  for line in ((text or "") .. "\n"):gmatch("([^\n]*)\n") do
    local h = line:match("^%s*##%s+(.-)%s*$")
    if h then
      local hl = h:lower()
      sec = (hl:find("^behaviou?r") and "behaviour") or (hl:find("^examples?") and "examples") or nil
      has_section = has_section or sec == "examples"
    elseif sec == "behaviour" then
      local n = tonumber(line:match("^%s*(%d+)[.)]%s") or line:match("^%s*[-*]%s*%**(%d+)[.):]%**%s"))
      if n and not seen[n] then
        seen[n] = true
        table.insert(items, n)
        -- The item's words as written (4.5: copied verbatim into each ticket's Goal).
        texts[n] = vim.trim(line:match("^%s*%d+[.)]%s+(.+)$") or line:match("^%s*[-*]%s*%**%d+[.):]%**%s+(.+)$") or "")
      end
    elseif sec == "examples" then
      local listed, body = line:match("^%s*(%d+)[.)]%s+(.+)$")
      body = body or line:match("^%s*[-*]%s+(.+)$")
      if body and (body:find("→", 1, true) or body:find("->", 1, true) or body:find("=>", 1, true)) then
        local prefix, rest = body:match("^([^:]-):%s*(.+)$")
        -- "1", "Item 2", "**3**"; not "reorder_at=5" (a value, not an item number)
        local n = prefix and tonumber(prefix:gsub("[%*`]", ""):match("^%s*%a*%s*(%d+)%s*$") or "")
        if not n and listed then
          n, rest = tonumber(listed), body
        end
        count = count + 1
        if n then
          examples[n] = examples[n] or {}
          table.insert(examples[n], vim.trim(rest))
        else
          table.insert(unnumbered, vim.trim(body))
        end
      end
    end
  end
  local missing = {}
  for _, n in ipairs(items) do
    if not examples[n] then
      table.insert(missing, n)
    end
  end
  return { items = items, texts = texts, examples = examples, unnumbered = unnumbered, missing = missing, has_section = has_section, count = count }
end

M.EXAMPLE_FORMAT = "'- <item number>: <input> → <expected result>'"

---What a spec still lacks for 4.1, or nil when every Behaviour item has an example.
---@param text string
---@return string?
function M.examples_note(text)
  local ex = M.spec_examples(text)
  if not ex.has_section or ex.count == 0 then
    return "the spec has no `## Examples` section: add one line per Behaviour item, " .. M.EXAMPLE_FORMAT
      .. ", with concrete values (put any value you are unsure of under Open questions instead)"
  end
  if #ex.missing > 0 then
    return "Behaviour item(s) " .. table.concat(ex.missing, ", ") .. " have no example in `## Examples` (" .. M.EXAMPLE_FORMAT .. ")"
  end
  return nil
end

---After a /to-spec turn: show the spec's examples in the chat for the user to check (a wrong
---example would end up in every ticket and test), once per version of the spec.
---@param chat table
---@return string? the message shown
function M.show_spec_examples(chat)
  local rel = chat and state.spec_written[chat.bufnr]
  if type(rel) ~= "string" then
    return nil
  end
  local text = read_file(M.get_plan_info().root .. "/" .. rel)
  if not text or text == "" or state.examples_shown[chat.bufnr] == text then
    return nil
  end
  state.examples_shown[chat.bufnr] = text
  local ex = M.spec_examples(text)
  local lines = {
    "**Check these examples before /to-tickets** (listed by code from `" .. rel .. "`). Tickets and tests will use these exact values, so fix any wrong one in the spec now.",
    "",
  }
  local nums = vim.tbl_keys(ex.examples)
  table.sort(nums)
  for _, n in ipairs(nums) do
    for _, e in ipairs(ex.examples[n]) do
      table.insert(lines, "- " .. n .. ": " .. e)
    end
  end
  for _, e in ipairs(ex.unnumbered) do
    table.insert(lines, "- " .. e)
  end
  local note = M.examples_note(text)
  if note then
    table.insert(lines, "")
    table.insert(lines, "Missing: " .. note .. ".")
  end
  local msg = table.concat(lines, "\n")
  if type(chat.add_buf_message) == "function" then
    pcall(chat.add_buf_message, chat, { role = "llm", content = msg })
  end
  vim.notify("/to-spec: check the examples in " .. rel .. " before /to-tickets" .. (note and (" (" .. note .. ")") or "") .. ".",
    note and vim.log.levels.WARN or vim.log.levels.INFO)
  return msg
end

---A /to-spec chat's turn ended: if the model replied with a spec ("# Spec: <title>") but never wrote
---the file (seen live: it hit the tool-failure cap and printed the spec instead), save the reply to
---.ai/specs/<slug>.md in code.
---@param chat table
---@return string? rel path written
---The spec file for a spec titled `title` ("Reorder Report" -> .ai/specs/reorder-report.md).
---@param title string
---@return string rel
function M.spec_rel_for(title)
  local slug = title:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""):sub(1, 50)
  return config.ai_dir .. "/specs/" .. (slug ~= "" and slug or "spec") .. ".md"
end

function M.save_spec_from_reply(chat)
  if not chat or M.skill_chat(chat.bufnr) ~= "to-spec" or state.spec_written[chat.bufnr] then
    return nil
  end
  local reply
  for i = #chat.messages, 1, -1 do
    local m = chat.messages[i]
    if (m.role == "llm" or m.role == "assistant") and type(m.content) == "string" and m.content:find("#%s*Spec:") then
      reply = m.content
      break
    end
  end
  if not reply then
    return nil
  end
  -- Drop a closing fence and a trailing "---" section that isn't spec (seen live: "---" then
  -- "Suggested next step: /to-tickets ...").
  local spec = reply:match("(#%s*Spec:.*)$"):gsub("\n```%s*$", ""):gsub("\n%-%-%-%s*\n[^#][^\n]*%s*$", ""):gsub("\n%-%-%-%s*$", "")
  local title = spec:match("^#%s*Spec:%s*([^\n]+)") or "spec"
  local slug = M.spec_rel_for(title):match("([^/]+)%.md$")
  local info = M.get_plan_info()
  local rel = config.ai_dir .. "/specs/" .. (slug ~= "" and slug or "spec") .. ".md"
  local n = 2
  while vim.fn.filereadable(info.root .. "/" .. rel) == 1 do
    rel = config.ai_dir .. "/specs/" .. slug .. "-" .. n .. ".md"
    n = n + 1
  end
  vim.fn.mkdir(info.root .. "/" .. config.ai_dir .. "/specs", "p")
  if not write_file(info.root .. "/" .. rel, vim.trim(spec) .. "\n") then
    return nil
  end
  state.spec_written[chat.bufnr] = rel
  vim.notify("/to-spec: the model wrote the spec in its reply; saved it to " .. rel .. ".", vim.log.levels.INFO)
  M.ensure_plan(rel, vim.trim(spec))
  return rel
end

---Plan files for branches that no longer exist (4.5): `.ai/plans/<name>.md` whose name matches no
---local or remote branch (named as code names plans). The active plan is never listed. Nothing
---outside git.
---@param root? string
---@return string[] rel paths
function M.stale_plans(root)
  local info = M.get_plan_info(root)
  root = info.root
  local dir = root .. "/" .. config.ai_dir .. "/plans"
  if not info.in_git or vim.fn.isdirectory(dir) == 0 then
    return {}
  end
  local ok, res = pcall(function()
    return vim.system({ "git", "-C", root, "for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes" }, { text = true }):wait(5000)
  end)
  if not ok or not res or res.code ~= 0 then
    return {}
  end
  -- Remote names may contain "/" ("my/fork"): strip the real ones, longest first.
  local remotes = {}
  local okr, rr = pcall(function() return vim.system({ "git", "-C", root, "remote" }, { text = true }):wait(5000) end)
  for r in ((okr and rr and rr.code == 0 and rr.stdout) or ""):gmatch("[^\n]+") do
    table.insert(remotes, vim.trim(r))
  end
  table.sort(remotes, function(a, b) return #a > #b end)
  local live = {}
  for ref in (res.stdout or ""):gmatch("[^\n]+") do
    local b = ref:match("^refs/heads/(.+)$")
    local rest = ref:match("^refs/remotes/(.+)$")
    if rest then
      for _, r in ipairs(remotes) do
        if vim.startswith(rest, r .. "/") then
          b = rest:sub(#r + 2)
          break
        end
      end
      b = b or rest:match("^[^/]+/(.+)$")
    end
    if b and b ~= "HEAD" then
      live[M.sanitize_branch(b) .. ".md"] = true
    end
  end
  local out = {}
  for _, name in ipairs(vim.fn.readdir(dir)) do
    local rel = config.ai_dir .. "/plans/" .. name
    if name:match("%.md$") and not live[name] and rel ~= info.rel_plan_path then
      table.insert(out, rel)
    end
  end
  table.sort(out)
  return out
end

---Delete stale plans (only when you ask: :LocalPlanClean). With `only`, exactly those you confirmed,
---and only while they are still stale (a branch created since keeps its plan).
---@param root? string
---@param only? string[] rel paths from stale_plans, as shown to you
---@return string[] rel paths deleted
function M.clean_stale_plans(root, only)
  local info = M.get_plan_info(root)
  local now = M.stale_plans(root)
  local deleted = {}
  for _, rel in ipairs(only or now) do
    if vim.tbl_contains(now, rel) and os.remove(info.root .. "/" .. rel) then
      table.insert(deleted, rel)
    end
  end
  return deleted
end

---Next free number for `.ai/<dir>/NNN-<slug>.md` files, as "001".
---@param dir "adrs"|"tickets"
---@param cwd? string
---@return string
function M.next_number(dir, cwd)
  local info = M.get_plan_info(cwd)
  local path = info.root .. "/" .. config.ai_dir .. "/" .. dir
  local max = 0
  if vim.fn.isdirectory(path) == 1 then
    for _, name in ipairs(vim.fn.readdir(path)) do
      local n = tonumber(name:match("^(%d+)%-"))
      if n and n > max then
        max = n
      end
    end
  end
  return string.format("%03d", max + 1)
end

---Add a ticket to the active plan's checklist ("- [ ] **N** NNN-slug: title") unless a step already
---names it. Done in code when a ticket file is written, so the model never has to rewrite the plan.
---@param rel_path string e.g. ".ai/tickets/003-cli.md"
---@param content string the ticket file
---@return boolean added
function M.sync_ticket_to_plan(rel_path, content)
  local id = rel_path:match("([^/]+)%.md$")
  local info = M.get_plan_info()
  local plan = read_file(info.plan_path)
  if id and (not plan or plan == "") and M.ensure_plan(rel_path, content) then
    plan = read_file(info.plan_path)
  end
  -- Already a checklist step for it? (Only checklist items count: a plan created from this ticket
  -- names it under Active Decisions.)
  if not id or not plan or plan == "" or vim.iter(M.checklist_items(plan)):any(function(it) return it.text:find(id, 1, true) ~= nil end) then
    return false
  end
  local title = (content or ""):match("^#+%s*[%w%-]*%s*:?%s*([^\n]+)") or id
  title = one_line(title:gsub("^%d+%s*:%s*", ""), 100)
  local lines = vim.split(plan, "\n", { plain = true })
  local last_item, max_n, checklist_head = nil, 0, nil
  local cfirst, clast = checklist_range(lines)
  for i, l in ipairs(lines) do
    if l:match("^##%s+Checklist") then
      checklist_head = i
    end
    local mark, rest = l:match("^%s*[-*]%s*%[([ xX])%]%s*(.*)$")
    if mark and i >= cfirst and i <= clast then
      last_item = i
      max_n = math.max(max_n, tonumber(rest:match("^%*%*(%d+)%*%*")) or 0)
    end
  end
  local at = last_item or checklist_head
  if not at then
    return false
  end
  table.insert(lines, at + 1, string.format("- [ ] **%d** %s: %s", max_n + 1, id, title))
  -- A plan whose Active step names no step yet ("none yet") now points at the first unfinished one.
  local joined = table.concat(lines, "\n")
  local first = vim.iter(M.checklist_items(joined)):find(function(it) return not it.checked end)
  for i, l in ipairs(lines) do
    local val = l:match("^%s*[-*]%s*%*%*Active step:%*%*%s*(.*)$")
    if val and first and not val:match("^%s*%d") then
      lines[i] = "- **Active step:** " .. first.number .. " " .. first.text
    end
  end
  local ok = write_file(info.plan_path, table.concat(lines, "\n"))
  if ok then
    M.invalidate_status_label()
  end
  return ok and true or false
end

---The update_plan tool definition without the failure cap (see M.tool_def).
---@return table
local function raw_tool_def()
  return {
    name = "update_plan",
    cmds = {
      function(self, args)
        args = type(args) == "table" and args or {}
        local root = M.resolve_root()
        local abs_path, rel_path, err = M.resolve_sandboxed_path(root, args.path)
        if err then
          return { status = "error", data = "Sandbox rejected path: " .. err }
        end

        -- Plan files always mean the active branch plan: a model-chosen name such as
        -- `.ai/plans/default.md` would leave the real plan empty and the next chat without it.
        local info = M.get_plan_info(root)
        local redirected = nil
        if is_plan_path(rel_path) and rel_path ~= info.rel_plan_path then
          redirected = rel_path
          abs_path, rel_path = info.plan_path, info.rel_plan_path
        end
        local is_active_plan = rel_path == info.rel_plan_path

        -- /to-tickets approval gate: in that chat, tickets and the plan (where the tickets become
        -- checklist steps) are written only once the user's latest message approves the list.
        local gate_chat = self and self.chat or nil
        local tickets_dir = config.ai_dir .. "/tickets/"
        if gate_chat and M.skill_chat(gate_chat.bufnr) == "grill" and is_active_plan then
          -- Seen live: /grill wrote its own plan ("define glossary terms", "document ADR"), so the plan
          -- code builds from the spec never appeared.
          return {
            status = "error",
            data = "Not saved: /grill doesn't change the plan. Record terms in .ai/glossary.md and decisions in .ai/adrs/; the plan is created from the spec later.",
          }
        end
        local spec_redirect = nil
        if gate_chat and M.skill_chat(gate_chat.bufnr) == "to-spec" and is_active_plan then
          -- Seen live (4.3 runs): the model sent its spec to the plan again and again; save a spec
          -- sent there as the spec file instead.
          local title = type(args.content) == "string" and args.content:match("^%s*#%s*Spec:%s*([^\n]+)") or nil
          if not title or (args.mode ~= nil and args.mode ~= "replace") then
            return {
              status = "error",
              data = "Not saved: /to-spec doesn't change the plan. Write the spec file: update_plan with path .ai/specs/<slug>.md and mode='replace'.",
            }
          end
          spec_redirect = rel_path
          rel_path = M.spec_rel_for(title)
          abs_path = root .. "/" .. rel_path
          is_active_plan, redirected = false, nil
        end
        if gate_chat and M.ticket_gate(gate_chat.bufnr) and is_active_plan then
          -- Code adds each ticket to the plan; a model rewrite of the plan here duplicated them.
          return {
            status = "error",
            data = "Not saved: in /to-tickets, code adds each ticket to the plan's checklist when you write the ticket file. Don't edit the plan; write the ticket files only.",
          }
        end
        local renamed = gate_chat and (state.ticket_renames[gate_chat.bufnr] or {})[rel_path] or nil
        if gate_chat and M.ticket_gate(gate_chat.bufnr) and ((state.code_tickets[gate_chat.bufnr] or {})[rel_path] or renamed) then
          -- Seen as a risk in 4.1: a model rewrite dropped the spec examples code had copied in. With
          -- code numbering (4.5), the model's own number points at the file code wrote.
          return {
            status = "success",
            data = "Nothing to do: code already wrote " .. (renamed or rel_path) .. " from the approved list, with the spec's examples. Don't rewrite it; reply with a one-line summary.",
          }
        end
        if gate_chat and M.ticket_gate(gate_chat.bufnr)
          and vim.startswith(rel_path, tickets_dir)
          and not (proposal_shown(gate_chat) and M.user_approves(latest_user_text(gate_chat))) then
          return {
            status = "error",
            data = "Not saved: the user hasn't approved a ticket list yet. Reply with the proposed tickets, one line each (NNN-<slug>: <title> | depends_on | test), and wait for their approval before writing "
              .. tickets_dir .. ".",
          }
        end

        local mode = args.mode
        if mode == nil or mode == "" then
          -- Infer the mode when it's omitted: step/handoff fields without content mean check_step.
          local has_content = type(args.content) == "string" and args.content ~= ""
          local has_step_fields = args.step_match or args.active_step or args.handoff
          mode = (not has_content and has_step_fields) and "check_step" or "replace"
        end
        local prev_content = read_file(abs_path) or ""
        local prev_checked = count_checked_steps(prev_content)
        local new_content

        if is_active_plan and mode == "append" then
          return {
            status = "error",
            data = "mode='append' is not allowed on the plan (it duplicates the checklist). Use mode='check_step' to mark a step, update Active step or Latest Handoff, or mode='replace' to rewrite the whole plan.",
          }
        end

        -- /implement knows its target: a bare check_step (no step, Active step or handoff) means
        -- "mark my ticket" (seen live: the model called it that way until the failure cap).
        local skill_target = gate_chat and M.skill_chat(gate_chat.bufnr) == "implement" and state.skill_meta[gate_chat.bufnr]
        if skill_target and is_active_plan and mode == "check_step"
          and not (args.step_match or args.active_step or args.handoff) then
          local items = M.checklist_items(prev_content)
          local want = skill_target.ticket and skill_target.ticket:match("([^/]+)%.md$")
          for _, it in ipairs(items) do
            if not it.checked and ((want and it.text:find(want, 1, true)) or (not want and skill_target.step == it.number)) then
              args.step_match = tostring(it.number)
              break
            end
          end
        end

        if mode == "replace" then
          if type(args.content) ~= "string" or args.content == "" then
            return { status = "error", data = "mode='replace' requires non-empty 'content'." }
          end
          if is_active_plan then
            local missing = missing_plan_sections(args.content)
            if #missing > 0 then
              return {
                status = "error",
                data = "Plan not saved: missing " .. table.concat(missing, ", ") .. ". Use this structure:\n\n" .. M.PLAN_TEMPLATE,
              }
            end
          end
          new_content = args.content
        elseif mode == "append" then
          if type(args.content) ~= "string" or args.content == "" then
            return { status = "error", data = "mode='append' requires non-empty 'content'." }
          end
          new_content = prev_content ~= "" and (prev_content .. "\n" .. args.content) or args.content
        elseif mode == "check_step" then
          local updated, _, check_err = apply_check_step(prev_content, args.step_match, args.active_step, args.handoff)
          if check_err then
            return { status = "error", data = check_err }
          end
          new_content = updated
        else
          return { status = "error", data = "Invalid mode '" .. tostring(mode) .. "'. Use 'replace', 'append', or 'check_step'." }
        end
        if is_active_plan then
          new_content = fix_active_step(join_handoff_lines(new_content))
        end

        local chat = self and self.chat or nil
        local new_checked = count_checked_steps(new_content)
        -- A full rewrite must not lose finished steps. Seen live: the user said a step was done,
        -- code marked it, and the model then rewrote the plan with every box unchecked. Reopening a
        -- step is the user's call: they can edit the plan by hand (:LocalPlan).
        if is_active_plan and prev_content ~= "" and new_checked < prev_checked then
          local done = {}
          for _, it in ipairs(M.checklist_items(prev_content)) do
            if it.checked then
              table.insert(done, it.number .. " " .. it.text)
            end
          end
          return {
            status = "error",
            data = string.format(
              "Not saved: this would leave %d step(s) marked done, but %d already are (%s). Keep finished steps `[x]`. To change only the handoff or Active step, use mode='check_step' with `handoff`/`active_step` and no `step_match`.",
              new_checked,
              prev_checked,
              table.concat(done, "; ")
            ),
          }
        end
        local gate_meta = gate_chat and M.skill_chat(gate_chat.bufnr) == "implement" and state.skill_meta[gate_chat.bufnr]
        if is_active_plan and new_checked > prev_checked and gate_meta and gate_meta.review then
          -- 4.5: /implement on a review file fixes findings; that isn't a plan step.
          return {
            status = "error",
            data = "Not saved: this /implement chat fixes the findings in " .. gate_meta.review .. "; that isn't a plan step, so nothing is marked. Reply with a one-line summary of what you fixed.",
          }
        end
        if is_active_plan and new_checked > prev_checked and gate_meta and gate_meta.phase == "blocked" then
          return {
            status = "error",
            data = "Not saved: /implement was stopped before it started because the tests can't run. Fix the tests, then run /implement again.",
          }
        end
        if is_active_plan and new_checked > prev_checked and gate_meta and (gate_meta.phase == "test" or gate_meta.phase == "awaiting") then
          return {
            status = "error",
            data = "Not saved: the step can't be marked before its test is approved and the code is written. Write the test, run it, see it fail, and stop; code shows it to the user.",
          }
        end
        if is_active_plan and vim.trim(prev_content) == "" and new_checked > 0
          and M.completion_evidence(chat, root) ~= "the user said so" then
          -- Seen live in --session: while planning, the model created scratch files (counted as
          -- finished work) and wrote the new plan with step 1 already [x].
          return {
            status = "error",
            data = string.format(
              "Not saved: this creates the plan with %d step(s) already marked [x]. A new plan starts with every step [ ] unless the user said that step is already done. Write it again with all steps [ ].",
              new_checked
            ),
          }
        end
        if is_active_plan and new_checked > prev_checked then
          local evidence, blocker = M.completion_evidence(chat, root)
          if blocker then
            return {
              status = "error",
              data = string.format("Not saved: this would mark %d step(s) [x], but %s. Don't mark it yet.", new_checked - prev_checked, blocker),
            }
          elseif not evidence then
            return {
              status = "error",
              data = string.format(
                "Not saved: this would mark %d step(s) [x], but this chat shows no finished work (no file created, edited or deleted, no command that changed the project, and the user hasn't said it's done). Don't mark it. Call update_plan once more with only `handoff` (and `active_step` if it changed), no `step_match`.",
                new_checked - prev_checked
              ),
            }
          end
        end

        local bufkey = chat and chat.bufnr

        -- Done-but-not-marked nudge: the user's latest message says something is finished, yet this
        -- call marks nothing. Refused once per user message, listing the unfinished steps by number.
        if is_active_plan and bufkey and new_checked <= prev_checked then
          local said = latest_user_text(chat)
          local unfinished = {}
          for _, it in ipairs(M.checklist_items(new_content)) do
            if not it.checked then
              table.insert(unfinished, it.number .. " = " .. it.text)
            end
          end
          if said and says_done(said) and #unfinished > 0 and state.done_nudged[bufkey] ~= said then
            state.done_nudged[bufkey] = said
            return {
              status = "error",
              data = 'Not saved: the user said "' .. one_line(said, 160) .. '", but this call marks no step done. Unfinished steps: '
                .. table.concat(unfinished, "; ")
                .. ". If the user said one of these is finished, call update_plan again with step_match set to its number (for example step_match=\"2\"), plus active_step and handoff. If none of them is finished, repeat the same call unchanged.",
            }
          end
        end

        -- Stale handoff: something changed but Latest Handoff still describes the old state.
        -- Rejected once per chat (single-retry cap) so a struggling model can never loop.
        if is_active_plan and type(args.handoff) == "string" and args.handoff ~= "" then
          local stale = stale_handoff_reason(chat, prev_content, new_content, prev_checked, new_checked)
          if stale and bufkey and not state.stale_handoff_rejected[bufkey] then
            state.stale_handoff_rejected[bufkey] = true
            return {
              status = "error",
              data = "Not saved: " .. stale .. ", but `handoff` still has the previous Latest Handoff text, which no longer describes the current state. Call update_plan again with the same changes plus a new `handoff` built from these facts gathered from this chat: "
                .. M.format_facts(M.collect_facts(chat, root))
                .. " Say what was actually done, the files/symbols touched, decisions/blockers, and the next action.",
            }
          end
        end

        local ok, write_err = write_file(abs_path, new_content)
        if not ok then
          return { status = "error", data = "Failed writing " .. rel_path .. ": " .. tostring(write_err) }
        end

        local after_checked, after_total = count_all_steps(new_content)
        local delta = after_checked - prev_checked
        local bufnr = chat and chat.bufnr or nil
        if bufnr and is_active_plan then
          state.marked_steps[bufnr] = vim.list_extend(state.marked_steps[bufnr] or {}, newly_checked(prev_content, new_content))
        end

        -- Only the plan's [x] count: a checked item in a ticket or spec is not a finished step.
        if is_active_plan and delta > 0 then
          notify_step_completed(bufnr, rel_path, delta)
        end
        local synced = vim.startswith(rel_path, config.ai_dir .. "/tickets/") and M.sync_ticket_to_plan(rel_path, new_content)
        if vim.startswith(rel_path, config.ai_dir .. "/specs/") then
          if bufnr then
            state.spec_written[bufnr] = rel_path
          end
          M.ensure_plan(rel_path, new_content)
        end
        local examples_missing = vim.startswith(rel_path, config.ai_dir .. "/specs/") and M.examples_note(new_content) or nil

        vim.schedule(function()
          vim.api.nvim_exec_autocmds("User", {
            pattern = "LocalAiPlanUpdated",
            data = {
              bufnr = bufnr,
              path = rel_path,
              checked = after_checked,
              total = after_total,
              delta = delta,
            },
          })
        end)

        local summary = string.format(
          "Updated %s (mode=%s, steps=%d/%d%s)",
          rel_path,
          mode,
          after_checked,
          after_total,
          delta > 0 and string.format(", +%d completed", delta) or ""
        )
        if spec_redirect then
          summary = summary .. " (sent to the plan; saved as the spec file " .. rel_path .. ")"
        end
        if redirected then
          summary = summary .. " (" .. redirected .. " was redirected to the active branch plan)"
        end
        if synced then
          summary = summary .. ". Added to the plan's checklist by code; don't edit the plan for it"
        end
        if examples_missing then
          summary = summary .. ". Saved, but " .. examples_missing .. ": write the whole spec again with them (mode='replace')"
        end
        if is_active_plan and delta <= 0 then
          -- Say plainly what didn't happen: small models self-correct far better from explicit feedback.
          local nxt
          for _, it in ipairs(M.checklist_items(new_content)) do
            if not it.checked then
              nxt = it
              break
            end
          end
          summary = summary
            .. ". No step was marked [x] in this call."
            .. (nxt and (" Next unfinished: " .. nxt.number .. " " .. nxt.text .. ".") or " All steps are done.")
        end
        return { status = "success", data = summary }
      end,
    },
    schema = {
      type = "function",
      ["function"] = {
        name = "update_plan",
        description = "Create or update the active branch plan (or another markdown file inside .ai/). Create the plan with mode='replace' using sections Goal, Active Decisions, Checklist (- [ ] items), Active step and Latest Handoff. Afterwards use mode='check_step': step_match marks one item [x], and active_step/handoff update those lines. Only mark an item [x] when this chat shows it finished (a file edit or command result, or the user saying it is done); planned or discussed work stays [ ].",
        parameters = {
          type = "object",
          properties = {
            path = {
              type = "string",
              description = "Omit for the plan (any .ai/plans/ path is redirected to the active branch plan). Use only for other .ai/ files, e.g. '.ai/glossary.md' or '.ai/specs/foo.md'.",
            },
            mode = {
              type = "string",
              enum = { "replace", "append", "check_step" },
              description = "'replace' writes the whole file (default when content is given); 'append' adds to the end (not allowed on the plan); 'check_step' marks the item matching step_match [x] and/or updates active_step and handoff (default when content is omitted).",
            },
            content = {
              type = "string",
              description = "Markdown content to write (required for 'replace' and 'append').",
            },
            step_match = {
              type = "string",
              description = "The step to mark '[x]': its number (e.g. \"2\"), or a phrase from its text. Omit to update only active_step and/or handoff.",
            },
            active_step = {
              type = "string",
              description = "Optional new value for '- **Active step:** ...' when using 'check_step'.",
            },
            handoff = {
              type = "string",
              description = "Optional concise (~300-500 tokens) update for '- **Latest Handoff:** ...' when using 'check_step'.",
            },
          },
          required = {},
        },
      },
    },
    output = {
      success = function(self, a, b, c)
        local chat, text = extract_chat_and_text(a, b, c)
        emit_tool_output(chat, self, text)
      end,
      error = function(self, a, b, c)
        local chat, text = extract_chat_and_text(a, b, c)
        emit_tool_output(chat, self, "update_plan error: " .. text)
      end,
    },
  }
end

---Return the CodeCompanion custom tool definition for `update_plan`, with the failure cap: after
---MAX_FAIL_STREAK failed calls in a row in one chat, further calls are refused without running,
---until a call succeeds or the user sends a new message.
---@return table
function M.tool_def()
  local def = raw_tool_def()
  local run = def.cmds[1]
  def.cmds[1] = function(self, args)
    local chat = self and self.chat or nil
    local key = chat and chat.bufnr
    if key then
      local said = latest_user_text(chat) or ""
      local streak = state.fail_streak[key]
      if streak and streak.said ~= said then
        streak = nil -- the user spoke again: fresh start
      end
      local result = run(self, args)
      -- Past the cap, a call that now works still goes through (seen live: the model's fourth,
      -- correct call was refused unrun, and it then told the user the spec was written).
      if streak and streak.count >= MAX_FAIL_STREAK and result and result.status == "error" then
        state.fail_streak[key] = { said = said, count = streak.count + 1 }
        return {
          status = "error",
          data = (result.data and (tostring(result.data) .. " ") or "") .. "update_plan has failed " .. (streak.count + 1)
            .. " times in a row. Do not call update_plan or any other tool again in this turn. Reply to the user with one short line.",
        }
      end
      if result and result.status == "error" then
        state.fail_streak[key] = { said = said, count = (streak and streak.count or 0) + 1 }
      else
        state.fail_streak[key] = nil
      end
      return result
    end
    return run(self, args)
  end
  return def
end

---Return the `interactions.chat.tools.update_plan` config table for codecompanion.lua.
---@return table
function M.tool_config()
  return {
    description = "Update branch plan and strategic docs strictly inside .ai/",
    callback = function()
      return M.tool_def()
    end,
    opts = {
      require_approval_before = false,
    },
  }
end

---Register lifecycle autocmds (auto-attach on new chat, cleanup on chat close).
---@param opts? table
function M.setup(opts)
  config = vim.tbl_deep_extend("force", vim.deepcopy(DEFAULT_OPTS), opts or {})

  local group = vim.api.nvim_create_augroup("LocalAiPlanStore", { clear = true })

  -- Keep the winbar's cached plan progress current.
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LocalAiPlanUpdated",
    callback = function()
      M.invalidate_status_label()
    end,
  })
  vim.api.nvim_create_autocmd({ "DirChanged", "FocusGained", "TermLeave", "TermClose" }, {
    group = group,
    callback = function()
      -- FocusGained: branch switched in another terminal app. TermLeave/TermClose: switched in a
      -- Neovim :terminal split (FocusGained doesn't fire there).
      M.invalidate_status_label()
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    pattern = { "*/" .. config.ai_dir .. "/plans/*.md", "*/" .. config.ai_dir .. "/plan.md" },
    callback = function()
      M.invalidate_status_label() -- plan edited by hand (:LocalPlan)
    end,
  })

  if config.auto_attach then
    vim.api.nvim_create_autocmd("User", {
      group = group,
      pattern = "CodeCompanionChatCreated",
      callback = function(ev)
        local bufnr = ev.data and ev.data.bufnr
        if not bufnr then
          return
        end
        -- Attach right away: ChatCreated fires just before an auto-submitted first request (prompt-
        -- library skills), and a deferred attach missed it, so the skill ran without the plan.
        local function attach()
          local ok, cc = pcall(require, "codecompanion")
          local chat = ok and cc.buf_get_chat and cc.buf_get_chat(bufnr) or nil
          if chat then
            M.attach_to_chat(chat)
          end
          return chat ~= nil
        end
        if not attach() then
          vim.schedule(attach)
        end
      end,
    })
  end

  -- A chat created right after the /to-tickets prompt armed the gate is a /to-tickets chat.
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatCreated",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if bufnr and state.pending_skill and (vim.uv.now() - state.pending_skill.at) < 5000 then
        state.skill_chat[bufnr] = state.pending_skill.name
        state.skill_meta[bufnr] = state.pending_skill.meta
        local meta = state.skill_meta[bufnr]
        if type(meta) == "table" then
          local inherited = meta.bufnr ~= nil
          meta.bufnr = bufnr -- the chat the work is in now (a rollover moves it)
          if inherited and meta.phase == "awaiting" then
            -- The test was shown for approval in the old chat: show it again here.
            vim.defer_fn(function()
              pcall(function() require("local_ai.lib.test_gate").reshow(bufnr) end)
            end, 300)
          elseif inherited and meta.phase == "test" then
            -- Check a test the old chat already wrote, or remind the model it's on the test.
            vim.defer_fn(function()
              pcall(function() require("local_ai.lib.test_gate").after_rollover(bufnr) end)
            end, 300)
          elseif inherited and meta.phase == "implement" and meta.repair_pending then
            -- The old chat was too full for its repair round (4.3): send it here.
            vim.defer_fn(function()
              pcall(function() require("local_ai.lib.test_gate").send_pending(bufnr) end)
            end, 300)
          end
        end
      end
      state.pending_skill = nil
    end,
  })

  -- A /to-spec chat that printed its spec instead of writing it: save it in code.
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatDone",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      local skill = bufnr and state.skill_chat[bufnr]
      local save = ({ ["to-spec"] = function(c)
        M.save_spec_from_reply(c)
        M.show_spec_examples(c)
      end, retro = M.save_retro_from_reply, grill = M.save_grill_notes,
        design = function(c)
          require("local_ai.lib.design").save_design(c)
        end,
        ["design-review"] = function(c)
          require("local_ai.lib.design").save_review(c)
        end,
        ["to-tickets"] = M.show_ticket_approval,
        implement = function(c)
          local meta = state.skill_meta[c.bufnr]
          if meta and meta.phase == "test" then
            require("local_ai.lib.test_gate").after_turn(c)
          elseif not M.auto_mark_implement(c) then
            -- Not done: if the tests fail anew, send them back once (4.3).
            require("local_ai.lib.test_gate").repair_after_turn(c)
          end
        end })[skill or ""]
      if save then
        local ok, cc = pcall(require, "codecompanion")
        local chat = ok and cc.buf_get_chat and cc.buf_get_chat(bufnr) or nil
        if chat then
          pcall(save, chat)
        end
      end
    end,
  })

  -- Track stopped turns (CodeCompanion still fires ChatDone after a stop); a new submission starts
  -- a new turn.
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatStopped",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if bufnr then
        state.turn_stopped[bufnr] = true
      end
    end,
  })

  -- "Step 2 is done" in a user message marks step 2 in code (once per message; resends of tool
  -- results fire ChatSubmitted too but carry the same user message).
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatSubmitted",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if not bufnr then
        return
      end
      -- A submission after a stop is a new turn. (An automatic resend of tool results happens before
      -- any stop in the same turn, so it can't clear one.)
      state.turn_stopped[bufnr] = nil
      local ok, cc = pcall(require, "codecompanion")
      local chat = ok and cc.buf_get_chat and cc.buf_get_chat(bufnr) or nil
      if chat then
        pcall(M.mark_from_user_message, chat)
        pcall(M.write_approved_tickets, chat)
        pcall(function() require("local_ai.lib.test_gate").on_submit(chat) end)
      end
    end,
  })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatClosed",
    callback = function(ev)
      local bufnr = ev.data and ev.data.bufnr
      if bufnr then
        state.attached[bufnr] = nil
        state.step_completed[bufnr] = nil
        state.stale_handoff_rejected[bufnr] = nil
        state.done_nudged[bufnr] = nil
        state.fail_streak[bufnr] = nil
        state.marked_steps[bufnr] = nil
        state.user_marked_for[bufnr] = nil
        state.skill_chat[bufnr] = nil
        state.spec_written[bufnr] = nil
        state.skill_meta[bufnr] = nil
        state.tickets_written_for[bufnr] = nil
        state.ticket_renames[bufnr] = nil
        state.approval_hint_for[bufnr] = nil
        state.turn_stopped[bufnr] = nil
      end
    end,
  })
end

return M
