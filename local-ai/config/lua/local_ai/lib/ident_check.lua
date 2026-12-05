-- Identifier check (P3.1): after a turn, code looks at the identifiers the model wrote (its reply, and the
-- text of the files it wrote or edited this turn): ARNs, AWS account IDs, AWS resource IDs (i-, sg-,
-- subnet-, vpc-, ami-, ...), UUIDs, sha256 digests and full git SHAs. Any that appear nowhere in what the
-- model was given (your messages, attached files and plan, tool output) are shown to you, with the given
-- identifier it most likely garbles when one differs by one or two characters.
--
-- Why: a small model recalls long identifiers approximately; one wrong digit in an account ID, digest or
-- ARN looks right and fails late (or targets the wrong account). Shown to you, not sent back to the model:
-- the point is that you check before using it.
--
-- Not flagged (to keep false alarms rare): AWS documentation placeholder accounts (123456789012,
-- 111122223333, 444455556666, 555555555555) and ARNs in them, AWS-managed ARNs (account "aws"), ARNs in any
-- account ("*"), ARNs with ${...}, and ARNs built from given parts (the account ID, if any, and the final
-- resource name were both given).
local M = {}

M.PLACEHOLDER_ACCOUNTS = { ["123456789012"] = true, ["111122223333"] = true, ["444455556666"] = true, ["555555555555"] = true, ["000000000000"] = true }
M.RESOURCE_PREFIXES = { "i", "sg", "subnet", "vpc", "ami", "vol", "snap", "eni", "igw", "nat", "rtb", "acl", "eipalloc",
  "lt", "tgw", "vpce", "pcx", "fs", "fsap", "cgw", "vgw", "dopt", "eigw" }
M.MAX_SHOWN = 8

local resource_prefix = {}
for _, p in ipairs(M.RESOURCE_PREFIXES) do
  resource_prefix[p] = true
end

local function add(out, seen, kind, id)
  local key = kind .. "\0" .. id
  if not seen[key] then
    seen[key] = true
    table.insert(out, { kind = kind, id = id })
  end
end

---Identifiers in `text`: { {kind, id}, ... } in order of first appearance.
---@param text string
---@return table[]
function M.extract(text)
  local out, seen = {}, {}
  if type(text) ~= "string" or text == "" then
    return out
  end
  -- ARNs (trailing punctuation and quotes/backticks dropped)
  for arn in text:gmatch("arn:aws[%w%-]*:[^%s\"'`<>,;%)%]}]+") do
    arn = arn:gsub("[%.:]+$", "")
    add(out, seen, "arn", arn)
  end
  -- UUIDs
  for u in text:gmatch("%f[%x]%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x%f[^%x]") do
    add(out, seen, "uuid", u:lower())
  end
  -- 64-hex digests (sha256:..., image digests) and 40-hex git SHAs
  for h in text:gmatch("%f[%w]%x+%f[^%w]") do
    if #h == 64 then
      add(out, seen, "sha256", h:lower())
    elseif #h == 40 and h:find("%a") and h:find("%d") then
      add(out, seen, "git sha", h:lower())
    end
  end
  -- AWS resource IDs
  for p, hex in text:gmatch("%f[%w]([%a]+)%-(%x+)%f[^%w%-]") do
    if resource_prefix[p] and (#hex == 8 or #hex == 17) and hex:find("%d") then
      add(out, seen, "resource id", p .. "-" .. hex:lower())
    end
  end
  -- 12-digit AWS account IDs (not part of a longer number)
  for n in text:gmatch("%f[%w]%d+%f[%W]") do -- a whole word of digits (not a run inside a hex string)
    if #n == 12 and not M.PLACEHOLDER_ACCOUNTS[n] then
      add(out, seen, "account", n)
    end
  end
  return out
end

---Edit distance, capped (returns cap + 1 when larger).
local function distance(a, b, cap)
  if math.abs(#a - #b) > cap then
    return cap + 1
  end
  local prev = {}
  for j = 0, #b do
    prev[j] = j
  end
  for i = 1, #a do
    local cur = { [0] = i }
    local best = cur[0]
    for j = 1, #b do
      local cost = a:sub(i, i) == b:sub(j, j) and 0 or 1
      cur[j] = math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
      if cur[j] < best then
        best = cur[j]
      end
    end
    if best > cap then
      return cap + 1
    end
    prev = cur
  end
  return prev[#b]
end
M._distance = distance

local function is_given(id, kind, known_text, known_lower)
  if kind == "arn" then
    if id:find("${", 1, true) then
      return true
    end
    if known_text:find(id, 1, true) then
      return true
    end
    local stripped = id:gsub("[/:]?%*+$", "")
    if stripped ~= id and known_text:find(stripped, 1, true) then
      return true
    end
    local _, _, _, account, resource = id:match("^arn:([^:]*):([^:]*):([^:]*):([^:]*):(.*)$")
    if account == "aws" or (account and (account:find("[%*%?]") or M.PLACEHOLDER_ACCOUNTS[account])) then
      return true -- AWS-managed, any account, or a documentation example: no account to get wrong
    end
    if not resource then
      return false
    end
    -- built from given parts: the account (if any) and the final resource name were both given
    if account ~= "" and not known_text:find(account, 1, true) then
      return false
    end
    local name = resource:gsub("%*", ""):match("([^/:]+)[/:]*$")
    return name ~= nil and #name >= 3 and known_text:find(name, 1, true) ~= nil
  end
  if kind == "account" then
    return known_text:find(id, 1, true) ~= nil
  end
  return known_lower:find(id, 1, true) ~= nil
end

---The given identifier `id` most likely garbles (same kind, 1-2 characters different), or nil.
local function lookalike(item, known_ids)
  local best, best_d
  local cap = item.kind == "arn" and 2 or (#item.id >= 20 and 2 or 1)
  for _, k in ipairs(known_ids) do
    if k.kind == item.kind and k.id ~= item.id then
      local d = distance(item.id, k.id, cap)
      if d <= cap and (not best_d or d < best_d) then
        best, best_d = k.id, d
      end
    end
  end
  return best, best_d
end

---Identifiers in `written` that are not in `given`.
---@param written string what the model wrote this turn
---@param given string everything it was given
---@return table[] { {kind, id, like?, distance?} }
function M.unknown(written, given)
  local out = {}
  local ids = M.extract(written)
  if #ids == 0 then
    return out
  end
  given = given or ""
  local lower = given:lower()
  local known_ids
  for _, it in ipairs(ids) do
    if not is_given(it.id, it.kind, given, lower) then
      known_ids = known_ids or M.extract(given)
      local like, d = lookalike(it, known_ids)
      table.insert(out, { kind = it.kind, id = it.id, like = like, distance = d })
    end
  end
  return out
end

local function call_args_text(m)
  local parts = {}
  for _, c in ipairs(m.tools and m.tools.calls or m.tool_calls or {}) do
    local a = c["function"] and c["function"].arguments
    if type(a) == "string" then
      local ok, t = pcall(vim.json.decode, a)
      a = ok and t or a
    end
    if type(a) == "table" then
      for _, k in ipairs({ "content", "new_string", "text" }) do
        if type(a[k]) == "string" then
          table.insert(parts, a[k])
        end
      end
    elseif type(a) == "string" then
      table.insert(parts, a)
    end
  end
  return table.concat(parts, "\n")
end

---What the model wrote in the last turn, and everything it was given (whole chat).
---@param messages table[] chat.messages
---@return string written, string given
function M.split_chat(messages)
  local last_user = 0
  for i = #messages, 1, -1 do
    if messages[i].role == "user" then
      last_user = i
      break
    end
  end
  local written, given = {}, {}
  for i, m in ipairs(messages) do
    local content = type(m.content) == "string" and m.content or ""
    if m.role == "llm" or m.role == "assistant" then
      if i > last_user then
        table.insert(written, content)
        table.insert(written, call_args_text(m))
      end
    else
      table.insert(given, content)
    end
  end
  return table.concat(written, "\n"), table.concat(given, "\n")
end

---The note shown to you, or nil.
---@param items table[]
---@return string|nil
function M.note(items)
  if #items == 0 then
    return nil
  end
  local lines = { "**Identifier check** (by code, not sent to the model): these identifiers in the last reply or its edits "
    .. "appear nowhere in what the model was given. Check them before using them." }
  for i = 1, math.min(#items, M.MAX_SHOWN) do
    local it = items[i]
    local like = it.like and ("; looks like given `%s` (%d character%s differ%s)"):format(it.like, it.distance,
      it.distance == 1 and "" or "s", it.distance == 1 and "s" or "") or ""
    table.insert(lines, ("- %s `%s`%s"):format(it.kind, it.id, like))
  end
  if #items > M.MAX_SHOWN then
    table.insert(lines, ("- ... and %d more"):format(#items - M.MAX_SHOWN))
  end
  return table.concat(lines, "\n")
end

---Check the chat's last turn; show a note when something is flagged. Returns the flagged items.
---@param chat table
---@return table[]
function M.after_turn(chat)
  if type(chat) ~= "table" or type(chat.messages) ~= "table" then
    return {}
  end
  local written, given = M.split_chat(chat.messages)
  local items = M.unknown(written, given)
  local text = M.note(items)
  if text then
    if type(chat.add_buf_message) == "function" then
      pcall(chat.add_buf_message, chat, { role = "llm", content = "\n\n" .. text })
    end
    vim.notify(("Identifier check: %d identifier(s) the model was never given; see the chat."):format(#items), vim.log.levels.WARN)
  end
  return items
end

function M.enabled()
  return vim.g.local_ai_ident_check ~= false
end

function M.setup()
  local group = vim.api.nvim_create_augroup("LocalAiIdentCheck", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeCompanionChatDone",
    callback = function(ev)
      if not M.enabled() then
        return
      end
      local ok, cc = pcall(require, "codecompanion")
      local chat = ok and ev.data and ev.data.bufnr and cc.buf_get_chat(ev.data.bufnr) or nil
      if type(chat) == "table" then
        pcall(M.after_turn, chat)
      end
    end,
  })
end

return M
