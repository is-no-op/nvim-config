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
M.TEST_TIMEOUT_MS = 60000 -- the test run before the passes (4.4)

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
  local parts, source, skipped = {}, nil, {}
  local tracked = git(root, vim.list_extend({ "diff", "HEAD", "--no-color" }, exclude)) or ""
  -- -z: raw paths (git quotes unusual names, e.g. "caf\303\251.log", which hid their extension).
  local untracked = git(root, vim.list_extend({ "ls-files", "-z", "--others", "--exclude-standard" }, exclude)) or ""
  -- New files that are likely clutter are left out (and listed) before choosing what to review, so a
  -- stray log doesn't hide the branch's commits.
  local new_files = {}
  for path in untracked:gmatch("[^%z]+") do
    local why = M.clutter(path, root)
    local lst = vim.uv.fs_lstat(root .. "/" .. path)
    -- A symlink is its target path (as git stores it), not the file it points at.
    local body = not why and (lst and lst.type == "link" and ((vim.uv.fs_readlink(root .. "/" .. path) or "") .. "\n")
      or read(root .. "/" .. path) or "") or ""
    if not why and body:find("%z") then
      why = "binary"
    end
    if why then
      table.insert(skipped, path .. " (" .. why .. ")")
    else
      table.insert(new_files, { path = path, body = body })
    end
  end
  if vim.trim(tracked) ~= "" or #new_files > 0 then
    source = "uncommitted changes"
    if vim.trim(tracked) ~= "" then
      table.insert(parts, tracked)
    end
    for _, nf in ipairs(new_files) do
      local path, body = nf.path, nf.body
      local lines = {}
      for l in (body .. (body:sub(-1) == "\n" and "" or "\n")):gmatch("([^\n]*)\n") do
        table.insert(lines, "+" .. l)
      end
      table.insert(parts, string.format("diff --git a/%s b/%s\nnew file\n--- /dev/null\n+++ b/%s\n%s\n", path, path, path, table.concat(lines, "\n")))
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
    local path = c:match("^diff %-%-git a/.- b/([^\n]+)") or "?"
    if total + #c <= M.DIFF_CHARS or #kept == 0 then
      table.insert(kept, #c > M.DIFF_CHARS and clip(c, M.DIFF_CHARS, "file diff") or c)
      table.insert(files, path)
      total = total + math.min(#c, M.DIFF_CHARS)
    else
      table.insert(omitted, path)
    end
  end
  return { text = table.concat(kept, "\n"), source = source or "no changes", files = files, omitted = omitted, skipped = skipped }
end

M.UNTRACKED_MAX_BYTES = 100000 -- a new file bigger than this is likely data or output, not code
local CLUTTER_EXT = { log = "log", tmp = "temp file", swp = "editor swap file", swo = "editor swap file", pyc = "compiled",
  pyo = "compiled", o = "compiled", class = "compiled", orig = "merge leftover", rej = "patch leftover", bak = "backup" }
local CLUTTER_NAMES = { [".DS_Store"] = "system file", ["nohup.out"] = "log", [".coverage"] = "coverage data" }

---Is an untracked file likely clutter rather than work (4.5): logs, editor/merge leftovers, compiled
---files, or one over M.UNTRACKED_MAX_BYTES? Returns why, or nil. (Binary files are found by content.)
---@param path string
---@param root string
---@return string?
function M.clutter(path, root)
  local name = path:match("([^/]+)$") or path
  if CLUTTER_NAMES[name] then
    return CLUTTER_NAMES[name]
  end
  if name:find("~$") then
    return "backup"
  end
  local ext = name:match("%.([%w]+)$")
  if ext and CLUTTER_EXT[ext:lower()] then
    return CLUTTER_EXT[ext:lower()]
  end
  if path:find("__pycache__/", 1, true) then
    return "compiled"
  end
  -- lstat: a symlink is a short path in the diff, whatever it points at.
  local st = vim.uv.fs_lstat(root .. "/" .. path)
  if st and st.type == "file" and st.size > M.UNTRACKED_MAX_BYTES then
    return string.format("%d KB", math.floor(st.size / 1024))
  end
  return nil
end

---The numbered items the spec pass checks one by one (4.4): the spec's `## Behaviour` items ("1".."n")
---and the ticket's `## Acceptance` bullets ("A1".."An"). Code lists them, so the model can't invent or
---repeat items (seen live: 26 verdicts for 6 items, one of them made up). Only top-level entries are
---items: an indented line (a wrapped line, a sub-item) belongs to the item above it. Any other heading
---ends the section; in Acceptance, an unindented other line ends the list too (4.1's "Examples from
---the spec" paragraph, whose bullets are the spec's examples, not acceptance items).
---@param docs { rel: string, text: string }[]
---@param scope? table<string, boolean> spec item numbers to keep (a ticket's "(items 2, 3)")
---@return { id: string, text: string }[]
function M.check_items(docs, scope)
  local items = {}
  local function clean(t)
    return vim.trim((t:gsub("%*%*", ""):gsub("%s+", " ")))
  end
  local function append(it, t)
    if it and #it.text < 240 then
      it.text = clean(it.text .. " " .. t)
    end
  end
  for _, d in ipairs(docs or {}) do
    local sec, base, last
    local acc = 0
    for line in ((d.text or "") .. "\n"):gmatch("([^\n]*)\n") do
      local ind = #(line:match("^(%s*)") or "")
      local blank = vim.trim(line) == ""
      if line:match("^%s*#") then
        local h = line:match("^%s*##%s+(.-)%s*$")
        local hl = h and h:lower() or ""
        sec = (hl:find("^behaviou?r") and "behaviour") or (hl:find("^acceptance") and "acceptance") or nil
        base, last = nil, nil
      elseif sec == "behaviour" and not blank then
        local n, rest = line:match("^%s*(%d+)[.)]%s+(.+)$")
        if not n then
          n, rest = line:match("^%s*[-*]%s*%**(%d+)[.):]%**%s+(.+)$")
        end
        if n and (base == nil or ind <= base) then
          base = base or ind
          if vim.iter(items):any(function(it) return it.id == n end) then
            last = nil
          else
            last = { id = n, text = clean(rest) }
            table.insert(items, last)
          end
        elseif last and ind > (base or 0) then
          append(last, line)
        end
      elseif sec == "acceptance" and not blank then
        local rest = line:match("^%s*[-*]%s+(.+)$") or line:match("^%s*%d+[.)]%s+(.+)$")
        if rest and (base == nil or ind <= base) then
          base = base or ind
          rest = rest:gsub("^%[[ xX]%]%s*", "")
          acc = acc + 1
          last = { id = "A" .. acc, text = clean(rest) }
          table.insert(items, last)
        elseif last and ind > (base or 0) then
          append(last, (line:gsub("^%s*[-*]%s+", "")))
        else
          sec, last = nil, nil
        end
      end
    end
  end
  if scope then
    items = vim.tbl_filter(function(it) return it.id:find("^A") ~= nil or scope[it.id] == true end, items)
  end
  return items
end

---A ticket's spec line: "spec: .ai/specs/x.md (items 2, 3)" (also "Spec:", backticks, "./").
---@param body? string
---@return string? rel, table<string, boolean>? scope
function M.linked_spec(body)
  for line in ((body or "") .. "\n"):gmatch("([^\n]*)\n") do
    local rest = line:match("^%s*[-*]?%s*[Ss]pec:%s*(.+)$")
    if rest then
      local path = rest:gsub("[`'\"]", ""):match("(%.?/?%.ai/specs/[^%s%)]+%.md)")
      if path then
        path = path:gsub("^%./", "")
        if path:find("..", 1, true) then
          return nil
        end
        local scope
        local nums = rest:match("%(%s*[Ii]tems?%s+([%d,%s]+)%)")
        if nums then
          scope = {}
          for n in nums:gmatch("%d+") do
            scope[n] = true
          end
        end
        return path, scope
      end
    end
  end
  return nil
end

---The spec (and ticket) to check against: the named file (a ticket brings the spec it names, and only
---the spec items it covers), else the Active step's ticket plus the latest spec, else the latest spec.
---@param root string
---@param target? string a path under the project, e.g. ".ai/specs/greet.md" or ".ai/tickets/003-x.md"
---@return { label: string, text: string, docs: { rel: string, text: string }[], items: { id: string, text: string }[] }?
function M.find_spec(root, target)
  local docs, labels, raw = {}, {}, {}
  local function add(rel)
    if vim.tbl_contains(labels, rel) then
      return nil
    end
    local body = read(root .. "/" .. rel)
    if body and body ~= "" then
      table.insert(docs, "### " .. rel .. "\n" .. clip(body, M.DOC_CHARS, rel))
      table.insert(labels, rel)
      table.insert(raw, { rel = rel, text = body })
      return body
    end
  end
  local scope
  target = target and vim.trim(target) or ""
  if target ~= "" then
    local body = add(target)
    local linked, sc = M.linked_spec(body)
    if linked then
      add(linked)
      scope = sc
    end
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
  -- Spec items first, then the ticket's acceptance list.
  local ordered = {}
  for _, d in ipairs(raw) do
    if d.rel:find("^%.ai/specs/") then
      table.insert(ordered, d)
    end
  end
  for _, d in ipairs(raw) do
    if not d.rel:find("^%.ai/specs/") then
      table.insert(ordered, d)
    end
  end
  return { label = table.concat(labels, " + "), text = table.concat(docs, "\n\n"), docs = raw, items = M.check_items(ordered, scope) }
end

-- ---- quotes checked by code (4.4) ----

local function squash(t)
  return vim.trim((t or ""):gsub("%s+", " "))
end

local SEP = "\1" -- between files and hunks: a quote can't span them

---The diff as evidence: the lines the code has now (added and unchanged context; no headers),
---prefix stripped, whitespace squashed, files and hunks separated by SEP. Removed lines only with
---opts.removed: a standards finding may be about a deletion ("this deletes low_stock()"), but a
---deleted line never proves a spec item is met.
---@param diff_text string
---@param opts? { removed?: boolean }
---@return string
function M.diff_body(diff_text, opts)
  opts = opts or {}
  local out = {}
  for line in ((diff_text or "") .. "\n"):gmatch("([^\n]*)\n") do
    if line:find("^diff %-%-git ") or line:find("^@@") then
      table.insert(out, SEP)
    elseif line:find("^%+%+%+ [ab]/") or line:find("^%+%+%+ /dev/null") or line:find("^%-%-%- [ab]/") or line:find("^%-%-%- /dev/null")
      or line:find("^index ") or line:find("^new file") or line:find("^deleted file mode") or line:find("^old mode ")
      or line:find("^new mode ") or line:find("^similarity index ") or line:find("^rename from ") or line:find("^rename to ")
      or line:find("^Binary files ") or line:find("^\\ No newline") then
      -- a header line, not code
    elseif line:sub(1, 1) == "-" then
      if opts.removed then
        table.insert(out, squash(line:sub(2)))
      end
    else
      table.insert(out, squash((line:gsub("^[+ ]", "", 1))))
    end
  end
  return "\n" .. table.concat(out, "\n") .. "\n"
end

M.MIN_QUOTE = 6 -- a shorter quote ("x", "pass") matches almost anything

---Prepared text to look quotes up in, squashed once (a reply can have dozens of quotes).
---@param text string diff_body, or spec/ticket text
---@param loose? boolean ignore ` and ** (spec/ticket text)
---@return { sq: string, loose: boolean }
function M.evidence(text, loose)
  local t = text or ""
  if loose then
    t = t:gsub("`", ""):gsub("%*%*", "")
  end
  return { sq = " " .. squash(t) .. " ", loose = loose == true }
end

local last_ev = { key = nil, loose = nil, ev = nil }
local function as_evidence(body, loose)
  if type(body) == "table" then
    return body
  end
  if last_ev.key ~= body or last_ev.loose ~= (loose == true) then
    last_ev = { key = body, loose = loose == true, ev = M.evidence(body, loose) }
  end
  return last_ev.ev
end

---Is `quote` really in the evidence? Whitespace is squashed (a quote may span lines, not files or
---hunks); for spec/ticket text, markdown emphasis and backticks are ignored too.
---@param quote string
---@param body string|table text, or M.evidence()
---@param loose? boolean
---@return boolean
function M.quote_in(quote, body, loose)
  local ev = as_evidence(body, loose)
  local q = squash(quote)
  if ev.loose then
    q = squash((q:gsub("`", ""):gsub("%*%*", "")))
  end
  if #q:gsub("%s", "") < M.MIN_QUOTE then
    return false
  end
  return ev.sq:find(q, 1, true) ~= nil
end

---A code quote must look like a line, not a lone name: an identifier the note mentions in backticks
---(`reorder_at`) is in the diff too, but proves nothing.
local function line_like(q)
  return q:find("[%s%(%)=:%[%]{},]") ~= nil
end

---The longest quote (between "" or ``; “” count as ") that `ok` accepts, opening where `opts` allows:
---  lead = true: only in the run of quote marks the text starts with (the quote field comes first);
---  before = n: only before position n.
---Code often contains quote marks or pipes itself, so every pair of marks is tried, longest first.
---@param s string
---@param ok fun(q: string): boolean
---@param opts? { lead?: boolean, before?: integer }
---@return string? quote, boolean had_quote, integer? stop position of the closing mark
function M.verified_quote(s, ok, opts)
  opts = opts or {}
  s = (s or ""):gsub("“", '"'):gsub("”", '"')
  local pos = {}
  for i = 1, #s do
    local ch = s:sub(i, i)
    if ch == '"' or ch == "`" then
      table.insert(pos, i)
      if #pos >= 40 then
        break
      end
    end
  end
  if #pos < 2 then
    return nil, false
  end
  local lead_end
  if opts.lead then
    local a, b = s:find("^%s*[\"`]+")
    if not a then
      return nil, true
    end
    lead_end = b
  end
  local pairs_ = {}
  for a = 1, #pos - 1 do
    local open = pos[a]
    if (not lead_end or open <= lead_end) and (not opts.before or open < opts.before) then
      for b = a + 1, #pos do
        if s:sub(open, open) == s:sub(pos[b], pos[b]) then
          table.insert(pairs_, { open, pos[b] })
        end
      end
    end
  end
  table.sort(pairs_, function(x, y) return (x[2] - x[1]) > (y[2] - y[1]) end)
  for _, pr in ipairs(pairs_) do
    local q = s:sub(pr[1] + 1, pr[2] - 1)
    if ok(q) then
      return q, true, pr[2]
    end
  end
  return nil, true
end

---What the model wrote after its quote: the note ("should exclude zero"), without leftover quote
---marks, pipes or brackets.
local function note_after(s, stop)
  if not stop then
    return ""
  end
  local rest = s:gsub("“", '"'):gsub("”", '"'):sub(stop + 1)
  -- Only the quote's own closing marks, then the field separator: the note may start with a backtick.
  rest = rest:gsub('^["`]+', ""):gsub("^%s*|", ""):gsub("[%s|]+$", "")
  rest = vim.trim(rest)
  if rest:match("^%(%s*%)$") or rest:match("^[%(%)%s]*$") then
    return ""
  end
  return vim.trim(rest)
end
M._note_after = note_after
M._line_like = line_like

local SYSTEM = "You are a careful code reviewer. Review ONLY the diff given. Report real problems; no praise, "
  .. "no restating the diff, no style nits a formatter would fix."
-- Both passes: a diff shows only the changed lines, so a model reading a hunk "sees" an import or
-- symbol without the rest of the file and reports it as unused or missing (live false positives).
local EVIDENCE = "Only report problems the diff itself shows. Don't report unused or missing imports, symbols "
  .. "or callers unless the whole file is in the diff, and don't speculate about inputs the code never receives."
M.MAX_FINDINGS = 8 -- code keeps the most severe ones; the model is asked for at most 6
local FORMAT = table.concat({
  "List at most 6 findings, most serious first, one per line:",
  '- [high|medium|low] <file>:<line> | "<the line, copied exactly from the diff>" | <problem> -> <fix>',
  "Code checks every quote against the diff and drops a finding whose quote isn't there.",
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

local function dropped_note(n, what)
  return n > 0 and string.format("(%d %s dropped by code: %s)", n, n == 1 and "line" or "lines", what) or nil
end

---Files the diff shows whole (new files): only there can a finding about imports or undefined names
---be judged from the diff.
---@param diff_text string
---@return table<string, boolean>
function M.whole_files(diff_text)
  local whole, cur = {}, nil
  for line in ((diff_text or "") .. "\n"):gmatch("([^\n]*)\n") do
    local f = line:match("^diff %-%-git a/.- b/(.+)$")
    if f then
      cur = f
    elseif cur and (line:find("^new file") or line:find("^@@ %-0,0 ")) then -- "new file" = untracked
      whole[cur] = true
    end
  end
  return whole
end

-- "x is not imported", "unused import", "undefined name": a hunk shows a few lines of a file, so
-- the model can't see its imports (seen live after the EVIDENCE rule: "`List` is not imported").
-- Checked in the finding's own words (not its quote), as whole words.
local function about_imports(text)
  local l = (text or ""):lower()
  return l:find("%f[%a]imports?%f[%A]") ~= nil or l:find("%f[%a]imported%f[%A]") ~= nil
    or l:find("not defined", 1, true) ~= nil or l:find("undefined name", 1, true) ~= nil
    or l:find("undefined variable", 1, true) ~= nil or l:find("undefined symbol", 1, true) ~= nil
end

local function severity(line)
  local l = line:lower()
  return l:match("%f[%a](high)%f[%A]") or l:match("%f[%a](medium)%f[%A]") or l:match("%f[%a](low)%f[%A]")
end

---Standards findings (4.4): every line that names a severity is a finding, whatever its list marker,
---and is kept only when it quotes a line-like text from the diff, in its location or quote field (not
---in its problem or fix text); a finding about imports or undefined names only for a file the diff
---shows whole. Dropped findings are counted.
---@param text string the pass's reply
---@param body string|table M.diff_body(diff.text) or M.evidence() of it
---@param whole? table<string, boolean> M.whole_files(diff.text)
---@return string findings (tidied), integer dropped
function M.verify_findings(text, body, whole)
  local ev = as_evidence(body)
  local ok = function(c) return line_like(c) and M.quote_in(c, ev) end
  local kept, dropped, imports, cancelled = {}, 0, 0, 0
  for line in (text or ""):gmatch("[^\n]+") do
    local t = vim.trim(line)
    if severity(t) and not t:lower():find("^no findings") then
      -- The location and quote fields: up to the second "|", else up to " -> ".
      local pipes = {}
      for i in t:gmatch("()|") do
        table.insert(pipes, i)
      end
      local before = pipes[2] or t:find(" -> ", 1, true)
      local q, _, stop = M.verified_quote(t, ok, { before = before })
      local in_whole = false
      for f in pairs(whole or {}) do
        if t:find(f, 1, true) then
          in_whole = true
        end
      end
      local own = note_after(t, stop):lower()
      if not q then
        dropped = dropped + 1
      elseif about_imports(own) and not in_whole then
        imports = imports + 1
      elseif own:find("%f[%a]no issue") or own:find("%f[%a]no problem") then
        -- Seen live in two runs: "... (correct) -> No issue, but clarify the comment".
        cancelled = cancelled + 1
      else
        table.insert(kept, (t:gsub("^%d+[.)]%s+", "- "):gsub("^%*%*%[", "- **[")))
      end
    elseif t ~= "" and not t:match("^%s*[-*]") then
      table.insert(kept, t) -- "No findings." and the like
    end
  end
  local out = M.tidy_findings(table.concat(kept, "\n"))
  if out == "" then
    out = "No findings."
  end
  for _, note in ipairs({
    dropped_note(dropped, "no quoted diff line, or the quote isn't in the diff") or false,
    dropped_note(imports, "about imports or names defined outside the lines the diff shows") or false,
    dropped_note(cancelled, "the finding itself says there is no issue") or false,
  }) do
    if note then
      out = out .. "\n" .. note
    end
  end
  return out, dropped + imports + cancelled
end

local VERDICTS = { met = true, missing = true, wrong = true, ["out-of-scope"] = true }
local function verdict_of(field)
  local f = (field or ""):lower():gsub("[%*%[%]`]", "")
  if f:match("^%s*out of scope") then
    return "out-of-scope"
  end
  local w = f:match("^%s*([%a%-]+)")
  return w and VERDICTS[w] and w or nil
end
local function item_of(field)
  local f = (field or ""):gsub("[%*`#%[%]]", "")
  local id = f:match("^%s*[Ii]tem%s+([Aa]?%d+)") or f:match("^%s*([Aa]?%d+)%f[^%w]")
  return id and id:upper() or nil
end

---"<none>", "<no lines>", "n/a", or nothing at all: the model saying there is no out-of-scope case.
local function placeholder(field)
  local t = vim.trim(((field or ""):gsub("[\"`<>|%(%)%.]", " "):lower():gsub("%s+", " ")))
  return t == "" or t:match("^none") ~= nil or t:match("^no lines?") ~= nil or t == "n/a" or t:match("^nothing") ~= nil
end

---An item named by its words instead of its number (seen live: "Filter items | wrong | ..." for a
---spec whose items start with a bold title). The listed item whose text starts with those words, when
---exactly one does.
local function item_by_name(field, items)
  local function norm(t)
    return vim.trim(((t or ""):lower():gsub("[%*`#%[%]]", ""):gsub("[^%w%s]", " "):gsub("%s+", " ")))
  end
  local f = norm(field)
  if #f < 4 then
    return nil
  end
  local found
  for _, it in ipairs(items or {}) do
    local t = norm(it.text)
    if t:sub(1, #f) == f and (#t == #f or t:sub(#f + 1, #f + 1) == " ") then
      if found then
        return nil
      end
      found = it.id
    end
  end
  return found
end

---The spec pass's reply, one verdict per listed item, quotes checked by code (4.4):
---  met / wrong: the quote field (right after the verdict) must hold a line-like text from the diff;
---  missing: it must hold the spec's or ticket's own words. Only the quote field counts, not quotes
---  in the note. A line whose quote doesn't check out, for an item that isn't listed, or with a
---  verdict code can't read ("partially met") is dropped and counted; the first checked line per
---  item counts. Out-of-scope lines need a diff quote too.
---@param text string
---@param ctx { items: { id: string, text: string }[], body: string|table, docs: string|table }
---@return string findings, table stats
function M.spec_check(text, ctx)
  local listed, order = {}, {}
  for _, it in ipairs(ctx.items) do
    listed[it.id] = it
    table.insert(order, it.id)
  end
  local body_ev = as_evidence(ctx.body)
  local docs_ev = type(ctx.docs) == "table" and ctx.docs or M.evidence(ctx.docs or "", true)
  local decided, oos, oos_seen = {}, {}, {}
  local stats = { met = 0, wrong = 0, missing = 0, oos = 0, dropped = 0, unknown = 0 }
  local in_diff = function(c) return line_like(c) and M.quote_in(c, body_ev) end
  local in_docs = function(c) return M.quote_in(c, docs_ev) end
  for line in (text or ""):gmatch("[^\n]+") do
    local body = line:gsub("^%s*[-*]%s*", "")
    local f1, f2, rest = body:match("^([^|]*)|([^|]*)|?(.*)$")
    if f1 then
      local verdict, item, item_field = verdict_of(f2), item_of(f1), f1
      if not verdict and verdict_of(f1) then -- "verdict | item | quote" (the old order)
        verdict, item, item_field = verdict_of(f1), item_of(f2), f2
      end
      if verdict and verdict ~= "out-of-scope" and not item then
        item = item_by_name(item_field, ctx.items)
      end
      if verdict == "out-of-scope" then
        -- "out-of-scope | <quote> | <what>": the quote field is the one after the verdict.
        local field = verdict_of(f1) and (f2 .. "|" .. (rest or "")) or (rest or "")
        local q, _, stop = M.verified_quote(field, in_diff, { lead = true })
        local empty = placeholder(field)
        if q and not oos_seen[squash(q)] then
          oos_seen[squash(q)] = true
          table.insert(oos, { q = q, note = note_after(field, stop) })
        elseif not q and not empty then
          stats.dropped = stats.dropped + 1 -- "out-of-scope | <none>" is not a finding
        end
      elseif verdict then
        if not item or not listed[item] then
          stats.unknown = stats.unknown + 1
        elseif not decided[item] then
          local q, _, stop = M.verified_quote(rest or "", verdict == "missing" and in_docs or in_diff, { lead = true })
          if q then
            decided[item] = { verdict = verdict, q = q, note = note_after(rest or "", stop) }
          else
            stats.dropped = stats.dropped + 1
          end
        end
      elseif item_of(f1) or item_of(f2) then
        stats.dropped = stats.dropped + 1 -- an item line with a verdict code can't read
      end
    end
  end
  local out = {}
  local undecided = {}
  local function short(t)
    return #t > 90 and (t:sub(1, 87) .. "...") or t
  end
  for _, id in ipairs(order) do
    local d = decided[id]
    if not d then
      table.insert(undecided, id)
    else
      stats[d.verdict] = stats[d.verdict] + 1
      if d.verdict == "wrong" then
        table.insert(out, 1, string.format('- [high] %s. %s: wrong. The diff has "%s"%s', id, short(listed[id].text), squash(d.q),
          d.note ~= "" and (" (" .. d.note .. ")") or ""))
      elseif d.verdict == "missing" then
        table.insert(out, string.format('- [medium] %s. %s: missing. Spec/ticket: "%s"', id, short(listed[id].text), squash(d.q)))
      end
    end
  end
  for i = #oos, 1, -1 do
    stats.oos = stats.oos + 1
    table.insert(out, 1, string.format('- [high] out of scope: "%s"%s', squash(oos[i].q), oos[i].note ~= "" and (" (" .. oos[i].note .. ")") or ""))
  end
  local summary = { string.format("(%d of %d items met)", stats.met, #order) }
  if #undecided > 0 then
    table.insert(summary, "(no checked verdict for item(s) " .. table.concat(undecided, ", ") .. ")")
  end
  local n_drop = stats.dropped + stats.unknown
  table.insert(summary, dropped_note(n_drop, "a quote not found in the diff (or, for missing, the spec), an item that isn't listed, or a verdict code can't read"))
  if #out == 0 then
    return "No findings. " .. table.concat(summary, " "), stats
  end
  vim.list_extend(out, summary)
  return table.concat(out, "\n"), stats
end

---The findings to show for a pass. ctx (from M.run): { body, whole, items, docs }; without it (older
---callers) the old parsing is used.
function M.findings_for(kind, body, ctx)
  if ctx and kind == "standards" then
    return (M.verify_findings(body, ctx.with_removed or ctx.body, ctx.whole))
  end
  if kind == "spec" then
    if ctx and ctx.items and #ctx.items > 0 then
      return (M.spec_check(body, ctx))
    end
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
  elseif doc.items and #doc.items > 0 then
    -- 4.4: code lists the items and checks every quote (seen live: 26 verdicts for 6 items, one made
    -- up, "wrong" with "the spec is unclear" as its evidence).
    local items = {}
    for _, it in ipairs(doc.items) do
      table.insert(items, it.id .. ". " .. it.text)
    end
    user = "Spec (" .. doc.label .. "):\n" .. doc.text .. "\n\n"
      .. (doc.tests and ("Last test run: " .. doc.tests .. "\n\n") or "")
      .. diff_block(diff) .. "\n\n"
      .. "Check each item below against the diff. Write exactly one line per item, in this order:\n"
      .. table.concat(items, "\n") .. "\n\n"
      .. "Line format (copy quotes exactly):\n"
      .. '- <item number> | met | "<the line from the diff that does it>"\n'
      .. '- <item number> | wrong | "<the line from the diff that does it differently>" | <what the spec says instead>\n'
      .. '- <item number> | missing | "<the spec\'s or ticket\'s words for the item>"\n'
      .. "<item number> is the number or id from the list above (1, 2, A1).\n"
      .. 'Then, only if the diff does something the spec lists as out of scope: - out-of-scope | "<the line from the diff>" | <what>\n'
      .. "Code checks every quote and drops a line whose quote isn't in the diff (for missing: in the spec or ticket). "
      .. "Nothing else: no other findings, no robustness the spec doesn't ask for. " .. EVIDENCE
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
    vim.notify("Review: nothing to review (no uncommitted changes and no commits on this branch beyond its base)"
      .. (#(diff.skipped or {}) > 0 and ("; untracked files left out as likely clutter: " .. table.concat(diff.skipped, ", ")) or "") .. ".", vim.log.levels.WARN)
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
  -- 4.4: quotes are checked against the diff's code lines and the spec/ticket text.
  local ctx = { body = M.evidence(M.diff_body(diff.text)), with_removed = M.evidence(M.diff_body(diff.text, { removed = true })),
    whole = M.whole_files(diff.text), items = spec and spec.items or {} }
  ctx.docs = M.evidence(spec and table.concat(vim.tbl_map(function(d) return d.text end, spec.docs or {}), "\n") or "", true)
  local url, model = opts.url, opts.model
  if not url then
    url, model = require("local_ai.lib.llm_request").endpoint(nil)
  end
  local id = os.date("%Y%m%d-%H%M%S")
  local dir = root .. "/.ai/reviews"
  local result = { id = id, files = {}, skipped = {}, findings = {} }
  running = true

  local function header(kind, doc)
    return string.format("# Review %s: %s\n\nDiff: %s (%d file(s): %s%s%s)\n%s: %s\n%s\n", id, kind, diff.source, #diff.files,
      table.concat(diff.files, ", "), #diff.omitted > 0 and ("; not shown: " .. table.concat(diff.omitted, ", ")) or "",
      #(diff.skipped or {}) > 0 and ("; untracked files left out: " .. table.concat(diff.skipped, ", ")) or "",
      kind == "standards" and "Standards" or "Spec", doc.label, result.tests and ("Tests: " .. result.tests .. "\n") or "")
  end
  local function write(kind, doc, body, usage)
    local findings = M.findings_for(kind, body, ctx)
    vim.fn.mkdir(dir, "p")
    local rel = ".ai/reviews/" .. id .. "-" .. kind .. ".md"
    local f = io.open(root .. "/" .. rel, "w")
    if f then
      local size = usage and usage.prompt_tokens and string.format("Prompt: %d tokens\n\n", usage.prompt_tokens) or ""
      f:write(header(kind, doc) .. size .. findings .. "\n")
      f:close()
      table.insert(result.files, rel)
    end
    result.findings[kind] = findings
    result.raw = result.raw or {}
    result.raw[kind] = body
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
  if #(diff.skipped or {}) > 0 then
    table.insert(result.skipped, "untracked files left out as likely clutter: " .. table.concat(diff.skipped, ", "))
  end
  if not spec then
    table.insert(result.skipped, "spec pass skipped: no spec found (name one: /review .ai/specs/<file>.md)")
  end
  local function passes()
    pass("standards", standards, 1, total, function()
      if spec then
        spec.tests = result.tests
        pass("spec", spec, 2, total, finish)
      else
        finish()
      end
    end)
  end
  -- 4.4: the spec pass gets the last test result (your .ai/test-command, run now), so it knows which
  -- behaviour is proven and which isn't. No test command: the passes run without it.
  local test_cmd, refused = opts.test_cmd, nil
  if test_cmd == nil then
    test_cmd, refused = ps().test_command(root)
  end
  if not test_cmd or test_cmd == false then
    if refused then
      result.tests = "not run (" .. refused .. ")"
    end
    passes()
    return true
  end
  vim.notify("Review: running the tests (" .. test_cmd .. ")…", vim.log.levels.INFO)
  local ok_run = pcall(vim.system, { "sh", "-c", test_cmd }, { cwd = root, text = true, timeout = M.TEST_TIMEOUT_MS }, function(res)
    vim.schedule(function()
      -- Whatever happens while reading the run, the passes still run (and the lock is released).
      local ok_sum, summary = pcall(function()
        local sum = ps().summarize_test_run(test_cmd, res)
        local names = {}
        local set = ps()._test_failures_of((res.stdout or "") .. "\n" .. (res.stderr or ""))
        for name in pairs(set or {}) do
          table.insert(names, name)
        end
        table.sort(names)
        if #names > 0 then
          local shown = vim.list_slice(names, 1, 6)
          sum = sum .. "; failing: " .. table.concat(shown, ", ") .. (#names > 6 and (" and " .. (#names - 6) .. " more") or "")
        end
        return sum
      end)
      result.tests = ok_sum and summary or ("`" .. test_cmd .. "` ran, but its output couldn't be read")
      passes()
    end)
  end)
  if not ok_run then
    result.tests = "`" .. test_cmd .. "` could not be started"
    passes()
  end
  return true
end

return M
