-- Measures /review's false-alarm and miss rates on the seeded set (tests/review_seeds.lua).
-- Started by tests/review-precision.sh (read it for the options); not part of tests/run.sh.
--
-- Each case becomes a throwaway git repo (base committed, change uncommitted) and gets a full
-- /review run (lib/review.lua: standards pass, code's quote and failing-condition checks, tool
-- checks; no spec, no test command, no chat). Scored per case:
--   correct code: a false alarm when any finding survives code's checks (and, for comparison, when
--                 the raw reply had any finding line before them)
--   buggy code:   a miss when no surviving finding quotes the bug line (raw: no finding line has it)
-- With REVIEW_PRECISION_FAKE=1 a fake server sends each case's ideal reply (no model): a self-test of
-- the set, the checks and the scoring, which must come out at 0% false alarms and 0% misses.
local HERE = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h")
local seeds = dofile(HERE .. "/review_seeds.lua")
local rv = require("local_ai.lib.review")

local FAKE = vim.env.REVIEW_PRECISION_FAKE == "1"
local RUNS = tonumber(vim.env.REVIEW_PRECISION_RUNS or "1") or 1
local OUT = vim.env.REVIEW_PRECISION_OUT
local TOOLS = vim.env.REVIEW_PRECISION_TOOLS ~= "0"
local PROBE = vim.env.REVIEW_PRECISION_PROBE ~= "0"
local slots = require("local_ai.lib.slots")
local BUDGET = rv.pass_budget()
local ONLY = {}
for id in (vim.env.REVIEW_PRECISION_ONLY or ""):gmatch("[^,%s]+") do
  ONLY[id] = true
end
vim.notify = function() end -- progress messages would clutter the report

local function rd(p)
  local f = io.open(p)
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local cases = vim.tbl_filter(function(c) return next(ONLY) == nil or ONLY[c.id] end, seeds.cases)
local unknown = vim.tbl_filter(function(id) return not vim.iter(seeds.cases):any(function(c) return c.id == id end) end, vim.tbl_keys(ONLY))
if #unknown > 0 or #cases == 0 then
  print("FAIL unknown case id(s): " .. table.concat(unknown, ", "))
  vim.cmd("cquit 2")
end

local url, model, srv, reply_file, tmp
if FAKE then
  tmp = vim.fn.tempname()
  vim.fn.mkdir(tmp, "p")
  reply_file = tmp .. "/reply"
  local f = io.open(reply_file, "w")
  f:write("No findings.")
  f:close()
  srv = vim.system({ "python3", HERE .. "/fake_llama.py", tmp .. "/port", reply_file, tmp .. "/requests.log" })
  vim.wait(5000, function() return (rd(tmp .. "/port") or "") ~= "" end, 50)
  url, model = "http://127.0.0.1:" .. rd(tmp .. "/port") .. "/v1/chat/completions", "fake"
else
  url, model = require("local_ai.lib.llm_request").endpoint(nil)
end

local start_dir = vim.fn.getcwd()
local scores, rows = {}, {}
local t_start = vim.uv.hrtime()
for run = 1, RUNS do
  for _, case in ipairs(cases) do
    if FAKE then
      local f = io.open(reply_file, "w")
      f:write(case.ideal)
      f:close()
    end
    local dir = seeds.materialize(case)
    vim.cmd.cd(vim.fn.fnameescape(dir))
    if FAKE and TOOLS and case.kind == "correct" and run == 1 then
      -- Self-test of the set: the tools must find nothing on the lines a correct case changes.
      local checks
      rv.check_files(dir, vim.tbl_keys(case.change), function(c) checks = c end)
      vim.wait(120000, function() return checks ~= nil end, 50)
      for path, c in pairs(checks or {}) do
        for _, is in ipairs(c.issues) do
          table.insert(scores, { id = case.id, kind = "self-test", error = path .. ":" .. tostring(is.line) .. " " .. is.msg })
          print("FAIL " .. case.id .. ": a tool flags correct code: " .. path .. ":" .. tostring(is.line) .. " " .. is.msg)
        end
      end
    end
    local result
    local t0 = vim.uv.hrtime()
    local started = rv.run({ url = url, model = model, open_chat = false, test_cmd = false, tool_checks = TOOLS,
      on_done = function(r) result = r end })
    if started then
      vim.wait(rv.PASS_TIMEOUT_MS + 120000, function() return result ~= nil end, 100)
    end
    local s = seeds.score(case, result or { error = started and "timed out" or "did not start" })
    s.run, s.secs = run, (vim.uv.hrtime() - t0) / 1e9
    s.reply = result and result.raw and result.raw.standards or ""
    s.findings = result and result.findings and result.findings.standards or ""
    -- The server's own prompt count (usage.prompt_tokens) next to code's estimate, per request.
    s.prompt = result and result.prompt_tokens and result.prompt_tokens.standards or nil
    local fit = result and result.fit and result.fit.standards or nil
    s.est = fit and fit.after or nil
    table.insert(scores, s)
    local outcome
    if s.error then
      outcome = "ERROR " .. tostring(s.error)
    elseif case.kind == "correct" then
      outcome = s.false_alarm and "FALSE ALARM" or "ok"
    else
      outcome = s.hit and "hit" or "MISS"
    end
    local tool = "-"
    if case.kind == "buggy" and s.hit and s.hit_verdict then
      tool = s.hit_verdict:match("^(not %a+)") or s.hit_verdict:match("^(%a+)") or "-"
    end
    table.insert(rows, string.format("| %d | %s | %s | %s | %s | %d | %d | %s | %s | %s | %.0f |", run, case.id, case.lang, case.kind, outcome,
      s.raw, s.kept, tool, s.prompt and tostring(s.prompt) or "?", s.est and tostring(s.est) or "?", s.secs))
    print(string.format("info run %d %-26s %-8s %-11s raw=%d kept=%d prompt=%s est=%s %.0fs", run, case.id, case.kind, outcome, s.raw, s.kept,
      tostring(s.prompt or "?"), tostring(s.est or "?"), s.secs))
    if FAKE and case.kind == "buggy" and case.tool and TOOLS then
      local want, got = case.tool, s.hit_verdict or ""
      if got:sub(1, #want) ~= want then
        table.insert(scores, { id = case.id, kind = "self-test", error = "tool verdict " .. got .. " (want " .. want .. ")" })
        print("FAIL " .. case.id .. ": tool verdict '" .. got .. "', expected '" .. want .. "'")
      end
    end
    vim.cmd.cd(vim.fn.fnameescape(start_dir))
    vim.fn.delete(dir, "rf")
  end
end

-- Budget probe (not scored): one diff far over slot 1's budget, to see the cut prompt's real size.
local probe
if PROBE and next(ONLY) == nil then
  local files = {}
  for f = 1, 5 do
    local l = {}
    for r = 1, 80 do
      local n = (f - 1) * 80 + r
      table.insert(l, string.format('resource "aws_s3_bucket" "b%d" {\n  bucket = "example-bucket-%d"\n  tags = {\n    Name = "bucket %d"\n    Env  = var.env\n  }\n}\n', n, n, n))
    end
    files["infra/buckets" .. f .. ".tf"] = table.concat(l, "\n")
  end
  local dir = seeds.materialize({ id = "budget-probe", base = {}, change = files })
  if FAKE then
    local f = io.open(reply_file, "w")
    f:write("No findings.")
    f:close()
  end
  vim.cmd.cd(vim.fn.fnameescape(dir))
  local result
  local t0 = vim.uv.hrtime()
  local started = rv.run({ url = url, model = model, open_chat = false, test_cmd = false, tool_checks = false,
    on_done = function(r) result = r end })
  if started then
    vim.wait(rv.PASS_TIMEOUT_MS + 120000, function() return result ~= nil end, 100)
  end
  vim.cmd.cd(vim.fn.fnameescape(start_dir))
  vim.fn.delete(dir, "rf")
  local fit = result and result.fit and result.fit.standards or {}
  local chars = 0
  for _, text in pairs(files) do
    chars = chars + #text
  end
  probe = { chars = chars, before = fit.before, est = fit.after, prompt = result and result.prompt_tokens and result.prompt_tokens.standards,
    note = rv.fit_note(fit), error = not result and "timed out" or result.error, secs = (vim.uv.hrtime() - t0) / 1e9 }
  print(string.format("info budget probe: %d-char diff, estimate %s -> %s, server prompt %s, %.0fs%s", chars, tostring(probe.before),
    tostring(probe.est), tostring(probe.prompt), probe.secs, probe.error and (" ERROR " .. tostring(probe.error)) or ""))
end

local t = seeds.summarize(scores)
-- Per language: false alarms on correct code, misses on buggy code (after code's checks; raw in brackets).
local by_lang, lang_order = {}, {}
for _, s in ipairs(scores) do
  if s.run and s.lang then
    if not by_lang[s.lang] then
      by_lang[s.lang] = { correct = 0, fa = 0, raw_fa = 0, buggy = 0, miss = 0, raw_miss = 0, errors = 0 }
      table.insert(lang_order, s.lang)
    end
    local L = by_lang[s.lang]
    if s.error then
      L.errors = L.errors + 1
    elseif s.kind == "correct" then
      L.correct, L.fa, L.raw_fa = L.correct + 1, L.fa + (s.false_alarm and 1 or 0), L.raw_fa + (s.raw_false_alarm and 1 or 0)
    else
      L.buggy, L.miss, L.raw_miss = L.buggy + 1, L.miss + (s.hit and 0 or 1), L.raw_miss + (s.raw_hit and 0 or 1)
    end
  end
end
local function pct(a, b) return b > 0 and string.format("%d/%d = %.0f%%", a, b, 100 * a / b) or "-" end
-- Prompt sizes: the server's count against the budget code sized the prompt to.
local tok = { n = 0, max = 0, over = 0, ratio_lo = math.huge, ratio_hi = 0, missing = 0 }
local function count_tokens(prompt, est)
  if not prompt then
    tok.missing = tok.missing + 1
    return
  end
  tok.n, tok.max = tok.n + 1, math.max(tok.max, prompt)
  if prompt > BUDGET then
    tok.over = tok.over + 1
  end
  if est and est > 0 then
    tok.ratio_lo, tok.ratio_hi = math.min(tok.ratio_lo, prompt / est), math.max(tok.ratio_hi, prompt / est)
  end
end
for _, s in ipairs(scores) do
  if s.run and not s.error then
    count_tokens(s.prompt, s.est)
  end
end
if probe and not probe.error then
  count_tokens(probe.prompt, probe.est)
end
local function verdict_split(m)
  local parts = {}
  for _, k in ipairs({ "confirmed", "flagged", "not reproduced", "not checkable", "not checkable (tool failed)", "-" }) do
    if m[k] then
      table.insert(parts, k .. " " .. m[k])
    end
  end
  return #parts > 0 and table.concat(parts, ", ") or "none"
end
local lines = {
  "# /review precision on the seeded set",
  "",
  string.format("- Date: %s", os.date("%Y-%m-%d %H:%M")),
  string.format("- Server: %s (model %s)%s", FAKE and "fake (ideal replies, no model)" or url, tostring(model), TOOLS and "" or "; tool checks off"),
  string.format("- Cases: %d correct, %d buggy; runs: %d; time: %.0f s", t.correct, t.buggy, RUNS, (vim.uv.hrtime() - t_start) / 1e9),
  "",
  "| | after code's checks | raw model reply |",
  "|---|---|---|",
  string.format("| False alarms (correct code flagged) | %d/%d = %.0f%% | %d/%d = %.0f%% |", t.fa, t.correct, t.fa_rate, t.raw_fa, t.correct, t.raw_fa_rate),
  string.format("| Misses (bug not quoted by any finding) | %d/%d = %.0f%% | %d/%d = %.0f%% |", t.miss, t.buggy, t.miss_rate, t.raw_miss, t.buggy, t.raw_miss_rate),
  "",
  "- Tool verdicts on findings about correct code: " .. verdict_split(t.fa_verdicts),
  "- Tool verdicts on hits (findings about the real bug): " .. verdict_split(t.hit_verdicts),
  "  (a verdict helps only if it splits these two rows; \"not reproduced\" never clears a finding)",
  string.format("- Extra findings on buggy cases (about other lines): %d; errors: %d", t.extra, t.errors),
  string.format("- Precision (findings about a real bug / all findings kept): %d/%d = %.0f%%", t.hit_findings, t.findings, t.precision),
  (function()
    local parts = {}
    for tool, f in pairs(t.tool_failures) do
      table.insert(parts, string.format("%s %d (%s)", tool, f.n, f.why ~= "" and f.why or "no message"))
    end
    table.sort(parts)
    return "- Tools that failed to run (the environment or the tool, not the code): " .. (#parts > 0 and table.concat(parts, "; ") or "none")
  end)(),
  string.format("- Prompt tokens (server's count, %d request(s)%s): max %d; over the %d-token budget: %d (slot 1: %d incl. the %d-token reply); server/estimate %s",
    tok.n, tok.missing > 0 and (", " .. tok.missing .. " without a count") or "", tok.max, BUDGET, tok.over, slots.SIDE_TOKENS, rv.MAX_REPLY_TOKENS,
    tok.n > 0 and tok.ratio_hi > 0 and string.format("%.2f-%.2f", tok.ratio_lo, tok.ratio_hi) or "-"),
  probe and string.format("- Budget probe (not scored): %d-char diff; estimate %s tokens before the cut, %s sent; server counted %s%s%s",
    probe.chars, tostring(probe.before or "?"), tostring(probe.est or "?"), tostring(probe.prompt or "?"),
    probe.note and ("; " .. probe.note) or "", probe.error and ("; ERROR " .. tostring(probe.error)) or "") or "- Budget probe: not run",
  "",
  "| Lang | False alarms (raw) | Misses (raw) | Errors |",
  "|---|---|---|---|",
}
for _, lang in ipairs(lang_order) do
  local L = by_lang[lang]
  table.insert(lines, string.format("| %s | %s (%s) | %s (%s) | %d |", lang, pct(L.fa, L.correct), pct(L.raw_fa, L.correct),
    pct(L.miss, L.buggy), pct(L.raw_miss, L.buggy), L.errors))
end
local HEAD_LINES = #lines
vim.list_extend(lines, {
  "",
  "| Run | Case | Lang | Kind | Outcome | Raw findings | Kept | Hit's tool verdict | Server prompt tokens | Estimated | Secs |",
  "|---|---|---|---|---|---|---|---|---|---|---|",
})
vim.list_extend(lines, rows)
table.insert(lines, "")
table.insert(lines, "## Findings per case")
for _, s in ipairs(scores) do
  if s.run then
    table.insert(lines, string.format("\n### %s (run %d, %s)\n\nRaw reply:\n\n```\n%s\n```\n\nAfter code's checks:\n\n```\n%s\n```",
      s.id, s.run, s.kind, vim.trim(s.reply or ""), vim.trim(s.findings or "")))
  end
end
local report = table.concat(lines, "\n") .. "\n"
if not OUT or OUT == "" then
  OUT = (vim.env.TMPDIR or "/tmp"):gsub("/$", "") .. "/review-precision-" .. os.date("%Y%m%d-%H%M%S") .. ".md"
end
local f = io.open(OUT, "w")
if f then
  f:write(report)
  f:close()
end
for i = 1, HEAD_LINES do
  print("info " .. lines[i])
end
print("info report: " .. OUT)

if srv then
  pcall(function() srv:kill(15) end)
  vim.fn.delete(tmp, "rf")
end
local bad = t.errors > 0 or (FAKE and (t.fa > 0 or t.miss > 0)) or (not FAKE and tok.over > 0) or (probe and probe.error ~= nil)
print(string.format("RESULT review_precision: false alarms %d/%d, misses %d/%d, errors %d, prompts over budget %d", t.fa, t.correct, t.miss, t.buggy, t.errors, tok.over))
vim.cmd("cquit " .. (bad and 1 or 0))
