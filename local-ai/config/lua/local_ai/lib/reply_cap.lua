-- Keep a chat usable after a tool call was cut off at the reply limit.
--
-- A whole-file write longer than the reply cap (codecompanion.lua MAX_REPLY_TOKENS, 8,192 tokens) stops
-- mid-JSON. nvim-local streams, so the chat stores the truncated arguments, and CodeCompanion answers the call
-- with 'You made an error in calling the <tool> tool: "<json error>"' (tools/init.lua). llama-server then
-- rejects every later request in that chat (see M.sanitize), so code repairs what is sent.
local M = {}

M.CUT_ARGS = "{}"

---Make every tool call in a request's messages carry JSON arguments.
---chat.messages keeps a cut-off call's arguments as received (half a JSON string). llama-server 1.1.0 parses
---every stored tool call's arguments on each request (common/chat.cpp func_args_not_string) and answers
---HTTP 500 "Failed to parse tool call arguments as JSON" when one fails, so one cut-off call would wedge the
---chat for good (llama.cpp #22948/#25510; the bundled web UI drops such calls, #32738). The call and its
---tool result stay (the result says what went wrong); only the arguments sent become "{}".
---Copies what it changes; the caller's tables are not modified.
---@param messages table[] OpenAI-shape messages
---@return table[] messages, integer repaired
function M.sanitize(messages)
  if type(messages) ~= "table" then
    return messages, 0
  end
  local repaired = 0
  local out = {}
  for i, m in ipairs(messages) do
    out[i] = m
    if type(m) == "table" and m.role == "assistant" and type(m.tool_calls) == "table" then
      local calls
      for ci, c in ipairs(m.tool_calls) do
        local fn = type(c) == "table" and c["function"] or nil
        local args = type(fn) == "table" and fn.arguments or nil
        if type(args) == "string" then
          local ok, v = pcall(vim.json.decode, args)
          if not ok or type(v) ~= "table" then
            calls = calls or vim.list_extend({}, m.tool_calls)
            local nfn = vim.tbl_extend("force", {}, fn, { arguments = M.CUT_ARGS })
            calls[ci] = vim.tbl_extend("force", {}, c, { ["function"] = nfn })
            repaired = repaired + 1
          end
        end
      end
      if calls then
        out[i] = vim.tbl_extend("force", {}, m, { tool_calls = calls })
      end
    end
  end
  return out, repaired
end

return M
