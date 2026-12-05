-- Deterministic tests for the Go and Rust checks after a turn (lib/go_check.lua, lib/rust_check.lua on
-- lib/check_loop.lua). Against tests/fake_llama.py (no model) with canned tool output; one section each
-- uses the real `go` / `cargo` when installed (standard library only, offline). Run via tests/run.sh.
local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra ~= nil and vim.inspect(extra) or '') end
end
local notes = {}
vim.notify = function(m) table.insert(notes, tostring(m)) end
local function rd(p) local f = io.open(p); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function wf(p, s) vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p'); local f = io.open(p, 'w'); f:write(s); f:close() end
local root = vim.fn.getcwd()

local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
local port_file, reply_file, log_file = dir .. '/port', dir .. '/reply', dir .. '/requests.log'
wf(reply_file, 'OK')
local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
local port = rd(port_file)
vim.wait(5000, function() return package.loaded['codecompanion'] ~= nil end)
local cc, ps = require('codecompanion'), require('local_ai.lib.plan_store')
local loop = require('local_ai.lib.check_loop')
local go, rs = require('local_ai.lib.go_check'), require('local_ai.lib.rust_check')
loop.SEND_DELAY_MS = 50
vim.api.nvim_create_autocmd('User', { pattern = 'CodeCompanionChatCreated', callback = function(ev)
  local c = ev.data and cc.buf_get_chat(ev.data.bufnr)
  if c then c.adapter.env.url = 'http://127.0.0.1:' .. port end
end })
local function requests()
  local out = {}
  for line in (rd(log_file) or ''):gmatch('[^\n]+') do local ok, b = pcall(vim.json.decode, line); if ok then table.insert(out, b) end end
  return out
end
local function last_user(b)
  for i = #(b.messages or {}), 1, -1 do
    local m = b.messages[i]
    if m.role == 'user' and type(m.content) == 'string' then return m.content end
  end
  return ''
end
local function busy(c) return c.current_request ~= nil or c._turn_in_progress end
local function buf_text(c) return table.concat(vim.api.nvim_buf_get_lines(c.bufnr, 0, -1, false), '\n') end

local ok, err = xpcall(function()
  check('the loop has the three checkers', #loop.checkers >= 3 and loop.checkers[1].name == 'Terraform'
    and vim.iter(loop.checkers):any(function(c) return c.name == 'Go' end)
    and vim.iter(loop.checkers):any(function(c) return c.name == 'Rust' end), vim.tbl_map(function(c) return c.name end, loop.checkers))
  check('check messages are never your words', not ps._is_user_words(go.PREFIX .. ' x') and not ps._is_user_words(rs.PREFIX .. ' x')
    and ps._is_user_words('Go check this, please'))

  vim.cmd('CodeCompanionChat')
  local chat = cc.last_chat()
  vim.wait(1000)
  local function add_calls(list)
    for _, c in ipairs(list) do
      local id = 'g' .. tostring(math.random(1e9))
      table.insert(chat.messages, { role = 'llm', content = '', tools = { calls = { { id = id, ['function'] = { name = c[1], arguments = vim.json.encode({ filepath = c[2] }) } } } } })
      table.insert(chat.messages, { role = 'tool', tools = { call_id = id, id = id, name = c[1] }, content = c[3] or ('Edited ' .. c[2]) })
    end
  end
  local ran, canned = {}, {}
  local function key_of(cmd)
    if cmd[2] == 'doc' then return 'doc ' .. table.concat(vim.list_slice(cmd, 3), ' ') end
    return cmd[2]
  end
  local function fake_run(cmd, cwd, cb)
    table.insert(ran, { cmd = cmd, cwd = cwd })
    local c = canned[key_of(cmd)] or { 0, '', '' }
    cb(c[1], c[2], c[3])
  end
  local function turn(mod, list)
    ran = {}
    add_calls(list or {})
    local result, n0 = nil, #requests()
    local first = mod.after_turn(chat, { run = fake_run, done = function(x) result = x end })
    if first ~= 'running' then return first, n0 end
    vim.wait(3000, function() return result ~= nil end, 20)
    if result == 'sent' then
      vim.wait(5000, function() return #requests() > n0 end, 20)
      vim.wait(5000, function() return not busy(chat) end, 20)
      vim.wait(200)
    end
    return result, n0
  end

  -- ============================================================ Go (canned output)
  wf(root .. '/go.mod', 'module example.com/app\n\ngo 1.22\n')
  wf(root .. '/health/health.go', 'package health\n\nimport (\n\t"context"\n\n\t"github.com/aws/aws-sdk-go-v2/service/ecs/types"\n\tlocal "example.com/app/internal/util"\n)\n\nvar _ = context.Background\nvar _ = types.Failure{}\nvar _ = local.X\n')
  wf(root .. '/internal/util/util.go', 'package util\n\nvar X = 1\n')
  local hdir = vim.fs.normalize(root .. '/health')
  table.insert(chat.messages, { role = 'user', content = 'Add the health check.' })
  check('go: no Go edits, nothing to do', turn(go, { { 'edit_file', 'README.md' } }) == nil)
  local res = turn(go, { { 'edit_file', 'health/health.go' } })
  check('go: clean build, then vet, in the package directory', res == 'clean' and #ran == 2 and ran[1].cmd[2] == 'build'
    and ran[1].cmd[4] == '/dev/null' and ran[2].cmd[2] == 'vet' and vim.fs.normalize(ran[1].cwd) == hdir, ran)

  canned = { build = { 1, '', '# example.com/app/health\n./health.go:11:9: undefined: types.RolloutStateFailed\n./health.go:12:9: undefined: local.Y\n' },
    ['doc -short github.com/aws/aws-sdk-go-v2/service/ecs/types'] = { 0, 'type DeploymentRolloutState string\n    const DeploymentRolloutStateCompleted DeploymentRolloutState = "COMPLETED" ...\ntype Failure struct{ ... }\n', '' },
    ['doc -all github.com/aws/aws-sdk-go-v2/service/ecs/types.DeploymentRolloutState'] = { 0,
      'package types // import "github.com/aws/aws-sdk-go-v2/service/ecs/types"\n\ntype DeploymentRolloutState string\n\nconst (\n\tDeploymentRolloutStateCompleted  DeploymentRolloutState = "COMPLETED"\n\tDeploymentRolloutStateFailed     DeploymentRolloutState = "FAILED"\n)\n    Enum values for DeploymentRolloutState\n    and a second doc line\n\n[API]: https://example.invalid/x\n', '' } }
  local r1, n1 = turn(go, { { 'edit_file', 'health/health.go' } })
  local s1 = last_user(requests()[n1 + 1] or {})
  check('go: build error sent back with the prefix', r1 == 'sent' and s1:find('^' .. vim.pesc(go.PREFIX)) ~= nil, { r1, s1 })
  check('go: error line names file:line:col', s1:find('health.go:11:9: undefined: types.RolloutStateFailed', 1, true) ~= nil, s1)
  check('go: vet is not run when the build fails', not vim.iter(ran):any(function(x) return x.cmd[2] == 'vet' end), ran)
  check('go: the real declarations come with an undefined name', s1:find('Real declarations', 1, true) ~= nil
    and s1:find('DeploymentRolloutStateFailed     DeploymentRolloutState = "FAILED"', 1, true) ~= nil, s1)
  check('go: declarations are compacted (no package line, links or second doc lines)', not s1:find('// import', 1, true)
    and not s1:find('https://', 1, true) and not s1:find('a second doc line', 1, true), s1)
  check('go: nothing is looked up for a package of this module', not vim.iter(ran):any(function(x)
    return x.cmd[2] == 'doc' and table.concat(x.cmd, ' '):find('example.com/app', 1, true) ~= nil end), ran)

  local r2, n2 = turn(go, { { 'edit_file', 'health/health.go' } })
  local s2 = last_user(requests()[n2 + 1] or {})
  check('go: declarations are sent once per message of yours', r2 == 'sent' and not s2:find('Real declarations', 1, true), s2)
  local r3 = turn(go, { { 'edit_file', 'health/health.go' } })
  check('go: the same errors three times in a row are not sent a third time', r3 == 'repeated', r3)

  table.insert(chat.messages, { role = 'user', content = 'Now vet.' })
  canned = { vet = { 1, '', '# example.com/app/health\nvet: ./health.go:7:2: fmt.Sprintf format %d has arg s of wrong type string\n' } }
  local r4, n4 = turn(go, { { 'edit_file', 'health/health.go' } })
  check('go: a vet finding is sent', r4 == 'sent' and last_user(requests()[n4 + 1] or {}):find('vet: fmt.Sprintf format', 1, true) ~= nil, r4)

  notes = {}
  canned = { build = { 1, '', 'go: github.com/aws/aws-sdk-go-v2@v1.32.6: module lookup disabled by GOPROXY=off\n' } }
  check('go: missing dependencies are skipped with a note, not sent', turn(go, { { 'edit_file', 'health/health.go' } }) == 'clean'
    and table.concat(notes, ' '):find('skipped in', 1, true) ~= nil, notes)

  canned = { build = { 1, '', '# example.com/app/health\n./health.go:6:2: no required module provides package github.com/made/up; to add it:\n\tgo get github.com/made/up\n' } }
  local r5, n5 = turn(go, { { 'edit_file', 'health/health.go' } })
  check('go: an import not in go.mod says not to add modules unasked', r5 == 'sent'
    and last_user(requests()[n5 + 1] or {}):find("needs the user's OK", 1, true) ~= nil, r5)

  canned = {}
  local real_meta = ps.skill_meta
  ps.skill_meta = function() return { phase = 'test' } end
  check('go: /implement writing its test is left to the test check', turn(go, { { 'edit_file', 'health/health.go' } }) == 'skipped')
  ps.skill_meta = real_meta

  -- imports and lookups
  local imps = go.imports('\nimport "fmt"\nimport (\n\tecs "github.com/aws/aws-sdk-go-v2/service/ecs"\n\t"gopkg.in/yaml.v3"\n\t"github.com/x/y/v2"\n\t_ "embed"\n)\n')
  check('go: imports by the name used in the file', imps.fmt == 'fmt' and imps.ecs and imps.yaml == 'gopkg.in/yaml.v3' and imps.y == 'github.com/x/y/v2' and imps._ == nil, imps)
  local q = go.lookup_for({ msg = 'f.Service undefined (type types.Failure has no field or method Service)' }, { types = 'github.com/x/types' }, 'example.com/app')
  check('go: a missing field looks up its type', q and q.kind == 'type' and q.type == 'Failure', q)
  q = go.lookup_for({ msg = 'unknown field OptimizeRecords in struct literal of type ecs.DescribeServicesInput' }, { ecs = 'github.com/x/ecs' }, 'example.com/app')
  check('go: an unknown struct field looks up the struct', q and q.type == 'DescribeServicesInput', q)

  -- ============================================================ Rust (canned output)
  wf(root .. '/crate/Cargo.toml', '[package]\nname = "t"\nversion = "0.1.0"\nedition = "2021"\n')
  wf(root .. '/crate/src/lib.rs', 'pub fn f() {}\n')
  local crate = vim.fs.normalize(root .. '/crate')
  local function msg(level, code, text, file, line, col, label, helps)
    local children = {}
    for _, h in ipairs(helps or {}) do
      table.insert(children, { level = 'help', message = h[1], spans = { { suggested_replacement = h[2] } } })
    end
    return vim.json.encode({ reason = 'compiler-message', message = { level = level, code = code and { code = code } or vim.NIL, message = text,
      spans = { { file_name = file, line_start = line, column_start = col, is_primary = true, label = label } }, children = children } })
  end
  table.insert(chat.messages, { role = 'user', content = 'Rust now.' })
  check('rust: no Rust edits, nothing to do', turn(rs, { { 'edit_file', 'README.md' } }) == nil)
  local E373 = msg('error', 'E0373', 'closure may outlive the current function, but it borrows `v`', 'src/lib.rs', 3, 32,
    'may outlive borrowed value `v`', { { 'to force the closure to take ownership of `v`, use the `move` keyword', 'move ' } })
  local W = msg('warning', 'unused_mut', 'variable does not need to be mutable', 'src/lib.rs', 2, 9, nil, { { 'remove this `mut`', '' } })
  canned = { check = { 101, table.concat({ W, E373, E373 }, '\n'), 'error: could not compile `t`' } }
  local q1, m1 = turn(rs, { { 'edit_file', 'crate/src/lib.rs' } })
  local t1 = last_user(requests()[m1 + 1] or {})
  check('rust: cargo check runs offline and locked in the crate', ran[1] and ran[1].cmd[2] == 'check' and vim.tbl_contains(ran[1].cmd, '--offline')
    and vim.tbl_contains(ran[1].cmd, '--locked') and vim.fs.normalize(ran[1].cwd) == crate, ran)
  check('rust: error sent with the prefix', q1 == 'sent' and t1:find('^' .. vim.pesc(rs.PREFIX)) ~= nil, { q1, t1 })
  check('rust: the error has its code, label and the help with its suggestion', t1:find('lib.rs:3:32: error[E0373]', 1, true) ~= nil
    and t1:find('may outlive borrowed value', 1, true) ~= nil and t1:find('use the `move` keyword: `move `', 1, true) ~= nil, t1)
  check('rust: warnings are not sent, and a duplicate error once', not t1:find('does not need to be mutable', 1, true)
    and select(2, t1:gsub('E0373', '')) == 1, t1)

  notes = {}
  canned = { check = { 0, W, '' } }
  check('rust: warnings only: clean, counted in a note', turn(rs, { { 'edit_file', 'crate/src/lib.rs' } }) == 'clean'
    and table.concat(notes, ' '):find('1 warning(s), no errors', 1, true) ~= nil, notes)
  notes = {}
  canned = { check = { 101, '', 'error: cannot create the lock file /x/Cargo.lock because --locked was passed to prevent this\n' } }
  check('rust: no Cargo.lock: skipped with a note', turn(rs, { { 'edit_file', 'crate/src/lib.rs' } }) == 'clean'
    and table.concat(notes, ' '):find('no Cargo.lock yet', 1, true) ~= nil, notes)

  -- ============================================================ the autocmd runs every checker
  local real_go_run = go.run
  local auto = 0
  go.run = function(cmd, cwd, cb) auto = auto + 1; cb(0, '', '') end
  add_calls({ { 'edit_file', 'health/health.go' } })
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatDone', data = { bufnr = chat.bufnr } })
  vim.wait(2000, function() return auto >= 2 end, 20)
  check('ChatDone runs the Go check', auto == 2, auto)
  go.run = real_go_run
  vim.wait(300)

  -- ============================================================ real go (standard library, offline)
  if vim.fn.executable('go') == 1 then
    wf(root .. '/realgo/go.mod', 'module example.com/realgo\n\ngo 1.21\n')
    wf(root .. '/realgo/s.go', 'package realgo\n\nimport "strings"\n\nfunc Has(s string) bool { return strings.Contans(s, "x") }\n')
    table.insert(chat.messages, { role = 'user', content = 'Real go.' })
    add_calls({ { 'create_file', 'realgo/s.go' } })
    local rres, nr = nil, #requests()
    go.after_turn(chat, { done = function(x) rres = x end })
    vim.wait(60000, function() return rres ~= nil end, 50)
    vim.wait(5000, function() return #requests() > nr end, 20)
    vim.wait(5000, function() return not busy(chat) end, 20)
    local sr = last_user(requests()[nr + 1] or {})
    check('real go: undefined name sent with the closest real names', rres == 'sent' and sr:find('undefined: strings.Contans', 1, true) ~= nil
      and sr:find('func Contains(', 1, true) ~= nil, { rres, sr })
    wf(root .. '/realgo/s.go', 'package realgo\n\nimport "strings"\n\nfunc Has(s string) bool { return strings.Contains(s, "x") }\n')
    table.insert(chat.messages, { role = 'user', content = 'Real go clean.' })
    add_calls({ { 'edit_file', 'realgo/s.go' } })
    rres = nil
    go.after_turn(chat, { done = function(x) rres = x end })
    vim.wait(60000, function() return rres ~= nil end, 50)
    check('real go: a clean package is clean', rres == 'clean', rres)
  else
    print('info check_loop_spec: go not installed; real-go checks skipped')
  end

  -- ============================================================ real cargo (std only, offline)
  local cargo = rs.cargo()
  if cargo then
    wf(root .. '/realrs/Cargo.toml', '[package]\nname = "realrs"\nversion = "0.1.0"\nedition = "2021"\n')
    wf(root .. '/realrs/src/lib.rs', 'pub fn f(v: Vec<String>) -> usize {\n    let h = std::thread::spawn(|| v.len());\n    h.join().unwrap()\n}\n')
    local lock_done = false
    rs.run({ cargo, 'generate-lockfile', '--offline' }, root .. '/realrs', function() lock_done = true end)
    vim.wait(60000, function() return lock_done end, 50)
    table.insert(chat.messages, { role = 'user', content = 'Real cargo.' })
    add_calls({ { 'create_file', 'realrs/src/lib.rs' } })
    local rres, nr = nil, #requests()
    rs.after_turn(chat, { done = function(x) rres = x end })
    vim.wait(120000, function() return rres ~= nil end, 50)
    vim.wait(5000, function() return #requests() > nr end, 20)
    vim.wait(5000, function() return not busy(chat) end, 20)
    local sr = last_user(requests()[nr + 1] or {})
    check('real cargo: E0373 sent with the move suggestion', rres == 'sent' and sr:find('error[E0373]', 1, true) ~= nil
      and sr:find('`move', 1, true) ~= nil, { rres, sr })
  else
    print('info check_loop_spec: cargo not found; real-cargo checks skipped')
  end
  do -- the same error many times in one file: one line with its other places
    local many = {}
    for i = 1, 17 do
      table.insert(many, { file = '/x/src/lib.rs', line = 10 + i, col = 5, msg = 'error[E0609]: no field `nodes` on type `&mut Lru`', labels = {}, helps = {} })
    end
    table.insert(many, { file = '/x/src/lib.rs', line = 3, col = 1, msg = 'error[E0412]: cannot find type `Nod` in this scope', labels = {}, helps = {} })
    local m = rs.message(many, {})
    local _, n609 = m:gsub('E0609', '')
    check('rust: a repeated error is one line', n609 == 1, m)
    check('rust: its other places are listed, capped', m:find('(also at 12:5, 13:5, 14:5, 15:5, 16:5, 17:5 and 10 more)', 1, true) ~= nil, m)
    check('rust: the other error still fits', m:find('E0412', 1, true) ~= nil)
  end
  do -- go: "the declarations above" only when go doc declarations are attached (2026-12-03 eval)
    local e = { { file = '/x/main.go', line = 3, col = 2, msg = 'undefined: foo.Bar' } }
    local plain = go.message(e, {}, {})
    check('go: no docs, no "declarations above"', not plain:find('declarations above', 1, true) and plain:find("read the package's source with read_file", 1, true) ~= nil, plain)
    local withdoc = go.message(e, {}, { { title = 'foo.Bar is undefined', doc = 'func Baz()' } })
    check('go: docs attached, points at them', withdoc:find('Use only names that exist: the declarations above', 1, true) ~= nil and withdoc:find('func Baz()', 1, true) ~= nil, withdoc)
  end
end, debug.traceback)
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end

pcall(function() srv:kill(15) end)
vim.fn.delete(dir, 'rf')
print(string.format('RESULT check_loop_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
