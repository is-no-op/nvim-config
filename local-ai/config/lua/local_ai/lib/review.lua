-- /review: two isolated review passes as direct requests (lib/llm_request.lua), not chat turns.
--   Pass 1: the diff against coding standards (.ai/standards.md, else a short built-in list).
--   Pass 2: the diff against the spec (named, else the Active step's ticket, else the latest spec);
--           skipped when there is no spec.
-- Code gathers the diff, runs the passes one after the other (one model at a time), writes
-- .ai/reviews/<id>-standards.md and <id>-spec.md, and opens a read-only chat seeded with both so you
-- can discuss the findings (fixing them is /implement's job). Nothing is sent to the model in that
-- chat until you ask something.

local M = {}

M.DIFF_CHARS = 24000 -- ~7k tokens of diff per pass; the rest is listed by name
M.DOC_CHARS = 5000 -- standards / spec / ticket text per pass
M.PASS_TIMEOUT_MS = 180000
M.MAX_REPLY_TOKENS = 1000

M.DEFAULT_STANDARDS = table.concat({
  "- Correctness: the change does what it claims; empty input, missing values and errors are handled.",
  "- Tests: new behaviour has tests; no test was weakened or edited just to make it pass.",
  "- Errors: failures are reported, not swallowed.",
  "- Clarity: names say what things do; no dead code, debug prints or scratch files left behind.",
  "- Scope: nothing unrelated to the task.",
  "- Security: no secrets in code; no shell or SQL built from unchecked input.",
}, "\n")

local running = false

local function ps()
  return require("local_ai.lib.plan_store")
end

local function read(path)
  local f = path and io.open(path, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function clip(s, max, what)
  if s and #s > max then
    return s:sub(1, max) .. "\n[... " .. what .. " truncated]"
  end
  return s
end

local function git(root, args)
  local cmd = { "git", "-C", root }
  vim.list_extend(cmd, args)
  local ok, res = pcall(function()
    return vim.system(cmd, { text = true }):wait(15000)
  end)
  if not ok or not res or res.code ~= 0 then
    return nil
  end
  return res.stdout or ""
end

---The diff to review: uncommitted changes (tracked, plus new untracked files) or, when there are
---none, the branch against its base (origin/HEAD, origin/main, origin/master, main, master).
---`.ai/` is left out. Capped at M.DIFF_CHARS on whole-file boundaries.
---@param root string
---@return { text: string, source: string, files: string[], omitted: string[] }
function M.collect_diff(root)
  local exclude = { "--", ".", ":(exclude).ai" }
  local parts, source = {}, nil
  local tracked = git(root, vim.list_extend({ "diff", "HEAD", "--no-color" }, exclude)) or ""
  local untracked = git(root, vim.list_extend({ "ls-files", "--others", "--exclude-standard" }, exclude)) or ""
  if vim.trim(tracked) ~= "" or vim.trim(untracked) ~= "" then
    source = "uncommitted changes"
    if vim.trim(tracked) ~= "" then
      table.insert(parts, tracked)
    end
    for path in untracked:gmatch("[^\n]+") do
      local body = read(root .. "/" .. path) or ""
      if not body:find("%z") then -- skip binary files
        local lines = {}
        for l in (body .. (body:sub(-1) == "\n" and "" or "\n")):gmatch("([^\n]*)\n") do
          table.insert(lines, "+" .. l)
        end
        table.insert(parts, string.format("diff --git a/%s b/%s\nnew file\n--- /dev/null\n+++ b/%s\n%s\n", path, path, path, table.concat(lines, "\n")))
      end
    end
  else
    for _, base in ipairs({ "origin/HEAD", "origin/main", "origin/master", "main", "master" }) do
      local mb = git(root, { "merge-base", "HEAD", base })
      local head = git(root, { "rev-parse", "HEAD" })
      if mb and head and vim.trim(mb) ~= vim.trim(head) then
        local d = git(root, vim.list_extend({ "diff", "--no-color", vim.trim(mb) .. "...HEAD" }, exclude))
        if d and vim.trim(d) ~= "" then
          source = "this branch against " .. base
          table.insert(parts, d)
          break
        end
      end
    end
  end
  -- Split into per-file chunks, keep whole files up to the cap.
  local chunks = {}
  for _, part in ipairs(parts) do
    local start = 1
    while true do
      local s = part:find("diff %-%-git ", start)
      if not s then
        break
      end
      local nxt = part:find("\ndiff %-%-git ", s + 1)
      table.insert(chunks, part:sub(s, nxt and nxt or #part))
      if not nxt then
        break
      end
      start = nxt + 1
    end
  end
  local kept, files, omitted, total = {}, {}, {}, 0
  for _, c in ipairs(chunks) do
    local path = c:match("^diff %-%-git a/(%S+)") or "?"
    if total + #c <= M.DIFF_CHARS or #kept == 0 then
      table.insert(kept, #c > M.DIFF_CHARS and clip(c, M.DIFF_CHARS, "file diff") or c)
      table.insert(files, path)
      total = total + math.min(#c, M.DIFF_CHARS)
    else
      table.insert(omitted, path)
    end
  end
  return { text = table.concat(kept, "\n"), source = source or "no changes", files = files, omitted = omitted }
end

---The spec (and ticket) to check against: the named file, else the Active step's ticket plus the
---latest spec, else the latest spec.
---@param root string
---@param target? string a path under the project, e.g. ".ai/specs/greet.md" or ".ai/tickets/003-x.md"
---@return { label: string, text: string }?
function M.find_spec(root, target)
  local docs, labels = {}, {}
  local function add(rel)
    local body = read(root .. "/" .. rel)
    if body and body ~= "" then
      table.insert(docs, "### " .. rel .. "\n" .. clip(body, M.DOC_CHARS, rel))
      table.insert(labels, rel)
    end
  end
  target = target and vim.trim(target) or ""
  if target ~= "" then
    add(target)
  else
    local st = ps().repo_state()
    local active = st.active or ""
    for _, t in ipairs(st.tickets) do
      if active:find((t:gsub("%.md$", "")), 1, true) then
        add(".ai/tickets/" .. t)
        break
      end
    end
    if #st.specs > 0 then
      add(".ai/specs/" .. st.specs[#st.specs])
    end
  end
  if #docs == 0 then
    return nil
  end
  return { label = table.concat(labels, " + "), text = table.concat(docs, "\n\n") }
end

local SYSTEM = "You are a careful code reviewer. Review ONLY the diff given. Report real problems; no praise, "
  .. "no restating the diff, no style nits a formatter would fix."
-- Both passes: a diff shows only the changed lines, so a model reading a hunk "sees" an import or
-- symbol without the rest of the file and reports it as unused or missing (live false positives).
local EVIDENCE = "Only report problems the diff itself shows. Don't report unused or missing imports, symbols "
  .. "or callers unless the whole file is in the diff, and don't speculate about inputs the code never receives."
M.MAX_FINDINGS = 8 -- code keeps the most severe ones; the model is asked for at most 6
local FORMAT = table.concat({
  "List at most 6 findings, most serious first, one per line:",
  "- [high|medium|low] <file>:<line> - <problem> -> <fix>",
  "If there are none, reply exactly: No findings.",
}, "\n")

local function diff_block(diff)
  local s = "Diff (" .. diff.source .. "):\n```diff\n" .. diff.text .. "\n```"
  if #diff.omitted > 0 then
    s = s .. "\n(Not shown, over the size limit: " .. table.concat(diff.omitted, ", ") .. ")"
  end
  return s
end

---Keep the review readable whatever the model returns: finding lines sorted by severity (high,
---medium, low; the model's order within a level), at most M.MAX_FINDINGS, with a count of the rest.
---Seen live: a spec pass listed 17 findings with the one real violation buried at medium.
---@param text string
---@return string
function M.tidy_findings(text)
  local rank = { high = 1, medium = 2, low = 3 }
  local items, other = {}, {}
  for line in (text or ""):gmatch("[^\n]+") do
    local sev = line:lower():match("%f[%a](high)%f[%A]") or line:lower():match("%f[%a](medium)%f[%A]") or line:lower():match("%f[%a](low)%f[%A]")
    if line:match("^%s*[-*]") and sev then
      table.insert(items, { r = rank[sev], i = #items, line = vim.trim(line) })
    elseif vim.trim(line) ~= "" then
      table.insert(other, vim.trim(line))
    end
  end
  if #items == 0 then
    return vim.trim(text or "")
  end
  table.sort(items, function(a, b)
    if a.r ~= b.r then
      return a.r < b.r
    end
    return a.i < b.i
  end)
  local out = {}
  for i = 1, math.min(#items, M.MAX_FINDINGS) do
    table.insert(out, items[i].line)
  end
  if #items > M.MAX_FINDINGS then
    table.insert(out, string.format("(%d lower-priority finding(s) not shown)", #items - M.MAX_FINDINGS))
  end
  return table.concat(out, "\n")
end

---Turn the spec pass's verdict lines into findings: "met" dropped; "wrong" and "out-of-scope" high,
---"missing" medium. Returns nil when the reply has no verdict lines (then tidy_findings is used).
---@param text string
---@return string? findings, table counts
function M.spec_verdicts(text)
  local counts = { met = 0, missing = 0, wrong = 0, ["out-of-scope"] = 0 }
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local verdict, item, evidence = line:match("^%s*[-*]?%s*%**%[?([%a%-]+)%]?%**%s*|%s*([^|]+)|?%s*(.*)$")
    verdict = verdict and verdict:lower()
    if verdict and counts[verdict] ~= nil then
      counts[verdict] = counts[verdict] + 1
      if verdict ~= "met" then
        local sev = verdict == "missing" and "medium" or "high"
        table.insert(out, { sev = sev, line = string.format("- [%s] %s: %s%s", sev, vim.trim(item), verdict,
          vim.trim(evidence or "") ~= "" and (" (" .. vim.trim(evidence) .. ")") or "") })
      end
    end
  end
  local total = counts.met + counts.missing + counts.wrong + counts["out-of-scope"]
  if total == 0 then
    return nil, counts
  end
  table.sort(out, function(a, b) return (a.sev == "high" and 1 or 2) < (b.sev == "high" and 1 or 2) end)
  local lines = vim.tbl_map(function(o) return o.line end, out)
  table.insert(lines, string.format("(%d of %d spec items met)", counts.met, counts.met + counts.missing + counts.wrong))
  if #out == 0 then
    return "No findings. " .. lines[#lines], counts
  end
  return table.concat(lines, "\n"), counts
end

---The findings to show for a pass: the spec pass's verdicts when it gave them, else the tidied list.
function M.findings_for(kind, body)
  if kind == "spec" then
    local v = M.spec_verdicts(body)
    if v then
      return v
    end
  end
  return M.tidy_findings(body)
end

---Messages for each pass.
function M.pass_messages(kind, diff, doc)
  local user
  if kind == "standards" then
    user = "Standards (" .. doc.label .. "):\n" .. doc.text .. "\n\n" .. diff_block(diff) .. "\n\n" .. EVIDENCE .. "\n" .. FORMAT
  else
    -- Structured: a verdict per requirement (an open question invited speculation: 17 findings, the
    -- real violation buried). Code drops "met" lines and turns the rest into findings.
    user = "Spec (" .. doc.label .. "):\n" .. doc.text .. "\n\n" .. diff_block(diff) .. "\n\n"
      .. "For EACH numbered behaviour or acceptance item in the spec, write one line:\n"
      .. "- <met|missing|wrong> | <item number and a few words> | <evidence: file:line in the diff, or 'not in the diff'>\n"
      .. "Then, only if the diff does something the spec lists as out of scope, one line per case:\n"
      .. "- out-of-scope | <what> | <file:line>\n"
      .. "Nothing else: no other findings, no robustness the spec doesn't ask for. " .. EVIDENCE
  end
  return { { role = "system", content = SYSTEM }, { role = "user", content = user } }
end

---Run /review. opts.target: a spec or ticket path (optional); opts.url/opts.model override the
---server (tests); opts.open_chat=false skips the follow-up chat; opts.on_done(result) is called at
---the end with { id, files, skipped, error }.
---@param opts? table
---@return boolean started
function M.run(opts)
  opts = opts or {}
  if running then
    vim.notify("Review: one is already running.", vim.log.levels.WARN)
    return false
  end
  local info = ps().get_plan_info()
  local root = info.root
  local diff = M.collect_diff(root)
  if diff.text == "" then
    vim.notify("Review: nothing to review (no uncommitted changes and no commits on this branch beyond its base).", vim.log.levels.WARN)
    if opts.on_done then
      opts.on_done({ error = "nothing to review" })
    end
    return false
  end
  local std_path = root .. "/.ai/standards.md"
  local std_text = read(std_path)
  local standards = std_text and std_text ~= "" and { label = ".ai/standards.md", text = clip(std_text, M.DOC_CHARS, "standards") }
    or { label = "built-in", text = M.DEFAULT_STANDARDS }
  local spec = M.find_spec(root, opts.target)
  local url, model = opts.url, opts.model
  if not url then
    url, model = require("local_ai.lib.llm_request").endpoint(nil)
  end
  local id = os.date("%Y%m%d-%H%M%S")
  local dir = root .. "/.ai/reviews"
  local result = { id = id, files = {}, skipped = {}, findings = {} }
  running = true

  local function header(kind, doc)
    return string.format("# Review %s: %s\n\nDiff: %s (%d file(s): %s%s)\n%s: %s\n\n", id, kind, diff.source, #diff.files,
      table.concat(diff.files, ", "), #diff.omitted > 0 and ("; not shown: " .. table.concat(diff.omitted, ", ")) or "",
      kind == "standards" and "Standards" or "Spec", doc.label)
  end
  local function write(kind, doc, body, usage)
    vim.fn.mkdir(dir, "p")
    local rel = ".ai/reviews/" .. id .. "-" .. kind .. ".md"
    local f = io.open(root .. "/" .. rel, "w")
    if f then
      local size = usage and usage.prompt_tokens and string.format("Prompt: %d tokens\n\n", usage.prompt_tokens) or ""
      f:write(header(kind, doc) .. size .. M.findings_for(kind, body) .. "\n")
      f:close()
      table.insert(result.files, rel)
    end
    result.findings[kind] = M.findings_for(kind, body)
    result.prompt_tokens = result.prompt_tokens or {}
    result.prompt_tokens[kind] = usage and usage.prompt_tokens or nil
  end
  local function finish()
    running = false
    local msg = "Review " .. id .. " written: " .. (#result.files > 0 and table.concat(result.files, ", ") or "nothing")
    if #result.skipped > 0 then
      msg = msg .. " (" .. table.concat(result.skipped, "; ") .. ")"
    end
    vim.notify(msg, result.error and vim.log.levels.WARN or vim.log.levels.INFO)
    if opts.open_chat ~= false and #result.files > 0 then
      -- The prefix marks this message as code speaking, not the user (plan_store.is_user_words).
      local parts = { ps().REVIEW_RESULTS_PREFIX, "Reviewed " .. diff.source .. " (" .. table.concat(diff.files, ", ") .. ")." }
      for _, kind in ipairs({ "standards", "spec" }) do
        if result.findings[kind] then
          table.insert(parts, "\n## " .. (kind == "standards" and "Standards pass" or "Spec pass") .. " (.ai/reviews/" .. id .. "-" .. kind .. ".md)\n" .. result.findings[kind])
        end
      end
      for _, s in ipairs(result.skipped) do
        table.insert(parts, "\n" .. s .. ".")
      end
      table.insert(parts, "\nAsk about any finding, or name the ones to fix; fixing them is /implement's job.")
      -- Shown in the chat (display only) and given to the model as hidden context, so the input box
      -- stays free for your question (an unsent user message would sit in the input box instead).
      pcall(function()
        local text = table.concat(parts, "\n")
        local chat = require("codecompanion").chat({ auto_submit = false })
        chat:add_message({ role = "system", content = text }, { visible = false, tag = "local_ai_review" })
        chat:add_buf_message({ role = "llm", content = text })
        result.chat = chat
      end)
    end
    if opts.on_done then
      opts.on_done(result)
    end
  end
  local function pass(kind, doc, n, total, nxt)
    vim.notify(string.format("Review: pass %d/%d (%s) on %d file(s)…", n, total, kind, #diff.files), vim.log.levels.INFO)
    require("local_ai.lib.llm_request").send({
      url = url,
      model = model,
      messages = M.pass_messages(kind, diff, doc),
      max_tokens = M.MAX_REPLY_TOKENS,
      timeout_ms = M.PASS_TIMEOUT_MS,
    }, function(text, err, usage)
      if text then
        write(kind, doc, text, usage)
      else
        result.error = err
        table.insert(result.skipped, kind .. " pass failed: " .. tostring(err))
      end
      nxt()
    end)
  end

  local total = spec and 2 or 1
  if not spec then
    table.insert(result.skipped, "spec pass skipped: no spec found (name one: /review .ai/specs/<file>.md)")
  end
  pass("standards", standards, 1, total, function()
    if spec then
      pass("spec", spec, 2, total, finish)
    else
      finish()
    end
  end)
  return true
end

return M
