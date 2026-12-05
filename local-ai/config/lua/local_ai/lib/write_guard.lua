-- Refuse whole-file writes that make no progress, and stop a turn stuck in them.
--
-- Seen in the Terraform eval (2026-12-02/03): after a check message the model wrote exactly the same
-- file again, up to nine times in a row, and also cycled between two or three versions (A, B, A, B)
-- until the tool-loop cap ended the turn. It ignored a refusal message six times in a row, so words
-- alone don't end it. CodeCompanion's edit_file already refuses an edit that changes nothing, and
-- create_file refuses an existing file; overwrite_file would show a no-change diff for review every time.
--
-- Within one message of yours (a "turn"), a whole-file write is refused, without writing or asking, when
--   * it would not change the file (same text as now), or
--   * the same file already held exactly that text earlier in the turn (going back to an old version).
-- The third refusal in a turn also stops the turn (chat:stop()) and tells you why.

local M = {}

M.MAX_REFUSALS = 3

---Absolute, normalized path for a tool's filepath (relative paths are under the working directory).
---@param filepath string
---@return string
function M.abs_path(filepath)
  local p = vim.fs.normalize(filepath)
  if p:sub(1, 1) ~= "/" then
    p = vim.fs.normalize((vim.uv.cwd() or vim.fn.getcwd()) .. "/" .. p)
  end
  return p
end

---Text as the comparison sees it: CRLF -> LF, trailing newlines dropped (an editor may add one).
local function norm(s)
  return (s:gsub("\r\n", "\n"):gsub("\n+$", ""))
end

local function digest(s)
  return vim.fn.sha256(norm(s))
end

---Current content of `path`: a loaded buffer wins (it may hold unsaved edits), else the file on disk.
---@return string|nil
function M.current(path)
  local bufnr = vim.fn.bufnr(path)
  if bufnr > 0 and vim.api.nvim_buf_is_loaded(bufnr) then
    return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  end
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

---A fresh per-turn state (plain data, so the eval harness can keep it in a JSON file).
---@return { written: table<string, table<string, boolean>>, refusals: integer }
function M.new_state()
  return { written = {}, refusals = 0 }
end

---Remember a version a file held this turn (before a write, and the text written).
function M.record(st, path, content)
  if type(content) ~= "string" then
    return
  end
  st.written[path] = st.written[path] or {}
  st.written[path][digest(content)] = true
end

---Decide on one whole-file write.
---@param st table per-turn state (M.new_state())
---@param filepath string as the model wrote it (shown in the message)
---@param content string
---@param current? string the file's text now (nil = no such file)
---@return string|nil refusal, boolean stop
function M.decide(st, filepath, content, current)
  local path = M.abs_path(filepath)
  local d = digest(content)
  local msg
  if current ~= nil and digest(current) == d then
    msg = ("No change: `%s` already has exactly this content, so nothing was written."):format(filepath)
  elseif st.written[path] and st.written[path][d] then
    msg = ("Not written: `%s` already held exactly this content earlier in this turn, and it was replaced "
      .. "since. Going back to it repeats an earlier attempt."):format(filepath)
  end
  if not msg then
    return nil, false
  end
  st.refusals = st.refusals + 1
  if st.refusals >= M.MAX_REFUSALS then
    return msg .. (" That makes %d refused writes this turn, so the turn is stopped here; the user will "
      .. "decide what to change."):format(st.refusals), true
  end
  return msg .. " Writing the same content again will not fix anything. If a check reported errors, "
    .. "change the lines it names (look them up first if unsure); otherwise you are done with this file.", false
end

---Backwards-compatible single check (no turn memory): the refusal for a no-change write, or nil.
---@return string|nil
function M.unchanged(filepath, content)
  if type(filepath) ~= "string" or filepath == "" or type(content) ~= "string" then
    return nil
  end
  local cur = M.current(M.abs_path(filepath))
  if cur == nil or digest(cur) ~= digest(content) then
    return nil
  end
  return (M.decide(M.new_state(), filepath, content, cur))
end

-- [bufnr] = { said = <index of your latest message>, st = state }
local turns = {}

---The per-turn state for a chat (a new one when you have sent a new message since).
local function state_for(chat)
  if type(chat) ~= "table" or not chat.bufnr then
    return M.new_state()
  end
  local said = 0
  local okp, ps = pcall(require, "local_ai.lib.plan_store")
  if okp and ps._latest_user_text then
    said = select(2, ps._latest_user_text(chat)) or 0
  end
  local t = turns[chat.bufnr]
  if not t or t.said ~= said then
    t = { said = said, st = M.new_state() }
    turns[chat.bufnr] = t
  end
  return t.st
end
M._state_for = state_for

function M._reset()
  turns = {}
end

---Stop the turn and say why. CodeCompanion's tool loop sends the next request on the next tick
---(agent_loop.after_tools -> chat:submit({ auto_submit = true })), and chat:stop() from inside a tool
---does not prevent that, so that one automatic resubmission is dropped here; your own next message goes
---through. The block expires after 5 s in case the resubmission never comes.
local function stop_turn(chat, filepath)
  if type(chat) ~= "table" then
    return
  end
  local blocked = true
  chat.submit = function(self, args)
    if blocked and type(args) == "table" and args.auto_submit then
      blocked = false
      chat.submit = nil -- back to the class method
      if type(args.callback) == "function" then
        pcall(args.callback) -- the tool loop's reset
      end
      if type(chat.stop) == "function" then
        pcall(chat.stop, chat) -- status, the ChatStopped event (plan_store marks the turn stopped)
      end
      return
    end
    blocked = false
    chat.submit = nil
    return getmetatable(self).__index.submit(self, args)
  end
  vim.defer_fn(function()
    if blocked then
      blocked = false
      chat.submit = nil
      if type(chat.stop) == "function" then
        pcall(chat.stop, chat)
      end
    end
  end, 5000)
  vim.schedule(function()
    vim.notify(("nvim-local: stopped the turn: the model kept rewriting `%s` with content it had already "
      .. "written (%d refused writes). Tell it what to change, or fix it yourself."):format(filepath, M.MAX_REFUSALS),
      vim.log.levels.WARN)
  end)
end

---Wrap a builtin whole-file write tool.
---@param base table the builtin tool module
---@return table tool
function M.wrap(base)
  local tool = vim.deepcopy(base)
  local inner = base.cmds[1]
  tool.cmds = {
    function(self, args, opts)
      local filepath = type(args) == "table" and args.filepath or nil
      local content = type(args) == "table" and args.content or nil
      if type(filepath) ~= "string" or filepath == "" or type(content) ~= "string" then
        return inner(self, args, opts) -- the builtin reports bad arguments itself
      end
      local chat = type(self) == "table" and self.chat or nil
      local st = state_for(chat)
      local path = M.abs_path(filepath)
      local cur = M.current(path)
      local refusal, stop = M.decide(st, filepath, content, cur)
      if refusal then
        opts.output_cb({ status = "error", data = refusal })
        if stop then
          stop_turn(chat, filepath)
        end
        return
      end
      M.record(st, path, cur) -- the version being replaced counts as "held earlier"
      local o = vim.tbl_extend("force", {}, opts or {})
      o.output_cb = function(res)
        if type(res) == "table" and res.status == "success" then
          M.record(st, path, content)
        end
        return opts.output_cb(res)
      end
      return inner(self, args, o)
    end,
  }
  return tool
end

return M
