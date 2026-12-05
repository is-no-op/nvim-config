-- Stale tool output masking for the local chat's requests (codecompanion.lua calls apply() from the llama
-- adapter's form_messages). Old tool results are sent as a one-line placeholder instead of their full
-- text, e.g. "[read_file main.tf lines 1-150: elided to save context (...). Call read_file again if you
-- need it.]". Masking matched LLM summarization at half the cost in SWE-agent runs, where tool output was
-- ~84% of a turn's tokens (The Complexity Trap, arXiv 2508.21433).
--
-- Only the request is changed. chat.messages keeps every result in full, so plan_store.write_calls,
-- /implement's test gate (lib/test_gate.lua), tf_check and Context Guard's handoff transcript read the
-- real output. Masking changes a message's content, never its role or tool_call_id, and never drops a
-- message, so every assistant tool call keeps its paired tool result.
--
-- When a result is masked:
--   * stale: it is from before the newest `keep_rounds` tool rounds, or `keep_turns` user turns came
--     after it; or superseded: a later read_file of the same file covers its lines, or the same tool was
--     later called with the same arguments;
--   * and it is at least `min_chars` long (short results, errors included, cost little and stay readable);
--   * whole-file writes (overwrite_file, create_file) are the exception to "results only": their file text
--     is the assistant's `content` argument, not a result, so it stayed in every request (a 300-line file
--     is ~3k tokens). A successful one that is stale by the same rules, or whose file a later write replaced,
--     is sent with `content` as a one-line note ("[N lines written to path; ...]"); the path and the call's
--     id stay, and the file on disk is current. Failed and refused writes keep their content;
--   * and only in a masking pass: the request is at least `mask_at_tokens`, the pass brings it down to
--     `mask_to_tokens` or less, and it saves at least max(min_saved_tokens, min_saved_fraction of the
--     request).
--
-- Why passes: llama-server reuses its KV cache only for an unchanged prompt prefix, and with Gemma's
-- sliding-window layers and ctx-checkpoints = 1 a change further back than the window means re-reading
-- the whole prompt (120-165 tokens/s here: ~2 min for 16k). Masking one result per tool round would
-- cost that on every round. So results are masked in rare, large batches, and a masked result stays
-- masked (the same placeholder every time), keeping the prompt prefix stable between passes.
--
-- Hysteresis: a pass starts at mask_at_tokens (27k) but only if it gets the request down to
-- mask_to_tokens (12k), so each pass buys at least ~15k tokens of room for a re-read of at most 12k
-- (~1.5 min), and the next pass is several turns away. Once what can't be masked (system prompt, the
-- model's own messages, placeholders, the newest rounds) is too big for that, masking stops and the
-- request grows again, so Context Guard's 28k post-step / 39k warn / 45k hard thresholds fire and hand the
-- work to a fresh chat: past that point a handoff costs about what a pass does and buys more room.
--
-- Tuning (2026-12): live, each pass re-read the whole prompt (0% cache reuse; ordinary requests reuse
-- ~89%). The old 24k -> 16k with the newest 3 rounds kept bought only 8k of room per 16k re-read; it
-- looked rarer than that only because the old token estimate overcounted 1.2-1.6x, so the 16k target was
-- often out of reach. With calibrated estimates (lib/tokens.lua) it would mask every 2-3 turns. Scripted
-- chats (tests/tool_output_spec.lua), passes with the old settings -> these: a check-C-like chat of 30
-- turns of two 150-line reads, 5 -> 3; a 120-round tool loop, 10 -> 5; 11 turns, 2 -> 1.

local tokens = require("local_ai.lib.tokens")

local M = {}

M.DEFAULTS = {
  enabled = true,
  mask_at_tokens = 27000, -- below Context Guard's post-step (28k) and warn (39k) lines, so masking comes first
  mask_to_tokens = 12000, -- a pass must bring the request down to this (hysteresis), or it doesn't happen
  keep_rounds = 2, -- results from the newest 2 tool rounds stay whole
  keep_turns = 2, -- results older than 2 user turns are stale even inside keep_rounds
  min_chars = 600,
  min_saved_tokens = 3000,
  min_saved_fraction = 0.15,
  exclude_tools = { update_plan = true },
  -- Whole-file writes: the file text is in the assistant's tool call (its `content` argument), not in a
  -- tool result, so it stays in every request. Once such a write succeeded and is stale by the same rules
  -- (or a later write replaced the file), its `content` is sent as a one-line note; the file on disk is
  -- the source of truth and read_file shows it. false turns this off.
  write_tools = { overwrite_file = true, create_file = true },
}
M.config = vim.deepcopy(M.DEFAULTS)

local masked = {} -- [key] = placeholder; monotonic, so the prompt prefix stays stable
local masked_n = 0
M.stats = { passes = 0, masked = 0, saved = 0 }

---Forget every mask (tests).
function M.reset()
  masked, masked_n = {}, 0
  M.stats = { passes = 0, masked = 0, saved = 0 }
  M.config = vim.deepcopy(M.DEFAULTS)
end

---@param opts? table
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(M.DEFAULTS), opts or {})
end

-- Tool call ids come from the server; the content is part of the key so an id reused by another chat
-- can't pick up a placeholder that isn't its own.
local function key_of(id, content)
  return table.concat({ tostring(id), tostring(#content), content:sub(1, 64), content:sub(-64) }, "\0")
end

-- JSON with sorted keys, so the same arguments compare equal however the table was built.
local function canonical(v)
  if type(v) ~= "table" then
    return vim.json.encode(v)
  end
  if vim.islist(v) then
    return "[" .. table.concat(vim.tbl_map(canonical, v), ",") .. "]"
  end
  local keys = vim.tbl_keys(v)
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local parts = {}
  for _, k in ipairs(keys) do
    table.insert(parts, vim.json.encode(tostring(k)) .. ":" .. canonical(v[k]))
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function decode_args(raw)
  if type(raw) == "table" then
    return raw
  end
  if type(raw) ~= "string" or raw == "" then
    return {}
  end
  local ok, t = pcall(vim.json.decode, raw)
  return (ok and type(t) == "table") and t or { _raw = raw }
end

local function clip(s, max)
  s = tostring(s or ""):gsub("%s+", " ")
  return #s > max and (s:sub(1, max - 1) .. "…") or s
end

---The lines a read_file result shows, from its header (lib/file_tools.lua):
---"`path` lines S-E of N".
local function read_range(content)
  local path, s, e = content:match("^`([^`\n]+)` lines (%d+)%-(%d+) of %d+")
  if path then
    return { path = path, s = tonumber(s), e = tonumber(e) }
  end
end

local function norm_path(p)
  return vim.fs.normalize(vim.fs.abspath(p))
end

local function placeholder(entry, reason)
  local r = entry.range
  if entry.name == "read_file" and r then
    return ("[read_file %s lines %d-%d: elided to save context (%s). Call read_file again if you need it.]"):format(r.path, r.s, r.e, reason)
  end
  local args = entry.args or {}
  local what = entry.name == "read_file" and tostring(args.filepath or "") or clip(canonical(args), 80)
  return ("[%s %s: output elided to save context (%s). Call it again if you need it.]"):format(entry.name, what, reason)
end

-- A whole-file write's result that says it was written (CodeCompanion's overwrite_file / create_file).
local function write_succeeded(result)
  return type(result) == "string" and (result:find("^Overwrote ") or result:find("^Created file ")) ~= nil
end

---The arguments a stale whole-file write is sent with: the path, and a note instead of the file text.
local function write_placeholder(w, reason)
  local text = w.args.content
  local n = select(2, text:gsub("\n", "")) + ((text ~= "" and text:sub(-1) ~= "\n") and 1 or 0)
  local note = ("[%d lines written to %s; content elided to save context (%s). The file on disk is current: "
    .. "read_file shows it.]"):format(n, tostring(w.args.filepath or "?"), reason)
  local args = vim.deepcopy(w.args)
  args.content = note
  return type(w.raw) == "string" and vim.json.encode(args) or args
end

---Mask stale tool results in a request's messages (OpenAI shape: role, content, tool_calls, tool_call_id).
---Returns a new list; the input messages are not modified.
---@param messages table[]
---@param opts? { known_tokens?: integer, config?: table } known_tokens: the server's count for the chat's last request
---@return table[] messages
---@return { masked_now: integer, masked_total: integer, saved: integer, estimate: integer, size?: integer, skipped?: string }
function M.apply(messages, opts)
  opts = opts or {}
  local cfg = opts.config and vim.tbl_deep_extend("force", M.config, opts.config) or M.config
  local info = { masked_now = 0, masked_total = 0, saved = 0, estimate = 0 }
  if type(messages) ~= "table" then
    return messages, info
  end
  local out = {}
  for i, m in ipairs(messages) do
    out[i] = m
  end
  if not cfg.enabled then
    return out, info
  end

  -- Tool calls by id, numbered by tool round (one assistant message with tool calls is one round).
  local calls, rounds, users = {}, 0, 0
  local entries, writes, results = {}, {}, {}
  local write_tools = cfg.write_tools or {}
  for i, m in ipairs(out) do
    if m.role == "assistant" and type(m.tool_calls) == "table" and #m.tool_calls > 0 then
      rounds = rounds + 1
      for ci, c in ipairs(m.tool_calls) do
        local fn = type(c) == "table" and c["function"] or nil
        if c.id and type(fn) == "table" then
          local name, args = tostring(fn.name or "?"), decode_args(fn.arguments)
          calls[c.id] = { name = name, args = args, round = rounds }
          if write_tools[name] and type(args.content) == "string" then
            table.insert(writes, { mi = i, ci = ci, id = c.id, name = name, args = args, raw = fn.arguments,
              round = rounds, users_before = users })
          end
        end
      end
    elseif m.role == "user" then
      users = users + 1
    end
    if m.role == "tool" and m.tool_call_id and type(m.content) == "string" then
      results[m.tool_call_id] = m.content
    end
    if m.role == "tool" and m.tool_call_id and calls[m.tool_call_id] and type(m.content) == "string" then
      local c = calls[m.tool_call_id]
      local e = { i = i, id = m.tool_call_id, name = c.name, args = c.args, round = c.round, users_before = users, content = m.content }
      e.key = key_of(e.id, e.content)
      if c.name == "read_file" then
        e.range = read_range(m.content)
        local fp = e.range and e.range.path or c.args.filepath
        e.path = type(fp) == "string" and norm_path(fp) or nil
      end
      e.sig = c.name .. canonical(c.args)
      table.insert(entries, e)
    end
  end

  -- Superseded by a later result: the same lines read again, or the same call repeated.
  for j, e in ipairs(entries) do
    for k = j + 1, #entries do
      local l = entries[k]
      if l.name == e.name then
        if e.range and l.range and e.path and e.path == l.path then
          if l.range.s <= e.range.s and l.range.e >= e.range.e then
            e.superseded = true
            break
          end
        elseif e.sig == l.sig then
          e.superseded = true
          break
        end
      end
    end
  end

  -- Whole-file writes that succeeded; one is superseded when a later successful write replaced the file.
  local copied = {}
  local function set_args(w, new_args) -- copy-on-write: the caller's messages are never modified
    if not copied[w.mi] then
      local m = vim.tbl_extend("force", {}, out[w.mi])
      m.tool_calls = vim.list_extend({}, out[w.mi].tool_calls)
      out[w.mi], copied[w.mi] = m, true
    end
    local c = vim.tbl_extend("force", {}, out[w.mi].tool_calls[w.ci])
    c["function"] = vim.tbl_extend("force", {}, c["function"], { arguments = new_args })
    out[w.mi].tool_calls[w.ci] = c
  end
  local ok_writes = {}
  for _, w in ipairs(writes) do
    if write_succeeded(results[w.id]) then
      w.path = type(w.args.filepath) == "string" and norm_path(w.args.filepath) or nil
      w.key = key_of("write\0" .. tostring(w.id), canonical(w.args))
      table.insert(ok_writes, w)
    end
  end
  for j, w in ipairs(ok_writes) do
    for k = j + 1, #ok_writes do
      if w.path and ok_writes[k].path == w.path then
        w.superseded = true
        break
      end
    end
  end

  -- Results (and write contents) masked in earlier passes stay masked.
  for _, e in ipairs(entries) do
    if masked[e.key] then
      out[e.i] = vim.tbl_extend("force", out[e.i], { content = masked[e.key] })
      e.done = true
      info.masked_total = info.masked_total + 1
    end
  end
  for _, w in ipairs(ok_writes) do
    if masked[w.key] then
      set_args(w, masked[w.key])
      w.done = true
      info.masked_total = info.masked_total + 1
    end
  end

  local estimate = 0
  for _, m in ipairs(out) do
    estimate = estimate + tokens.message(m)
  end
  info.estimate = estimate
  local size = math.max(estimate, tonumber(opts.known_tokens) or 0)

  -- The newest round is always sent whole (the model just asked for it), whatever the config says.
  local keep_rounds, keep_turns = math.max(1, cfg.keep_rounds), math.max(1, cfg.keep_turns)
  local candidates, saved = {}, 0
  for _, e in ipairs(entries) do
    if not e.done and not cfg.exclude_tools[e.name] and #e.content >= cfg.min_chars then
      local reason = (e.superseded and (e.name == "read_file" and "superseded by a later read of these lines" or "superseded by a later identical call"))
        or (e.round <= rounds - keep_rounds and ("older than the last %d tool rounds"):format(keep_rounds))
        or (users - e.users_before >= keep_turns and "from an earlier turn")
      if reason then
        local ph = placeholder(e, reason)
        local gain = tokens.estimate(e.content) - tokens.estimate(ph)
        if gain > 0 then
          table.insert(candidates, { e = e, ph = ph })
          saved = saved + gain
        end
      end
    end
  end
  for _, w in ipairs(ok_writes) do
    if not w.done and #w.args.content >= cfg.min_chars then
      local reason = (w.superseded and "the file was written again later")
        or (w.round <= rounds - keep_rounds and ("older than the last %d tool rounds"):format(keep_rounds))
        or (users - w.users_before >= keep_turns and "from an earlier turn")
      if reason then
        local ph = write_placeholder(w, reason)
        local ph_text = type(ph) == "string" and ph or vim.json.encode(ph)
        local gain = tokens.estimate(type(w.raw) == "string" and w.raw or vim.json.encode(w.args)) - tokens.estimate(ph_text)
        if gain > 0 then
          table.insert(candidates, { w = w, ph = ph })
          saved = saved + gain
        end
      end
    end
  end

  info.size = size
  if #candidates == 0 or size < cfg.mask_at_tokens or saved < math.max(cfg.min_saved_tokens, cfg.min_saved_fraction * size) then
    return out, info
  end
  if size - saved > cfg.mask_to_tokens then
    info.skipped = "target" -- not enough left to mask: let the request grow so Context Guard hands off
    return out, info
  end

  if masked_n > 20000 then -- bound memory in a very long Neovim session (unmasks once, then rebuilds)
    masked, masked_n = {}, 0
  end
  for _, c in ipairs(candidates) do
    masked_n = masked_n + 1
    if c.w then
      masked[c.w.key] = c.ph
      set_args(c.w, c.ph)
    else
      masked[c.e.key] = c.ph
      out[c.e.i] = vim.tbl_extend("force", out[c.e.i], { content = c.ph })
    end
  end
  info.masked_now = #candidates
  info.masked_total = info.masked_total + #candidates
  info.saved = saved
  M.stats.passes = M.stats.passes + 1
  M.stats.masked = M.stats.masked + #candidates
  M.stats.saved = M.stats.saved + saved
  return out, info
end

return M
