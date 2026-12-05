-- Go check after a chat turn that edited .go files (code, not the model, runs it; lib/check_loop.lua
-- runs the rounds):
--   go build -o /dev/null .   in each edited file's package directory: type and syntax errors
--   go vet .                  in each package that builds: vet's correctness checks, test files included
-- Offline and read-only: GOPROXY=off and GOTOOLCHAIN=local, so nothing is downloaded; a module whose
-- dependencies aren't in the module cache is skipped with a note. Nothing is written but Go's build cache.
--
-- When an error names something that doesn't exist in another package (`undefined: types.X`, `x.F
-- undefined (type pkg.T has no field or method F)`, `unknown field F in struct literal of type pkg.T`),
-- the message carries that package's real declarations from `go doc`, once per message of yours.
-- Measured 2026-12-03 on Gemma 4 12B (ECS SDK task): compiler errors alone never fixed an invented
-- name (0/3 compiled); with the declarations 3/3 compiled. Declarations in every prompt instead cost
-- accuracy on an API the model knew (SSM: 3/3 -> 1/3 first-try passes), so they come only on such errors.
local M = {}

M.PREFIX = "Go check (by code):" -- plan_store.GO_CHECK_PREFIX
M.MAX_ROUNDS = 3
M.SEND_CHARS = 1800 -- the error lines
M.DOC_CHARS = 3000 -- all declarations in one message
M.DOC_ONE_CHARS = 1600 -- one declaration block
M.MAX_LOOKUPS = 3 -- go doc lookups per check
M.TIMEOUT_MS = 60000
M.LINE_CHARS = 300

local function loop()
  return require("local_ai.lib.check_loop")
end

local state = {
  docs = {}, -- [bufnr] = { said, keys = { [lookup key] = true } }: declarations already sent
  cache = {}, -- [root .. "\0" .. args] = output of go doc
}

function M.is_go_path(path)
  return type(path) == "string" and path:match("%.go$") ~= nil
end

function M.go_bin()
  return M.bin or "go"
end

function M.disabled()
  return vim.g.local_ai_go_check == false or vim.fn.executable(M.go_bin()) ~= 1
end

-- No downloads: modules come from the module cache (or vendor/), and the installed Go is used as is.
M.ENV = { GOPROXY = "off", GOTOOLCHAIN = "local" }

---Run `cmd` in `cwd`; cb(code, stdout, stderr), possibly off the main loop. Replaced in tests.
function M.run(cmd, cwd, cb)
  local ok, err = pcall(vim.system, cmd, { cwd = cwd, env = M.ENV, text = true, timeout = M.TIMEOUT_MS }, function(res)
    cb(res.code, res.stdout or "", res.stderr or "")
  end)
  if not ok then
    cb(-1, "", tostring(err))
  end
end

local function read(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

---The module path in `root`/go.mod.
function M.module_path(root)
  local body = read(root .. "/go.mod") or ""
  return body:match("^%s*module%s+([^%s]+)") or body:match("\n%s*module%s+([^%s]+)")
end

---The package name an import path is used by when the import has no alias.
function M.default_name(imp)
  local last = imp:match("([^/]+)$") or imp
  if last:match("^v%d+$") then
    last = imp:match("([^/]+)/v%d+$") or last
  end
  last = last:gsub("%.v%d+$", ""):gsub("^go%-", ""):gsub("%-go$", "")
  return (last:gsub("[^%w_]", ""))
end

---Imports of a Go source text: name used in the file -> import path.
function M.imports(src)
  local out = {}
  local function add(alias, imp)
    if alias == "_" or alias == "." then
      return
    end
    out[alias ~= "" and alias or M.default_name(imp)] = imp
  end
  for alias, imp in src:gmatch('\nimport%s+([%w_%.]*)%s*"([^"]+)"') do
    add(alias, imp)
  end
  for block in src:gmatch("\nimport%s*(%b())") do
    for line in block:gmatch("[^\n]+") do
      local alias, imp = line:match('^%s*([%w_%.]*)%s*"([^"]+)"')
      if imp then
        add(alias, imp)
      end
    end
  end
  return out
end

local SETUP = { "GOPROXY=off", "missing go.sum entry", "updates to go.mod needed", "go.mod file not found",
  "cannot find main module", "requires go >=", "toolchain", "module lookup disabled", "go: inconsistent vendoring",
  "found packages", "build constraints exclude all Go files" }

local function is_setup(text)
  for _, w in ipairs(SETUP) do
    if text:find(w, 1, true) then
      return true
    end
  end
  return false
end

---Parse `go build` / `go vet` output run in `dir`.
---@return table[] errors {file, line, col, msg}, string? note (failed with nothing located)
function M.parse(dir, code, stdout, stderr, tool)
  local out = (stderr or "") .. "\n" .. (stdout or "")
  local errs, last = {}, nil
  for line in out:gmatch("[^\n]+") do
    local l = line:gsub("^vet: ", "")
    local file, ln, col, msg = l:match("^(%S-%.go):(%d+):(%d+): (.+)$")
    if not file then
      file, ln, msg = l:match("^(%S-%.go):(%d+): (.+)$")
    end
    if file then
      local abs = file:sub(1, 1) == "/" and file or vim.fs.normalize(dir .. "/" .. file)
      last = { file = abs, line = tonumber(ln), col = tonumber(col), msg = vim.trim(msg), tool = tool }
      table.insert(errs, last)
    elseif last and line:match("^\t") and #last.msg < 400 then
      last.msg = last.msg .. " " .. vim.trim(line) -- "have (...)" / "want (...)" lines
    elseif not line:match("^#") then
      last = nil
    end
  end
  if code ~= 0 and #errs == 0 then
    local first = vim.trim(out):match("^[^\n]*") or ""
    if first:find("no non-test Go files", 1, true) or first:find("no Go files", 1, true) then
      return {}, nil
    end
    return {}, tool .. " did not run in " .. loop().display(dir) .. ": " .. first:sub(1, 160)
  end
  return errs, nil
end

-- ---- declarations from go doc ----

---camelCase / snake_case words of an identifier, lower case.
local function words(name)
  local out = {}
  for w in name:gsub("(%l)(%u)", "%1 %2"):gsub("(%u)(%u%l)", "%1 %2"):gsub("[_%d]", " "):gmatch("%S+") do
    out[w:lower()] = true
  end
  return out
end

---Edit distance between two short strings (case ignored), stopping early past `max`.
local function distance(a, b, max)
  a, b = a:lower(), b:lower()
  if math.abs(#a - #b) > max then
    return max + 1
  end
  local prev = {}
  for j = 0, #b do
    prev[j] = j
  end
  for i = 1, #a do
    local cur, best = { [0] = i }, i
    for j = 1, #b do
      local cost = a:sub(i, i) == b:sub(j, j) and 0 or 1
      cur[j] = math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
      best = math.min(best, cur[j])
    end
    if best > max then
      return max + 1
    end
    prev = cur
  end
  return prev[#b]
end

---How close a `go doc` line's name is to the wanted name: shared words, words with the same first
---four letters (Contans ~ Contains), and a near-identical whole name.
local function score(line, want, wanted_name)
  local name = line:match("^%s*func%s+%b()%s*([%w_]+)") or line:match("^%s*%a+%s+([%w_]+)") or line
  local s = 0
  for w in pairs(words(name)) do
    if want[w] then
      s = s + 1
    else
      for u in pairs(want) do
        if #u >= 4 and #w >= 4 and u:sub(1, 4) == w:sub(1, 4) then
          s = s + 0.5
          break
        end
      end
    end
  end
  if wanted_name and #wanted_name >= 4 and distance(name, wanted_name, 2) <= 2 then
    s = s + 2
  end
  return s
end

---`go doc` output made short: no module noise, links or long comments (the first line of each).
function M.compact(text, limit, want)
  local keep, in_comment, in_para = {}, false, false
  for line in (text or ""):gmatch("([^\n]*)\n?") do
    if line:match("^go: ") or line:match("^package %S+ // import") or line:match("^%s*%[[^%]]+%]: https?://") then
      goto continue
    end
    if line:match("^%s*//") then
      if not in_comment then
        table.insert(keep, line)
      end
      in_comment = true
      goto continue
    end
    in_comment = false
    if line:match("^    %S") then -- a doc paragraph under a declaration
      if not in_para then
        table.insert(keep, line)
      end
      in_para = true
      goto continue
    end
    if line:match("^%s*$") then -- a blank line inside a paragraph doesn't end it
      if #keep > 0 and keep[#keep] ~= "" then
        table.insert(keep, "")
      end
      goto continue
    end
    in_para = false
    table.insert(keep, line)
    ::continue::
  end
  while keep[#keep] == "" do
    table.remove(keep)
  end
  local s = table.concat(keep, "\n")
  if #s > limit and want then
    -- Too long (a client with a hundred methods): keep declarations, and only the methods and
    -- fields closest to the name the model wanted.
    local scored = {}
    for i, l in ipairs(keep) do
      if l:match("^func %b()") or l:match("^\t[%w_]+%s") then
        table.insert(scored, { i = i, s = score(l:gsub("^\t", "x "), want) })
      end
    end
    table.sort(scored, function(a, b)
      return a.s > b.s or (a.s == b.s and a.i < b.i)
    end)
    local drop = {}
    for k = 13, #scored do
      drop[scored[k].i] = true
    end
    local short = {}
    for i, l in ipairs(keep) do
      if not drop[i] then
        table.insert(short, l)
      end
    end
    s = table.concat(short, "\n")
  end
  if #s > limit then
    s = s:sub(1, limit):match("^(.*)\n") .. "\n..."
  end
  return s
end

---What to look up for one error, if anything: { key, args = go doc args, title, want = words }.
function M.lookup_for(e, imports, modpath)
  local function outside(imp)
    return imp and not (modpath and (imp == modpath or vim.startswith(imp, modpath .. "/")))
  end
  local alias, name = e.msg:match("^undefined: ([%w_]+)%.([%w_]+)")
  if alias and outside(imports[alias]) then
    return { kind = "name", imp = imports[alias], name = name, key = imports[alias] .. "." .. name,
      title = ("`%s.%s` does not exist in %s"):format(alias, name, imports[alias]), want = words(name) }
  end
  local field, ta, tn = e.msg:match("%.([%w_]+) undefined %(type %*?([%w_]+)%.([%w_]+) has no field or method")
  if not field then
    field, ta, tn = e.msg:match("^unknown field ([%w_]+) in struct literal of type %*?([%w_]+)%.([%w_]+)")
  end
  if field and outside(imports[ta]) then
    return { kind = "type", imp = imports[ta], type = tn, key = imports[ta] .. "." .. tn,
      title = ("%s.%s has no `%s`"):format(ta, tn, field), want = words(field) }
  end
  local fa, fn = e.msg:match("arguments in call to ([%w_]+)%.([%w_]+)")
  if fa and outside(imports[fa]) then
    return { kind = "type", imp = imports[fa], type = fn, key = imports[fa] .. "." .. fn,
      title = ("the signature of %s.%s"):format(fa, fn), want = words(fn) }
  end
  return nil
end

local function go_doc(run, root, args, cb)
  local key = root .. "\0" .. table.concat(args, " ")
  if state.cache[key] then
    return cb(state.cache[key])
  end
  local cmd = { M.go_bin(), "doc" }
  vim.list_extend(cmd, args)
  run(cmd, root, function(code, stdout)
    vim.schedule(function()
      local out = code == 0 and stdout or nil
      if out then
        state.cache[key] = out
      end
      cb(out)
    end)
  end)
end

---Fill q.doc for one lookup; cb() when done.
local function resolve(run, root, q, cb)
  if q.kind == "type" then
    return go_doc(run, root, { "-all", q.imp .. "." .. q.type }, function(out)
      if not out then
        -- -all on a type with many methods can be huge or fail; the plain form lists signatures.
        return go_doc(run, root, { q.imp .. "." .. q.type }, function(out2)
          q.doc = out2 and M.compact(out2, M.DOC_ONE_CHARS, q.want) or nil
          cb()
        end)
      end
      q.doc = M.compact(out, M.DOC_ONE_CHARS, q.want)
      cb()
    end)
  end
  go_doc(run, root, { "-short", q.imp }, function(out)
    if not out then
      return cb()
    end
    local scored = {}
    for line in out:gmatch("[^\n]+") do
      local s = score(line, q.want, q.name)
      if s > 0 then
        table.insert(scored, { line = vim.trim(line), s = s })
      end
    end
    table.sort(scored, function(a, b)
      return a.s > b.s
    end)
    -- Only the best matches: a lone half-point (a shared first four letters) is noise beside a real match.
    local top = scored[1] and scored[1].s or 0
    scored = vim.tbl_filter(function(x)
      return x.s >= math.max(1, top / 2)
    end, scored)
    if #scored == 0 then
      return cb()
    end
    local lines = {}
    for i = 1, math.min(8, #scored) do
      table.insert(lines, scored[i].line)
    end
    -- The type the closest names belong to, with its constants written out (`go doc -short` folds a
    -- constant group into "..."; -all on the type lists every value).
    local tname
    for _, it in ipairs(scored) do
      tname = it.line:match("^type ([%w_]+)") or it.line:match("^const [%w_]+ ([%w_]+) =")
      if tname then
        break
      end
    end
    if not tname then
      q.doc = table.concat(lines, "\n")
      return cb()
    end
    go_doc(run, root, { "-all", q.imp .. "." .. tname }, function(t)
      local parts = { "Closest names in " .. q.imp .. ":", table.concat(lines, "\n") }
      if t then
        table.insert(parts, "")
        table.insert(parts, M.compact(t, M.DOC_ONE_CHARS - #table.concat(lines, "\n"), q.want))
      end
      q.doc = table.concat(parts, "\n")
      cb()
    end)
  end)
end

-- ---- the checker ----

local function err_line(e)
  local where = loop().display(e.file) .. ":" .. (e.line or "?") .. (e.col and (":" .. e.col) or "")
  local hint = ""
  if e.msg:find("no required module provides package", 1, true) then
    hint = " (not in go.mod: use the standard library or a module go.mod already requires; adding a module needs the user's OK)"
  end
  return loop().clip(("- %s: %s%s"):format(where, (e.tool == "go vet" and "vet: " or "") .. e.msg, hint), M.LINE_CHARS)
end

function M.message(own, others, docs)
  local lines = { M.PREFIX .. " `go build` / `go vet` report errors after your edits." }
  if #own > 0 then
    table.insert(lines, "In files you edited:")
    vim.list_extend(lines, vim.tbl_map(err_line, own))
  end
  if #others > 0 then
    table.insert(lines, "In other files (they may predate your change: fix them only if your change caused them):")
    vim.list_extend(lines, vim.tbl_map(err_line, others))
  end
  local text = table.concat(lines, "\n")
  if #text > M.SEND_CHARS then
    text = text:sub(1, M.SEND_CHARS - 30):match("^(.*)\n") .. "\n- ... (more errors cut)"
  end
  local doc_parts, used = {}, 0
  for _, q in ipairs(docs or {}) do
    if q.doc and used + #q.doc <= M.DOC_CHARS then
      table.insert(doc_parts, ("%s. Real declarations (`go doc`):\n```go\n%s\n```"):format(q.title, q.doc))
      used = used + #q.doc
    end
  end
  if #doc_parts > 0 then
    text = text .. "\n\n" .. table.concat(doc_parts, "\n\n")
  end
  local where = #doc_parts > 0 and "the declarations above, or read the package's source"
    or "read the package's source"
  return text .. "\nFix them with the smallest edit. Use only names that exist: " .. where
    .. " with read_file / grep_search; never guess a name. Then stop."
end

local function jobs(edits)
  local out, seen = {}, {}
  for path, tool in pairs(edits) do
    local dir = vim.fs.dirname(path)
    local root = vim.fs.root(path, "go.mod")
    if root and not seen[dir] and vim.fn.isdirectory(dir) == 1 and (tool ~= "delete_file" or vim.fn.glob(dir .. "/*.go") ~= "") then
      seen[dir] = true
      table.insert(out, { kind = "build", dir = dir, root = root, cmd = { M.go_bin(), "build", "-o", "/dev/null", "." }, cwd = dir })
    end
  end
  table.sort(out, function(a, b)
    return a.dir < b.dir
  end)
  return out
end

local function collect(results, ctx, done)
  local run = ctx.run or M.run
  local errs, notes, vets = {}, {}, {}
  for _, r in ipairs(results) do
    local e, note = M.parse(r.dir, r.code, r.stdout, r.stderr, "go build")
    local all = (r.stderr or "") .. (r.stdout or "")
    if #e == 0 and r.code ~= 0 and is_setup(all) then
      table.insert(notes, "skipped in " .. loop().display(r.dir) .. ": " .. vim.trim(all):match("^[^\n]*"):sub(1, 160))
    elseif note then
      table.insert(notes, note)
    elseif #e > 0 then
      vim.list_extend(errs, e)
    else
      table.insert(vets, { cmd = { M.go_bin(), "vet", "." }, cwd = r.dir, dir = r.dir, root = r.root })
    end
  end
  local function finish()
    local own, others, docs, seen = {}, {}, {}, {}
    local dstate = state.docs[ctx.bufnr]
    if not dstate or dstate.said ~= ctx.said_idx then
      dstate = { said = ctx.said_idx, keys = {} }
      state.docs[ctx.bufnr] = dstate
    end
    local lookups = {}
    for _, e in ipairs(errs) do
      e.key = ("%s:%s:%s"):format(e.file, e.line or "?", e.msg)
      e.sig = ("%s:%s"):format(e.file, e.msg:gsub("%d+", "N"))
      if not seen[e.key] then
        seen[e.key] = true
        table.insert(ctx.edits[e.file] and own or others, e)
        if ctx.edits[e.file] and #lookups < M.MAX_LOOKUPS then
          local root = vim.fs.root(e.file, "go.mod")
          local q = root and M.lookup_for(e, M.imports("\n" .. (read(e.file) or "")), M.module_path(root))
          if q and not dstate.keys[q.key] and not vim.iter(lookups):any(function(x) return x.key == q.key end) then
            q.root = root
            table.insert(lookups, q)
          end
        end
      end
    end
    local pending = #lookups
    local function send()
      for _, q in ipairs(lookups) do
        if q.doc then
          dstate.keys[q.key] = true
          table.insert(docs, q)
        end
      end
      ctx.docs = docs
      done({ own = own, others = others, info = notes })
    end
    if pending == 0 then
      return send()
    end
    for _, q in ipairs(lookups) do
      resolve(run, q.root, q, function()
        pending = pending - 1
        if pending == 0 then
          send()
        end
      end)
    end
  end
  if #vets == 0 then
    return finish()
  end
  loop().run_all(run, vets, function(vres)
    for _, r in ipairs(vres) do
      local e, note = M.parse(r.dir, r.code, r.stdout, r.stderr, "go vet")
      if note then
        table.insert(notes, note)
      end
      vim.list_extend(errs, e)
    end
    finish()
  end)
end

M.spec = loop().register({
  name = "Go",
  prefix = M.PREFIX,
  max_rounds = function()
    return M.MAX_ROUNDS
  end,
  is_path = M.is_go_path,
  disabled = M.disabled,
  jobs = jobs,
  run = function(cmd, cwd, cb)
    return M.run(cmd, cwd, cb)
  end,
  collect = collect,
  message = function(own, others, ctx)
    return M.message(own, others, ctx and ctx.docs)
  end,
  after_turn = function(chat)
    return M.after_turn(chat)
  end,
})

---@param chat table
---@param opts? { run?: fun(cmd: string[], cwd: string, cb: fun(code: integer, stdout: string, stderr: string)), done?: fun(result: string) }
function M.after_turn(chat, opts)
  return loop().after_turn(M.spec, chat, opts)
end

function M._reset(bufnr)
  loop()._reset(M.spec.name, bufnr)
  if bufnr then
    state.docs[bufnr] = nil
  else
    state.docs, state.cache = {}, {}
  end
end

return M
