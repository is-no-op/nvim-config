-- Matt Pocock-style workflow skills for nvim-local, as CodeCompanion prompt-library entries.
--
-- Every skill opens a FRESH chat (`:CodeCompanion /<alias> [text]`, the action palette, or a keymap).
-- A fresh chat gets the default tools (read-only + update_plan) plus exactly the entry's `tools`, so
-- the tool boundary is enforced by construction: only /implement adds the `agent` group (edits and
-- commands, each still asking for approval). None is a slash command inside an existing chat
-- (`is_slash_cmd`), because there a prompt's tools are only ADDED: a read-only skill would keep
-- whatever `@{agent}` tools that chat already had.
--
-- Prompts are short and imperative (the model is 14B with a 16k context); detail lives in `.ai/`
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
  "The snapshot ends with a suggestion computed by code from its facts. Give that suggestion unless my question",
  "clearly asks for something else; then name the other command and say why. Don't read files or edit anything.",
}, "\n")

M.IMPLEMENT_SYSTEM = table.concat({
  "You are /implement. Build exactly ONE ticket or plan step, test first:",
  "1. Read the ticket (or the plan step) and only the files it names.",
  "2. Write or update a test at the seam the ticket or spec names; run the tests and see it fail.",
  "3. Make the smallest change that passes; run the full test command again.",
  "4. When the tests pass, mark the plan step done: update_plan with mode='check_step' and step_match set to its number.",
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
  "3. Don't write a spec, tickets or code. When nothing important is unclear, say so and suggest /to-spec.",
}, "\n")

M.TO_SPEC_SYSTEM = table.concat({
  "You are /to-spec. Write ONE spec from what is already decided: what was agreed in /grill (below, when there is a",
  "record), .ai/glossary.md and the ADRs the snapshot lists. Build only what was agreed; anything else goes under Open questions.",
  "Write it with update_plan, path .ai/specs/<slug>.md, mode='replace', in exactly this structure:",
  "# Spec: <title>",
  "## Problem",
  "## Behaviour (numbered; each item testable)",
  "## Test seams (where tests hook in: functions, CLI, files)",
  "## Out of scope",
  "## Open questions",
  "Use the glossary's terms. Don't invent requirements: put gaps under Open questions.",
  "Then reply with a 3-line summary and suggest /to-tickets <spec path>.",
}, "\n")

M.TO_TICKETS_SYSTEM = table.concat({
  "You are /to-tickets. Split ONE spec into small vertical slices, each testable end to end.",
  "1. The spec is below. Reply with the proposed tickets ONLY, one line each, numbered from the next ticket number.",
  "   Cover only the spec's Behaviour items; nothing from Out of scope or Open questions; at most 4 tickets:",
  "   NNN-<slug>: <title> | depends_on: <numbers or none> | test: <acceptance test>",
  "2. Wait for my approval. Writing tickets before I approve is refused.",
  "3. After I approve, write each ticket with update_plan, path .ai/tickets/NNN-<slug>.md, mode='replace':",
  "   '# NNN: <title>', 'depends_on: [..]', '## Goal', '## Acceptance' (test names), '## Files'.",
  "   Code adds each ticket to the plan's checklist; don't edit the plan yourself.",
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

---A read-only skill entry (default tools only) with a system prompt and a user prompt builder.
local function read_only_skill(alias, index, description, system, user_fn)
  return {
    interaction = "chat",
    description = description,
    opts = { alias = alias, auto_submit = true, index = index },
    prompts = {
      { role = "system", content = system },
      { role = "user", content = user_fn },
    },
  }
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
      tools = { "agent" },
      prompts = {
        { role = "system", content = M.IMPLEMENT_SYSTEM },
        {
          role = "user",
          content = function(context)
            local named = context and type(context.user_prompt) == "string" and vim.trim(context.user_prompt) or ""
            -- Code then knows which plan step this chat is for (a bare check_step marks it).
            ps().arm_skill_chat("implement", {
              ticket = named:match("%S+%.md") or nil,
              step = tonumber((active_step()):match("^%s*(%d+)")),
            })
            return ps().SKILL_PROMPT_PREFIX .. "\n"
              .. ps().repo_snapshot()
              .. "\n\nTarget: "
              .. (named ~= "" and named or ("the plan's Active step (" .. active_step() .. ")"))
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
        ps().arm_ticket_gate() -- the chat about to be created waits for approval before ticket writes
        local named = context and type(context.user_prompt) == "string" and vim.trim(context.user_prompt) or ""
        local specs = ps().repo_state().specs
        local spec = named ~= "" and named or (#specs > 0 and (".ai/specs/" .. specs[#specs]) or "(no spec yet: ask me which)")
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
      end),
  }
end

---Aliases of the skills that may edit files or run commands (everything else is read-only).
M.WRITE_SKILLS = { implement = true }

return M
