local M = {}

local MAX_TOOL_BYTES = 16 * 1024 -- 16 KB hard ceiling per tool message
local MAX_OUTPUT_TOKENS = 4000

-- Item 2: System prompt guardrails
M.system_rules = [[

<shell_and_file_safety_rules>
When inspecting files or running shell commands, strictly follow these rules:
1. Never run macOS `textutil` on PDFs, images, archives, or any binary file.
2. Always check file type and size before reading downloaded or unknown files (`file <path>` and `ls -lh <path>`).
3. Never run an unbounded `cat` on downloaded, converted, or large files. Preview first with `head -n 50` or `head -c 2000`.
4. For PDFs, use `pdftotext` (or `pdfinfo` first). If `pdftotext` is unavailable or returns empty output (e.g., a scanned/image PDF), stop and report that to the user instead of trying arbitrary converters.
5. Never dump raw binary or base64 data into tool output.
</shell_and_file_safety_rules>
]]

-- Replace invalid UTF-8 byte sequences with '?'
local function scrub_invalid_utf8(s)
  local out = {}
  local i, len = 1, #s
  while i <= len do
    local b1 = s:byte(i)
    if b1 < 0x80 then
      out[#out + 1] = s:sub(i, i)
      i = i + 1
    elseif b1 >= 0xC2 and b1 <= 0xDF and i + 1 <= len then
      local b2 = s:byte(i + 1)
      if b2 >= 0x80 and b2 <= 0xBF then
        out[#out + 1] = s:sub(i, i + 1)
        i = i + 2
      else
        out[#out + 1] = "?"
        i = i + 1
      end
    elseif b1 >= 0xE0 and b1 <= 0xEF and i + 2 <= len then
      local b2, b3 = s:byte(i + 1, i + 2)
      local valid = (b2 >= 0x80 and b2 <= 0xBF)
        and (b3 >= 0x80 and b3 <= 0xBF)
        and not (b1 == 0xE0 and b2 < 0xA0)
        and not (b1 == 0xED and b2 >= 0xA0)
      if valid then
        out[#out + 1] = s:sub(i, i + 2)
        i = i + 3
      else
        out[#out + 1] = "?"
        i = i + 1
      end
    elseif b1 >= 0xF0 and b1 <= 0xF4 and i + 3 <= len then
      local b2, b3, b4 = s:byte(i + 1, i + 3)
      local valid = (b2 >= 0x80 and b2 <= 0xBF)
        and (b3 >= 0x80 and b3 <= 0xBF)
        and (b4 >= 0x80 and b4 <= 0xBF)
        and not (b1 == 0xF0 and b2 < 0x90)
        and not (b1 == 0xF4 and b2 >= 0x90)
      if valid then
        out[#out + 1] = s:sub(i, i + 3)
        i = i + 4
      else
        out[#out + 1] = "?"
        i = i + 1
      end
    else
      out[#out + 1] = "?"
      i = i + 1
    end
  end
  return table.concat(out)
end

-- Item 4: Sanitize text payloads before they reach llama-server
function M.sanitize_text(str, max_bytes)
  if type(str) ~= "string" or #str == 0 then
    return str
  end

  local _, nul_count = str:gsub("%z", "")
  local _, ctrl_count = str:gsub("[%z\001-\008\011\012\014-\031\127]", "")
  if nul_count > 0 or (ctrl_count / #str) > 0.01 then
    return string.format(
      "[Blocked binary/corrupted output: %d bytes, %d control bytes. Inspect with `file` or `head` instead.]",
      #str,
      ctrl_count
    )
  end

  local clean = str:gsub("[%z\001-\008\011\012\014-\031\127]", "")
  clean = scrub_invalid_utf8(clean)

  local limit = max_bytes or MAX_TOOL_BYTES
  if #clean > limit then
    clean = clean:sub(1, limit)
      .. string.format("\n... [truncated: %d bytes omitted]", #clean - limit)
  end

  return clean
end

function M.sanitize_messages(messages)
  if type(messages) ~= "table" then
    return messages
  end
  local out = {}
  for i, msg in ipairs(messages) do
    local copy = vim.deepcopy(msg)
    local limit = (copy.role == "tool") and MAX_TOOL_BYTES or (64 * 1024)

    if type(copy.content) == "string" then
      copy.content = M.sanitize_text(copy.content, limit)
    elseif type(copy.content) == "table" then
      for _, part in ipairs(copy.content) do
        if type(part) == "table" and type(part.text) == "string" then
          part.text = M.sanitize_text(part.text, limit)
        end
      end
    end

    out[i] = copy
  end
  return out
end

local function patch_chat_section(chat)
  if type(chat) ~= "table" then
    return
  end

  -- Item 2: Append rules to system_prompt
  chat.opts = chat.opts or {}
  if not chat.opts._guardrails_sp_wrapped then
    chat.opts._guardrails_sp_wrapped = true
    local orig_sp = chat.opts.system_prompt
    if type(orig_sp) == "function" then
      chat.opts.system_prompt = function(...)
        local res = orig_sp(...)
        if type(res) == "string" and not res:find("<shell_and_file_safety_rules>", 1, true) then
          return res .. M.system_rules
        end
        return res
      end
    elseif type(orig_sp) == "string" then
      if not orig_sp:find("<shell_and_file_safety_rules>", 1, true) then
        chat.opts.system_prompt = orig_sp .. M.system_rules
      end
    else
      chat.opts.system_prompt = function(ctx)
        return (ctx and ctx.default_system_prompt or "") .. M.system_rules
      end
    end
  end

  -- Item 4: Cap tool output tokens
  chat.tools = chat.tools or {}
  chat.tools.opts = chat.tools.opts or {}
  local cur = chat.tools.opts.max_output_tokens
  if type(cur) ~= "number" or cur > MAX_OUTPUT_TOKENS then
    chat.tools.opts.max_output_tokens = MAX_OUTPUT_TOKENS
  end
end

-- Automatically patch live CodeCompanion config and all resolved adapters
function M.apply_live()
  local ok_cfg, cfg = pcall(require, "codecompanion.config")
  if ok_cfg and type(cfg) == "table" then
    if type(cfg.interactions) == "table" then
      patch_chat_section(cfg.interactions.chat)
    end
    if type(cfg.strategies) == "table" then
      patch_chat_section(cfg.strategies.chat)
    end
  end

  local ok_adp, adapters = pcall(require, "codecompanion.adapters")
  if ok_adp and type(adapters) == "table" and type(adapters.resolve) == "function" then
    if not adapters._guardrails_wrapped then
      adapters._guardrails_wrapped = true
      local orig_resolve = adapters.resolve
      adapters.resolve = function(...)
        local adapter = orig_resolve(...)
        if
          type(adapter) == "table"
          and type(adapter.handlers) == "table"
          and type(adapter.handlers.form_messages) == "function"
          and not adapter.handlers._guardrails_wrapped
        then
          adapter.handlers._guardrails_wrapped = true
          local orig_form = adapter.handlers.form_messages
          adapter.handlers.form_messages = function(self, messages)
            return orig_form(self, M.sanitize_messages(messages))
          end
        end
        return adapter
      end
    end
  end
end

return M
