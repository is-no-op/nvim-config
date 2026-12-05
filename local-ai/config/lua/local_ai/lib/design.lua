-- /design and /design-review (lib/skills.lua registers them): architecture decisions as ADRs with a
-- Mermaid diagram, and a review of one against a short AWS checklist.
--
-- Both chats have no tools: the facts they need are gathered here in code (the snapshot, the /grill
-- record, the glossary, ADR titles, the newest spec, the stack and a file list; for a review, the
-- design itself), and code saves the reply (like /retro: seen live, a 12B model wrote the document in
-- its reply and never saved it).
--   /design [topic]        -> .ai/adrs/<next>-<slug of the reply's title>.md
--   /design-review [path]  -> .ai/design-reviews/<date>-<design file name>.md
-- Code checks what it can tell for certain, so the model's misses don't matter there:
--   - region-bound services: CloudFront's ACM certificate and WAF web ACL, and Lambda@Edge, must be in
--     us-east-1. Measured 2026-12-03 on Gemma 4 12B: a design review found 6 of 7 planted problems
--     every run and always missed the CloudFront certificate's region;
--   - every finding the model writes must quote the design: a quote code can't find in it is marked;
--   - Mermaid node labels with ( ) are quoted (an unquoted `A[Lambda (Go)]` doesn't render).
local M = {}

M.DESIGN_DIR = "adrs"
M.REVIEW_DIR = "design-reviews"
M.CONTEXT_CHARS = 5000 -- the gathered context, before the snapshot
M.DESIGN_CHARS = 7000 -- the design text a review gets
M.QUOTE_NOTE = " **(quote not found in the design: check this finding)**"

local function ps()
  return require("local_ai.lib.plan_store")
end

local function read(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function write(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = io.open(path, "w")
  if not f then
    return false
  end
  f:write(text)
  f:close()
  return true
end

local function cap(s, n)
  s = vim.trim(s or "")
  return #s > n and (s:sub(1, n) .. "\n[... cut]") or s
end

M.SYSTEM = table.concat({
  "You are /design. Decide ONE architecture or infrastructure question and write it up as an ADR.",
  "Use the facts below (gathered by code); don't invent requirements. If a fact you need is missing and no sensible",
  "default exists, reply with at most 3 questions instead, and nothing else.",
  "Otherwise reply with the ADR only, in markdown, exactly these sections:",
  "# ADR <number>: <title>",
  "## Status (Proposed)",
  "## Context (the problem, constraints, numbers that matter: load, data size, latency, cost)",
  "## Options (2 or 3; for each: what it is, pros, cons)",
  "## Decision (the option chosen and why, in a few sentences)",
  "## Diagram (one ```mermaid flowchart of the chosen design: components and the data flow between them)",
  "## Consequences (what gets easier, what gets harder, risks)",
  "## Implementation (numbered steps, each small and testable, in build order)",
  "For AWS designs also state: the region(s), how many Availability Zones, where secrets live, what crosses the",
  "internet or AZ boundaries (egress cost), and any service limit the design depends on.",
  "Code saves your reply to the path given; when I ask for changes, reply with the whole revised ADR.",
}, "\n")

M.CHECKLIST = {
  "requirements: each requirement the design states (ordering, uptime, RPO/RTO, latency, sizes, durations): does the design as written meet it?",
  "region: a service that must live in one region (CloudFront's ACM certificate and WAF web ACL, Lambda@Edge: us-east-1), or data that must stay in a region",
  "limits: a hard service limit the design runs into: compare each number the design gives (job durations, payload or item sizes, request rates) with the limit of the service that handles it",
  "availability: a single point of failure (one AZ, one NAT gateway, one instance, a single-AZ database)",
  "egress: traffic that costs money or time (NAT gateway processing, cross-AZ or cross-region traffic, internet egress, no VPC endpoints)",
  "secrets: credentials in code, environment variables, task definitions, user data or Terraform state instead of Secrets Manager / SSM SecureString",
  "access: IAM wider than needed (*, service:*), or a public resource that should be private",
}

M.REVIEW_SYSTEM = table.concat({
  "You are /design-review. Check ONE design (below) against this checklist:",
  table.concat(vim.tbl_map(function(c)
    return "- " .. c
  end, M.CHECKLIST), "\n"),
  "Report only problems the design text shows. Each finding is one line:",
  '- [<checklist word>] "<exact words copied from the design>" — <what goes wrong>. Fix: <the change>',
  "The quote must be copied exactly from the design; code checks it. No quote, no finding.",
  "Don't repeat what code already found (listed below). Then one line: 'Checked: <checklist words with no problem>'.",
  "Reply with the review only, starting with '# Design review'; code saves it.",
}, "\n")

---A file name slug: lowercase words joined by '-', at most 6 words.
function M.slug(title)
  local words = {}
  for w in (title or ""):lower():gsub("[^%w]+", " "):gmatch("%S+") do
    table.insert(words, w)
    if #words == 6 then
      break
    end
  end
  return #words > 0 and table.concat(words, "-") or "design"
end

---Languages and tools the repo uses, from its files (cheap facts the model would spend tool rounds on).
local function stack(files)
  local seen, out = {}, {}
  local marks = {
    { "%.tf$", "Terraform" }, { "go%.mod$", "Go" }, { "Cargo%.toml$", "Rust" }, { "package%.json$", "Node" },
    { "pyproject%.toml$", "Python" }, { "requirements%.txt$", "Python" }, { "pom%.xml$", "Java" },
    { "Dockerfile$", "Docker" }, { "template%.ya?ml$", "CloudFormation/SAM" }, { "cdk%.json$", "CDK" },
    { "serverless%.ya?ml$", "Serverless Framework" }, { "%.github/workflows/", "GitHub Actions" },
  }
  for _, f in ipairs(files) do
    for _, m in ipairs(marks) do
      if f:find(m[1]) and not seen[m[2]] then
        seen[m[2]] = true
        table.insert(out, m[2])
      end
    end
  end
  return out
end

local function repo_files(root)
  local res = vim.system({ "git", "ls-files" }, { cwd = root, text = true }):wait(5000)
  local out = {}
  for l in ((res and res.code == 0 and res.stdout) or ""):gmatch("[^\n]+") do
    if not l:match("^%.ai/") then
      table.insert(out, l)
    end
  end
  return out
end

---Titles of the ADRs so far ("003-queue.md: ADR 3: Use SQS for the export queue").
local function adr_titles(root, ai)
  local dir = root .. "/" .. ai .. "/" .. M.DESIGN_DIR
  local out = {}
  if vim.fn.isdirectory(dir) == 1 then
    local names = vim.tbl_filter(function(n)
      return n:match("%.md$") ~= nil
    end, vim.fn.readdir(dir))
    table.sort(names)
    for _, n in ipairs(names) do
      local first = (read(dir .. "/" .. n) or ""):match("^#%s*([^\n]+)") or ""
      table.insert(out, n .. (first ~= "" and (": " .. first) or ""))
    end
  end
  return out
end

---The facts /design gets, gathered in code and capped at CONTEXT_CHARS.
---@return string
function M.context()
  local info = ps().get_plan_info()
  local root, ai = info.root, ".ai"
  local parts = {}
  local files = repo_files(root)
  local st = stack(files)
  table.insert(parts, "Stack (from the repo's files): " .. (#st > 0 and table.concat(st, ", ") or "unknown"))
  if #files > 0 then
    local shown = vim.list_slice(files, 1, 60)
    table.insert(parts, ("Repo files (%d%s):\n%s"):format(#files, #files > 60 and ", first 60" or "", table.concat(shown, "\n")))
  end
  local adrs = adr_titles(root, ai)
  table.insert(parts, "ADRs so far: " .. (#adrs > 0 and ("\n" .. table.concat(adrs, "\n")) or "none"))
  local grill = read(root .. "/" .. ai .. "/grill/" .. ps().sanitize_branch(info.branch or "work") .. ".md")
  if grill and vim.trim(grill) ~= "" then
    table.insert(parts, "Agreed in /grill:\n```markdown\n" .. cap(grill, 1500) .. "\n```")
  end
  local glossary = read(root .. "/" .. ai .. "/glossary.md")
  if glossary and vim.trim(glossary) ~= "" then
    table.insert(parts, "Glossary:\n" .. cap(glossary, 800))
  end
  local specs = ps().repo_state().specs
  if #specs > 0 then
    local rel = ai .. "/specs/" .. specs[#specs]
    table.insert(parts, "Newest spec (" .. rel .. "):\n```markdown\n" .. cap(read(root .. "/" .. rel), 1500) .. "\n```")
  end
  local text = table.concat(parts, "\n\n")
  return #text > M.CONTEXT_CHARS and (text:sub(1, M.CONTEXT_CHARS) .. "\n[... cut]") or text
end

-- ---- checks by code ----

---The first line of `text` that matches any of `pats` (lowercased), trimmed: the quote for a finding.
local function line_with(text, pats)
  for l in text:gmatch("[^\n]+") do
    local low = l:lower()
    for _, p in ipairs(pats) do
      if low:find(p) then
        local t = vim.trim(l:gsub("^[%s%-%*#>]+", ""))
        return #t > 160 and t:sub(1, 160) or t
      end
    end
  end
end

---Findings code can tell for certain from the design text: region-bound services outside us-east-1.
---@param text string
---@return string[] finding lines in the review's format
function M.code_findings(text)
  local low = (text or ""):lower()
  local out = {}
  if low:find("us%-east%-1") then
    return out
  end
  local cloudfront = low:find("cloudfront") ~= nil
  local function add(pats, why)
    local q = line_with(text, pats)
    if q then
      table.insert(out, ('- [region] "%s" — %s'):format(q, why))
    end
  end
  if cloudfront and (low:find("acm") or low:find("certificate")) then
    add({ "acm", "certificate" }, "CloudFront uses ACM certificates only from us-east-1 (N. Virginia); a certificate issued in another region can't be attached. Fix: request the certificate in us-east-1 (a second provider alias in Terraform).")
  end
  if cloudfront and low:find("waf") then
    add({ "waf" }, "a WAF web ACL for CloudFront must be created in us-east-1 (scope CLOUDFRONT). Fix: create the web ACL in us-east-1.")
  end
  if low:find("lambda@edge") then
    add({ "lambda@edge" }, "Lambda@Edge functions must be created in us-east-1. Fix: deploy the function to us-east-1 (CloudFront replicates it).")
  end
  return out
end

---Mark each finding line whose quote isn't in the design.
---@param reply string the model's review
---@param design string the design text
---@return string reply, integer marked
function M.verify_quotes(reply, design)
  local rv = require("local_ai.lib.review")
  local ev = rv.evidence(design, true)
  local out, marked = {}, 0
  for _, l in ipairs(vim.split(reply, "\n", { plain = true })) do
    if l:match("^%s*[%-%*]%s+%[") or l:match('^%s*[%-%*]%s+"') or l:match("^%s*%d+[%.%)]%s+%[") then
      local q = rv.verified_quote(l, function(s)
        return rv.match_quote(s, ev, true)
      end)
      if not q then
        l = l .. M.QUOTE_NOTE
        marked = marked + 1
      end
    end
    table.insert(out, l)
  end
  return table.concat(out, "\n"), marked
end

---Quote flowchart node labels holding ( ): `A[Lambda (Go)]` -> `A["Lambda (Go)"]`. Shapes that use
---parentheses themselves ([( )], (( )), ( )) are left alone.
---@param text string
---@return string text, integer fixed
function M.fix_mermaid(text)
  local fixed = 0
  local out = text:gsub("```mermaid\n(.-)```", function(body)
    local first = body:match("^%s*(%S+)") or ""
    if first ~= "flowchart" and first ~= "graph" then
      return nil
    end
    body = body:gsub("([%w_]+)%[([^%[%]\"\n]+)%]", function(id, label)
      if label:find("[%(%)]") and not (label:sub(1, 1) == "(" and label:sub(-1) == ")") then
        fixed = fixed + 1
        return id .. '["' .. label .. '"]'
      end
    end)
    return "```mermaid\n" .. body .. "```"
  end)
  return out, fixed
end

M.ADR_SECTIONS = { "Context", "Options", "Decision", "Diagram", "Consequences", "Implementation" }

---Sections an ADR reply lacks.
function M.missing_sections(text)
  local out = {}
  for _, s in ipairs(M.ADR_SECTIONS) do
    if not text:find("\n##%s*" .. s) then
      table.insert(out, s)
    end
  end
  if not text:find("```mermaid", 1, true) then
    table.insert(out, "a ```mermaid diagram")
  end
  return out
end

local function last_reply(chat)
  for i = #chat.messages, 1, -1 do
    local m = chat.messages[i]
    if (m.role == "llm" or m.role == "assistant") and type(m.content) == "string" and #vim.trim(m.content) > 80 then
      return vim.trim(m.content)
    end
  end
end

-- ---- the skills' prompts ----

---/design's first message; arms the chat so code saves its ADR.
function M.design_prompt(context)
  local topic = context and type(context.user_prompt) == "string" and vim.trim(context.user_prompt) or ""
  local number = ps().next_number(M.DESIGN_DIR)
  ps().arm_skill_chat("design", { number = number, topic = topic })
  return ps().SKILL_PROMPT_PREFIX .. "\n" .. ps().repo_snapshot(nil, { suggest = false })
    .. "\n\n" .. M.context()
    .. "\n\nQuestion to decide: " .. (topic ~= "" and topic or "(none given: ask me what to design)")
    .. "\nADR number: " .. number
    .. "\nCode saves your ADR to: .ai/adrs/" .. number .. "-<slug of your title>.md"
end

---The design to review: the path named, else the newest ADR. Only files inside the repo.
---@return string? rel, string? text
function M.review_target(named)
  local info = ps().get_plan_info()
  local rel = (named or ""):match("%S+")
  if not rel then
    local adrs = ps().repo_state().adrs
    rel = #adrs > 0 and (".ai/adrs/" .. adrs[#adrs]) or nil
  end
  if not rel then
    return nil
  end
  local abs = vim.fs.normalize(rel:sub(1, 1) == "/" and rel or (info.root .. "/" .. rel))
  local root = vim.fs.normalize(info.root)
  if abs:sub(1, #root + 1) ~= root .. "/" or abs:find("/%.%./") then
    return nil
  end
  local text = read(abs)
  if not text then
    return nil
  end
  return abs:sub(#root + 2), text
end

---/design-review's first message; arms the chat so code checks the quotes and saves the review.
function M.review_prompt(context)
  local named = context and type(context.user_prompt) == "string" and vim.trim(context.user_prompt) or ""
  local rel, text = M.review_target(named)
  if not rel then
    ps().arm_skill_chat("design-review", {})
    return ps().SKILL_PROMPT_PREFIX .. "\n" .. ps().repo_snapshot(nil, { suggest = false })
      .. "\n\nNo design to review" .. (named ~= "" and (": " .. named .. " is not a file in this repo.") or ": there is no ADR yet.")
      .. " Ask me which file holds the design, and stop."
  end
  local design = cap(text, M.DESIGN_CHARS)
  local found = M.code_findings(design)
  local path = ("%s/%s/%s-%s"):format(".ai", M.REVIEW_DIR, os.date("%Y-%m-%d"), (rel:match("([^/]+)$") or "design.md"):gsub("%.%w+$", "") .. ".md")
  ps().arm_skill_chat("design-review", { path = path, design = rel, text = design, found = found })
  return ps().SKILL_PROMPT_PREFIX
    .. "\nDesign (" .. rel .. "):\n```markdown\n" .. design .. "\n```"
    .. "\n\nAlready found by code: " .. (#found > 0 and ("\n" .. table.concat(found, "\n")) or "nothing")
    .. "\n\nCode saves your review to: " .. path
end

-- ---- saving replies (CodeCompanionChatDone, lib/plan_store.lua) ----

---A /design turn ended: save the ADR in the reply. Questions (no Decision section) are not saved; a
---revised ADR later in the same chat replaces the file this chat wrote.
---@return string? rel path written
function M.save_design(chat)
  local meta = chat and ps().skill_meta(chat.bufnr)
  if not meta or ps().skill_chat(chat.bufnr) ~= "design" then
    return nil
  end
  local reply = last_reply(chat)
  if not reply or not reply:find("\n##%s*Decision") then
    return nil
  end
  reply = reply:gsub("^```markdown\n(.*)\n```$", "%1")
  local title = reply:match("^#%s*([^\n]+)") or meta.topic or "design"
  title = vim.trim((title:gsub("^ADR%s*%d*%s*[:%-]?%s*", "")))
  if not reply:find("^#") then
    reply = "# ADR " .. tonumber(meta.number) .. ": " .. title .. "\n\n" .. reply
  end
  local fixed
  reply, fixed = M.fix_mermaid(reply)
  local info = ps().get_plan_info()
  local rel = meta.saved or (".ai/" .. M.DESIGN_DIR .. "/" .. meta.number .. "-" .. M.slug(title) .. ".md")
  if not meta.saved and vim.fn.filereadable(info.root .. "/" .. rel) == 1 then
    return nil -- never overwrite an ADR this chat didn't write
  end
  if not write(info.root .. "/" .. rel, reply .. "\n") then
    return nil
  end
  meta.saved = rel
  local missing = M.missing_sections("\n" .. reply)
  vim.notify(("/design: saved to %s.%s%s"):format(rel,
    fixed > 0 and (" Quoted " .. fixed .. " Mermaid label(s) with ( ).") or "",
    #missing > 0 and (" Missing: " .. table.concat(missing, ", ") .. ".") or ""), vim.log.levels.INFO)
  return rel
end

---A /design-review turn ended: mark findings whose quote isn't in the design, put code's findings
---first, and save. A later turn in the same chat replaces the file.
---@return string? rel path written
function M.save_review(chat)
  local meta = chat and ps().skill_meta(chat.bufnr)
  if not meta or not meta.path or ps().skill_chat(chat.bufnr) ~= "design-review" then
    return nil
  end
  local reply = last_reply(chat)
  if not reply then
    return nil
  end
  local info = ps().get_plan_info()
  local abs = info.root .. "/" .. meta.path
  if not meta.saved and vim.fn.filereadable(abs) == 1 then
    return nil
  end
  local marked
  reply, marked = M.verify_quotes(reply, meta.text or "")
  if not reply:find("^#") then
    reply = "# Design review: " .. (meta.design or "") .. "\n\n" .. reply
  end
  local head, rest = reply:match("^([^\n]*)\n?(.*)$")
  local body = head .. "\n\nDesign: " .. (meta.design or "?") .. "\n"
  if meta.found and #meta.found > 0 then
    body = body .. "\n## Found by code\n" .. table.concat(meta.found, "\n") .. "\n\n## Found by the model\n"
  end
  body = body .. rest
  if not write(abs, vim.trim(body) .. "\n") then
    return nil
  end
  meta.saved = meta.path
  vim.notify(("/design-review: saved to %s.%s"):format(meta.path,
    marked > 0 and (" " .. marked .. " finding(s) quote text that isn't in the design: marked.") or ""), vim.log.levels.INFO)
  return meta.path
end

return M
