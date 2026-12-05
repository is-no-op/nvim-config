-- Direct, non-streaming requests to nvim-local's llama-server, outside any chat. Used where a
-- small focused request beats a turn in a long chat: Context Guard's handoff and /review's passes.
-- The request body goes through a temp file (no length limits on the command line) and curl's own
-- --max-time is the timeout. Every request here runs in the side slot (lib/slots.lua).

local M = {}

---Server URL and model for a request: the given chat's adapter, else nvim-local's `llama` adapter
---(the chat default), else localhost on NVIM_LOCAL_PORT (default 8484).
---@param chat? table CodeCompanion chat
---@return string url, string? model
function M.endpoint(chat)
  local adapter = chat and chat.adapter or nil
  if not adapter then
    local ok, adapters = pcall(require, "codecompanion.adapters")
    if ok then
      local ok2, a = pcall(adapters.resolve, "llama")
      adapter = ok2 and a or nil
    end
  end
  local env = (adapter and adapter.env) or {}
  local url = (env.url or ("http://127.0.0.1:" .. (vim.env.NVIM_LOCAL_PORT or "8484"))) .. (env.chat_url or "/v1/chat/completions")
  local model = chat and chat.settings and chat.settings.model or nil
  if not model and adapter and adapter.schema and adapter.schema.model then
    local d = adapter.schema.model.default
    if type(d) == "function" then
      local ok, v = pcall(d, adapter)
      d = ok and v or nil
    end
    model = type(d) == "string" and d or nil
  end
  return url, model
end

---POST a non-streaming chat completion.
---@param opts { url: string, model?: string, messages: table, max_tokens: integer, timeout_ms: integer, temperature?: number, purpose?: "handoff"|"review" } purpose: what the request is for; a thinking model (lib/thinking.lua) gets the matching chat_template_kwargs, any other model gets none
---@param cb fun(text?: string, err?: string, usage?: table) called on the main loop; usage = the
---server's token counts ({ prompt_tokens, completion_tokens }) when it sent them
---@return table? handle vim.system object (has :kill())
function M.send(opts, cb)
  local tmp = vim.fn.tempname()
  vim.fn.writefile({
    vim.json.encode({
      model = opts.model,
      messages = opts.messages,
      max_tokens = opts.max_tokens,
      temperature = opts.temperature or 0.2,
      stream = false,
      chat_template_kwargs = require("local_ai.lib.thinking").kwargs(opts.model, opts.purpose or "chat"),
      id_slot = require("local_ai.lib.slots").id("side"), -- the chat keeps slot 0 (lib/slots.lua)
    }),
  }, tmp)
  local secs = math.max(1, math.floor(opts.timeout_ms / 1000))
  local ok, handle = pcall(vim.system, {
    "curl", "-sS", "--max-time", tostring(secs), "-H", "Content-Type: application/json", "--data-binary", "@" .. tmp, opts.url,
  }, { text = true }, function(res)
    os.remove(tmp)
    local text, err, usage
    if res.code == 28 then
      err = string.format("took longer than %ds", secs)
    elseif res.signal and res.signal ~= 0 then
      err = "stopped"
    elseif res.code ~= 0 then
      err = "request failed (curl " .. res.code .. ")"
    else
      local okj, data = pcall(vim.json.decode, res.stdout or "")
      local choice = okj and type(data) == "table" and type(data.choices) == "table" and data.choices[1] or nil
      text = choice and choice.message and choice.message.content or nil
      usage = okj and type(data) == "table" and type(data.usage) == "table" and data.usage or nil
      if type(text) ~= "string" then
        text, err = nil, "unexpected reply from the server"
      end
    end
    vim.schedule(function()
      cb(text, err, usage)
    end)
  end)
  if not ok then
    os.remove(tmp)
    vim.schedule(function()
      cb(nil, tostring(handle))
    end)
    return nil
  end
  return handle
end

return M
