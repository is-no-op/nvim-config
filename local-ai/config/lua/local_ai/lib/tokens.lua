-- Token estimates for Gemma 4 12B's tokenizer, from what the text is made of.
--
-- The tokenizer (BPE, 262k pieces, no pre-split) makes about one token per ASCII word (a single space
-- before it is free), one per digit, roughly one per run of punctuation, newline run, run of 2+ spaces
-- (indentation) and tab, and about one per non-ASCII character; long and upper-case words split further.
-- estimate() counts those features (features()) and weighs them (WEIGHTS). The weights were fitted to
-- exact counts of ~600 texts: the 60 tool outputs measured live with llama-server's /tokenize (HCL
-- windows and raw files, grep, diffs, Lua/shell/Markdown windows), every /review prompt, and Terraform,
-- Lua, Python, shell, log, JSON and Markdown windows and diffs counted offline with the model file's own
-- vocabulary (a count that equals the server's on all 60 live samples), then scaled so that no text of
-- 40+ tokens is underestimated. Every live sample lands at 1.01-1.17x its real count, each kind at
-- 1.08-1.12x overall; held-out texts (other Terraform files, plugin sources and docs) at 1.01-1.17x.
-- tests/token_fixtures.lua keeps the features and real counts of the live samples and /review prompts,
-- so a change can't push one below 1.0. The flat 1.9/2.46 chars/token used before overcounted tool
-- output by 1.06-1.63x and prose by ~2.3x, and undercounted base64 and hash sums (0.6-0.75x).
-- Repeated single letters ("xxxx...") and CJK text are overcounted (~1.7-2x), which is the safe side.
-- Go was overcounted 1.27x (up to 1.34x) while every tab weighed 1.30: its tab indentation runs are
-- about one token each, so a run now counts once and each further tab 0.10 (Go 1.12-1.15x on 15 model
-- replies counted with the model's vocabulary, 2026-12-03; every other kind unchanged).
--
-- These are estimates for text the server has not seen yet. Wherever the server has reported a count
-- (usage.prompt_tokens / total_tokens, or timings), that count wins (context_guard.get_tokens).

local M = {}

-- Chars per token for turning a token budget into a byte cap (chars_for, read_file's window, the
-- guardrails' tool-output cut, /review's diff cut). Not used by estimate(). Deliberately the dense end
-- (HCL measures 2.54-3.17 chars/token, code and grep 2.6-3.1, a dense diff 2.09), so a byte cap lets
-- through fewer tokens than its budget for ordinary text: a 4,000-token read_file window or an 8,000-token
-- tool-output cut is really ~2.5-3.3k or ~5-6.5k tokens. Only base64 and hash sums (1.1-1.4 chars/token)
-- are denser, and pass a byte cap at up to ~1.4x its token budget.
M.RATIO = {
  hcl = 2.46,
  unknown = 1.9,
}

-- Tokens per feature of the text (see the header). The first nine were fitted, then rounded up; the
-- last four were set from edge cases checked offline (base64 and hash blobs, CRLF, emoji, wide space
-- runs), which the fitted texts rarely contain.
M.WEIGHTS = {
  word = 1.09, -- run of ASCII letters
  long_letter = 0.22, -- each letter past the 8th in a word
  upper = 0.07, -- each upper-case letter
  digit = 1.00, -- digits are always split one per token
  punct_run = 1.23, -- run of ASCII punctuation
  space_run = 0.90, -- run of 2+ spaces (indentation, alignment)
  newline_run = 1.15,
  tab = 1.30, -- each run of tabs
  tab_extra = 0.10, -- each further tab in a run: Go's nested indentation ("\t\t\t") is about one token
  non_ascii = 1.05, -- each 2- or 3-byte UTF-8 character (accents, CJK, symbols)
  astral = 2.00, -- each 4-byte UTF-8 character (emoji), which rarely merges with the space before it
  control = 1.00, -- each other control character (CR, ESC, ...)
  space_wrap = 1.00, -- each further 31 spaces in a run (the longest space piece)
  blob_char = 0.74, -- each character of a base64-like blob (see features), ~1.4 chars/token
  hex_char = 0.92, -- each character of a hex run (hash sums), ~1.1 chars/token
}

-- One tool result may add at most this many tokens to a request (codecompanion_guardrails.lua cuts
-- longer ones). Context Guard's estimate caps each new tool result here too, so a 200 KB command
-- output that will be cut to ~8k tokens doesn't trigger an emergency handoff by itself.
M.TOOL_RESULT_TOKENS = 8000

local HCL_EXT = { tf = true, tfvars = true, hcl = true, tftest = true }
local HCL_FENCE = { hcl = true, tf = true, terraform = true, tfvars = true }
-- Top-level HCL block openers (`resource "aws_s3_bucket" "x" {`, `locals {`, ...), at line start.
local HCL_BLOCK = { "resource", "data", "module", "variable", "output", "provider", "locals", "terraform", "moved", "import", "check", "removed" }

---Is `path` a Terraform/HCL file (by extension)?
---@param path? string
---@return boolean
function M.is_hcl_path(path)
  if type(path) ~= "string" then
    return false
  end
  local ext = path:match("%.([%w]+)$")
  return ext ~= nil and HCL_EXT[ext:lower()] == true
end

---Which byte ratio (RATIO) applies to `text`: "hcl" for Terraform (by path hint, code fence or top-level blocks),
---"unknown" for everything else. A diff of .tf files is a diff (its lines start with +/-/space).
---@param text string
---@param hint_path? string file the text came from, if known
---@return "hcl"|"unknown"
function M.kind(text, hint_path)
  if M.is_hcl_path(hint_path) then
    return "hcl"
  end
  if type(text) ~= "string" or text == "" then
    return "unknown"
  end
  local head = text:sub(1, 4000)
  if head:find("^diff %-%-git") or head:find("\ndiff %-%-git") or head:find("\n@@ %-%d") or head:find("^@@ %-%d") then
    return "unknown"
  end
  local fence = head:match("```+(%w+)")
  if fence then
    return HCL_FENCE[fence:lower()] and "hcl" or "unknown"
  end
  local blocks = 0
  for line in head:gmatch("[^\n]+") do
    local word = line:match("^(%l+)%s*[\"{]")
    if word and vim.tbl_contains(HCL_BLOCK, word) then
      blocks = blocks + 1
      if blocks >= 2 then
        return "hcl"
      end
    end
  end
  return "unknown"
end

---Tokens for a read_file line-number prefix ("123\t"): one per digit plus one for the tab, as the
---tokenizer splits digits one by one.
---@param n integer|string the line number
---@return integer
function M.line_prefix_tokens(n)
  return #tostring(n) + 1
end

local function count(text, pattern)
  local _, n = text:gsub(pattern, "")
  return n
end

---The counts estimate() weighs (ASCII classes spelled out, so the locale can't change them). A run of
---16+ letters, digits, `+`, `/` and `=` that mixes upper case, lower case and digits is a blob (base64,
---keys, hash sums in lock files): it tokenizes at ~1.4 chars/token, far denser than words, so it is
---counted by its length and left out of the other counts; so is a 16+ run of lower-case hex with digits
---(sha sums), ~1.1 chars/token.
---@param text string
---@return table<string, integer>
function M.features(text)
  local f = { word = 0, long_letter = 0, blob_char = 0, hex_char = 0, space_run = 0, space_wrap = 0 }
  text = text:gsub("[A-Za-z0-9+/=]+", function(run)
    if #run < 16 or not run:find("[0-9]") then
      return nil
    end
    if not run:find("[^0-9a-f]") and run:find("[a-f]") then
      f.hex_char = f.hex_char + #run
      return " "
    end
    if run:find("[A-Z]") and run:find("[a-z]") then
      f.blob_char = f.blob_char + #run
      return " "
    end
  end)
  for w in text:gmatch("[A-Za-z]+") do
    f.word = f.word + 1
    if #w > 8 then
      f.long_letter = f.long_letter + #w - 8
    end
  end
  for run in text:gmatch("  +") do
    f.space_run = f.space_run + 1
    f.space_wrap = f.space_wrap + math.floor((#run - 1) / 31)
  end
  f.upper = count(text, "[A-Z]")
  f.digit = count(text, "[0-9]")
  f.punct_run = count(text, "[!-/:-@[-`{-~]+")
  f.newline_run = count(text, "\n+")
  f.tab, f.tab_extra = 0, 0
  for run in text:gmatch("\t+") do
    f.tab, f.tab_extra = f.tab + 1, f.tab_extra + #run - 1
  end
  f.control = count(text, "[%z\1-\8\11-\31\127]")
  f.non_ascii = count(text, "[\192-\239]")
  f.astral = count(text, "[\240-\247]")
  return f
end

---Estimated tokens for a feature count (estimate() without the text; the regression fixtures use it).
---@param f table as returned by features()
---@return integer
function M.from_features(f)
  local n = 0
  for k, w in pairs(M.WEIGHTS) do
    n = n + w * (f[k] or 0)
  end
  return math.ceil(n)
end

---Estimated tokens in `text`, from its features (see the header): about 1.0-1.15x the real count for
---code, HCL, diffs, grep output, logs, JSON and prose alike.
---@param text? string
---@param kind? string accepted for older callers; the estimate no longer depends on it
---@return integer
local memo, memo_n = {}, 0 -- estimates of long texts: masking, the token log and Context Guard
-- re-estimate the same messages on every request (~30 ms per 200 KB uncached)

function M.estimate(text, kind) -- luacheck: ignore kind
  if type(text) ~= "string" or text == "" then
    return 0
  end
  local long = #text >= 1024
  if long and memo[text] then
    return memo[text]
  end
  local n = M.from_features(M.features(text))
  if long then
    if memo_n >= 512 then
      memo, memo_n = {}, 0
    end
    memo[text], memo_n = n, memo_n + 1
  end
  return n
end

---How many bytes of text of `kind` fit in `tokens`.
---@param tokens integer
---@param kind? "hcl"|"unknown"
---@return integer
function M.chars_for(tokens, kind)
  return math.floor(tokens * (M.RATIO[kind or "unknown"] or M.RATIO.unknown))
end

---Estimated tokens of one chat message's text (string content, or the text parts of a list), plus
---the arguments of any tool calls it carries.
---@param msg table
---@return integer
function M.message(msg)
  if type(msg) ~= "table" then
    return 0
  end
  local n = 0
  if type(msg.content) == "string" then
    n = M.estimate(msg.content)
  elseif type(msg.content) == "table" then
    for _, part in ipairs(msg.content) do
      if type(part) == "table" and type(part.text) == "string" then
        n = n + M.estimate(part.text)
      end
    end
  end
  for _, call in ipairs((type(msg.tool_calls) == "table" and msg.tool_calls) or (msg.tools and msg.tools.calls) or {}) do
    local fn = type(call) == "table" and call["function"] or nil
    if type(fn) == "table" then
      n = n + M.estimate(tostring(fn.name or "")) + M.estimate(type(fn.arguments) == "string" and fn.arguments or vim.json.encode(fn.arguments or {}))
    end
  end
  return n
end

---The server's token count from one response chunk (a decoded table or the raw `data: {...}` line):
---usage when the server sent it (stream_options.include_usage), else llama-server's timings
---(cache_n + prompt_n is the whole prompt; prompt_n alone excludes the reused cache).
---@param data string|table
---@return { prompt: integer, completion: integer, total: integer, source: "usage"|"timings" }?
function M.server_usage(data)
  local json = data
  if type(data) == "string" then
    local cleaned = vim.trim((data:gsub("^data:%s*", "")))
    if cleaned == "" or cleaned == "[DONE]" then
      return nil
    end
    local ok, decoded = pcall(vim.json.decode, cleaned)
    if not ok or type(decoded) ~= "table" then
      return nil
    end
    json = decoded
  end
  if type(json) ~= "table" then
    return nil
  end
  local u = json.usage
  if type(u) == "table" and type(u.prompt_tokens) == "number" then
    local completion = type(u.completion_tokens) == "number" and u.completion_tokens or 0
    local total = type(u.total_tokens) == "number" and u.total_tokens or (u.prompt_tokens + completion)
    return { prompt = u.prompt_tokens, completion = completion, total = total, source = "usage" }
  end
  local t = json.timings
  if type(t) == "table" and type(t.prompt_n) == "number" then
    local prompt = t.prompt_n + (type(t.cache_n) == "number" and t.cache_n or 0)
    local completion = type(t.predicted_n) == "number" and t.predicted_n or 0
    return { prompt = prompt, completion = completion, total = prompt + completion, source = "timings" }
  end
  return nil
end

---What a request sends, for the calibration log: estimated tokens, characters and messages.
---@param messages table[]
---@return { tokens: integer, chars: integer, messages: integer, masked: integer }
function M.describe(messages)
  local d = { tokens = 0, chars = 0, messages = 0, masked = 0 }
  for _, m in ipairs(type(messages) == "table" and messages or {}) do
    d.messages = d.messages + 1
    d.tokens = d.tokens + M.message(m)
    if type(m.content) == "string" then
      d.chars = d.chars + #m.content
      if m.role == "tool" and m.content:find("elided to save context", 1, true) then
        d.masked = d.masked + 1
      end
    end
  end
  return d
end

M.LOG_MAX_BYTES = 1024 * 1024

---Where the calibration log goes: $NVIM_LOCAL_TOKEN_LOG ("" or "off" turns it off), else
---<stdpath state>/local-ai/token-calibration.jsonl.
---@return string?
function M.log_path()
  local env = vim.env.NVIM_LOCAL_TOKEN_LOG
  if env ~= nil then
    return (env ~= "" and env ~= "off") and env or nil
  end
  return vim.fn.stdpath("state") .. "/local-ai/token-calibration.jsonl"
end

-- One JSON line appended to the log; rotates to .1 at LOG_MAX_BYTES. Every line carries the time and nvim's
-- pid, so lines from two nvim instances can be told apart.
local function append(fields)
  local path = M.log_path()
  if not path then
    return
  end
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local st = vim.uv.fs_stat(path)
  if st and st.size > M.LOG_MAX_BYTES then
    os.rename(path, path .. ".1")
  end
  local f = io.open(path, "a")
  if not f then
    return
  end
  fields.t = os.date("!%Y-%m-%dT%H:%M:%SZ")
  fields.pid = vim.uv.os_getpid()
  f:write(vim.json.encode(fields) .. "\n")
  f:close()
end

---Append one line per request: our estimate of the messages vs the server's prompt count. The gap
---between them is the tool schemas and chat template (roughly constant) plus the estimate's error,
---so a week of lines shows whether the weights above hold. `extra` (model, chat_ctx) also makes the log a
---record of how large chats get in daily use, for sizing ctx-size: server_prompt is the chat's size.
---@param sent { tokens: integer, chars: integer, messages: integer, masked?: integer }
---@param usage { prompt: integer, completion: integer, total: integer, source: string }
---@param extra? { model?: string, chat_ctx?: integer }
function M.log_calibration(sent, usage, extra)
  extra = type(extra) == "table" and extra or {}
  append({
    est_tokens = sent.tokens,
    chars = sent.chars,
    messages = sent.messages,
    masked = sent.masked or 0,
    server_prompt = usage.prompt,
    server_completion = usage.completion,
    source = usage.source,
    model = extra.model,
    chat_ctx = extra.chat_ctx,
  })
end

---Append one event line (e.g. a handoff starting) to the same log, so chat sizes and handoffs read in order.
---@param event string
---@param fields? table
function M.log_event(event, fields)
  local line = vim.deepcopy(type(fields) == "table" and fields or {})
  line.event = event
  append(line)
end

return M
