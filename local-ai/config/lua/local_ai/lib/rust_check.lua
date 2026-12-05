-- Rust check after a chat turn that edited .rs files (code, not the model, runs it; lib/check_loop.lua
-- runs the rounds):
--   cargo check --offline --locked --all-targets --message-format=json   in each edited crate
-- Errors only (warnings are counted, not sent), each with the compiler's own labels and its help
-- suggestions ("use the `move` keyword: `move `"). Measured 2026-12-03 on Gemma 4 12B: compiler errors
-- fed back fixed E0373 / E0382-style errors in 3 of 3 runs of one task; warnings sent ahead of the
-- errors crowded them out of the message.
-- Offline and --locked: no downloads and no Cargo.lock written; a crate without Cargo.lock, or whose
-- dependencies aren't downloaded, is skipped with a note. cargo writes only its target/ directory.
-- cargo is found on PATH, else in the newest ~/.rustup stable toolchain (rustup's proxies need not be
-- installed).
local M = {}

M.PREFIX = "Rust check (by code):" -- plan_store.RUST_CHECK_PREFIX
M.MAX_ROUNDS = 3
M.SEND_CHARS = 2400
M.LINE_CHARS = 420
M.TIMEOUT_MS = 120000

local function loop()
  return require("local_ai.lib.check_loop")
end

function M.is_rs_path(path)
  return type(path) == "string" and path:match("%.rs$") ~= nil
end

---cargo's path and the toolchain bin directory to put first on PATH (nil when cargo is on PATH).
---@return string? cargo, string? bindir
function M.cargo()
  if M.bin then
    return M.bin, nil
  end
  if vim.fn.executable("cargo") == 1 then
    return "cargo", nil
  end
  local home = vim.env.RUSTUP_HOME or ((vim.env.HOME or "") .. "/.rustup")
  local dirs = vim.fn.glob(home .. "/toolchains/stable-*/bin", false, true)
  if #dirs == 0 then
    dirs = vim.fn.glob(home .. "/toolchains/*/bin", false, true)
  end
  table.sort(dirs)
  for i = #dirs, 1, -1 do
    if vim.fn.executable(dirs[i] .. "/cargo") == 1 then
      return dirs[i] .. "/cargo", dirs[i]
    end
  end
  return nil, nil
end

function M.disabled()
  return vim.g.local_ai_rust_check == false or M.cargo() == nil
end

---Run `cmd` in `cwd`; cb(code, stdout, stderr), possibly off the main loop. Replaced in tests.
function M.run(cmd, cwd, cb)
  local _, bindir = M.cargo()
  local env = { CARGO_TERM_COLOR = "never", CARGO_NET_OFFLINE = "true" }
  if bindir then
    env.PATH = bindir .. ":" .. (vim.env.PATH or "")
  end
  local ok, err = pcall(vim.system, cmd, { cwd = cwd, env = env, text = true, timeout = M.TIMEOUT_MS }, function(res)
    cb(res.code, res.stdout or "", res.stderr or "")
  end)
  if not ok then
    cb(-1, "", tostring(err))
  end
end

---A span's file as an absolute path: cargo gives it relative to the workspace root, which may be any
---directory from the crate up.
local function abs_of(dir, file)
  if file:sub(1, 1) == "/" then
    return vim.fs.normalize(file)
  end
  local d = dir
  while d and d ~= "" do
    local p = vim.fs.normalize(d .. "/" .. file)
    if vim.uv.fs_stat(p) then
      return p
    end
    local up = vim.fs.dirname(d)
    if up == d then
      break
    end
    d = up
  end
  return vim.fs.normalize(dir .. "/" .. file)
end

---Parse `cargo check` / `cargo clippy` `--message-format=json` output run in `dir`.
---@param with_lints? boolean also return the warnings (clippy's lints) as the 4th value
---@return table[] errors, integer warnings, string? note (failed with no compiler error to show), table[] lints
function M.parse(dir, code, stdout, stderr, with_lints)
  local errs, warnings, seen, lints = {}, 0, {}, {}
  for line in (stdout or ""):gmatch("[^\n]+") do
    local ok, d = pcall(vim.json.decode, line)
    local m = ok and type(d) == "table" and d.reason == "compiler-message" and d.message or nil
    if type(m) == "table" then
      local lint = m.level == "warning" and with_lints and type(m.spans) == "table" and #m.spans > 0
      if m.level == "warning" then
        warnings = warnings + 1
      end
      if lint or ((m.level == "error" or m.level == "error: internal compiler error") and type(m.spans) == "table" and #m.spans > 0) then
        local primary
        for _, s in ipairs(m.spans) do
          if s.is_primary then
            primary = s
            break
          end
        end
        primary = primary or m.spans[1]
        local labels = {}
        if type(primary.label) == "string" and primary.label ~= "" then
          table.insert(labels, primary.label)
        end
        for _, s in ipairs(m.spans) do
          if s ~= primary and type(s.label) == "string" and s.label ~= "" and #labels < 3 then
            table.insert(labels, ("%s at %d:%d"):format(s.label, s.line_start, s.column_start))
          end
        end
        local helps = {}
        for _, c in ipairs(type(m.children) == "table" and m.children or {}) do
          if c.level == "help" and #helps < 2 then
            local repl
            for _, s in ipairs(type(c.spans) == "table" and c.spans or {}) do
              if type(s.suggested_replacement) == "string" then
                repl = s.suggested_replacement
                break
              end
            end
            local h = "help: " .. (c.message or "")
            if repl then
              h = h .. (repl == "" and " (remove it)" or (": `" .. repl:gsub("\n", " ") .. "`"))
            end
            table.insert(helps, h)
          end
        end
        local codev = type(m.code) == "table" and m.code.code or nil
        local e = {
          file = abs_of(dir, primary.file_name),
          line = primary.line_start,
          col = primary.column_start,
          msg = ("%s%s: %s"):format(lint and "warning" or "error", codev and ("[" .. codev .. "]") or "", m.message or "?"),
          labels = labels,
          helps = helps,
        }
        e.key = ("%s:%s:%s:%s"):format(e.file, e.line, e.col, e.msg)
        e.sig = ("%s:%s"):format(e.file, e.msg:gsub("%d+", "N"))
        if not seen[e.key] then -- lib and lib test report the same error twice
          seen[e.key] = true
          table.insert(lint and lints or errs, e)
        end
      end
    end
  end
  if code ~= 0 and #errs == 0 then
    local first = vim.trim(stderr or ""):match("[^\n]*error[^\n]*") or vim.trim(stderr or ""):match("^[^\n]*") or ""
    local why = first
    if first:find("lock file", 1, true) then
      why = "no Cargo.lock yet (run `cargo generate-lockfile` once to turn the check on)"
    elseif first:find("offline", 1, true) or first:find("download", 1, true) then
      why = "dependencies aren't downloaded (run `cargo fetch` once)"
    end
    return errs, warnings, "skipped in " .. loop().display(dir) .. ": " .. why:sub(1, 200), lints
  end
  return errs, warnings, nil, lints
end

local function err_line(e)
  local where = loop().display(e.file) .. ":" .. e.line .. ":" .. e.col
  local s = ("- %s: %s"):format(where, e.msg)
  if e.also and #e.also > 0 then
    local shown = vim.list_slice(e.also, 1, 6)
    s = s .. (" (also at %s%s)"):format(table.concat(shown, ", "), #e.also > 6 and (" and " .. (#e.also - 6) .. " more") or "")
  end
  if #e.labels > 0 then
    s = s .. " (" .. table.concat(e.labels, "; ") .. ")"
  end
  if #e.helps > 0 then
    s = s .. " " .. table.concat(e.helps, " ")
  end
  return loop().clip(s, M.LINE_CHARS)
end

---The same error in one file once, with its other places (seen 2026-12-03: one struct the model got
---wrong gave 17 "no field `nodes`" errors, and the message was cut after the first 3 errors).
local function fold(errs)
  local out, first = {}, {}
  for _, e in ipairs(errs) do
    local k = e.file .. "\0" .. e.msg
    local f = first[k]
    if f then
      table.insert(f.also, e.line .. ":" .. e.col)
    else
      f = vim.tbl_extend("force", {}, e, { also = {} })
      first[k] = f
      table.insert(out, f)
    end
  end
  return out
end
M._fold = fold

function M.message(own, others)
  local lines = { M.PREFIX .. " `cargo check` reports errors after your edits." }
  if #own > 0 then
    table.insert(lines, "In files you edited:")
    vim.list_extend(lines, vim.tbl_map(err_line, fold(own)))
  end
  if #others > 0 then
    table.insert(lines, "In other files (they may predate your change: fix them only if your change caused them):")
    vim.list_extend(lines, vim.tbl_map(err_line, fold(others)))
  end
  local tail = "Fix them with the smallest edit, following the compiler's help where it gives one. Then stop."
  local text = table.concat(lines, "\n")
  if #text > M.SEND_CHARS - #tail - 1 then
    text = text:sub(1, M.SEND_CHARS - #tail - 30):match("^(.*)\n") .. "\n- ... (more errors cut)"
  end
  return text .. "\n" .. tail
end

local function jobs(edits)
  local cargo = M.cargo()
  local out, seen = {}, {}
  for path in pairs(edits) do
    local root = vim.fs.root(path, "Cargo.toml")
    if root and not seen[root] then
      seen[root] = true
      table.insert(out, { dir = root, cwd = root,
        cmd = { cargo, "check", "--offline", "--locked", "--all-targets", "--message-format=json", "--quiet" } })
    end
  end
  table.sort(out, function(a, b)
    return a.dir < b.dir
  end)
  return out
end

local function collect(results, ctx, done)
  local own, others, info, seen, warnings = {}, {}, {}, {}, 0
  for _, r in ipairs(results) do
    local errs, w, note = M.parse(r.dir, r.code, r.stdout, r.stderr)
    warnings = warnings + w
    if note then
      table.insert(info, note)
    end
    for _, e in ipairs(errs) do
      if not seen[e.key] then
        seen[e.key] = true
        table.insert(ctx.edits[e.file] and own or others, e)
      end
    end
  end
  if warnings > 0 and #own + #others == 0 then
    table.insert(info, ("%d warning(s), no errors."):format(warnings))
  end
  done({ own = own, others = others, info = info })
end

M.spec = loop().register({
  name = "Rust",
  prefix = M.PREFIX,
  max_rounds = function()
    return M.MAX_ROUNDS
  end,
  is_path = M.is_rs_path,
  disabled = M.disabled,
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

function M.after_turn(chat, opts)
  return loop().after_turn(M.spec, chat, opts)
end

function M._reset(bufnr)
  loop()._reset(M.spec.name, bufnr)
end

return M
