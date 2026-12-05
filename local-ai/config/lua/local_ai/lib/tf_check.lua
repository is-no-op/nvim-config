-- Terraform check after a chat turn that edited Terraform files (code, not the model, runs it):
--   terraform fmt -check <file>   for each edited .tf/.tfvars file: catches syntax errors anywhere,
--                                 and lists files whose layout fmt would change
--   terraform validate -json      in each edited file's directory: unknown arguments, missing required
--                                 ones, wrong block counts, bad references. Needs the providers in
--                                 .terraform; where they aren't (a child module, a partial init) it
--                                 only says "run terraform init", and that is skipped, not reported.
-- Errors go back to the model as one message (at most MAX_ROUNDS per message of yours; lib/check_loop.lua
-- runs the rounds), pointing it at the terraform_schema tool. Formatting-only findings, and errors past
-- the round limit, repeated, or near the context limit, are shown to you instead. Both commands are read-only: validate reads the module and
-- the providers already in .terraform; it never touches state, the backend or the network.
--
-- Stays out of the way of /implement's test check (lib/test_gate.lua), like every check on the loop.
local M = {}

M.PREFIX = "Terraform check (by code):" -- plan_store.TF_CHECK_PREFIX: never counts as your words
M.MAX_ROUNDS = 3
M.SEND_CHARS = 1800
M.SEND_DELAY_MS = 1500
M.TIMEOUT_MS = 60000


local function loop()
  return require("local_ai.lib.check_loop")
end

---@param path any
---@return boolean
function M.is_tf_path(path)
  return type(path) == "string" and (path:match("%.tf$") or path:match("%.tfvars$") or path:match("%.tf%.json$")
    or path:match("%.tfvars%.json$")) ~= nil
end

local function display(path)
  return vim.fn.fnamemodify(path, ":~:.")
end

---Run `cmd` in `cwd`; cb(code, stdout, stderr), possibly off the main loop. Replaced in tests.
function M.run(cmd, cwd, cb)
  local env = { TF_IN_AUTOMATION = "1", TF_INPUT = "0", CHECKPOINT_DISABLE = "1", TFENV_AUTO_INSTALL = "false" }
  local ok, err = pcall(vim.system, cmd, { cwd = cwd, env = env, text = true, timeout = M.TIMEOUT_MS }, function(res)
    cb(res.code, res.stdout or "", res.stderr or "")
  end)
  if not ok then
    cb(-1, "", tostring(err))
  end
end

---Terraform files the model wrote in tool calls not checked before. Marks those calls as checked
---unless `peek` (a turn that is skipped keeps its edits for the next check).
---@return table<string, string> abs path -> tool name
function M.new_edits(chat, peek)
  return loop().new_edits(M.spec, chat, peek)
end

-- A validate diagnostic that only means the directory isn't (fully) initialised.
local INIT_WORDS = { "terraform init", "not installed", "reinitialization required", "initialization required",
  "dependency lock file", "could not load plugin", "failed to load plugin schemas", "missing required provider" }

-- A validate diagnostic that only says this terraform binary is too old or new for the module: not
-- the model's to fix (it would otherwise be told to edit required_version).
local function wrong_core(d)
  return ((d.summary or "") .. " " .. (d.detail or "")):lower():find("unsupported terraform core version", 1, true) ~= nil
end

local function needs_init(d)
  local t = ((d.summary or "") .. " " .. (d.detail or "")):lower()
  for _, w in ipairs(INIT_WORDS) do
    if t:find(w, 1, true) then
      return true
    end
  end
  return false
end

---Parse `terraform validate -json` output.
---@return table[]? errors {file, line, summary, detail, context, code}, string? why_skipped
function M.parse_validate(dir, code, stdout, stderr)
  local ok, doc = pcall(vim.json.decode, stdout or "")
  if not ok or type(doc) ~= "table" then
    return nil, "validate did not run: " .. vim.trim(stderr or stdout or ""):sub(1, 200)
  end
  local errs = {}
  for _, d in ipairs(doc.diagnostics or {}) do
    if d.severity == "error" then
      if needs_init(d) then
        return nil, "the directory needs `terraform init` (" .. (d.summary or "?") .. ")"
      end
      if wrong_core(d) then
        return nil, "the local terraform version doesn't satisfy the module's required_version"
      end
      local r = type(d.range) == "table" and d.range or {}
      local sn = type(d.snippet) == "table" and d.snippet or {}
      table.insert(errs, {
        file = r.filename and vim.fs.normalize(dir .. "/" .. r.filename) or nil,
        line = r.start and r.start.line or nil,
        summary = d.summary or "error",
        detail = d.detail or "",
        context = sn.context ~= vim.NIL and sn.context or nil,
        code = sn.code ~= vim.NIL and sn.code and vim.trim(sn.code) or nil,
      })
    end
  end
  return errs
end

---Parse `terraform fmt -check <file>`: exit 0 clean, 3 layout only, else a parse error on stderr.
---@return string kind "clean"|"layout"|"error"|"failed", table? error
function M.parse_fmt(path, code, stdout, stderr)
  if code == 0 then
    return "clean"
  elseif code == 3 then
    return "layout"
  end
  local summary = stderr:match("Error: ([^\n]+)")
  if not summary then
    return "failed"
  end
  local line = tonumber(stderr:match(" line (%d+)"))
  -- Paragraphs: "Error: <summary>", "  on <file> line N ...:" plus snippet lines, then the detail.
  local paras = vim.split(vim.trim(stderr), "\n%s*\n")
  local rest = {}
  for i = 2, #paras do
    if not paras[i]:match("^%s*on .- line %d+") then
      table.insert(rest, vim.trim(paras[i]))
    end
  end
  local detail = table.concat(rest, " ")
  local code_line = stderr:match("\n%s*%d+:([^\n]*)")
  return "error", { file = path, line = line, summary = summary, detail = detail, code = code_line and vim.trim(code_line) or nil }
end

local function err_key(e)
  return ("%s:%s:%s:%s"):format(e.file or "?", e.line or "?", e.summary, e.detail)
end

M.LINE_CHARS = 420 -- one error line; a long snippet (a one-line jsonencode policy) must not crowd out the rest

local function clip(s, n)
  s = tostring(s or "")
  return #s > n and (s:sub(1, n - 3) .. "...") or s
end

local function err_line(e)
  local where = display(e.file or "?") .. (e.line and (":" .. e.line) or "")
  local ctx = e.context and (" in " .. clip(e.context, 80)) or ""
  if e.path and e.path ~= "" then
    ctx = ctx .. " > " .. e.path:gsub("%.", " > ")
  end
  local code = e.code and e.code ~= "" and (" (`" .. clip(e.code, 100) .. "`)") or ""
  local detail = e.detail ~= "" and (": " .. e.detail:gsub("%s+", " ")) or ""
  local line = ("- %s%s%s: %s%s"):format(where, ctx, code, e.summary, detail)
  return clip(line, M.LINE_CHARS) .. (e.hint and (" " .. e.hint) or "")
end

---`line` without string contents and comments (braces inside "${...}" or a string don't count).
function M._code_only(line)
  local out, i, n, in_str = {}, 1, #line, false
  while i <= n do
    local ch = line:sub(i, i)
    if in_str then
      if ch == "\\" then
        i = i + 1
      elseif ch == '"' then
        in_str = false
        table.insert(out, '"')
      end
    elseif ch == '"' then
      in_str = true
      table.insert(out, '"')
    elseif ch == "#" or (ch == "/" and line:sub(i + 1, i + 1) == "/") then
      break
    else
      table.insert(out, ch)
    end
    i = i + 1
  end
  return table.concat(out)
end

---Block path of `lineno` in HCL `lines` below the top-level block, e.g. "default_action" or
---"rule.statement". Brace counting with strings, comments and heredocs skipped: a hint for the model,
---not a parser, so it returns nil when unsure.
function M.block_path(lines, lineno)
  local stack, heredoc = {}, nil
  for i = 1, math.min(lineno - 1, #lines) do
    local l = lines[i]
    if heredoc then
      if vim.trim(l) == heredoc then
        heredoc = nil
      end
    else
      local tag = l:match("<<%-?([%w_]+)%s*$")
      local code = M._code_only(l)
      local name = code:match("^%s*([%w_%-]+)[^=]*{%s*$")
      local opens = select(2, code:gsub("{", ""))
      local closes = select(2, code:gsub("}", ""))
      if opens > closes then
        for k = 1, opens - closes do
          table.insert(stack, (k == 1 and name) or "?")
        end
      elseif closes > opens then
        for _ = 1, closes - opens do
          table.remove(stack)
        end
      end
      if tag then
        heredoc = tag
      end
    end
  end
  if #stack < 2 then
    return nil
  end
  for i = 2, #stack do
    if stack[i] == "?" then
      return nil
    end
  end
  return table.concat(stack, ".", 2)
end

---Add the block path and, for an unknown argument or block, where in this resource's schema that name
---is valid (from the terraform_schema cache, when it has been built). Seen live: the model put a
---redirect's arguments straight into default_action, was told only "not expected here", and kept
---them there for three rounds.
function M.annotate(e)
  if not e.file or not e.line then
    return e
  end
  local ok, lines = pcall(vim.fn.readfile, e.file)
  if not ok then
    return e
  end
  e.path = M.block_path(lines, e.line)
  local kind, rtype = (e.context or ""):match('^(%a+)%s+"([%w_%-]+)"')
  local name = e.detail:match('argument named "([^"]+)"') or e.detail:match('[Bb]locks of type "([^"]+)"')
  if rtype and name and (kind == "resource" or kind == "data") and e.summary:match("^Unsupported") then
    local okb, block = pcall(function()
      return require("local_ai.lib.tf_schema").cached_block(rtype, kind, vim.fs.dirname(e.file))
    end)
    if okb and block then
      local paths = require("local_ai.lib.tf_schema").paths_of(block, name)
      if #paths > 0 then
        local shown = vim.tbl_map(function(p)
          return p == "" and "the top level of the resource" or p:gsub("%.", " > ")
        end, vim.list_slice(paths, 1, 4))
        e.hint = ('In %s "%s" is valid only inside: %s.'):format(rtype, name, table.concat(shown, "; "))
      else
        e.hint = ('%s has no "%s" anywhere.'):format(rtype, name)
      end
    end
  end
  return e
end

---The message for the model.
function M.message(own, others)
  local lines = { M.PREFIX .. " `terraform validate` / `terraform fmt` report errors after your edits." }
  if #own > 0 then
    table.insert(lines, "In files you edited:")
    vim.list_extend(lines, vim.tbl_map(err_line, own))
  end
  if #others > 0 then
    table.insert(lines, "In other files of the same module (they may predate your change: fix them only if your change caused them):")
    vim.list_extend(lines, vim.tbl_map(err_line, others))
  end
  local tail = "Fix them with the smallest edit. For any argument or block you are not certain of, call terraform_schema "
    .. "for that resource type first; never guess names. Then stop."
  local text = table.concat(lines, "\n")
  if #text > M.SEND_CHARS - #tail - 1 then
    text = text:sub(1, M.SEND_CHARS - #tail - 30):match("^(.*)\n") .. "\n- ... (more errors cut)"
  end
  return text .. "\n" .. tail
end

---Collect one check's results into errors in edited files (own) and in other files (others).
local function collect(results, ctx, done)
  local own, others, layout, notes, seen = {}, {}, {}, {}, {}
  local function add(e)
    local k = err_key(e)
    if seen[k] then
      return
    end
    -- fmt and validate both report a syntax error: keep one.
    local short = ("%s:%s:%s"):format(e.file or "?", e.line or "?", e.summary)
    if seen[short] then
      return
    end
    seen[k], seen[short] = true, true
    pcall(M.annotate, e)
    e.key = k
    if e.file and ctx.edits[e.file] then
      table.insert(own, e)
    else
      table.insert(others, e)
    end
  end
  for _, r in ipairs(results) do
    if r.kind == "fmt" then
      local kind, e = M.parse_fmt(r.path, r.code, r.stdout, r.stderr)
      if kind == "layout" then
        table.insert(layout, display(r.path))
      elseif kind == "error" then
        add(e)
      elseif kind == "failed" then
        table.insert(notes, "fmt failed on " .. display(r.path) .. ": " .. vim.trim(r.stderr):sub(1, 120))
      end
    else
      local errs, why = M.parse_validate(r.dir, r.code, r.stdout, r.stderr)
      if errs then
        vim.tbl_map(add, errs)
      else
        table.insert(notes, "validate skipped in " .. display(r.dir) .. ": " .. why)
      end
    end
  end
  local info = {}
  if #layout > 0 then
    table.insert(info, "`terraform fmt` would change the layout of " .. table.concat(layout, ", ") .. ".")
  end
  vim.list_extend(info, notes)
  done({ own = own, others = others, info = info })
end

local function jobs(edits)
  local tf = M.terraform_bin or "terraform"
  local out, dirs = {}, {}
  for path, tool in pairs(edits) do
    local dir = vim.fs.dirname(path)
    if tool ~= "delete_file" and vim.fn.filereadable(path) == 1 and not path:match("%.json$") then
      table.insert(out, { kind = "fmt", path = path, dir = dir, cmd = { tf, "fmt", "-check", "-no-color", path } })
    end
    dirs[dir] = true
  end
  for dir in pairs(dirs) do
    if vim.fn.isdirectory(dir) == 1 then
      table.insert(out, { kind = "validate", dir = dir, cmd = { tf, "validate", "-no-color", "-json" } })
    end
  end
  return out
end

M.spec = loop().register({
  name = "Terraform",
  prefix = M.PREFIX,
  max_rounds = function()
    return M.MAX_ROUNDS
  end,
  send_delay_ms = function()
    return M.SEND_DELAY_MS
  end,
  is_path = M.is_tf_path,
  disabled = function()
    return require("local_ai.lib.tf_schema").disabled()
  end,
  jobs = jobs,
  run = function(cmd, cwd, cb)
    return M.run(cmd, cwd, cb)
  end,
  collect = collect,
  message = function(own, others)
    return M.message(own, others)
  end,
  after_turn = function(chat)
    return M.after_turn(chat)
  end,
})

---Check the Terraform files this turn edited. Returns what it did ("running" when checks were started;
---opts.done(result) is called with the final outcome).
---@param chat table
---@param opts? { run?: fun(cmd: string[], cwd: string, cb: fun(code: integer, stdout: string, stderr: string)), done?: fun(result: string) }
---@return string?
function M.after_turn(chat, opts)
  return loop().after_turn(M.spec, chat, opts)
end

function M._reset(bufnr)
  loop()._reset(M.spec.name, bufnr)
end

---Wires every check on the loop (Terraform, Go, Rust) to the end of a chat turn.
function M.setup()
  loop().setup()
end

return M
