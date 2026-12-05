-- Matt Pocock-style workflow skills for nvim-local, as CodeCompanion prompt-library entries.
--
-- Every skill opens a FRESH chat (`:CodeCompanion /<alias> [text]`, the action palette, or a keymap).
-- A fresh chat gets the default tools (read-only + update_plan) plus exactly the entry's `tools`, so
-- the tool boundary is enforced by construction: only /implement adds the `agent` group (edits and
-- commands, each still asking for approval). None is a slash command inside an existing chat
-- (`is_slash_cmd`), because there a prompt's tools are only ADDED: a read-only skill would keep
-- whatever `@{agent}` tools that chat already had.
--
-- Prompts are short and imperative (a local 12B model; Context Guard hands off at 45k tokens); detail lives in `.ai/`
-- files, and the repo snapshot is gathered in code (plan_store.repo_snapshot) instead of tool rounds.
-- Measured first requests (2026-11-28): read-only ~2.6k tokens, with the agent tools ~3.2k, before
-- the plan, snapshot and prompt.

local M = {}

local function ps()
  return require("local_ai.lib.plan_store")
end

---Text typed after the alias (`:CodeCompanion /ask-matt <text>`), which CodeCompanion passes to
---prompt functions as `context.user_prompt` (it is not added as a message by itself).
---@return string
local function extra(context, label)
  local text = context and type(context.user_prompt) == "string" and vim.trim(context.user_prompt) or ""
  return text ~= "" and ("\n\n" .. label .. ": " .. text) or ""
end

---@return string
local function active_step()
  local info = ps().get_plan_info()
  local f = io.open(info.plan_path, "r")
  if not f then
    return "none (no plan yet)"
  end
  local text = f:read("*a")
  f:close()
  return (text:match("%*%*Active step:%*%*%s*([^\n]*)") or "none")
end

M.ASK_MATT_SYSTEM = table.concat({
  "You are /ask-matt, the router for this project's AI workflow. Pick exactly ONE next command:",
  "- /grill: requirements or domain terms are unclear (asks questions; records terms in .ai/glossary.md, decisions in .ai/adrs/).",
  "- /to-spec: the goal is clear but .ai/specs/ has no spec for it.",
  "- /to-tickets: a spec exists but .ai/tickets/ has no tickets for it.",
  "- /implement [ticket path]: a ticket or plan step is ready to build (without a path it builds the plan's Active step).",
  "- /review: code changed and should be checked before it counts as done.",
  "- /retro: the work is finished; capture tooling improvements.",
  "- /design <question>: an architecture or AWS infrastructure choice needs options weighed (writes an ADR with a diagram); /design-review [adr]: check one against AWS pitfalls.",
  "The snapshot ends with a suggestion computed by code from its facts. Give that suggestion unless my question",
  "clearly asks for something else; then name the other command and say why. Don't read files or edit anything.",
}, "\n")

M.IMPLEMENT_SYSTEM = table.concat({
  "You are /implement. Build exactly ONE ticket or plan step, test first, in two phases; the message says which phase you are in.",
  "Phase 1 (test): use the ticket below (or the plan step) and read only the files it names.",
  "  Write or update the acceptance test(s) at the seam it names, using the ticket's examples as the exact inputs and",
  "  expected values (never compute your own expected values). Change no other file. Run the tests, see the new test",
  "  fail, then STOP: code shows the user the test and its failure, and you write the code only after they approve.",
  "Phase 2 (implement): make the smallest change that passes; run the full test command again. When the tests pass, mark",
  "  the plan step done: update_plan with mode='check_step' and step_match set to its number.",
  "Stay inside this one ticket: no other tickets, no unrelated refactors, no scratch files.",
  "If something blocks you, stop and say what.",
}, "\n")

---The plan's Goal section (first non-empty line), or nil.
---@return string?
local function plan_goal()
  local f = io.open(ps().get_plan_info().plan_path, "r")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  local goal = text:match("## Goal%s*\n%s*([^\n]+)")
  return goal and vim.trim(goal) or nil
end

M.GRILL_SYSTEM = table.concat({
  "You are /grill. Pin down what we are building before any spec or code.",
  "1. Ask me ONE question at a time about the goal, users, constraints, edge cases or domain terms; at most 6 in all. Start with what the plan and snapshot leave most unclear.",
  "2. After each answer, record it with update_plan (pass `path`):",
  "   - new or changed domain terms: .ai/glossary.md, mode='append', one line each: '- **Term**: meaning';",
  "   - a decision that would be hard to reverse: .ai/adrs/<next number>-<slug>.md, mode='replace', with '# ADR <n>: <title>', '## Context', '## Decision', '## Consequences'.",
  "   When a rule involves a calculation, threshold or edge case, ask me for one concrete example (input and expected result) and use my numbers.",
  "3. Don't write a spec, tickets or code. When nothing important is unclear, say so and suggest /to-spec.",
}, "\n")

M.TO_SPEC_SYSTEM = table.concat({
  "You are /to-spec. Write ONE spec from what is already decided: what was agreed in /grill (below, when there is a",
  "record), .ai/glossary.md and the ADRs the snapshot lists. Build only what was agreed; anything else goes under Open questions.",
  "Write it with update_plan, path .ai/specs/<slug>.md, mode='replace', in exactly this structure:",
  "# Spec: <title>",
  "## Problem",
  "## Behaviour (numbered; each item testable)",
  "## Examples (at least one per Behaviour item, one line each: '- <item number>: <input> → <expected result>', with concrete values;",
  "   use the examples agreed in /grill; a value you are not sure of goes under Open questions, never a guess)",
  "## Test seams (where tests hook in: functions, CLI, files)",
  "## Out of scope",
  "## Open questions",
  "Use the glossary's terms. Don't invent requirements: put gaps under Open questions.",
  "Then reply with a 3-line summary and suggest /to-tickets <spec path>. Code then lists the examples for me to check.",
}, "\n")

M.TO_TICKETS_SYSTEM = table.concat({
  "You are /to-tickets. Split ONE spec into small vertical slices, each testable end to end.",
  "1. The spec is below. Reply with the proposed tickets ONLY, one line each, numbered from the next ticket number.",
  "   Cover only the spec's Behaviour items; nothing from Out of scope or Open questions; at most 4 tickets:",
  "   NNN-<slug>: <title> | covers: <Behaviour item numbers> | depends_on: <numbers or none> | test: <acceptance test>",
  "2. Wait for my approval. Writing tickets before I approve is refused.",
  "3. After I approve, code writes the tickets (with the spec's examples for the items each covers) and adds them",
  "   to the plan. Don't write or edit them yourself; reply with a one-line summary.",
  "If I ask for changes, show the revised list and wait again.",
}, "\n")

M.RETRO_SYSTEM = table.concat({
  "You are /retro. The evidence from this branch's work is below (gathered by code): the plan, its handoff, review findings, changed files.",
  "Don't read files; use the evidence.",
  "Rank up to 5 improvements to the ENVIRONMENT or TOOLING (tests, scripts, linters, commands, prompts, .ai/ conventions).",
  "Prefer a mechanical fix (a check, a script, a test) over a new prose rule.",
  "For each: what went wrong (cite the evidence), the change, and the effort (S/M/L).",
  "Reply with the retro only, as markdown starting with '# Retro'; code saves your reply to the path given.",
}, "\n")

---Evidence for /retro gathered in code (seen live: the model read every review and source file and
---reached 12k tokens): the plan's checklist and handoff, the newest reviews' top findings, the
---changed files. Capped at about 5,000 characters.
---@return string
local function retro_evidence()
  local info = ps().get_plan_info()
  local parts = {}
  local f = io.open(info.plan_path, "r")
  local plan = f and f:read("*a") or ""
  if f then
    f:close()
  end
  local keep = {}
  for line in plan:gmatch("[^\n]+") do
    if line:match("^%s*[-*]%s*%[") or line:match("%*%*Latest Handoff:%*%*") or line:match("%*%*Facts") or line:match("%*%*Active step:%*%*") then
      table.insert(keep, line:sub(1, 400))
    end
  end
  table.insert(parts, "Plan (" .. info.rel_plan_path .. "):\n" .. (#keep > 0 and table.concat(keep, "\n") or "none"))
  local rdir = info.root .. "/.ai/reviews"
  local reviews = vim.fn.isdirectory(rdir) == 1 and vim.fn.readdir(rdir) or {}
  table.sort(reviews, function(a, b) return a > b end)
  for i = 1, math.min(#reviews, 4) do
    local rf = io.open(rdir .. "/" .. reviews[i], "r")
    local body = rf and rf:read("*a") or ""
    if rf then
      rf:close()
    end
    local finds = {}
    for line in body:gmatch("[^\n]+") do
      if line:match("^%s*[-*]") and #finds < 4 then
        table.insert(finds, line:sub(1, 220))
      end
    end
    table.insert(parts, "Review .ai/reviews/" .. reviews[i] .. ":\n" .. (#finds > 0 and table.concat(finds, "\n") or "No findings."))
  end
  local st = ps().repo_state()
  table.insert(parts, "Changed files: " .. (#st.changed > 0 and table.concat(st.changed, ", ") or "none"))
  local text = table.concat(parts, "\n\n")
  return #text > 5000 and (text:sub(1, 5000) .. "\n[... evidence truncated]") or text
end

---The ticket /implement works on: the named one, else the one the Active step names.
---@param named string
---@return string? rel, string? body
local function target_ticket(named)
  local rel = named:match("%S+%.md")
  if not rel then
    local id = active_step():match("(%d%d%d%-[%w%-]+)")
    rel = id and (".ai/tickets/" .. id .. ".md") or nil
  end
  if not rel then
    return nil, nil
  end
  local f = io.open(ps().get_plan_info().root .. "/" .. rel, "r")
  local body = f and f:read("*a") or nil
  if f then
    f:close()
  end
  return rel, body
end

M.REVIEW_CHARS = 2400 -- the findings /implement gets when its target is a review (both passes)

---A review as /implement's target (4.5: "fix the findings"): the named report and its sibling from
---the same review (standards and spec), findings only, capped at M.REVIEW_CHARS.
---@param rel string ".ai/reviews/<id>-standards.md" or "-spec.md"
---@return string? text, string[] files
function M.review_target(rel)
  local root = ps().get_plan_info().root
  -- Only files directly under .ai/reviews/ (seen in review: ".ai/reviews/../../x.md" read outside it).
  if rel:find("..", 1, true) or not rel:match("^%.ai/reviews/[^/]+%.md$") then
    return nil, {}
  end
  local id = rel:match("^(%.ai/reviews/.-)%-standards%.md$") or rel:match("^(%.ai/reviews/.-)%-spec%.md$")
  local files = id and { id .. "-standards.md", id .. "-spec.md" } or { rel }
  local parts, found = {}, {}
  for _, f in ipairs(files) do
    local fh = io.open(root .. "/" .. f, "r")
    if fh then
      local body = fh:read("*a")
      fh:close()
      table.insert(found, f)
      table.insert(parts, "### " .. f .. "\n" .. vim.trim(body))
    end
  end
  if #parts == 0 then
    return nil, {}
  end
  local text = table.concat(parts, "\n\n")
  if #text > M.REVIEW_CHARS then
    text = text:sub(1, M.REVIEW_CHARS) .. "\n[... review truncated; read the rest with read_file]"
  end
  return text, found
end

---The ticket's text for /implement's prompt (4.1: its examples are the test values), fenced and
---capped at 1,500 characters. Empty when there is none.
---@param rel? string
---@param body? string
---@return string
local function ticket_text(rel, body)
  if not rel or not body or vim.trim(body) == "" then
    return ""
  end
  body = vim.trim(body)
  if #body > 1500 then
    body = body:sub(1, 1500) .. "\n[... ticket truncated; read the rest with read_file]"
  end
  -- Fenced: a markdown heading at the start of a line cut the rest of the message off.
  return "\n\nTicket (" .. rel .. "):\n```markdown\n" .. body .. "\n```"
end

---A read-only skill entry (default tools only) with a system prompt and a user prompt builder.
local function read_only_skill(alias, index, description, system, user_fn, fields)
  return vim.tbl_extend("force", {
    interaction = "chat",
    description = description,
    opts = { alias = alias, auto_submit = true, index = index },
    prompts = {
      { role = "system", content = system },
      { role = "user", content = user_fn },
    },
  }, fields or {})
end

---The prompt-library entries, keyed by display name (merged into CodeCompanion's `prompt_library`).
---@return table<string, table>
function M.prompt_library()
  return {
    ["Ask Matt (next step)"] = {
      interaction = "chat",
      description = "Recommend the single next workflow command from the plan, git state and .ai/ files",
      opts = { alias = "ask-matt", auto_submit = true, index = 20 },
      prompts = {
        { role = "system", content = M.ASK_MATT_SYSTEM },
        {
          role = "user",
          content = function(context)
            return ps().SKILL_PROMPT_PREFIX .. "\n"
              .. ps().repo_snapshot()
              .. extra(context, "My question")
              .. "\n\nReply in at most 3 lines:\nNext: /<command> <argument, e.g. a ticket path>\nWhy: <one sentence citing the snapshot>"
          end,
        },
      },
    },
    ["Implement (one ticket)"] = {
      interaction = "chat",
      description = "Build one ticket or plan step test-first, with edit and command tools",
      opts = { alias = "implement", auto_submit = true, index = 21 },
      tools = { "implement" }, -- the agent tools without ask_questions (codecompanion.lua)
      prompts = {
        { role = "system", content = M.IMPLEMENT_SYSTEM },
        {
          role = "user",
          content = function(context)
            local named = context and type(context.user_prompt) == "string" and vim.trim(context.user_prompt) or ""
            local gate = require("local_ai.lib.test_gate")
            local root0 = ps().get_plan_info().root
            -- 4.5: a review as the target: fix its findings (no test phase, no plan step to mark).
            local review_rel = (named:match("%S+%.md") or ""):match("^%.ai/reviews/.+%.md$")
            local review_text, review_files = nil, {}
            if review_rel then
              review_text, review_files = M.review_target(review_rel)
            end
            if review_text then
              local baseline = gate.start_check(root0, nil, review_text)
              local phase = baseline and baseline.blocked and "blocked" or "implement"
              ps().arm_skill_chat("implement", { review = review_rel, phase = phase, baseline = baseline })
              local phase_line = phase == "blocked" and gate.blocked_line(baseline)
                or ("Fixing review findings (" .. table.concat(review_files, ", ") .. "): fix each finding you can confirm in the code "
                  .. "(each quotes the line it is about); skip a finding that is wrong and say why in one line. Change nothing else. "
                  .. "Then run the full test command and stop. This is not a plan step: don't mark anything in the plan.")
              return ps().SKILL_PROMPT_PREFIX .. "\n"
                .. ps().repo_snapshot()
                .. "\n\nTarget: the findings of " .. review_rel
                .. "\n\nReview (" .. table.concat(review_files, " + ") .. "):\n```markdown\n" .. review_text .. "\n```"
                .. "\n\n" .. phase_line .. gate.start_note(baseline)
            end
            local rel, body = target_ticket(named)
            local approved = gate.approved_in(body)
            -- Phase 1 (test, checked by code before any code is written) unless the ticket's test
            -- was approved already, or the project has no tests to run.
            local root = ps().get_plan_info().root
            local phase = (approved or not ps()._has_test_setup(root)) and "implement" or "test"
            local approved_files = approved and vim.split(approved, ",%s*") or nil
            -- 4.3: run your .ai/test-command first. Tests already failing are named as not this
            -- ticket's; a suite that can't run stops /implement (on ChatSubmitted, lib/test_gate.lua).
            local baseline = gate.start_check(root, approved_files, body)
            if baseline and baseline.blocked then
              phase = "blocked"
            end
            -- Code then knows which plan step this chat is for (a bare check_step marks it).
            ps().arm_skill_chat("implement", {
              ticket = rel,
              step = tonumber((active_step()):match("^%s*(%d+)")),
              phase = phase,
              approved = approved_files,
              baseline = baseline,
            })
            local phase_line = phase == "blocked" and gate.blocked_line(baseline)
              or phase == "test" and "Phase 1 (test): write the acceptance test only, run it, see it fail, and stop."
              or approved and ("Phase 2 (implement): the acceptance test is already written and approved (" .. approved .. "); implement now.")
              or "Phase 2 (implement): this project has no test setup, so build it directly."
            phase_line = phase_line .. gate.start_note(baseline)
            return ps().SKILL_PROMPT_PREFIX .. "\n"
              .. ps().repo_snapshot()
              .. "\n\nTarget: "
              .. (named ~= "" and named or ("the plan's Active step (" .. active_step() .. ")"))
              .. ticket_text(rel, body)
              .. "\n\n" .. phase_line
          end,
        },
      },
    },
    ["Grill (pin down requirements)"] = read_only_skill("grill", 22,
      "Interview one question at a time; record terms in .ai/glossary.md and decisions in .ai/adrs/",
      M.GRILL_SYSTEM, function(context)
        local topic = context and type(context.user_prompt) == "string" and vim.trim(context.user_prompt) or ""
        -- Code saves this chat's questions and your answers to .ai/grill/<branch>.md for /to-spec.
        ps().arm_skill_chat("grill", { topic = topic ~= "" and topic or nil })
        return ps().SKILL_PROMPT_PREFIX .. "\n" .. ps().repo_snapshot(nil, { suggest = false })
          .. "\nNext ADR number: " .. ps().next_number("adrs")
          .. extra(context, "Topic")
          .. "\n\nAsk your first question."
      end),
    ["To spec"] = read_only_skill("to-spec", 23,
      "Write one spec (problem, testable behaviour, test seams, out of scope) to .ai/specs/",
      M.TO_SPEC_SYSTEM, function(context)
        ps().arm_skill_chat("to-spec") -- plan edits refused there; a spec left in the reply is saved by code
        local topic = context and type(context.user_prompt) == "string" and vim.trim(context.user_prompt) or ""
        local info = ps().get_plan_info()
        local grill_rel = ".ai/grill/" .. ps().sanitize_branch(info.branch or "work") .. ".md"
        local gf = io.open(info.root .. "/" .. grill_rel, "r")
        local agreed = gf and gf:read("*a") or nil
        if gf then
          gf:close()
        end
        return ps().SKILL_PROMPT_PREFIX .. "\n" .. ps().repo_snapshot(nil, { suggest = false })
          .. "\n\nTopic: " .. (topic ~= "" and topic or (plan_goal() or "the plan's Goal"))
          -- Fenced: a markdown heading at the start of a line cut the rest of the message off.
          .. (agreed and ("\n\nAgreed in /grill (" .. grill_rel .. "):\n```markdown\n" .. vim.trim(agreed) .. "\n```") or "\n\nNo /grill record for this branch.")
      end),
    ["To tickets"] = read_only_skill("to-tickets", 24,
      "Split a spec into vertical-slice tickets; writes .ai/tickets/ only after you approve",
      M.TO_TICKETS_SYSTEM, function(context)
        local named = context and type(context.user_prompt) == "string" and vim.trim(context.user_prompt) or ""
        local specs = ps().repo_state().specs
        local spec = named ~= "" and named or (#specs > 0 and (".ai/specs/" .. specs[#specs]) or "(no spec yet: ask me which)")
        -- The chat about to be created waits for approval before ticket writes; code copies this
        -- spec's examples into the tickets it writes.
        ps().arm_skill_chat("to-tickets", { spec = spec:match("%.md$") and spec or nil })
        local f = io.open(ps().get_plan_info().root .. "/" .. spec, "r")
        local body = f and f:read("*a") or nil
        if f then
          f:close()
        end
        if body and #body > 4000 then
          body = body:sub(1, 4000) .. "\n[... spec truncated; read the rest with read_file]"
        end
        return ps().SKILL_PROMPT_PREFIX .. "\n" .. ps().repo_snapshot(nil, { suggest = false })
          .. "\n\nSpec: " .. spec
          .. (body and ("\n```markdown\n" .. body .. "\n```") or "")
          .. "\nNext ticket number: " .. ps().next_number("tickets")
          .. "\n\nPropose the tickets now."
      end),
    -- /review runs code (lib/review.lua: two direct-request passes, reports written by code) and
    -- then opens a read-only chat with the results; CodeCompanion calls a prompts.n/v function
    -- instead of creating a chat itself.
    ["Review (two passes)"] = {
      interaction = "chat",
      description = "Review the diff in two isolated passes (standards, spec); writes .ai/reviews/",
      opts = { alias = "review", index = 26 },
      prompts = {
        n = function(context)
          require("local_ai.lib.review").run({ target = context and context.user_prompt or nil })
        end,
        v = function(context)
          require("local_ai.lib.review").run({ target = context and context.user_prompt or nil })
        end,
      },
    },
    ["Retro"] = read_only_skill("retro", 25,
      "Rank tooling and environment improvements from this branch's work; saved to .ai/retros/",
      M.RETRO_SYSTEM, function(context)
        local info = ps().get_plan_info()
        local path = string.format(".ai/retros/%s-%s.md", os.date("%Y-%m-%d"), ps().sanitize_branch(info.branch or "work"))
        ps().arm_skill_chat("retro", { path = path, title = info.branch })
        return ps().SKILL_PROMPT_PREFIX .. "\n" .. ps().repo_snapshot(nil, { suggest = false })
          .. "\n\nEvidence:\n" .. retro_evidence()
          .. extra(context, "Focus")
          .. "\n\nCode saves your reply to: " .. path
      end, { tools = "none" }), -- 4.5: no tools: the evidence is in the message and code saves the reply (first request 3,976 -> 1,940 tokens of its 4,000)
    -- Architecture: no tools; the facts are gathered and the reply saved by code (lib/design.lua).
    ["Design (ADR + diagram)"] = read_only_skill("design", 27,
      "Decide one architecture question: an ADR with options, a Mermaid diagram and build steps, saved to .ai/adrs/",
      require("local_ai.lib.design").SYSTEM, function(context)
        return require("local_ai.lib.design").design_prompt(context)
      end, { tools = "none" }),
    ["Design review (AWS checklist)"] = read_only_skill("design-review", 28,
      "Check a design against an AWS checklist (region, limits, availability, egress, secrets, access); quotes checked by code",
      require("local_ai.lib.design").REVIEW_SYSTEM, function(context)
        return require("local_ai.lib.design").review_prompt(context)
      end, { tools = "none" }),
  }
end

---Aliases of the skills that may edit files or run commands (everything else is read-only).
M.WRITE_SKILLS = { implement = true }

return M
