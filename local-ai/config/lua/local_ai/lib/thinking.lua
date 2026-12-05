-- Whether (and how much) a thinking model reasons before it answers, chosen per request and sent as
-- chat_template_kwargs. Each model registers the style of switch its chat template takes:
--
--   "toggle"  Gemma 4: enable_thinking on/off only (its template has no effort levels). Off by default: in
--             nvim-local's MLX tests (2026-11-20) Gemma 4 12B with thinking on was slower (~7 min/task) and no
--             better on agent work. llama-server's Gemma 4 parser (reasoning-format = deepseek in presets.ini)
--             moves the thought channel into reasoning_content, so turning it on doesn't touch replies or tool calls.
--   "effort"  Granite 4.2 (dormant): enable_thinking plus reasoning_effort. Measured on the eval (2026-12-01):
--             full thinking spends the whole reply cap on reasoning for one-shot prompts; "low" passes every
--             implement case; "off" is fastest but worse on review.
--
-- Modes (:LocalThinking auto|on|low|off; lasts for this Neovim session, like the model switch):
--   auto (default)  toggle models: off.  effort models: low for chat, agent work and /review, off for the handoff
--   on              thinking on with the template's default effort (toggle models: on except for the handoff)
--   low             effort models: always low.  toggle models: same as on
--   off             always off
-- The handoff reply is capped (context_guard.lua), so a toggle model never thinks for it: a long thought
-- could use up the cap and leave an empty handoff.
-- Models that registered no style are never sent anything: kwargs() returns nil for them.

local M = {}

M.MODES = { "auto", "on", "low", "off" }
M.LOW = { enable_thinking = true, reasoning_effort = "low" }
M.ON = { enable_thinking = true }
M.OFF = { enable_thinking = false }

local state = { mode = "auto", models = {} }

---Declare which switch a model id takes (codecompanion.lua does this from its model table).
---@param id string
---@param style "toggle"|"effort"|boolean|nil true means "effort" (older callers); false/nil means none
function M.register(id, style)
  if style == true then
    style = "effort"
  end
  state.models[id] = (style == "toggle" or style == "effort") and style or nil
end

---@param id? string
---@return boolean
function M.supports(id)
  return id ~= nil and state.models[id] ~= nil
end

---@param id? string
---@return "toggle"|"effort"|nil
function M.style(id)
  return id ~= nil and state.models[id] or nil
end

---@return "auto"|"on"|"low"|"off"
function M.get()
  return state.mode
end

---@param mode string
---@return boolean ok false (and no change) for an unknown mode
function M.set(mode)
  for _, m in ipairs(M.MODES) do
    if m == mode then
      state.mode = mode
      return true
    end
  end
  return false
end

---The setting a request of this purpose actually gets.
---@param purpose? "chat"|"handoff"|"review" what the request is for (default "chat")
---@param id? string model id; without one, the "effort" policy is reported
---@return "on"|"low"|"off"
function M.effective(purpose, id)
  local style = (id ~= nil and state.models[id]) or "effort"
  local mode = state.mode
  if mode == "off" then
    return "off"
  end
  if style == "toggle" then
    if mode == "auto" or purpose == "handoff" then
      return "off"
    end
    return "on"
  end
  if mode == "low" then
    return "low"
  end
  if mode == "on" then
    return "on"
  end
  return purpose == "handoff" and "off" or "low"
end

---chat_template_kwargs for a request, or nil when the model has no thinking switch.
---@param id? string model id (a preset name)
---@param purpose? "chat"|"handoff"|"review"
---@return table? kwargs a fresh table, safe for the caller to modify
function M.kwargs(id, purpose)
  if not M.supports(id) then
    return nil
  end
  local eff = M.effective(purpose, id)
  return vim.deepcopy(eff == "low" and M.LOW or eff == "on" and M.ON or M.OFF)
end

return M
