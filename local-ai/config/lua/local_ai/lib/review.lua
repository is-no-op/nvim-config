-- /review: two isolated review passes as direct requests (lib/llm_request.lua), not chat turns.
--   Pass 1: the diff against coding standards (.ai/standards.md, else a short built-in list).
--   Pass 2: the diff against the spec (named, else the Active step's ticket, else the latest spec);
--           skipped when there is no spec.
-- Precision first: a standards finding must quote the diff line(s) it is about and name a failing
-- condition ("when <input or state> -> <wrong result>") and touch a changed line; code drops the rest
-- and counts them, then runs read-only, offline tools (terraform fmt/validate, tflint, conftest,
-- shellcheck) on the files the kept findings are about and tags each one confirmed / flagged / not
-- reproduced / not checkable. Shellcheck also runs on every changed shell file, and its warnings on
-- added lines no finding covers are reported as findings of their own (M.tool_findings).
-- Code gathers the diff, runs the passes one after the other (one model at a time), writes
-- .ai/reviews/<id>-standards.md and <id>-spec.md, and opens a read-only chat seeded with both so you
-- can discuss the findings (fixing them is /implement's job). Nothing is sent to the model in that
-- chat until you ask something.

local M = {}

-- Each pass is one request in the side slot (lib/slots.lua: SIDE_TOKENS = 20,480 of the shared KV
-- pool), so its prompt + reply must fit there: M.fit_pass sizes it by tokens (lib/tokens.lua) to
-- SIDE_TOKENS - SIDE_MARGIN_TOKENS - MAX_REPLY_TOKENS = 17,980 prompt tokens for instructions, docs and
-- diff together, as lib/tokens.lua estimates them (from what the text is made of, ~1.1x the real count).
-- The diff cut is sized by that estimate (a bisection on the byte cap), so a cut prompt fills the budget
-- (a 48,000-char diff + three 5,000-char docs: ~25,000 estimated, cut to just under 17,980). DIFF_CHARS
-- is only a first cut on whole files to bound memory; what fit_pass leaves out is listed in the report
-- and the chat.
M.DIFF_CHARS = 200000
M.DOC_CHARS = 5000 -- standards / spec / ticket text per pass, before fitting
M.DOC_FLOOR_CHARS = 1500 -- fitting cuts each doc down to this before it cuts any diff
M.SIDE_MARGIN_TOKENS = 1500 -- the estimate's error, and the chat template's tokens around messages
M.MSG_OVERHEAD_TOKENS = 8 -- role markers per message
M.FILL_MIN_CHARS = 2000 -- room left beside whole files/hunks that fit_diff fills with part of a hunk
-- A pass filled to the budget: ~18k prompt tokens at 100-160 tokens/s (this Mac's server log) is 2-3 min,
-- plus up to 1,000 reply tokens at 12-15 tokens/s; 180 s was too short for it.
M.PASS_TIMEOUT_MS = 360000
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
    -- At a line end when there is one in the second half (a cut line reads as a different line).
    local head = s:sub(1, max)
    local nl = head:match(".*()\n")
    return (nl and nl > max / 2 and head:sub(1, nl - 1) or head) .. "\n[... " .. what .. " truncated]"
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
---`.ai/` is left out. Whole files up to M.DIFF_CHARS (the first file even when bigger); M.fit_pass then sizes each pass by tokens.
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
  -- The first file is kept whole even when it is over the cap: M.fit_pass cuts it by hunks.
  local kept, files, omitted, omitted_lines, total = {}, {}, {}, 0, 0
  for _, c in ipairs(chunks) do
    local path = c:match("^diff %-%-git a/.- b/([^\n]+)") or "?"
    if total + #c <= M.DIFF_CHARS or #kept == 0 then
      table.insert(kept, c)
      table.insert(files, path)
      total = total + #c
    else
      table.insert(omitted, path)
      omitted_lines = omitted_lines + M.changed_lines(c)
    end
  end
  return { text = table.concat(kept, "\n"), source = source or "no changes", files = files, omitted = omitted,
    omitted_lines = omitted_lines, skipped = skipped }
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
  return { label = table.concat(labels, " + "), text = table.concat(docs, "\n\n"), parts = docs, docs = raw, items = M.check_items(ordered, scope) }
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

local function is_word(ch)
  return ch ~= "" and ch:find("[%w_]") ~= nil
end

---Where q occurs in s with no word glued on at either end ("count = 1" is not in "count = 10").
local function find_all(s, q, limit)
  local out, from = {}, 1
  local wa, wb = is_word(q:sub(1, 1)), is_word(q:sub(-1))
  while #out < (limit or 10) do
    local a = s:find(q, from, true)
    if not a then
      break
    end
    local b = a + #q - 1
    if not (wa and is_word(s:sub(a - 1, a - 1))) and not (wb and is_word(s:sub(b + 1, b + 1))) then
      table.insert(out, a)
    end
    from = a + 1
  end
  return out
end

---Ways a model copies a line that still mean that line, tried after the quote as written: escaped
---quote marks (`\"` inside an HCL string, written JSON-style) and the diff's own +/- marker at the
---start of each quoted line ("+  count = 2").
---@param q string
---@return string[]
function M.quote_variants(q)
  q = q or ""
  local out, seen = {}, {}
  local function add(v)
    if not seen[v] then
      seen[v] = true
      table.insert(out, v)
    end
  end
  add(q)
  if q:find("\\", 1, true) then
    add((q:gsub('\\(["`\\])', "%1")))
  end
  for i = 1, #out do
    local parts = vim.split(out[i], "\n", { plain = true })
    for j, l in ipairs(parts) do
      parts[j] = (l:gsub("^%s*[%+%-]", "", 1))
    end
    add(table.concat(parts, "\n"))
  end
  return out
end

---The quote as it matches the evidence (see M.quote_variants), or nil. Whitespace is squashed (a
---quote may span lines, not files or hunks), the match must not cut a word, and for spec/ticket text
---markdown emphasis and backticks are ignored.
---@param quote string
---@param body string|table text, or M.evidence()
---@param loose? boolean
---@return string?
function M.match_quote(quote, body, loose)
  local ev = as_evidence(body, loose)
  for _, v in ipairs(M.quote_variants(quote)) do
    local q = squash(v)
    if ev.loose then
      q = squash((q:gsub("`", ""):gsub("%*%*", "")))
    end
    if #q:gsub("%s", "") >= M.MIN_QUOTE and #find_all(ev.sq, q, 1) > 0 then
      return v
    end
  end
  return nil
end

---Is `quote` really in the evidence? (M.match_quote)
---@param quote string
---@param body string|table text, or M.evidence()
---@param loose? boolean
---@return boolean
function M.quote_in(quote, body, loose)
  return M.match_quote(quote, body, loose) ~= nil
end

---A code quote must look like a line, not a lone name: an identifier the note mentions in backticks
---(`reorder_at`) is in the diff too, but proves nothing.
local function line_like(q)
  return q:find("[%s%(%)=:%[%]{},]") ~= nil
end

---The longest quote (between "" or ``; “” count as ") that `ok` accepts (ok may return the form that
---matched, e.g. unescaped), opening where `opts` allows:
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
    local r = ok(q)
    if r then
      return type(r) == "string" and r or q, true, pr[2]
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

-- First words that make the part after "->" a fix ("-> guard it"), not a wrong result ("-> raises
-- TypeError"). Base forms only: "returns None" is a result, "return early" a fix.
local FIX_WORDS = {}
-- Only words that are clearly orders: "-> make fails" or "-> delete removes /" read as results.
for w in ([[fix guard use add remove rename replace change consider should must wrap validate handle
  refactor move avoid ensure quote initialize initialise pin restore clamp escape document clarify inline
  import define declare prefer switch revert extract simplify]]):gmatch("%a+") do
  FIX_WORDS[w] = true
end

---The failing condition in a finding's own words: "when <input or state> -> <wrong result>" (also
---"→", and "=>" when there is no other arrow). Both sides need words, and the result must not be a fix ("-> guard it", the old format).
---@param note string the text after the quote
---@return { trigger: string, result: string }?
function M.failing_condition(note)
  local n = (note or ""):gsub("→", "->")
  local a, b = n:find("%-+>")
  if not a then
    a, b = n:find("=>", 1, true)
  end
  if not a then
    return nil
  end
  local trigger, result = vim.trim(n:sub(1, a - 1)), vim.trim(n:sub(b + 1))
  local function words(s)
    return #(s:gsub("[^%a]", "")) >= 3
  end
  if not words(trigger) or not words(result) then
    return nil
  end
  local r = result:gsub("^[%s%*`\"'%(%[]+", "")
  local first, second = r:match("^(%a+)"), r:match("^%a+%s+(%a+)")
  -- "-> use of an undefined value", "-> change of bucket name" are results, not orders.
  if first and FIX_WORDS[first:lower()] and (second or ""):lower() ~= "of" then
    return nil
  end
  return { trigger = trigger, result = result }
end

-- Precision first: small reviewers mostly fail by flagging correct code, and asking them to explain
-- or fix makes that worse (an 8B model rejected 57-75% of correct code with direct prompts, 87-92%
-- with "explain" prompts; checking claims by execution cut wrong rejections from 54.8% to 16.3%). So a
-- finding is a quoted diff line plus the condition under which it fails, nothing else, and code and
-- tools check what they can (M.verify_findings, M.check_files).
local SYSTEM = "You are a careful code reviewer. Review ONLY the diff given. Report only problems you can show "
  .. "fail; when you are not sure something is wrong, leave it out. No praise, no restating the diff, no style "
  .. "nits a formatter would fix."
-- Both passes: a diff shows only the changed lines, so a model reading a hunk "sees" an import or
-- symbol without the rest of the file and reports it as unused or missing (live false positives).
local EVIDENCE = "Only report problems the diff itself shows. Don't report unused or missing imports, symbols "
  .. "or callers unless the whole file is in the diff, and don't speculate about inputs the code never receives."
M.MAX_FINDINGS = 8 -- code keeps the most severe ones; the model is asked for at most 6
local FORMAT = table.concat({
  "List at most 6 findings, most serious first, one per line:",
  '- [high|medium|low] <file>:<line> | "<the line(s), copied exactly from the diff>" | when <input or state> -> <wrong result>',
  "Each finding needs both: the exact diff line(s) it is about, and a concrete failing condition, i.e. the input "
    .. "or state that triggers it and the wrong result it causes (for example: when count is 0 -> the loop reads "
    .. "past the end). State the failure only: no explanation, no fix.",
  "Code checks every quote against the diff and drops a finding whose quote isn't there or that has no failing "
    .. "condition; tools (terraform validate, shellcheck, ...) check the rest where they can.",
  "If there are none, reply exactly: No findings.",
}, "\n")

local function diff_block(diff)
  local s = "Diff (" .. diff.source .. "):\n```diff\n" .. diff.text .. "\n```"
  if diff.left_out then
    s = s .. "\n(Not shown, to fit the request: " .. diff.left_out .. ")"
  elseif #diff.omitted > 0 then
    s = s .. "\n(Not shown, over the size limit: " .. table.concat(diff.omitted, ", ") .. ")"
  end
  return s
end

local function severity(line)
  local l = line:lower()
  return l:match("%f[%a](high)%f[%A]") or l:match("%f[%a](medium)%f[%A]") or l:match("%f[%a](low)%f[%A]")
end

---A finding's severity, from the part before its quote, pipe or arrow: "when load is high" in the
---note is not one.
local function prefix_severity(line)
  local cut = #line + 1
  for _, pat in ipairs({ "|", '"', "`", "“", " ->", " =>", " →" }) do
    local p = line:find(pat, 1, true)
    if p and p < cut then
      cut = p
    end
  end
  return severity(line:sub(1, cut - 1))
end
M._prefix_severity = prefix_severity

---Keep the review readable whatever the model returns: finding lines sorted by severity (high,
---medium, low; the model's order within a level), at most M.MAX_FINDINGS, with a count of the rest.
---Seen live: a spec pass listed 17 findings with the one real violation buried at medium.
---@param text string
---@return string
function M.tidy_findings(text)
  local rank = { high = 1, medium = 2, low = 3 }
  local items, other = {}, {}
  for line in (text or ""):gmatch("[^\n]+") do
    local sev = prefix_severity(line)
    if line:match("^%s*[-*]") and sev then
      table.insert(items, { r = rank[sev], i = #items, line = vim.trim(line) })
    elseif vim.trim(line) ~= "" then
      table.insert(other, vim.trim(line))
    end
  end
  if #items == 0 then
    return vim.trim(text or "")
  end
  -- Within a severity, findings a tool confirmed (M.tool_verdict) come first.
  for _, it in ipairs(items) do
    it.c = it.line:find("[tool: confirmed", 1, true) and 0 or 1
  end
  table.sort(items, function(a, b)
    if a.r ~= b.r then
      return a.r < b.r
    end
    if a.c ~= b.c then
      return a.c < b.c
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
-- Checked in the finding's own words (not its quote), as whole words. Not applied to Terraform and
-- shell files: there `terraform validate` / shellcheck can check an undeclared name (M.tool_verdict).
local function about_imports(text)
  local l = (text or ""):lower()
  return l:find("%f[%a]imports?%f[%A]") ~= nil or l:find("%f[%a]imported%f[%A]") ~= nil
    or l:find("not defined", 1, true) ~= nil or l:find("undefined name", 1, true) ~= nil
    or l:find("undefined variable", 1, true) ~= nil or l:find("undefined symbol", 1, true) ~= nil
end

local function tool_checks_names(path)
  return path ~= nil and (path:match("%.tf$") or path:match("%.tf%.json$") or path:match("%.tfvars$")
    or path:match("%.sh$") or path:match("%.bash$") or path:match("%.ksh$")) ~= nil
end


---The diff parsed into files and hunks. Each hunk has its old side (removed and context lines) and
---its new side (added and context lines), as { t = squashed text, changed = bool, n = line number on
---that side } (n from the @@ header; 1 for a new file without one). Paths come from the ---/+++
---lines when present (the diff --git line is ambiguous for a name with " b/" in it).
---@param diff_text string
---@return { files: { path: string, hunks: table[] }[] }
function M.parse_diff(diff_text)
  local files, cur, hunk = {}, nil, nil
  local function start_hunk(o, n)
    hunk = { old = {}, new = {}, o = o, n = n }
    table.insert(cur.hunks, hunk)
  end
  for line in ((diff_text or "") .. "\n"):gmatch("([^\n]*)\n") do
    local hdr = line:match("^diff %-%-git (.+)$")
    if hdr then
      cur = { path = hdr:match("^a/.- b/(.+)$") or hdr, hunks = {} }
      table.insert(files, cur)
      hunk = nil
    elseif cur and line:find("^@@") then
      local o, n = line:match("^@@ %-(%d+)[^ ]* %+(%d+)")
      start_hunk(tonumber(o) or 1, tonumber(n) or 1)
    elseif cur and not hunk and (line:find("^%+%+%+ ") or line:find("^%-%-%- ") or not line:find("^[%+%- ]")) then
      local np, op = line:match("^%+%+%+ b/(.+)$"), line:match("^%-%-%- a/(.+)$")
      if np then
        cur.path = np
      elseif op then
        cur.old_path = op
      elseif line == "+++ /dev/null" and cur.old_path then
        cur.path = cur.old_path
      end
    elseif cur and not line:find("^\\ No newline") then
      if not hunk then
        start_hunk(1, 1)
      end
      local m, t = line:sub(1, 1), squash(line:sub(2))
      if m == "+" then
        table.insert(hunk.new, { t = t, changed = true, n = hunk.n })
        hunk.n = hunk.n + 1
      elseif m == "-" then
        table.insert(hunk.old, { t = t, changed = true, n = hunk.o })
        hunk.o = hunk.o + 1
      else
        table.insert(hunk.new, { t = t, changed = false, n = hunk.n })
        table.insert(hunk.old, { t = t, changed = false, n = hunk.o })
        hunk.n, hunk.o = hunk.n + 1, hunk.o + 1
      end
    end
  end
  return { files = files }
end

-- One side of one hunk as a single squashed string, with where each line starts (cached on it).
local function segment(side)
  if side.seg then
    return side.seg
  end
  local buf, starts, len = {}, {}, 0
  for i, l in ipairs(side) do
    if l.t ~= "" then
      if len > 0 then
        table.insert(buf, " ")
        len = len + 1
      end
      table.insert(starts, { pos = len + 1, i = i })
      table.insert(buf, l.t)
      len = len + #l.t
    end
  end
  side.seg = { s = table.concat(buf), starts = starts }
  return side.seg
end

local function index_at(starts, p)
  local found = starts[1] and starts[1].i or 1
  for _, st in ipairs(starts) do
    if st.pos > p then
      break
    end
    found = st.i
  end
  return found
end

---Where a quote is in the parsed diff: within one side of one hunk, never spliced from a removed and
---an added line. Returns the matches { file, side = "new"|"old", lines = { {t, changed, n} },
---changed = bool } and the quote variant that matched (M.quote_variants).
---@param quote string
---@param parsed table M.parse_diff()
---@param opts? { old?: boolean } also look in removed lines
---@return table[] matches, string? variant
function M.locate(quote, parsed, opts)
  opts = opts or {}
  local sides = opts.old and { "new", "old" } or { "new" }
  for _, v in ipairs(M.quote_variants(quote)) do
    local q = squash(v)
    if #q:gsub("%s", "") >= M.MIN_QUOTE then
      local matches = {}
      for _, f in ipairs(parsed.files or {}) do
        for _, h in ipairs(f.hunks) do
          for _, side in ipairs(sides) do
            local seg = segment(h[side])
            for _, a in ipairs(find_all(seg.s, q, 10)) do
              local lines = vim.list_slice(h[side], index_at(seg.starts, a), index_at(seg.starts, a + #q - 1))
              local changed = false
              for _, l in ipairs(lines) do
                changed = changed or l.changed
              end
              table.insert(matches, { file = f.path, side = side, lines = lines, changed = changed })
            end
          end
        end
      end
      if #matches > 0 then
        return matches, v
      end
    end
  end
  return {}, nil
end

---Each file's lines in the diff as evidence, to tell which file a quote is from.
---@param diff_text string
---@param opts? { removed?: boolean }
---@return table<string, table> path -> M.evidence()
function M.file_bodies(diff_text, opts)
  local out = {}
  for _, f in ipairs(M.parse_diff(diff_text).files) do
    local parts = {}
    for _, h in ipairs(f.hunks) do
      for _, side in ipairs(opts and opts.removed and { "new", "old" } or { "new" }) do
        table.insert(parts, segment(h[side]).s)
      end
    end
    out[f.path] = M.evidence(table.concat(parts, " " .. SEP .. " "))
  end
  return out
end

-- Of the files a quote is in, the one the location field names (full path, else a unique base name).
local function pick_file(loc, cands)
  if #cands <= 1 then
    return cands[1]
  end
  table.sort(cands, function(a, b) return #a > #b or (#a == #b and a < b) end)
  for _, p in ipairs(cands) do
    if loc:find(p, 1, true) then
      return p
    end
  end
  local hit
  for _, p in ipairs(cands) do
    if loc:find(p:match("[^/]+$"), 1, true) then
      if hit then
        return nil
      end
      hit = p
    end
  end
  return hit
end

---The diff file a finding is about, decided by its quote (not by the path the model wrote): the one
---file whose lines hold the quote; when several do, the one the location field names.
---@param loc string the finding's text before its note
---@param q string the verified quote
---@param files? table<string, table> M.file_bodies()
---@return string?
function M.finding_file(loc, q, files)
  local cands = {}
  for path, ev in pairs(files or {}) do
    if M.quote_in(q, ev) then
      table.insert(cands, path)
    end
  end
  return pick_file(loc, cands)
end

-- A reply's lines, with a finding's wrapped continuation ("  when applied -> ...") joined to it.
local function reply_entries(text)
  local entries = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local t = vim.trim(line)
    local item = line:match("^%s*[-*]%s") or line:match("^%s*%d+[.)]%s") or line:match("^%s*%*%*")
    local last = entries[#entries]
    local l = t:lower()
    local cont = not item and last and last.finding and t ~= ""
      and (line:match("^%s+%S") or l:match("^when%s") or l:match("^if%s") or t:match("^%-+>") or t:match("^=>") or t:find("^→"))
    if cont then
      last.t = last.t .. " " .. t
    elseif t ~= "" then
      table.insert(entries, { t = t, finding = prefix_severity(t) ~= nil and not l:find("^no findings") })
    end
  end
  return entries
end

---Standards findings (4.4, precision-first): every line that names a severity before its quote is a
---finding, whatever its list marker (a condition wrapped onto the next line belongs to it). It is
---kept only when
---  * it quotes a line-like text from the diff, in its location or quote field (not in its note),
---    within one side of one hunk, and (with a parsed diff) touching an added or removed line;
---  * its note names a failing condition, "when <input or state> -> <wrong result>" (not a fix);
---  * it isn't about imports or undefined names, unless the diff shows the file whole or a tool can
---    check names in that file (Terraform, shell);
---  * it doesn't say itself that there is no issue.
---Dropped findings are counted; other text in the reply is left out ("No findings." when nothing is
---kept). body: M.parse_diff() (as /review uses), or for older callers a diff_body string or
---M.evidence() (no changed-line check). opts.files (M.file_bodies) ties findings to files for those
---older callers; opts.verdict(finding) returns a tool verdict to show with it (M.tool_verdict).
---@param text string the pass's reply
---@param body string|table
---@param whole? table<string, boolean> M.whole_files(diff.text)
---@param opts? { files?: table<string, table>, verdict?: fun(f: table): string? }
---@return string findings (tidied), integer dropped, table[] kept { line, sev, quote, cond, file, lines? }
function M.verify_findings(text, body, whole, opts)
  opts = opts or {}
  local parsed = type(body) == "table" and body.files and body or nil
  local ev = not parsed and as_evidence(body) or nil
  local function ok_with(need_changed)
    return function(c)
      if not line_like(c) then
        return nil
      end
      if not parsed then
        return M.match_quote(c, ev)
      end
      local ms, v = M.locate(c, parsed, { old = true })
      for _, m in ipairs(ms) do
        if m.changed or not need_changed then
          return v
        end
      end
      return nil
    end
  end
  local ok, ok_any = ok_with(true), ok_with(false)
  local kept, found, dropped, imports, cancelled, nocond, context, repeats = {}, {}, 0, 0, 0, 0, 0, 0
  local tally, said_none, seen = {}, false, {}
  local RANK = { high = 3, medium = 2, low = 1 }
  for _, e in ipairs(reply_entries(text)) do
    -- “” count as ", here too, so positions match what verified_quote sees.
    local t = e.t:gsub("“", '"'):gsub("”", '"')
    if e.finding then
      -- The location and quote fields: up to the second "|", else up to the first arrow.
      local pipes = {}
      for i in t:gmatch("()|") do
        table.insert(pipes, i)
      end
      local before = pipes[2] or t:find("%s%-+>") or t:find("%s=>") or t:find("→", 1, true)
      local q, _, stop = M.verified_quote(t, ok, { before = before })
      local only_context = not q and parsed and M.verified_quote(t, ok_any, { before = before }) ~= nil
      local in_whole = false
      for f in pairs(whole or {}) do
        if t:find(f, 1, true) then
          in_whole = true
        end
      end
      local note = note_after(t, stop)
      local own = note:lower()
      local cond = q and M.failing_condition(note)
      local f
      if q then
        f = { line = (t:gsub("^%d+[.)]%s+", "- "):gsub("^%*%*%[", "- **[")), sev = prefix_severity(t), quote = q, cond = cond, note = note }
        local loc = t:sub(1, before or #t)
        if parsed then
          local by_file, cands = {}, {}
          for _, m in ipairs((M.locate(q, parsed, { old = true }))) do
            if m.changed then
              if not by_file[m.file] then
                by_file[m.file] = {}
                table.insert(cands, m.file)
              end
              table.insert(by_file[m.file], m)
            end
          end
          f.file = pick_file(loc, cands)
          if f.file then
            -- The added lines the quote covers: what a tool's line numbers are compared with.
            f.lines = {}
            for _, m in ipairs(by_file[f.file]) do
              if m.side == "new" then
                for _, l in ipairs(m.lines) do
                  if l.changed then
                    table.insert(f.lines, l.n)
                  end
                end
              end
            end
          end
        else
          f.file = M.finding_file(loc, q, opts.files)
        end
      end
      if not q then
        if only_context then
          context = context + 1
        else
          dropped = dropped + 1
        end
      elseif about_imports(own) and not in_whole and not tool_checks_names(f.file) then
        imports = imports + 1
      elseif own:find("%f[%a]no issues?%f[%A]") or own:find("%f[%a]no problems?%f[%A]") then
        -- Seen live in two runs: "... (correct) -> No issue, but clarify the comment".
        cancelled = cancelled + 1
      elseif not cond then
        nocond = nocond + 1
      else
        -- One finding per line: a second one about the same added line(s) (or the same removed-line
        -- quote) only repeats it (seen live: two conditions for one `for` line). The more serious stays.
        local key = (f.file or "?") .. "\0" .. ((f.lines and #f.lines > 0) and table.concat(f.lines, ",") or squash(q))
        local prev = seen[key]
        if prev and (RANK[f.sev or ""] or 0) <= (RANK[found[prev].sev or ""] or 0) then
          repeats = repeats + 1
          goto continue
        end
        local v = opts.verdict and opts.verdict(f)
        if v then
          f.verdict = v
          f.line = f.line .. " [tool: " .. v .. "]"
          local k = v:match("^(not %a+)") or v:match("^(%a+)")
          tally[k] = (tally[k] or 0) + 1
        end
        if prev then
          -- A more serious repeat replaces the earlier finding (its tool verdict leaves the tally).
          repeats = repeats + 1
          local old = found[prev].verdict
          local ok_k = old and (old:match("^(not %a+)") or old:match("^(%a+)"))
          if ok_k then
            tally[ok_k] = tally[ok_k] - 1
            if tally[ok_k] == 0 then
              tally[ok_k] = nil
            end
          end
          found[prev], kept[prev] = f, f.line
        else
          table.insert(found, f)
          table.insert(kept, f.line)
          seen[key] = #found
        end
      end
    elseif t:lower():find("^no findings") then
      said_none = true
    end
    ::continue::
  end
  local out = #kept > 0 and M.tidy_findings(table.concat(kept, "\n")) or "No findings."
  if said_none and #kept == 0 then
    out = "No findings."
  end
  if next(tally) then
    local parts = {}
    for _, k in ipairs({ "confirmed", "flagged", "not reproduced", "not checkable" }) do
      if tally[k] then
        table.insert(parts, tally[k] .. " " .. k)
      end
    end
    out = out .. "\n(tool check: " .. table.concat(parts, ", ") .. ")"
  end
  for _, n in ipairs({
    dropped_note(dropped, "no quoted diff line, or the quote isn't in the diff") or false,
    dropped_note(context, "the quote is only unchanged lines (code this change didn't touch)") or false,
    dropped_note(nocond, "no failing condition (when <input or state> -> <wrong result>)") or false,
    dropped_note(imports, "about imports or names defined outside the lines the diff shows") or false,
    dropped_note(cancelled, "the finding itself says there is no issue") or false,
    dropped_note(repeats, "repeated a line already reported (the more serious finding is kept)") or false,
  }) do
    if n then
      out = out .. "\n" .. n
    end
  end
  return out, dropped + context + imports + cancelled + nocond + repeats, found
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
  local stats = { met = 0, wrong = 0, missing = 0, oos = 0, dropped = 0, unknown = 0, nocond = 0 }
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
          local note = q and note_after(rest or "", stop) or ""
          if q and verdict == "wrong" and not M.failing_condition(note) then
            -- Precision first: "wrong" must say when it fails (another line may still decide the item).
            stats.nocond = stats.nocond + 1
          elseif q then
            decided[item] = { verdict = verdict, q = q, note = note }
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
  table.insert(summary, dropped_note(stats.nocond, "wrong without a failing condition (when <input or state> -> <wrong result>)"))
  if #out == 0 then
    return "No findings. " .. table.concat(summary, " "), stats
  end
  vim.list_extend(out, summary)
  return table.concat(out, "\n"), stats
end

-- ---- tool checks: settle findings by running a tool where one can ----
-- Read-only, offline commands only: `terraform fmt -check`, `terraform validate` (never init; a
-- directory that needs init is noted), and tflint / conftest / shellcheck when already installed
-- (tflint's update check is turned off; tflint with AWS deep_check and conftest set to download
-- policies are skipped, both would go online). A tool's verdict is attached to the finding, never
-- used to delete it: a clean tool run says nothing about a logic error.

M.CHECK_TIMEOUT_MS = 60000 -- one command
M.CHECK_BUDGET_MS = 180000 -- all tool checks of one review; the rest is skipped with a note
M.CHECK_MAX_FILES = 12 -- files checked per review (one command at a time: the model holds the memory)
-- Module- or file-wide rules reported at line 1: they would land on any finding on that line.
M.IGNORED_RULES = { terraform_required_version = true, terraform_required_providers = true,
  terraform_standard_module_structure = true, SC2148 = true }
-- Advice, not defects: shellcheck info/style, tflint notice.
M.IGNORED_LEVELS = { info = true, style = true, notice = true }
-- Tools that only check syntax: their silence says nothing about a finding.
local SYNTAX_ONLY = { ["terraform fmt"] = true }

---Is `name` on PATH? Replaced in tests.
function M.executable(name)
  return vim.fn.executable(name) == 1
end

---Run `cmd` in `cwd`; cb(code, stdout, stderr) on the main loop. Replaced in tests.
function M.exec(cmd, cwd, cb, timeout_ms, extra_env)
  -- Offline: no Go module or toolchain downloads, no cargo network.
  local env = { TF_IN_AUTOMATION = "1", TF_INPUT = "0", CHECKPOINT_DISABLE = "1", TFENV_AUTO_INSTALL = "false",
    TFLINT_DISABLE_VERSION_CHECK = "1", GOPROXY = "off", GOTOOLCHAIN = "local", CARGO_NET_OFFLINE = "true",
    CARGO_TERM_COLOR = "never" }
  for k, v in pairs(extra_env or {}) do
    env[k] = v
  end
  local ok, err = pcall(vim.system, cmd, { cwd = cwd, env = env, text = true, timeout = timeout_ms or M.CHECK_TIMEOUT_MS }, function(res)
    vim.schedule(function()
      cb(res.code, res.stdout or "", res.stderr or "")
    end)
  end)
  if not ok then
    vim.schedule(function()
      cb(-1, "", "could not start: " .. tostring(err))
    end)
  end
end

local function first_line(s)
  return vim.trim(((s or ""):match("^%s*([^\n]*)") or ""))
end

local function json_of(s)
  local i = (s or ""):find("[%[{]")
  if not i then
    return nil
  end
  local ok, v = pcall(vim.json.decode, s:sub(i))
  return ok and type(v) == "table" and v or nil
end

local function is_shell(abs, rel)
  local ext = rel:match("%.([%w]+)$")
  if ext then
    return ext == "sh" or ext == "bash" or ext == "ksh"
  end
  local f = io.open(abs, "r")
  local l = f and f:read("*l") or ""
  if f then
    f:close()
  end
  return l:match("^#!.*[/ ]b?a?sh%s*$") ~= nil or l:match("^#!.*[/ ]bash") ~= nil or l:match("^#!.*[/ ]dash") ~= nil
    or l:match("^#!.*[/ ]ksh") ~= nil or l:match("^#!.*/env%s+sh%f[%W]") ~= nil
end

local function why_not_run(tool, stdout, stderr)
  local msg = first_line(stderr ~= "" and stderr or stdout)
  return tool .. " did not run" .. (msg ~= "" and (": " .. msg) or "")
end

local parsers = {}

function parsers.fmt(abs, code, stdout, stderr)
  local kind, e = require("local_ai.lib.tf_check").parse_fmt(abs, code, stdout or "", stderr or "")
  if kind == "failed" then
    return nil, why_not_run("terraform fmt", stdout, stderr)
  end
  -- "layout" is a formatter nit (the prompt rules those out), not a failure.
  return { issues = kind == "error" and { { file = abs, line = e.line, msg = "terraform fmt: " .. e.summary,
    text = e.summary .. " " .. (e.detail or "") } } or {} }
end

function parsers.validate(dir, code, stdout, stderr)
  local errs, why = require("local_ai.lib.tf_check").parse_validate(dir, code, stdout, stderr)
  if not errs then
    return nil, why
  end
  local issues = {}
  for _, e in ipairs(errs) do
    table.insert(issues, { file = e.file, line = e.line, msg = "terraform validate: " .. e.summary,
      text = e.summary .. " " .. (e.detail or "") })
  end
  return { issues = issues }
end

function parsers.tflint(dir, code, stdout, stderr)
  local doc = json_of(stdout)
  if not doc or (type(doc.issues) ~= "table" and type(doc.errors) ~= "table") then
    return nil, why_not_run("tflint", stdout, stderr)
  end
  if type(doc.errors) == "table" and #doc.errors > 0 then
    -- Plugins that failed to load, a config error: its silence would mean nothing. Worded like any tool
    -- that failed to start ("did not run"), so reports can tell it from "no checker" or "needs init".
    return nil, "tflint did not run: " .. first_line(doc.errors[1].message)
  end
  local issues = {}
  for _, it in ipairs(doc.issues or {}) do
    local rule = type(it.rule) == "table" and it.rule or {}
    local r = type(it.range) == "table" and it.range or {}
    if not M.IGNORED_RULES[rule.name or ""] and not M.IGNORED_LEVELS[rule.severity or ""] and r.filename and type(r.start) == "table" then
      table.insert(issues, { file = vim.fs.normalize(dir .. "/" .. r.filename), line = r.start.line,
        end_line = type(r["end"]) == "table" and r["end"].line or nil,
        msg = "tflint " .. (rule.name or "?") .. ": " .. first_line(it.message), text = it.message })
    end
  end
  return { issues = issues }
end

function parsers.conftest(abs, code, stdout, stderr)
  local doc = json_of(stdout)
  if not doc or not vim.islist(doc) then
    return nil, why_not_run("conftest", stdout, stderr)
  end
  local whole = {}
  for _, r in ipairs(doc) do
    for _, f in ipairs(type(r) == "table" and r.failures or {}) do
      table.insert(whole, "conftest: " .. first_line(f.msg))
    end
  end
  return { issues = {}, whole = whole }
end

function parsers.shellcheck(abs, code, stdout, stderr)
  local doc = json_of(stdout)
  if not doc or type(doc.comments) ~= "table" then
    return nil, why_not_run("shellcheck", stdout, stderr)
  end
  local issues = {}
  for _, c in ipairs(doc.comments) do
    local rule = "SC" .. tostring(c.code)
    if not M.IGNORED_RULES[rule] and not M.IGNORED_LEVELS[c.level or ""] then
      table.insert(issues, { file = abs, line = c.line, end_line = c.endLine,
        msg = string.format("shellcheck %s (%s): %s", rule, c.level or "?", first_line(c.message)), text = c.message })
    end
  end
  return { issues = issues }
end

function parsers.govet(dir, code, stdout, stderr)
  local errs, note = require("local_ai.lib.go_check").parse(dir, code, stdout, stderr, "go vet")
  if note then
    return nil, note
  end
  local issues = {}
  for _, e in ipairs(errs) do
    table.insert(issues, { file = e.file, line = e.line, msg = "go vet: " .. e.msg, text = e.msg })
  end
  return { issues = issues }
end

function parsers.staticcheck(dir, code, stdout, stderr)
  local issues, any = {}, false
  for line in (stdout or ""):gmatch("[^\n]+") do
    local ok, d = pcall(vim.json.decode, line)
    if ok and type(d) == "table" and type(d.location) == "table" then
      any = true
      if d.severity ~= "ignored" and d.code ~= "compile" then
        table.insert(issues, { file = vim.fs.normalize(d.location.file or ""), line = d.location.line,
          msg = ("staticcheck %s: %s"):format(d.code or "?", first_line(d.message)), text = d.message })
      end
    end
  end
  if not any and code ~= 0 then
    return nil, why_not_run("staticcheck", stdout, stderr)
  end
  return { issues = issues }
end

function parsers.clippy(root, code, stdout, stderr)
  local errs, _, note, lints = require("local_ai.lib.rust_check").parse(root, code, stdout, stderr, true)
  if note and #errs == 0 and #lints == 0 then
    return nil, note
  end
  local issues = {}
  for _, e in ipairs(vim.list_extend(vim.list_extend({}, errs), lints)) do
    table.insert(issues, { file = e.file, line = e.line, msg = "clippy " .. e.msg, text = e.msg })
  end
  return { issues = issues }
end

function parsers.iam(abs, code, stdout, stderr)
  if code ~= 0 then
    return nil, "iam check failed: " .. first_line(stderr)
  end
  local ok, list = pcall(vim.json.decode, stdout)
  if not ok or type(list) ~= "table" then
    return nil, "iam check: no result"
  end
  local issues = {}
  for _, it in ipairs(list) do
    table.insert(issues, { file = abs, line = it.line, msg = "iam check: " .. it.msg, text = it.msg })
  end
  return { issues = issues }
end

local function file_has(path, pat)
  local body = read(path)
  return body ~= nil and body:find(pat) ~= nil
end

---The checks for one changed file: { tool, key, cmd, cwd, parse, arg }, plus notes on why a check
---that would apply can't run (not installed, would go online). Nothing for a file type with no checker.
---@return table[] commands, string[] notes
function M.checkers_for(root, rel)
  local abs = vim.fs.normalize(root .. "/" .. rel)
  local dir = vim.fs.dirname(abs)
  local cmds, missing = {}, {}
  local tf = rel:match("%.tf$") or rel:match("%.tf%.json$")
  if tf or rel:match("%.tfvars$") then
    if not M.executable("terraform") then
      table.insert(missing, "terraform is not installed")
    else
      if not rel:match("%.json$") then
        table.insert(cmds, { tool = "terraform fmt", key = "fmt:" .. abs, cmd = { "terraform", "fmt", "-check", "-no-color", abs },
          cwd = dir, parse = parsers.fmt, arg = abs })
      end
      if tf then
        table.insert(cmds, { tool = "terraform validate", key = "validate:" .. dir, cmd = { "terraform", "validate", "-json", "-no-color" },
          cwd = dir, parse = parsers.validate, arg = dir })
      end
    end
    if tf and M.executable("tflint") then
      local deep = "deep_check%s*=%s*true"
      if file_has(dir .. "/.tflint.hcl", deep) or file_has(root .. "/.tflint.hcl", deep) or file_has((vim.env.HOME or "") .. "/.tflint.hcl", deep) then
        table.insert(missing, "tflint: skipped, its config turns on deep_check (calls the cloud API)")
      else
        table.insert(cmds, { tool = "tflint", key = "tflint:" .. dir, cmd = { "tflint", "--format=json" }, cwd = dir, parse = parsers.tflint, arg = dir })
      end
    end
    if rel:match("%.tf$") and M.executable("conftest") and vim.fn.isdirectory(root .. "/policy") == 1 then
      if file_has(root .. "/conftest.toml", "update") then
        table.insert(missing, "conftest: skipped, conftest.toml downloads policies")
      else
        -- The absolute path: a relative one starting with "-" would read as a flag.
        table.insert(cmds, { tool = "conftest", key = "conftest:" .. abs, cmd = { "conftest", "test", "--no-color", "--output=json", abs },
          cwd = root, parse = parsers.conftest, arg = abs })
      end
    end
  elseif rel:match("%.go$") then
    local mod = vim.fs.root(abs, "go.mod")
    if not mod then
      table.insert(missing, "go vet: no go.mod above the file")
    elseif not M.executable("go") then
      table.insert(missing, "go is not installed")
    else
      table.insert(cmds, { tool = "go vet", key = "govet:" .. dir, cmd = { "go", "vet", "." }, cwd = dir, parse = parsers.govet, arg = dir })
      if M.executable("staticcheck") then
        table.insert(cmds, { tool = "staticcheck", key = "staticcheck:" .. dir, cmd = { "staticcheck", "-f", "json", "." }, cwd = dir,
          parse = parsers.staticcheck, arg = dir })
      end
    end
  elseif rel:match("%.rs$") then
    local crate = vim.fs.root(abs, "Cargo.toml")
    local cargo, bindir = require("local_ai.lib.rust_check").cargo()
    if not crate then
      table.insert(missing, "clippy: no Cargo.toml above the file")
    elseif not cargo then
      table.insert(missing, "cargo is not installed")
    else
      table.insert(cmds, { tool = "clippy", key = "clippy:" .. crate, cwd = crate, parse = parsers.clippy, arg = crate,
        cmd = { cargo, "clippy", "--offline", "--locked", "--all-targets", "--message-format=json", "--quiet" },
        env = bindir and { PATH = bindir .. ":" .. (vim.env.PATH or "") } or nil })
    end
  elseif is_shell(abs, rel) then
    if M.executable("shellcheck") then
      table.insert(cmds, { tool = "shellcheck", key = "shellcheck:" .. abs, cmd = { "shellcheck", "-f", "json1", abs }, cwd = dir,
        parse = parsers.shellcheck, arg = abs })
    else
      table.insert(missing, "shellcheck is not installed")
    end
  end
  -- IAM policies (policy JSON, aws_iam_policy_document, jsonencode) are checked in code.
  if rel:match("%.json$") or rel:match("%.tf$") then
    local iam = require("local_ai.lib.iam_check")
    local body = read(abs)
    if body and iam.has_policy(body, rel) then
      table.insert(cmds, { tool = "iam check", key = "iam:" .. abs, parse = parsers.iam, arg = abs, fn = function()
        return vim.json.encode(iam.check_text(read(abs) or "", rel))
      end })
    end
  end
  return cmds, missing
end

---Run the checks for `files` (diff paths), one command at a time, within M.CHECK_BUDGET_MS; a
---directory-wide command runs once. cb(checks) is always called later on the main loop, once, with
---checks[rel] = { abs, ran = { tool... }, issues = {...}, whole = { msg... }, skipped = { why... } }.
---A tool that can't start or whose output can't be read is "skipped" with the reason, never "ran".
---Results already in `cache` (same table, from an earlier pass) are reused.
---@param root string
---@param files string[]
---@param cb fun(checks: table)
---@param cache? table
function M.check_files(root, files, cb, cache)
  local checks = cache or {}
  local queue, by_key = {}, {}
  local n = 0
  for _, rel in ipairs(files) do
    if not checks[rel] then
      local abs = vim.fs.normalize(root .. "/" .. rel)
      local st = vim.uv.fs_stat(abs)
      local c = { abs = abs, ran = {}, issues = {}, whole = {}, skipped = {} }
      checks[rel] = c
      if rel:find("^/") or ("/" .. rel .. "/"):find("/%.%./") then
        table.insert(c.skipped, "the path is outside the project")
      elseif n >= M.CHECK_MAX_FILES then
        table.insert(c.skipped, "over the limit of " .. M.CHECK_MAX_FILES .. " files checked per review")
      elseif not st or st.type ~= "file" then
        table.insert(c.skipped, "the file is not in the working tree")
      else
        n = n + 1
        local cmds, missing = M.checkers_for(root, rel)
        vim.list_extend(c.skipped, missing)
        c.none = #cmds == 0 and #missing == 0
        for _, cmd in ipairs(cmds) do
          if not by_key[cmd.key] then
            by_key[cmd.key] = { cmd = cmd, users = {} }
            table.insert(queue, by_key[cmd.key])
          end
          table.insert(by_key[cmd.key].users, c)
        end
      end
    end
  end
  local started, i, finished = vim.uv.hrtime(), 0, false
  local function finish()
    if not finished then
      finished = true
      vim.schedule(function()
        cb(checks)
      end)
    end
  end
  local step
  step = function()
    i = i + 1
    local job = queue[i]
    if not job then
      return finish()
    end
    local left = M.CHECK_BUDGET_MS - (vim.uv.hrtime() - started) / 1e6
    if left <= 0 then
      for j = i, #queue do
        for _, c in ipairs(queue[j].users) do
          table.insert(c.skipped, queue[j].cmd.tool .. ": over the time budget for tool checks")
        end
      end
      return finish()
    end
    local answered = false
    local function on_result(code, stdout, stderr)
      if answered then
        return
      end
      answered = true
      local ok, res, why = pcall(job.cmd.parse, job.cmd.arg, code, stdout or "", stderr or "")
      for _, c in ipairs(job.users) do
        if ok and res then
          table.insert(c.ran, job.cmd.tool)
          for _, is in ipairs(res.issues or {}) do
            if is.file == c.abs then
              table.insert(c.issues, is)
            end
          end
          if job.cmd.arg == c.abs then
            vim.list_extend(c.whole, res.whole or {})
          end
        else
          table.insert(c.skipped, job.cmd.tool .. ": " .. tostring(ok and why or res))
        end
      end
      vim.schedule(step)
    end
    if job.cmd.fn then -- a check done in code (iam_check): its result in the same form as a command's
      local ok_f, out = pcall(job.cmd.fn)
      vim.schedule(function()
        on_result(ok_f and 0 or -1, ok_f and out or "", ok_f and "" or tostring(out))
      end)
      return
    end
    local ok_e, err = pcall(M.exec, job.cmd.cmd, job.cmd.cwd, on_result, math.max(1000, math.min(M.CHECK_TIMEOUT_MS, left)), job.cmd.env)
    if not ok_e then
      on_result(-1, "", "could not start: " .. tostring(err))
    end
  end
  step()
end

---Where a quote sits in a file: { {first, last}, ... } line ranges (whitespace squashed, never cutting
---a word; at most 10). For callers without the diff's own line numbers (M.verify_findings gives
---those).
---@param text string
---@param quote string
---@return integer[][]
function M.quote_lines(text, quote)
  local side = {}
  for n, l in ipairs(vim.split(text or "", "\n", { plain = true })) do
    table.insert(side, { t = squash(l), n = n })
  end
  local seg = segment(side)
  local out = {}
  local q = squash(quote)
  if #q:gsub("%s", "") < M.MIN_QUOTE then
    return out
  end
  for _, a in ipairs(find_all(seg.s, q, 10)) do
    table.insert(out, { side[index_at(seg.starts, a)].n, side[index_at(seg.starts, a + #q - 1)].n })
  end
  return out
end

-- Words of a finding's condition and of a tool's message, for "is this message about that finding".
local STOP = {}
for w in ([[a an and are as at be but by can could do does for from has have here if in into is it its
  may might must no not of on or should so than that the then there this to too use used uses using was
  were when where which will with would value values line lines file files code error errors fail fails
  failed failing variable variables input name names resource argument arguments]]):gmatch("%S+") do
  STOP[w] = true
end
local function words_of(s)
  local out = {}
  for w in (s or ""):lower():gmatch("[%a_][%w_]*") do
    if #w >= 2 and not STOP[w] then
      out[w] = true
    end
  end
  return out
end

---Does a tool's message share a word with the finding's failing condition (a name, "cd", "index")?
local function related(f, is)
  local mine = words_of(f.cond and (f.cond.trigger .. " " .. f.cond.result) or f.note or "")
  for w in pairs(words_of(is.text or is.msg)) do
    if mine[w] then
      return true
    end
  end
  return false
end

---The tool verdict for a finding ({ file, quote, cond, lines } from M.verify_findings), from
---M.check_files' results. Only the added lines the quote covers count (f.lines, from the diff):
---  "confirmed by <tool>: <message> (line n)"  a tool reports a defect there, and its message shares a
---      word with the finding's failing condition;
---  "flagged by <tool>: ... not clearly about this finding"  a tool reports a defect there, about
---      something the condition doesn't name;
---  "not reproduced: <tools> report nothing on these lines"  tools that check more than syntax ran
---      and are clean there (a logic error can still be real);
---  "not checkable: <why>"  no such tool could look (file type, not installed, needs init, only fmt
---      ran, a removed line).
---@param f table
---@param checks table
---@return string
function M.tool_verdict(f, checks)
  if not f.file then
    return "not checkable: can't tell which file the quote is from"
  end
  local c = checks and checks[f.file]
  if not c then
    return "not checkable: the file was not checked"
  end
  if c.none then
    return "not checkable: no checker for this file type"
  end
  if #c.ran == 0 then
    return "not checkable: " .. (#c.skipped > 0 and table.concat(c.skipped, "; ") or "no checker ran")
  end
  local lines = {}
  if f.lines then
    if #f.lines == 0 then
      return "not checkable: the quoted line was removed"
    end
    for _, ln in ipairs(f.lines) do
      lines[ln] = true
    end
  else
    local ranges = M.quote_lines(read(c.abs) or "", f.quote or "")
    if #ranges == 0 then
      return "not checkable: the quoted line isn't in the file now"
    end
    for _, r in ipairs(ranges) do
      for ln = r[1], r[2] do
        lines[ln] = true
      end
    end
  end
  local flagged
  for _, is in ipairs(c.issues) do
    if is.line then
      for ln = is.line, math.min(is.end_line or is.line, is.line + 200) do
        if lines[ln] then
          if related(f, is) then
            return string.format("confirmed by %s (line %d)", is.msg, ln)
          end
          flagged = flagged or string.format("flagged by %s (line %d), not clearly about this finding", is.msg, ln)
          break
        end
      end
    end
  end
  if flagged then
    return flagged
  end
  local notes = ""
  if #c.whole > 0 then
    notes = notes .. "; file-wide: " .. table.concat(vim.list_slice(c.whole, 1, 2), "; ")
  end
  if #c.skipped > 0 then
    notes = notes .. "; not run: " .. table.concat(c.skipped, "; ")
  end
  local deep = vim.tbl_filter(function(t) return not SYNTAX_ONLY[t] end, c.ran)
  if #deep == 0 then
    return "not checkable: only " .. table.concat(c.ran, ", ") .. " ran, which checks syntax only" .. notes
  end
  return "not reproduced: " .. table.concat(deep, ", ") .. (#deep == 1 and " reports" or " report") .. " nothing on these lines" .. notes
end

---Findings from shellcheck alone: its warnings and errors (M.check_files keeps no info/style) on added
---lines of changed shell files that no kept finding's lines cover. /review runs shellcheck on every
---changed shell file, not only the files the model named: on 2026-12-03 the model missed a
---`local rev=$(cmd)` that hides cmd's exit status, which shellcheck reports as SC2155. One finding per
---line and rule, at the first added line the warning spans. A line whose text in the working tree
---differs from the diff's is skipped (the tool's line numbers would point at other code).
---@param checks table M.check_files' results
---@param parsed table M.parse_diff()
---@param kept table[] the pass's kept findings (M.verify_findings), for the lines already covered
---@return table[] { line, sev, quote, file, lines, verdict, tool_only = true }
function M.tool_findings(checks, parsed, kept)
  local out = {}
  if not checks or not parsed then
    return out
  end
  local covered, seen = {}, {}
  for _, f in ipairs(kept or {}) do
    for _, ln in ipairs(f.lines or {}) do
      covered[(f.file or "?") .. "\0" .. ln] = true
    end
  end
  for _, pf in ipairs(parsed.files or {}) do
    local c = checks[pf.path]
    if c and vim.tbl_contains(c.ran, "shellcheck") and #c.issues > 0 then
      local added = {}
      for _, h in ipairs(pf.hunks) do
        for _, l in ipairs(h.new) do
          if l.changed and l.t ~= "" then
            added[l.n] = l.t
          end
        end
      end
      local text = vim.split(read(c.abs) or "", "\n", { plain = true })
      for _, is in ipairs(c.issues) do
        local rule, level = (is.msg or ""):match("^shellcheck (SC%d+) %((%a+)%)")
        if rule and is.line then
          for ln = is.line, math.min(is.end_line or is.line, is.line + 200) do
            if added[ln] and squash(text[ln] or "") == added[ln] then
              local key = pf.path .. "\0" .. ln
              if not covered[key] and not seen[key .. "\0" .. rule] then
                seen[key .. "\0" .. rule] = true
                local sev = level == "error" and "high" or "medium"
                local quote = vim.trim(text[ln])
                table.insert(out, { file = pf.path, lines = { ln }, quote = quote, sev = sev, tool_only = true,
                  verdict = string.format("found by %s (line %d)", is.msg, ln),
                  line = string.format("- [%s] %s:%d | `%s` | %s", sev, pf.path, ln, quote, is.msg) })
              end
              break
            end
          end
        end
      end
    end
  end
  return out
end

---The findings to show for a pass. ctx (from M.run): { parsed, body, whole, items, docs, files, checks };
---without it (older callers) the old parsing is used. With ctx.checks, standards findings get tool
---verdicts.
function M.findings_for(kind, body, ctx)
  if ctx and kind == "standards" then
    return M.verify_findings(body, ctx.parsed or ctx.with_removed or ctx.body, ctx.whole, {
      files = ctx.files,
      verdict = ctx.checks and function(f) return M.tool_verdict(f, ctx.checks) end or nil,
    })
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
    user = "Standards (" .. doc.label .. "):\n" .. doc.text .. "\n\n" .. diff_block(diff) .. "\n\n" .. EVIDENCE
      .. "\n" .. FORMAT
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
      .. '- <item number> | wrong | "<the line from the diff that does it differently>" | when <input or state> -> <what it gives instead of what the spec says>\n'
      .. '- <item number> | missing | "<the spec\'s or ticket\'s words for the item>"\n'
      .. "<item number> is the number or id from the list above (1, 2, A1).\n"
      .. 'Then, only if the diff does something the spec lists as out of scope: - out-of-scope | "<the line from the diff>" | <what>\n'
      .. "Code checks every quote and drops a line whose quote isn't in the diff (for missing: in the spec or ticket), "
      .. "and a wrong line without a failing condition (when ... -> ...). "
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

-- ---- each pass fitted to the side slot by tokens ----

local FALLBACK_CHARS_PER_TOKEN = 1.9 -- if lib/tokens.lua can't be used: a flat ratio, dense (safe) end

local function tokens_lib()
  local ok, tk = pcall(require, "local_ai.lib.tokens")
  return ok and type(tk) == "table" and tk or nil
end

---Estimated tokens of `text`: lib/tokens.lua's estimate (from the text's words, digits, punctuation and
---so on, ~1.1x the real count), or chars / 1.9 if that estimator is missing or fails.
---@param text? string
---@return integer
function M.estimate_tokens(text)
  text = text or ""
  local tk = tokens_lib()
  if tk and type(tk.estimate) == "function" then
    local ok, n = pcall(tk.estimate, text, "unknown")
    if ok and type(n) == "number" and n >= 0 then
      return math.ceil(n)
    end
  end
  return math.ceil(#text / FALLBACK_CHARS_PER_TOKEN)
end

---Chars per token for how much of the docs to cut (fit_pass): tokens.RATIO.unknown, the dense end, so
---docs are cut no more than needed. The diff cut is sized by the estimate itself, not by this.
local function chars_per_token()
  local tk = tokens_lib()
  local r = tk and type(tk.RATIO) == "table" and tonumber(tk.RATIO.unknown) or nil
  return (r and r > 0.5 and r < 10) and r or FALLBACK_CHARS_PER_TOKEN
end

---Estimated prompt tokens of a request's messages (content plus role markers).
---@param messages table[]
---@return integer
function M.messages_tokens(messages)
  local n = 0
  for _, m in ipairs(messages or {}) do
    n = n + M.estimate_tokens(type(m.content) == "string" and m.content or "") + M.MSG_OVERHEAD_TOKENS
  end
  return n
end

---Prompt tokens one pass may use: slot 1's reserve (lib/slots.lua SIDE_TOKENS) less the safety margin
---and the reply.
---@return integer
function M.pass_budget()
  local ok, slots = pcall(require, "local_ai.lib.slots")
  local side = ok and type(slots) == "table" and tonumber(slots.SIDE_TOKENS) or 20480
  return side - M.SIDE_MARGIN_TOKENS - M.MAX_REPLY_TOKENS
end

---A diff text as files, each { path, head = lines before the first hunk, hunks = { lines..., changed },
---changed }. A new file shown without "@@" (collect_diff's untracked files) is one hunk. Joining every
---file's head and hunk lines with "\n" gives the text back unchanged.
---@param text string
function M.split_diff(text)
  local files, f, h = {}, nil, nil
  local function new_file(path)
    f, h = { path = path, head = {}, hunks = {}, changed = 0 }, nil
    table.insert(files, f)
  end
  for _, line in ipairs(vim.split(text or "", "\n", { plain = true })) do
    if line:find("^diff %-%-git ") then
      new_file(line:match("^diff %-%-git a/.- b/(.+)$") or "?")
      table.insert(f.head, line)
    else
      if not f then
        new_file("?")
      end
      if line:find("^@@ ") or (not h and f.plus and line:find("^[%+%- ]")) then
        h = { changed = 0 }
        table.insert(f.hunks, h)
      end
      if h then
        table.insert(h, line)
        if line:find("^[%+%-]") then
          h.changed, f.changed = h.changed + 1, f.changed + 1
        end
      else
        table.insert(f.head, line)
        if line:find("^%+%+%+ ") then
          f.plus = true
          f.path = line:match("^%+%+%+ b/(.+)$") or f.path
        end
      end
    end
  end
  return files
end

---Changed (+/-) lines in a diff text, file headers not counted.
---@param text string
---@return integer
function M.changed_lines(text)
  local n = 0
  for _, f in ipairs(M.split_diff(text)) do
    n = n + f.changed
  end
  return n
end

local function lines_size(t, upto)
  local n = 0
  for i = 1, upto or #t do
    n = n + #t[i] + 1
  end
  return n
end

---Cut a diff to `max_chars`, never inside a line: whole files first, those with the most changed
---lines first; then, of a file that doesn't fit, the hunks that do; when not even one hunk fits, the
---first hunk of the most-changed file up to a line end. Kept parts stay in their original order.
---Returns { text, left_files = { paths }, left_files_lines, partial = { { path, hunks, of, cut, lines } },
---left_lines }.
---@param text string
---@param max_chars integer
function M.fit_diff(text, max_chars)
  local files = M.split_diff(text)
  for _, f in ipairs(files) do
    f.head_size = lines_size(f.head)
    f.size = f.head_size
    for _, h in ipairs(f.hunks) do
      h.size = lines_size(h)
      f.size = f.size + h.size
    end
  end
  local order = {}
  for i in ipairs(files) do
    order[i] = i
  end
  table.sort(order, function(a, b)
    if files[a].changed ~= files[b].changed then
      return files[a].changed > files[b].changed
    end
    return a < b
  end)
  local keep, used = {}, 0
  for _, i in ipairs(order) do
    local f = files[i]
    if used + f.size <= max_chars then
      keep[i], used = true, used + f.size
    elseif #f.hunks > 0 and used + f.head_size < max_chars then
      local part, u = {}, used + f.head_size
      for j, h in ipairs(f.hunks) do
        if u + h.size <= max_chars then
          part[j], u = true, u + h.size
        end
      end
      if next(part) then
        keep[i], used = part, u
      end
    end
  end
  -- At least FILL_MIN_CHARS still free (big single-hunk files), or not even one hunk fit: the first
  -- left-out hunk of the most-changed file not kept whole, up to a line end. One such cut at most; less
  -- room than that isn't worth a cut hunk.
  if max_chars - used >= M.FILL_MIN_CHARS or next(keep) == nil then
    for _, i in ipairs(order) do
      local f = files[i]
      if keep[i] ~= true then
        local part = keep[i] or {}
        local room = max_chars - used - (keep[i] and 0 or f.head_size)
        local j = 1
        while part[j] do
          j = j + 1
        end
        local h, n = f.hunks[j], 0
        while h and n < #h and lines_size(h, n + 1) <= room do
          n = n + 1
        end
        if h and n > 1 then
          part[j] = n
          keep[i] = part
          break
        end
      end
    end
  end
  local out = { left_files = {}, left_files_lines = 0, partial = {}, left_lines = 0 }
  local lines = {}
  for i, f in ipairs(files) do
    local k = keep[i]
    if k == true then
      vim.list_extend(lines, f.head)
      for _, h in ipairs(f.hunks) do
        vim.list_extend(lines, h)
      end
    elseif k then
      vim.list_extend(lines, f.head)
      local p = { path = f.path, hunks = 0, of = #f.hunks, cut = false, lines = 0 }
      for j, h in ipairs(f.hunks) do
        if k[j] == true then
          vim.list_extend(lines, h)
        elseif k[j] then
          vim.list_extend(lines, vim.list_slice(h, 1, k[j]))
          p.cut = true
          for x = k[j] + 1, #h do
            p.lines = p.lines + (h[x]:find("^[%+%-]") and 1 or 0)
          end
        else
          p.hunks, p.lines = p.hunks + 1, p.lines + h.changed
        end
      end
      table.insert(out.partial, p)
      out.left_lines = out.left_lines + p.lines
    else
      table.insert(out.left_files, f.path)
      out.left_files_lines = out.left_files_lines + f.changed
      out.left_lines = out.left_lines + f.changed
    end
  end
  out.text = table.concat(lines, "\n")
  return out
end

local function names(list, max)
  local shown = vim.list_slice(list, 1, max)
  return table.concat(shown, ", ") .. (#list > max and (" and " .. (#list - max) .. " more") or "")
end

---What of the diff a pass doesn't see, in words ("3 files, 412 changed lines (a.tf, b.tf, c.sh); 5 of
---9 hunks of big.tf (230 changed lines)"), from collect_diff's cut (diff.omitted) and fit_diff's
---(`fd`); nil when nothing is left out.
---@return string?
function M.left_out_note(diff, fd)
  local files = vim.list_extend(vim.deepcopy(diff.omitted or {}), fd and fd.left_files or {})
  local parts = {}
  if #files > 0 then
    local n = (diff.omitted_lines or 0) + (fd and fd.left_files_lines or 0)
    table.insert(parts, string.format("%d file(s), %d changed line(s) (%s)", #files, n, names(files, 8)))
  end
  for _, p in ipairs(fd and fd.partial or {}) do
    local what = p.hunks > 0 and string.format("%d of %d hunk(s)%s", p.hunks, p.of, p.cut and " and the end of another" or "")
      or "the end of 1 hunk"
    table.insert(parts, string.format("%s of %s (%d changed line(s))", what, p.path, p.lines))
  end
  return #parts > 0 and table.concat(parts, "; ") or nil
end

local function cut_lines(s, max)
  if #s <= max then
    return s, nil
  end
  local nl = s:sub(1, max):match(".*()\n")
  local kept = nl and s:sub(1, nl - 1) or ""
  local rest = nl and s:sub(nl + 1) or s
  local left = select(2, rest:gsub("\n", "")) + ((rest ~= "" and rest:sub(-1) ~= "\n") and 1 or 0)
  return kept .. "\n[... " .. left .. " more line(s) left out to fit the request]", left
end

---The messages for one pass, cut to fit M.pass_budget(): first the docs (standards / spec / ticket),
---each in proportion and to no less than DOC_FLOOR_CHARS, then the diff (M.fit_diff). Never cuts inside
---a line. Returns { messages, before, after, budget, diff, doc, fd, left_out, docs_cut }: before/after are
---the estimated prompt tokens; left_out / docs_cut say in words what the model doesn't see.
---@param kind "standards"|"spec"
function M.fit_pass(kind, diff, doc, budget)
  budget = budget or M.pass_budget()
  local msgs = M.pass_messages(kind, diff, doc)
  local before = M.messages_tokens(msgs)
  local fit = { kind = kind, before = before, after = before, budget = budget, diff = diff, doc = doc, messages = msgs,
    left_out = M.left_out_note(diff, nil) }
  if before <= budget then
    return fit
  end
  local r = chars_per_token()
  local parts = doc.parts or { doc.text }
  local total = 0
  for _, p in ipairs(parts) do
    total = total + #p
  end
  local over = math.ceil((before - budget) * r)
  local new_parts, cut = {}, {}
  for _, p in ipairs(parts) do
    local want = math.max(M.DOC_FLOOR_CHARS, #p - math.ceil(over * #p / math.max(total, 1)))
    local s, left = cut_lines(p, want)
    table.insert(new_parts, s)
    if left then
      table.insert(cut, string.format("%s (%d line(s))", p:match("^### ([^\n]+)") or doc.label, left))
    end
  end
  if #cut > 0 then
    doc = vim.tbl_extend("force", doc, { text = table.concat(new_parts, "\n\n"), parts = new_parts })
    fit.docs_cut = table.concat(cut, ", ")
    msgs = M.pass_messages(kind, diff, doc)
  end
  local est = M.messages_tokens(msgs)
  if est > budget then
    -- The most diff whose whole request the estimate puts within the budget: a bisection on fit_diff's
    -- byte cap, every step re-estimated (lib/tokens.lua is >= 1.0x the real count on every measured
    -- sample, so estimate <= budget keeps the real count within it; SIDE_MARGIN_TOKENS is on top).
    -- Whichever fitting cut is largest by the estimate wins (fit_diff's greedy choice of files and hunks
    -- isn't strictly monotonic in the cap).
    local function try(cap)
      local fd = M.fit_diff(diff.text, cap)
      local d2 = vim.tbl_extend("force", diff, { text = fd.text, left_out = M.left_out_note(diff, fd) })
      local m = M.pass_messages(kind, d2, doc)
      return { fd = fd, diff = d2, messages = m, est = M.messages_tokens(m) }
    end
    local best = try(0)
    local lo, hi = 0, #diff.text
    while hi - lo > 64 do
      local mid = math.floor((lo + hi) / 2)
      local c = try(mid)
      if c.est <= budget then
        lo = mid
        if c.est > best.est then
          best = c
        end
      else
        hi = mid
      end
    end
    fit.diff, fit.left_out, fit.fd = best.diff, best.diff.left_out, best.fd
    msgs, est = best.messages, best.est
  end
  fit.doc, fit.messages, fit.after = doc, msgs, est
  return fit
end

---The report's / chat's line on what a fitted pass left out, or nil.
---@return string?
function M.fit_note(fit)
  if not fit then
    return nil
  end
  local parts = {}
  if fit.left_out then
    table.insert(parts, "not reviewed: " .. fit.left_out .. "; run /review on a narrower range")
  end
  if fit.docs_cut then
    table.insert(parts, "shortened to fit: " .. fit.docs_cut)
  end
  return #parts > 0 and table.concat(parts, "; ") or nil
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
  -- 4.4: quotes are checked against the diff's code lines and the spec/ticket text; standards
  -- findings against the parsed diff (one side of a hunk, touching a changed line).
  local ctx = { body = M.evidence(M.diff_body(diff.text)), with_removed = M.evidence(M.diff_body(diff.text, { removed = true })),
    whole = M.whole_files(diff.text), items = spec and spec.items or {}, parsed = M.parse_diff(diff.text) }
  -- Tool checks for the standards findings (opts.tool_checks = false: none, as before).
  if opts.tool_checks ~= false then
    ctx.checks = {}
  end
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
    local fit = result.fit and result.fit[kind]
    local note = M.fit_note(fit)
    return string.format("# Review %s: %s\n\nDiff: %s (%d file(s): %s%s%s)\n%s: %s\n%s%s%s\n", id, kind, diff.source, #diff.files,
      table.concat(diff.files, ", "), #diff.omitted > 0 and ("; not shown: " .. table.concat(diff.omitted, ", ")) or "",
      #(diff.skipped or {}) > 0 and ("; untracked files left out: " .. table.concat(diff.skipped, ", ")) or "",
      kind == "standards" and "Standards" or "Spec", doc.label, result.tests and ("Tests: " .. result.tests .. "\n") or "",
      fit and string.format("Request: ~%d tokens estimated, budget %d (slot 1)%s\n", fit.after, fit.budget,
        fit.after ~= fit.before and string.format(", cut from ~%d", fit.before) or "") or "",
      note and ("Not reviewed / shortened: " .. note .. "\n") or "")
  end
  local function write(kind, doc, body, usage)
    local findings, _, kept = M.findings_for(kind, body, ctx)
    if kind == "standards" and ctx.checks and type(kept) == "table" then
      -- Shellcheck's own findings on lines the model said nothing about (a failure here keeps the report).
      local ok_t, extra = pcall(M.tool_findings, ctx.checks, ctx.parsed, kept)
      if ok_t and #extra > 0 then
        local lines = {}
        for _, f in ipairs(extra) do
          table.insert(kept, f)
          table.insert(lines, f.line)
        end
        findings = (findings:gsub("^No findings%.", "No findings from the model.", 1)) .. "\n\n"
          .. "Found by shellcheck alone (run on every changed shell file; the model did not report these lines):\n"
          .. table.concat(lines, "\n")
      elseif not ok_t then
        table.insert(result.skipped, "shellcheck findings could not be added: " .. tostring(extra))
      end
    end
    result.kept = result.kept or {}
    result.kept[kind] = type(kept) == "table" and kept or nil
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
      if (result.findings.standards or ""):find("[tool: ", 1, true) then
        table.insert(parts, "\n[tool: ...] is a tool's check of the quoted added line(s): confirmed = a tool reports a defect "
          .. "there that names what the finding names; flagged = a tool reports a defect there, maybe a different one; "
          .. "not reproduced = tools that check more than syntax ran and report nothing there (a logic error can still "
          .. "be real); not checkable = no such tool could look.")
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
    -- Sized by tokens to slot 1's reserve: docs shortened first, then the diff by files and hunks.
    local fit = M.fit_pass(kind, diff, doc)
    result.fit = result.fit or {}
    result.fit[kind] = fit
    local fnote = M.fit_note(fit)
    if fnote then
      table.insert(result.skipped, (kind == "standards" and "standards" or "spec") .. " pass: " .. fnote)
    end
    require("local_ai.lib.llm_request").send({
      url = url,
      model = model,
      messages = fit.messages,
      max_tokens = M.MAX_REPLY_TOKENS,
      timeout_ms = M.PASS_TIMEOUT_MS,
      purpose = "review",
    }, function(text, err, usage)
      if text and kind == "standards" and ctx.checks then
        -- Run the tools for the files the kept findings are about, and shellcheck on every changed
        -- shell file (M.tool_findings reports what it finds there that the model didn't), then write.
        local _, _, found = M.verify_findings(text, ctx.parsed, ctx.whole)
        local files, seen = {}, {}
        for _, f in ipairs(found) do
          if f.file and not seen[f.file] then
            seen[f.file] = true
            table.insert(files, f.file)
          end
        end
        for _, pf in ipairs(ctx.parsed.files) do
          local p = pf.path
          if not seen[p] and not p:find("^/") and not ("/" .. p .. "/"):find("/%.%./") then
            local has_added = false
            for _, h in ipairs(pf.hunks) do
              for _, l in ipairs(h.new) do
                has_added = has_added or l.changed
              end
            end
            if has_added and is_shell(vim.fs.normalize(root .. "/" .. p), p) then
              seen[p] = true
              table.insert(files, p)
            end
          end
        end
        if #files > 0 then
          vim.notify("Review: checking " .. #files .. " file(s) with tools…", vim.log.levels.INFO)
        end
        -- Once only, whichever comes first: the checks' callback, or the fallback below.
        local fired = false
        local function after()
          if fired then
            return
          end
          fired = true
          local ok_w, werr = pcall(write, kind, doc, text, usage)
          if not ok_w then
            result.error = tostring(werr)
            table.insert(result.skipped, kind .. " pass: writing the report failed: " .. tostring(werr))
          end
          nxt()
        end
        local ok_chk, cerr = pcall(M.check_files, root, files, after, ctx.checks)
        if not ok_chk and not fired then
          ctx.checks = nil
          table.insert(result.skipped, "tool checks failed: " .. tostring(cerr))
          after()
        end
        return
      end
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
