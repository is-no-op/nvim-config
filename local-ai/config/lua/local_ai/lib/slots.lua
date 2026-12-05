-- Which llama-server slot each request uses, and how much of the KV pool the chat may fill.
--
-- presets.ini runs two slots sharing one KV pool (parallel = 2, kv-unified = true, cache-ram = 0):
--   slot 0 (CHAT)  the CodeCompanion chat (and its inline prompts, which use the same adapter)
--   slot 1 (SIDE)  /review passes, Context Guard's handoff and model warm-up (lib/llm_request.lua)
-- Pinning matters: without id_slot, llama-server gives a request whose prompt matches no slot to the
-- least recently used one, which after a /review pass is the chat's, and the chat would be re-read.
--
-- An idle slot keeps its last request in the shared pool, so the chat can use the pool minus what slot 1
-- may hold. With one slot (or no presets.ini) nothing is pinned and the chat gets the whole context.

local M = {}

M.CHAT = 0
M.SIDE = 1
-- The largest side request: a /review pass (~19,000 prompt tokens with review.DIFF_CHARS = 48,000, plus a
-- 1,000-token reply). The handoff is ~4,000 and warm-up 1.
M.SIDE_TOKENS = 20480

local cfg = { parallel = 1, unified = false }

---Called once with the values read from presets.ini's [*] section.
---@param opts { parallel?: integer, kv_unified?: boolean }
function M.configure(opts)
  opts = opts or {}
  cfg.parallel = tonumber(opts.parallel) or 1
  cfg.unified = opts.kv_unified == true
end

---True when requests are pinned (two or more slots).
function M.enabled()
  return cfg.parallel >= 2
end

---id_slot for a request, or nil when nothing is pinned (the server then picks a slot).
---@param kind "chat"|"side"
---@return integer?
function M.id(kind)
  if not M.enabled() then
    return nil
  end
  return kind == "chat" and M.CHAT or M.SIDE
end

---Tokens the chat may use out of the server's ctx-size.
---@param ctx integer ctx-size from presets.ini
---@return integer
function M.chat_ctx(ctx)
  if not M.enabled() then
    return ctx
  end
  if cfg.unified then
    return math.max(0, ctx - M.SIDE_TOKENS)
  end
  return math.floor(ctx / cfg.parallel) -- separate pools: each slot gets an equal share
end

return M
