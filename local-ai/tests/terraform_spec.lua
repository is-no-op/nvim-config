-- Deterministic tests for Terraform grounding: the terraform_schema tool (lib/tf_schema.lua) and the
-- end-of-turn terraform fmt/validate check (lib/tf_check.lua). Against tests/fake_llama.py (no model)
-- and a fake `terraform` script; one section uses the real terraform when it is installed (no
-- providers or network needed). Run via tests/run.sh (throwaway git repo on branch feat/foo).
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
local tfs, tfc = require('local_ai.lib.tf_schema'), require('local_ai.lib.tf_check')
tfc.SEND_DELAY_MS = 50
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

-- ---------------------------------------------------------------- fixture schema
local function attrs(n)
  local t = {}
  for i = 1, n do t[('arg_%03d'):format(i)] = { type = 'string', optional = true, description = 'x' } end
  return t
end
local DOC = { format_version = '1.0', provider_schemas = {
  ['registry.terraform.io/hashicorp/aws'] = {
    provider = { block = {} },
    resource_schemas = {
      aws_s3_bucket_versioning = { version = 0, block = {
        attributes = {
          bucket = { type = 'string', required = true },
          id = { type = 'string', optional = true, computed = true },
          expected_bucket_owner = { type = 'string', optional = true, deprecated = true },
          arn = { type = 'string', computed = true },
          tags = { type = { 'map', 'string' }, optional = true },
        },
        block_types = {
          versioning_configuration = { nesting_mode = 'list', min_items = 1, max_items = 1,
            block = { attributes = { status = { type = 'string', required = true } } } },
          timeouts = { nesting_mode = 'single', block = { attributes = { create = { type = 'string', optional = true } } } },
        },
      } },
      aws_deep = { block = { block_types = {
        a = { nesting_mode = 'list', block = { block_types = {
          b = { nesting_mode = 'set', min_items = 1, block = { block_types = {
            c = { nesting_mode = 'list', max_items = 1, block = { attributes = { leaf = { type = 'string', required = true } } } },
          } } },
        } } },
      } } },
      aws_big = { block = { attributes = attrs(400) } },
      aws_nested = { block = { attributes = {
        name = { type = 'string', required = true },
        rules = { optional = true, nested_type = { nesting_mode = 'list', attributes = {
          port = { type = 'number', required = true }, note = { type = 'string', optional = true } } } },
      } } },
      aws_listener_fake = { block = {
        attributes = { port = { type = 'number', optional = true } },
        block_types = { default_action = { nesting_mode = 'list', min_items = 1, block = {
          attributes = { type = { type = 'string', required = true } },
          block_types = {
            redirect = { nesting_mode = 'list', max_items = 1, block = { attributes = {
              status_code = { type = 'string', required = true }, port = { type = 'string', optional = true } } } },
            fixed_response = { nesting_mode = 'list', max_items = 1, block = { attributes = {
              status_code = { type = 'string', optional = true } } } },
          } } } },
      } },
      aws_s3_bucket = { block = { attributes = { bucket = { type = 'string', optional = true, computed = true } } } },
    },
    data_source_schemas = {
      aws_caller_identity = { block = { attributes = { account_id = { type = 'string', computed = true } } } },
    },
  },
} }

local ok, err = xpcall(function()
  -- ============================================================ tf_schema: pure parts
  check('provider_of', tfs.provider_of('aws_s3_bucket') == 'aws' and tfs.provider_of('google_storage_bucket') == 'google'
    and tfs.provider_of('nounderscore') == nil and tfs.provider_of(nil) == nil)
  check('version_less is numeric', tfs.version_less('6.9.1', '6.68.0') and not tfs.version_less('6.68.0', '6.9.1')
    and tfs.version_less('6.68.0-beta1', '6.68.0') and not tfs.version_less('6.68.0', '6.68.0'))

  -- Fake downloaded providers: two hashicorp/aws versions (lock pins the older), a third-party aws, a
  -- nested root module, and one too deep to be found.
  local proj = dir .. '/proj'
  local function provider(base, ns, name, ver)
    vim.fn.mkdir(base .. '/.terraform/providers/registry.terraform.io/' .. ns .. '/' .. name .. '/' .. ver .. '/darwin_arm64', 'p')
  end
  provider(proj, 'hashicorp', 'aws', '6.68.0')
  provider(proj, 'hashicorp', 'aws', '6.9.1')
  provider(proj, 'acme', 'aws', '9.0.0')
  provider(proj .. '/envs/prod', 'hashicorp', 'random', '3.6.0')
  provider(proj .. '/a/b/c/d', 'hashicorp', 'null', '3.2.0')
  wf(proj .. '/.terraform.lock.hcl', '# lock\nprovider "registry.terraform.io/hashicorp/aws" {\n  version     = "6.68.0"\n  hashes = []\n}\n')
  local found = tfs.find_providers(proj)
  local names = {}
  for _, p in ipairs(found) do names[p.ns .. '/' .. p.name .. '@' .. p.version] = true end
  check('find_providers: root and nested root modules', names['hashicorp/aws@6.68.0'] and names['hashicorp/aws@6.9.1']
    and names['acme/aws@9.0.0'] and names['hashicorp/random@3.6.0'], names)
  check('find_providers: not below SCAN_DEPTH', not names['hashicorp/null@3.2.0'], names)
  local picked = tfs.pick(found, 'aws', proj)
  check('pick: the version the lock file pins, hashicorp first', picked and picked.ns == 'hashicorp' and picked.version == '6.68.0', picked)
  vim.fn.delete(proj .. '/.terraform.lock.hcl')
  picked = tfs.pick(found, 'aws', proj)
  check('pick: newest without a lock pin (numeric order)', picked and picked.version == '6.68.0', picked)
  provider(proj, 'hashicorp', 'aws', '6.70.0')
  picked = tfs.pick(tfs.find_providers(proj), 'aws', proj)
  check('pick: newest is 6.70.0 now', picked and picked.version == '6.70.0', picked)
  vim.fn.delete(proj .. '/.terraform/providers/registry.terraform.io/hashicorp/aws/6.70.0', 'rf')
  check('pick: none for an unknown provider', tfs.pick(found, 'google', proj) == nil)
  provider(proj .. '/envs/a', 'hashicorp', 'aws', '5.100.0')
  wf(proj .. '/envs/a/.terraform.lock.hcl', 'provider "registry.terraform.io/hashicorp/aws" {\n  version = "5.100.0"\n}\n')
  local f2 = tfs.find_providers(proj)
  local pa = tfs.pick(f2, 'aws', proj, proj .. '/envs/a')
  local pa_sub = tfs.pick(f2, 'aws', proj, proj .. '/envs/a/modules/x')
  local pr = tfs.pick(f2, 'aws', proj, nil)
  check('pick: the root module holding the file wins (its own lock)', pa and pa.version == '5.100.0' and pa_sub and pa_sub.version == '5.100.0', { pa, pa_sub })
  check('pick: without an anchor, a lower version in a sub-root does not win', pr and pr.version == '6.68.0', pr)
  vim.fn.delete(proj .. '/envs/a', 'rf')

  -- Render.
  local blk = DOC.provider_schemas['registry.terraform.io/hashicorp/aws'].resource_schemas
  local r = tfs.render(blk.aws_s3_bucket_versioning.block)
  check('render: required first', r:find('^required:\n  bucket  string') ~= nil, r)
  check('render: deprecated + provider default marked', r:find('expected_bucket_owner  string  %(DEPRECATED%)') ~= nil
    and r:find('id  string  %[default from provider%]') ~= nil, r)
  check('render: read-only attributes on one line', r:find('read%-only %(set by the provider, never in config%): arn') ~= nil, r)
  check('render: collection types', r:find('tags  map%(string%)') ~= nil, r)
  check('render: block counts', r:find('versioning_configuration {  exactly 1') ~= nil and r:find('timeouts {  single block') ~= nil, r)
  local deep = tfs.render(blk.aws_deep.block)
  check('render: deeper blocks folded with one hint', deep:find('c { ... }  at most 1; 1 attributes, 0 blocks') ~= nil
    and deep:find('block="a.b.c"', 1, true) ~= nil and select(2, deep:gsub('block=', '')) == 1, deep)
  check('render: set nesting and "1 or more"', deep:find('b {  1 or more, set') ~= nil, deep)
  local big = tfs.render(blk.aws_big.block)
  check('render: capped at MAX_CHARS', #big <= tfs.MAX_CHARS + 100 and big:find('(cut:', 1, true) ~= nil, #big)
  local sub, derr = tfs.descend(blk.aws_deep.block, 'a.b')
  check('descend: dotted path', sub and sub.block_types and sub.block_types.c ~= nil)
  sub, derr = tfs.descend(blk.aws_deep.block, 'a.nope')
  check('descend: unknown block names the real ones', sub == nil and derr:find('blocks: b', 1, true) ~= nil, derr)
  local near = tfs.closest({ 'aws_s3_bucket', 'aws_s3_bucket_versioning', 'aws_iam_role', 'aws_s3_object' }, 'aws_s3_bucket_versionning', 3)
  check('closest: the typo first', near[1] == 'aws_s3_bucket_versioning', near)

  -- ============================================================ tf_schema: build via a fake terraform
  tfs._cache_root = dir .. '/cache'
  local schema_file, tf_log = dir .. '/schema.json', dir .. '/tf.log'
  wf(schema_file, vim.json.encode(DOC))
  local fake_tf = dir .. '/bin/terraform'
  wf(fake_tf, table.concat({
    '#!/bin/bash',
    'echo "$PWD|$*" >> "' .. tf_log .. '"',
    'case "$1" in',
    '  init) case "$*" in *-plugin-dir=*) grep -q required_providers main.tf && exit 0;; esac; echo "init: no plugin dir" >&2; exit 1;;',
    '  providers) sleep 0.3; cat "' .. schema_file .. '";;',
    '  *) exit 9;;',
    'esac',
  }, '\n'))
  vim.fn.setfperm(fake_tf, 'rwxr-xr-x')
  tfs.terraform_bin = fake_tf
  local function lookup(args)
    local text, lerr, done
    tfs.lookup(args, proj, function(t, e) text, lerr, done = t, e, true end)
    vim.wait(10000, function() return done end, 20)
    return text, lerr
  end
  -- Two lookups at once share one build.
  local n_done, outs = 0, {}
  for i, name in ipairs({ 'aws_s3_bucket_versioning', 'aws_deep' }) do
    tfs.lookup({ name = name }, proj, function(t, e) outs[i] = t or e; n_done = n_done + 1 end)
  end
  vim.wait(10000, function() return n_done == 2 end, 20)
  local calls = vim.split(vim.trim(rd(tf_log) or ''), '\n')
  check('build: one init + one schema for concurrent lookups', #calls == 2 and calls[1]:find('|init -backend=false', 1, true) ~= nil
    and calls[1]:find('-plugin-dir=' .. proj .. '/.terraform/providers', 1, true) ~= nil and calls[2]:find('|providers schema -json', 1, true) ~= nil, calls)
  check('build: runs in a scratch dir, never in the project', not calls[1]:find(proj .. '|', 1, true), calls[1])
  check('build: both lookups answered', (outs[1] or ''):find('resource "aws_s3_bucket_versioning" in hashicorp/aws 6.68.0', 1, true) ~= nil
    and (outs[2] or ''):find('a {', 1, true) ~= nil, outs)
  check('build: cache has one file per type', vim.fn.filereadable(dir .. '/cache/hashicorp_aws_6.68.0/resource/aws_deep.json') == 1
    and vim.fn.filereadable(dir .. '/cache/hashicorp_aws_6.68.0/data/aws_caller_identity.json') == 1)
  check('build: no temp dirs left in the cache', #vim.fn.glob(dir .. '/cache/*.tmp*', false, true) == 0)
  local t, e = lookup({ name = 'aws_deep', block = 'a.b' })
  check('cached: no new terraform run', #vim.split(vim.trim(rd(tf_log)), '\n') == 2)
  check('lookup: block path header shows how it is written', t and t:find(', inside a > b (written as: a { b { ... } })\n', 1, true) ~= nil
    and t:find('c {  at most 1', 1, true) ~= nil and not t:find('block a.b', 1, true), t or e)
  t, e = lookup({ name = 'aws_deep', block = vim.NIL, kind = vim.NIL })
  check('lookup: JSON null arguments (vim.NIL) are ignored', t and t:find('^resource "aws_deep"') ~= nil, t or e)
  t, e = lookup({ name = 'aws_s3_bucket_versioning.logs' })
  check('lookup: a resource address is reduced to its type', t and t:find('resource "aws_s3_bucket_versioning" in', 1, true) ~= nil, t or e)
  t, e = lookup({ name = 'data.aws_caller_identity.current' })
  check('lookup: a data address means kind=data', t and t:find('^data "aws_caller_identity"') ~= nil, t or e)
  t, e = lookup({ name = 'aws_nested' })
  check('lookup: nested attributes show their syntax and members', t and t:find('rules = [{ ... }]  nested attribute (list; an argument, not a block)', 1, true) ~= nil
    and t:find('rules members (* = required): note string, port* number', 1, true) ~= nil, t or e)
  t, e = lookup({ name = 'aws_nested', block = 'rules' })
  check('lookup: block= descends into a nested attribute', t and t:find('port  number', 1, true) ~= nil, t or e)
  check('paths_of: where a name is valid', vim.deep_equal(tfs.paths_of(blk.aws_deep.block, 'leaf'), { 'a.b.c' })
    and vim.deep_equal(tfs.paths_of(blk.aws_deep.block, 'nope'), {}))
  local n1, k1, b1 = tfs.normalize_args({ name = ' resource "aws_x" ', kind = vim.NIL, block = '' })
  vim.g.local_ai_terraform = false
  local off_out
  tfs.tool_def().cmds[1]({}, { name = 'aws_deep' }, { output_cb = function(o) off_out = o end })
  vim.wait(500, function() return off_out ~= nil end, 10)
  local off_check = tfc.after_turn({ bufnr = 1, messages = {} }, {})
  vim.g.local_ai_terraform = nil
  check('off switch: the tool says it is off, the check does not run', off_out and off_out.status == 'error'
    and off_out.data:find('turned off', 1, true) ~= nil and off_check == 'disabled' and not tfs.disabled(), { off_out, off_check })
  check('normalize_args', n1 == 'aws_x' and k1 == 'resource' and b1 == nil, { n1, k1, b1 })
  t, e = lookup({ name = 'aws_s3_bucket_versionning' })
  check('lookup: unknown type suggests the right one', t == nil and e:find('does not exist', 1, true) ~= nil
    and e:find('Closest resource types: aws_s3_bucket_versioning', 1, true) ~= nil, e)
  t, e = lookup({ name = 'aws_caller_identity' })
  check('lookup: a data source asked as a resource', t == nil and e:find('kind="data"', 1, true) ~= nil, e)
  t, e = lookup({ name = 'aws_caller_identity', kind = 'data' })
  check('lookup: data source', t and t:find('^data "aws_caller_identity"') ~= nil and t:find('account_id', 1, true) ~= nil, t or e)
  t, e = lookup({ name = 'resource "aws_s3_bucket"' })
  check('lookup: tolerates HCL-style names', t and t:find('resource "aws_s3_bucket" in', 1, true) ~= nil, t or e)
  t, e = lookup({ name = 'aws_deep', block = 'a.zzz' })
  check('lookup: bad block path', t == nil and e:find('no block or argument "zzz"', 1, true) ~= nil and e:find('blocks: b', 1, true) ~= nil, e)
  t, e = lookup({ name = 'aws_s3_bucket_versioning', block = 'bucket' })
  check('lookup: an argument asked as a block says so', t == nil and e:find('"bucket" is an argument of type string, not a nested block', 1, true) ~= nil
    and e:find('jsonencode', 1, true) ~= nil, e)
  t, e = lookup({ name = 'aws_s3_bucket_versioning', block = 'tags' })
  check('lookup: non-string argument, no jsonencode hint', t == nil and e:find('type map(string)', 1, true) ~= nil and not e:find('jsonencode', 1, true), e)
  t, e = lookup({ name = 'aws_s3_bucket_versioning', block = 'versioning_configuration.status' })
  check('lookup: argument inside a block', t == nil and e:find('"status" is an argument', 1, true) ~= nil, e)

  -- Repeat guard (seen live: the same lookup nine times in a row).
  local store = {}
  local g1, g2, g3 = tfs.guard(store, 1, { name = 'aws_x', block = 'b' }), tfs.guard(store, 1, { name = 'aws_x', block = 'b' }), tfs.guard(store, 1, { name = 'aws_x', block = 'b' })
  check('guard: two identical lookups answered, the third refused', g1 == nil and g2 == nil and type(g3) == 'string' and g3:find('2 times', 1, true) ~= nil, g3)
  check('guard: a different block is a different lookup', tfs.guard(store, 1, { name = 'aws_x', block = 'c' }) == nil)
  check('guard: kind matters', tfs.guard(store, 1, { name = 'aws_x', block = 'b', kind = 'data' }) == nil)
  check('guard: a new message of yours resets it', tfs.guard(store, 2, { name = 'aws_x', block = 'b' }) == nil)
  check('guard: garbage args do not crash', tfs.guard(store, 2, 'x') == nil)
  t, e = lookup({ name = 'google_storage_bucket' })
  check('lookup: provider not downloaded lists what is', t == nil and e:find('no downloaded "google" provider', 1, true) ~= nil
    and e:find('hashicorp/aws 6.68.0', 1, true) ~= nil, e)
  t, e = lookup({ name = 'bucket' })
  check('lookup: rejects a bare name', t == nil and e:find('full type', 1, true) ~= nil, e)
  local empty = dir .. '/empty'; vim.fn.mkdir(empty, 'p')
  local done_e, e2
  tfs.lookup({ name = 'aws_s3_bucket' }, empty, function(_, x) e2, done_e = x, true end)
  vim.wait(2000, function() return done_e end, 20)
  check('lookup: no providers at all says how to get them', (e2 or ''):find('terraform init -backend=false', 1, true) ~= nil, e2)

  -- A failing build reports and caches nothing.
  provider(proj, 'hashicorp', 'random', '3.6.0')
  wf(fake_tf, '#!/bin/bash\necho "Error: plugin not found" >&2\nexit 1\n')
  t, e = lookup({ name = 'random_id' })
  check('build failure is reported', t == nil and e:find('terraform init (offline', 1, true) ~= nil and e:find('plugin not found', 1, true) ~= nil, e)
  check('build failure caches nothing', vim.fn.isdirectory(dir .. '/cache/hashicorp_random_3.6.0') == 0)
  tfs.terraform_bin = dir .. '/bin/does-not-exist'
  t, e = lookup({ name = 'random_id' })
  check('missing terraform binary is an error, not a crash', t == nil and type(e) == 'string', e)

  -- The CodeCompanion tool: async output, success and error.
  tfs.terraform_bin = fake_tf
  local def = tfs.tool_def()
  check('tool: schema', def.name == 'terraform_schema' and def.schema['function'].parameters.required[1] == 'name')
  local real_root = ps.resolve_root
  ps.resolve_root = function() return proj end
  local got
  def.cmds[1]({}, { name = 'aws_s3_bucket_versioning' }, { output_cb = function(m) got = m end })
  vim.wait(2000, function() return got ~= nil end, 20)
  check('tool: success', got and got.status == 'success' and got.data:find('versioning_configuration', 1, true) ~= nil, got)
  got = nil
  def.cmds[1]({}, { name = 'aws_nope_nope' }, { output_cb = function(m) got = m end })
  vim.wait(2000, function() return got ~= nil end, 20)
  check('tool: error status for an unknown type', got and got.status == 'error' and got.data:find('does not exist', 1, true) ~= nil, got)
  got = nil
  def.cmds[1]({}, 'garbage', { output_cb = function(m) got = m end })
  vim.wait(2000, function() return got ~= nil end, 20)
  check('tool: bad arguments are an error', got and got.status == 'error', got)
  -- The guard inside the tool, per chat.
  local fchat = { bufnr = 99901, messages = { { role = 'user', content = 'write the job definition' } } }
  local outs3 = {}
  for i = 1, 3 do
    local g
    def.cmds[1]({ chat = fchat }, { name = 'aws_s3_bucket_versioning', block = 'bucket' }, { output_cb = function(m) g = m end })
    vim.wait(2000, function() return g ~= nil end, 20)
    outs3[i] = g
  end
  check('tool: third identical call refused', outs3[3] and outs3[3].status == 'error' and outs3[3].data:find('Do not call terraform_schema', 1, true) ~= nil
    and outs3[2].data:find('is an argument', 1, true) ~= nil, outs3)
  ps.resolve_root = real_root
  local added
  def.output.success(def, { 'schema text' }, { tools = { chat = { add_tool_output = function(_, _, o) added = o.content end } } })
  check('tool: output reaches the chat', added == 'schema text', added)

  -- Registered in the chat config: read-only default tool and in /implement's group.
  local cfg = require('codecompanion.config').interactions.chat.tools
  check('config: terraform_schema registered without approval', cfg.terraform_schema and cfg.terraform_schema.opts.require_approval_before == false)
  check('config: in default_tools', vim.tbl_contains(cfg.opts.default_tools, 'terraform_schema'))
  check('config: in the implement group', vim.tbl_contains(cfg.groups.implement.tools, 'terraform_schema'))

  -- ============================================================ tf_check: parsers
  check('is_tf_path', tfc.is_tf_path('a/main.tf') and tfc.is_tf_path('x.tfvars') and tfc.is_tf_path('x.tf.json')
    and not tfc.is_tf_path('main.tfstate') and not tfc.is_tf_path('tf.md') and not tfc.is_tf_path(nil))
  local FMT_ERR = '\nError: Invalid expression\n\n  on /p/broken.tf line 2, in resource "x" "y":\n   2:   a = \n\nExpected the start of an expression, but found an invalid expression token.\n\n'
  local kind, fe = tfc.parse_fmt('/p/broken.tf', 2, '', FMT_ERR)
  check('parse_fmt: syntax error', kind == 'error' and fe.line == 2 and fe.summary == 'Invalid expression'
    and fe.detail:find('^Expected the start') ~= nil and fe.code == 'a =', fe)
  check('parse_fmt: layout / clean / failed', tfc.parse_fmt('x', 3, 'x.tf\n', '') == 'layout' and tfc.parse_fmt('x', 0, '', '') == 'clean'
    and tfc.parse_fmt('x', 127, '', 'command not found') == 'failed')
  local function vjson(diags) return vim.json.encode({ format_version = '1.0', valid = #diags == 0, error_count = #diags, warning_count = 0, diagnostics = diags }) end
  local function diag(file, line, summary, detail, ctx, code)
    return { severity = 'error', summary = summary, detail = detail, range = { filename = file, start = { line = line, column = 3, byte = 1 }, ['end'] = { line = line, column = 9, byte = 7 } },
      snippet = { context = ctx or vim.NIL, code = code or '  x', start_line = line, highlight_start_offset = 0, highlight_end_offset = 1, values = {} } }
  end
  local errs = tfc.parse_validate('/p', 1, vjson({ diag('main.tf', 7, 'Unsupported argument', 'An argument named "made_up" is not expected here.', 'resource "aws_s3_bucket_versioning" "v"', '  made_up = 1') }), '')
  check('parse_validate: error with file, line, context, code', errs and errs[1].file == '/p/main.tf' and errs[1].line == 7
    and errs[1].context == 'resource "aws_s3_bucket_versioning" "v"' and errs[1].code == 'made_up = 1', errs)
  local errs2, why = tfc.parse_validate('/p', 1, vjson({ diag('main.tf', 1, 'Missing required provider', 'This configuration requires provider registry.terraform.io/hashicorp/aws, but that provider isn\'t available. You may be able to install it automatically by running:\n  terraform init') }), '')
  check('parse_validate: init needed = skipped', errs2 == nil and why:find('needs `terraform init`', 1, true) ~= nil, why)
  local errs3, why3 = tfc.parse_validate('/p', 1, 'not json', 'boom')
  check('parse_validate: garbage = skipped', errs3 == nil and why3:find('did not run', 1, true) ~= nil, why3)
  local warn_only = tfc.parse_validate('/p', 0, vim.json.encode({ valid = true, diagnostics = { { severity = 'warning', summary = 'Deprecated' } } }), '')
  check('parse_validate: warnings are not errors', warn_only and #warn_only == 0)
  local FMT2 = '\nError: Unterminated template string\n\n  on /p/a.tf line 3:\n   3:   x = <<EOF\n   4:   y\n\nNo closing marker was found for the heredoc.\n\n'
  local k2, fe2 = tfc.parse_fmt('/p/a.tf', 2, '', FMT2)
  check('parse_fmt: multi-line snippet keeps the detail', k2 == 'error' and fe2.detail == 'No closing marker was found for the heredoc.' and fe2.line == 3, fe2)
  local e_core, why_core = tfc.parse_validate('/p', 1, vjson({ diag('versions.tf', 2, 'Unsupported Terraform Core version', 'This configuration does not support Terraform version 1.3.9.') }), '')
  check('parse_validate: wrong terraform version = skipped, never sent', e_core == nil and why_core:find('required_version', 1, true) ~= nil, why_core)
  local huge = { { file = '/p/main.tf', line = 3, summary = 'Invalid function argument', detail = 'x', code = 'policy = jsonencode(' .. string.rep('a', 3000) .. ')' },
    { file = '/p/main.tf', line = 9, summary = 'Unsupported argument', detail = 'An argument named "zzz" is not expected here.' } }
  local hm = tfc.message(huge, {})
  check('message: one huge error line does not crowd out the others', hm:find('main.tf:3', 1, true) ~= nil and hm:find('main.tf:9', 1, true) ~= nil
    and not hm:find('more errors cut', 1, true) and #hm <= tfc.SEND_CHARS, #hm)
  local fchat2 = { messages = {} }
  for i, res in ipairs({ 'Could not edit `main.tf`: no match for old_string', 'Edited `main.tf`', '`content` is required' }) do
    local id = 'fe' .. i
    table.insert(fchat2.messages, { role = 'llm', tools = { calls = { { id = id, ['function'] = { name = i == 3 and 'overwrite_file' or 'edit_file', arguments = vim.json.encode({ filepath = 'main.tf' }) } } } } })
    table.insert(fchat2.messages, { role = 'tool', tools = { call_id = id }, content = res })
  end
  local wc = ps._write_calls(fchat2)
  check('write_calls: a failed file tool is "failed", not "ok"', wc[1].outcome == 'failed' and wc[2].outcome == 'ok' and wc[3].outcome == 'failed', vim.tbl_map(function(x) return x.outcome end, wc))
  check('code messages are never your words', not ps._is_user_words(tfc.PREFIX .. ' fix it') and ps._is_user_words('fix it'))
  local long = {}
  for i = 1, 60 do table.insert(long, { file = '/p/main.tf', line = i, summary = 'Unsupported argument', detail = ('An argument named "a%d" is not expected here.'):format(i) }) end
  local msg = tfc.message(long, {})
  check('message: capped, keeps the instruction', #msg <= tfc.SEND_CHARS and msg:find('more errors cut', 1, true) ~= nil
    and msg:find('call terraform_schema', 1, true) ~= nil, #msg)

  -- Hints: block path and where the name is valid, from the schema cache.
  local lbf = proj .. '/lb.tf'
  wf(lbf, 'resource "aws_listener_fake" "http" {\n  default_action {\n    type        = "redirect"\n    status_code = "HTTP_301"\n  }\n}\n')
  local ae = tfc.annotate({ file = lbf, line = 4, summary = 'Unsupported argument', detail = 'An argument named "status_code" is not expected here.', context = 'resource "aws_listener_fake" "http"' })
  check('annotate: enclosing block path', ae.path == 'default_action', ae.path)
  check('annotate: where the argument is valid', (ae.hint or ''):find('valid only inside: default_action > fixed_response; default_action > redirect', 1, true) ~= nil, ae.hint)
  local am = tfc.message({ ae }, {})
  check('message: shows the block path and the hint', am:find('in resource "aws_listener_fake" "http" > default_action', 1, true) ~= nil and am:find('valid only inside', 1, true) ~= nil, am)
  local ae2 = tfc.annotate({ file = lbf, line = 4, summary = 'Unsupported argument', detail = 'An argument named "nope_arg" is not expected here.', context = 'resource "aws_listener_fake" "http"' })
  check('annotate: a name valid nowhere says so', (ae2.hint or ''):find('has no "nope_arg" anywhere', 1, true) ~= nil, ae2.hint)
  local ae3 = tfc.annotate({ file = lbf, line = 4, summary = 'Unsupported argument', detail = 'An argument named "x" is not expected here.', context = 'resource "aws_uncached_thing" "y"' })
  check('annotate: no cache, no hint (never builds)', ae3.hint == nil and ae3.path == 'default_action', ae3)

  -- ============================================================ tf_check: after a turn (fake terraform runs)
  vim.cmd('CodeCompanionChat')
  local chat = cc.last_chat()
  vim.wait(1000)
  table.insert(chat.messages, { role = 'user', content = 'Add versioning to the logs bucket.' })
  wf(root .. '/main.tf', 'resource "aws_s3_bucket_versioning" "v" {\n  bucket = "x"\n}\n')
  wf(root .. '/other.tf', 'locals {}\n')
  wf(root .. '/README.md', '# r\n')
  local main_abs = vim.fs.normalize(root .. '/main.tf')
  local function add_calls(list)
    for _, c in ipairs(list) do
      local id = 'g' .. tostring(math.random(1e9))
      table.insert(chat.messages, { role = 'llm', content = '', tools = { calls = { { id = id, ['function'] = { name = c[1], arguments = vim.json.encode({ filepath = c[2] }) } } } } })
      table.insert(chat.messages, { role = 'tool', tools = { call_id = id, id = id, name = c[1] }, content = c[3] or ('Edited ' .. c[2]) })
    end
  end
  local ran = {}
  local canned = {}
  local function fake_run(cmd, cwd, cb)
    table.insert(ran, { cmd = cmd, cwd = cwd })
    local c = canned[cmd[2]] or { 0, '', '' }
    cb(c[1], c[2], c[3])
  end
  local function turn(list)
    ran = {}
    add_calls(list or {})
    local result, n0 = nil, #requests()
    local first = tfc.after_turn(chat, { run = fake_run, done = function(x) result = x end })
    if first ~= 'running' then return first, n0 end
    vim.wait(3000, function() return result ~= nil end, 20)
    if result == 'sent' then
      vim.wait(5000, function() return #requests() > n0 end, 20)
      vim.wait(5000, function() return not busy(chat) end, 20)
      vim.wait(200)
    end
    return result, n0
  end
  local V_ERR = vjson({ diag('main.tf', 4, 'Unsupported argument', 'An argument named "enabled" is not expected here.', 'resource "aws_s3_bucket_versioning" "v"', '    enabled = true') })

  check('no Terraform edits: nothing to do', turn({ { 'edit_file', 'README.md' } }) == nil)
  check('a rejected edit is not checked', turn({ { 'edit_file', 'main.tf', 'User rejected the execution' } }) == nil)
  canned = { validate = { 0, vjson({}), '' } }
  local res = turn({ { 'edit_file', 'main.tf' } })
  check('clean edit: fmt + validate run, nothing sent', res == 'clean' and #ran == 2, ran)
  local fmt_run, val_run
  for _, r0 in ipairs(ran) do if r0.cmd[2] == 'fmt' then fmt_run = r0 else val_run = r0 end end
  check('fmt checks the edited file only', fmt_run and fmt_run.cmd[3] == '-check' and fmt_run.cmd[#fmt_run.cmd] == main_abs, fmt_run)
  check('validate runs in its directory', val_run and val_run.cmd[2] == 'validate' and vim.fs.normalize(val_run.cwd) == vim.fs.normalize(root), val_run)
  check('the same calls are not checked twice', turn() == nil)

  notes = {}
  canned = { fmt = { 3, main_abs .. '\n', '' }, validate = { 0, vjson({}), '' } }
  res = turn({ { 'edit_file', 'main.tf' } })
  check('layout only: shown to you, not sent', res == 'clean' and table.concat(notes, ' '):find('would change the layout of main.tf', 1, true) ~= nil, notes)

  canned = { validate = { 1, V_ERR, '' } }
  local res1, n1 = turn({ { 'edit_file', 'main.tf' } })
  local body = requests()[n1 + 1] or {}
  local sent = last_user(body)
  check('validate error: sent back', res1 == 'sent' and sent:find('^' .. vim.pesc(tfc.PREFIX)) ~= nil, { res1, sent })
  check('message: file:line, resource and code', sent:find('main.tf:4 in resource "aws_s3_bucket_versioning" "v" (`enabled = true`): Unsupported argument', 1, true) ~= nil, sent)
  check('message: points at terraform_schema', sent:find('call terraform_schema', 1, true) ~= nil, sent)
  check('the next turn runs on chat slot 0', body.id_slot == 0, body.id_slot)
  local tnames = {}
  for _, t0 in ipairs(body.tools or {}) do tnames[(t0['function'] or {}).name or '?'] = true end
  check('a new chat offers terraform_schema to the model', tnames.terraform_schema == true, vim.tbl_keys(tnames))

  -- Different errors each round (the same ones three times in a row stop sooner; below).
  local V_ERR2 = vjson({ diag('main.tf', 4, 'Unsupported argument', 'An argument named "status" is not expected here.', 'resource "aws_s3_bucket_versioning" "v"', '    status = "Enabled"') })
  local res2 = turn({ { 'edit_file', 'main.tf' } })
  canned = { validate = { 1, V_ERR2, '' } }
  local res3 = turn({ { 'edit_file', 'main.tf' } })
  canned = { validate = { 1, V_ERR, '' } }
  local res4 = turn({ { 'edit_file', 'main.tf' } })
  check('at most MAX_ROUNDS per message of yours', res2 == 'sent' and res3 == 'sent' and res4 == 'spent', { res2, res3, res4 })
  check('past the limit: shown to you', buf_text(chat):find('3 rounds already for your last message', 1, true) ~= nil)
  table.insert(chat.messages, { role = 'user', content = 'Try once more.' })
  check('a new message of yours resets the rounds', turn({ { 'edit_file', 'main.tf' } }) == 'sent')
  -- The same errors (line numbers aside) three times in a row: the third is shown, not sent.
  table.insert(chat.messages, { role = 'user', content = 'Repeat case.' })
  local rr1 = turn({ { 'edit_file', 'main.tf' } })
  canned = { validate = { 1, vjson({ diag('main.tf', 9, 'Unsupported argument', 'An argument named "enabled" is not expected here.', 'resource "aws_s3_bucket_versioning" "v"', '    enabled = true') }), '' } }
  local rr2 = turn({ { 'edit_file', 'main.tf' } })
  local rr3 = turn({ { 'edit_file', 'main.tf' } })
  check('same errors three times in a row: not sent a third time', rr1 == 'sent' and rr2 == 'sent' and rr3 == 'repeated', { rr1, rr2, rr3 })
  check('repeated: shown to you', buf_text(chat):find('the same errors came back 3 times in a row', 1, true) ~= nil)
  canned = { validate = { 1, V_ERR, '' } }

  -- Errors in a file the model didn't touch: sent once with a caveat, then not again.
  table.insert(chat.messages, { role = 'user', content = 'Next change.' })
  canned = { validate = { 1, vjson({ diag('other.tf', 1, 'Reference to undeclared resource', 'A managed resource "aws_s3_bucket" "gone" has not been declared.') }), '' } }
  local r5, n5 = turn({ { 'edit_file', 'main.tf' } })
  local s5 = last_user(requests()[n5 + 1] or {})
  check('other-file error: sent with the caveat', r5 == 'sent' and s5:find('may predate your change', 1, true) ~= nil and s5:find('other.tf:1', 1, true) ~= nil, s5)
  check('other-file error: not sent twice for one message', turn({ { 'edit_file', 'main.tf' } }) == 'clean')
  table.insert(chat.messages, { role = 'user', content = 'Still broken?' })
  local r5b, n5b = turn({ { 'edit_file', 'main.tf' } })
  check('other-file error: sent again after your next message', r5b == 'sent' and last_user(requests()[n5b + 1] or {}):find('other.tf:1', 1, true) ~= nil, r5b)

  -- Syntax error reported by both fmt and validate: one line.
  table.insert(chat.messages, { role = 'user', content = 'Another.' })
  canned = { fmt = { 2, '', (FMT_ERR:gsub('/p/broken.tf', main_abs)) },
    validate = { 1, vjson({ diag('main.tf', 2, 'Invalid expression', 'Expected the start of an expression, but found an invalid expression token.') }), '' } }
  local r6, n6 = turn({ { 'edit_file', 'main.tf' } })
  local s6 = last_user(requests()[n6 + 1] or {})
  check('syntax error: sent once, not twice', r6 == 'sent' and select(2, s6:gsub('Invalid expression', '')) == 1, s6)

  -- Init needed: skipped with a note.
  notes = {}
  canned = { validate = { 1, vjson({ diag('main.tf', 1, 'Missing required provider', 'run terraform init') }), '' } }
  check('init needed: not sent', turn({ { 'edit_file', 'main.tf' } }) == 'clean'
    and table.concat(notes, ' '):find('needs `terraform init`', 1, true) ~= nil, notes)

  -- Deleted file: validate only.
  canned = { validate = { 0, vjson({}), '' } }
  turn({ { 'delete_file', 'old.tf', 'Deleted old.tf' } })
  check('deleted .tf: validate only', #ran == 1 and ran[1].cmd[2] == 'validate', ran)

  -- Things that leave the turn alone.
  local real_stopped, real_meta, real_tc = ps.turn_stopped, ps.skill_meta, ps.test_command
  ps.turn_stopped = function() return true end
  check('stopped turn: skipped', turn({ { 'edit_file', 'main.tf' } }) == 'skipped')
  ps.turn_stopped = real_stopped
  ran = {}
  canned = { validate = { 0, vjson({}), '' } }
  local later = tfc.after_turn(chat, { run = fake_run, done = function() end })
  vim.wait(1000, function() return #ran > 0 end, 20)
  check('edits from a skipped turn are checked at the next turn', later == 'running' and #ran == 2, { later, #ran })
  vim.wait(200)
  ps.skill_meta = function() return { phase = 'test' } end
  check('/implement writing its test: left to the test check', turn({ { 'edit_file', 'main.tf' } }) == 'skipped')
  ps.skill_meta = function() return { phase = 'implement' } end
  ps.test_command = function() return 'terraform test' end
  check('/implement with a test command: left to the test check', turn({ { 'edit_file', 'main.tf' } }) == 'skipped')
  ps.test_command = function() return nil end
  canned = { validate = { 0, vjson({}), '' } }
  check('/implement without a test command: checked', turn({ { 'edit_file', 'main.tf' } }) == 'clean')
  ps.skill_meta, ps.test_command = real_meta, real_tc

  -- The chat moves on while the check runs.
  table.insert(chat.messages, { role = 'user', content = 'Again.' })
  canned = { validate = { 1, V_ERR, '' } }
  local pending_cb
  add_calls({ { 'edit_file', 'main.tf' } })
  local stale_res
  tfc.after_turn(chat, { run = function(cmd, cwd, cb)
    if cmd[2] == 'validate' then pending_cb = cb else cb(0, '', '') end
  end, done = function(x) stale_res = x end })
  table.insert(chat.messages, { role = 'user', content = 'Actually, something else.' })
  pending_cb(1, V_ERR, '')
  vim.wait(2000, function() return stale_res ~= nil end, 20)
  check('new message while running: shown, not sent', stale_res == 'stale' and buf_text(chat):find('the chat moved on while it ran', 1, true) ~= nil, stale_res)

  -- Busy when the send fires: shown, round refunded.
  table.insert(chat.messages, { role = 'user', content = 'And again.' })
  add_calls({ { 'edit_file', 'main.tf' } })
  local busy_res
  local n7 = #requests()
  tfc.after_turn(chat, { run = fake_run, done = function(x) busy_res = x; chat._turn_in_progress = true end })
  vim.wait(2000, function() return busy_res ~= nil end, 20)
  vim.wait(300)
  chat._turn_in_progress = nil
  check('busy at send time: shown, not sent', busy_res == 'sent' and #requests() == n7
    and buf_text(chat):find('the chat was busy or you were typing', 1, true) ~= nil, { busy_res, #requests() - n7 })
  check('busy: the round is given back', turn({ { 'edit_file', 'main.tf' } }) == 'sent')

  -- Context Guard hands the chat off between the check and the send: shown, not sent.
  local guard = require('local_ai.lib.context_guard')
  local real_active = guard.handoff_active
  table.insert(chat.messages, { role = 'user', content = 'Handoff case.' })
  add_calls({ { 'edit_file', 'main.tf' } })
  local ho_res
  local n_ho = #requests()
  tfc.after_turn(chat, { run = fake_run, done = function(x) ho_res = x; guard.handoff_active = function() return true end end })
  vim.wait(2000, function() return ho_res ~= nil end, 20)
  vim.wait(300)
  guard.handoff_active = real_active
  check('handoff starting before the send: not sent', ho_res == 'sent' and #requests() == n_ho and buf_text(chat):find('handing this chat off', 1, true) ~= nil, ho_res)
  guard.handoff_active = function() return false end
  local ho2
  add_calls({ { 'edit_file', 'main.tf' } })
  -- active while the check runs: decided as stale
  tfc.after_turn(chat, { run = function(cmd, cwd, cb) guard.handoff_active = function() return true end; fake_run(cmd, cwd, cb) end, done = function(x) ho2 = x end })
  vim.wait(2000, function() return ho2 ~= nil end, 20)
  guard.handoff_active = real_active
  check('handoff starting while the check runs: not sent', ho2 == 'stale', ho2)

  -- Near the context limit: shown.
  local tg = require('local_ai.lib.test_gate')
  local real_near = tg._near_limit
  tg._near_limit = function() return true, 40000 end
  table.insert(chat.messages, { role = 'user', content = 'Last one.' })
  check('near the limit: shown, not sent', turn({ { 'edit_file', 'main.tf' } }) == 'shown'
    and buf_text(chat):find('near its context limit', 1, true) ~= nil)
  tg._near_limit = real_near

  -- The autocmd is wired: a finished turn with a .tf edit runs the check (fake runner via M.run).
  local real_run = tfc.run
  local auto_ran = 0
  tfc.run = function(cmd, cwd, cb) auto_ran = auto_ran + 1; cb(0, cmd[2] == 'validate' and vjson({}) or '', '') end
  add_calls({ { 'edit_file', 'main.tf' } })
  vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionChatDone', data = { bufnr = chat.bufnr } })
  vim.wait(2000, function() return auto_ran >= 2 end, 20)
  check('ChatDone runs the check', auto_ran == 2, auto_ran)
  tfc.run = real_run

  -- ============================================================ tf_check: real terraform (no providers needed)
  if vim.fn.executable('terraform') == 1 then
    local mod = root .. '/mod'
    wf(mod .. '/vars.tf', 'variable "x" {\n  type = strin\n}\n')
    table.insert(chat.messages, { role = 'user', content = 'Real terraform.' })
    add_calls({ { 'create_file', 'mod/vars.tf' } })
    local real_res, n8 = nil, #requests()
    tfc.after_turn(chat, { done = function(x) real_res = x end })
    vim.wait(30000, function() return real_res ~= nil end, 50)
    vim.wait(5000, function() return #requests() > n8 end, 20)
    vim.wait(5000, function() return not busy(chat) end, 20)
    local s8 = last_user(requests()[n8 + 1] or {})
    check('real terraform: validate error sent', real_res == 'sent' and s8:find('mod/vars.tf:2', 1, true) ~= nil
      and s8:find('Invalid type specification', 1, true) ~= nil, { real_res, s8 })
    wf(mod .. '/vars.tf', 'variable "x" {\n  type = \n}\n')
    table.insert(chat.messages, { role = 'user', content = 'Real syntax.' })
    add_calls({ { 'edit_file', 'mod/vars.tf' } })
    real_res, n8 = nil, #requests()
    tfc.after_turn(chat, { done = function(x) real_res = x end })
    vim.wait(30000, function() return real_res ~= nil end, 50)
    vim.wait(5000, function() return #requests() > n8 end, 20)
    vim.wait(5000, function() return not busy(chat) end, 20)
    local s9 = last_user(requests()[n8 + 1] or {})
    check('real terraform: syntax error once', real_res == 'sent' and s9:find('mod/vars.tf:2', 1, true) ~= nil
      and select(2, s9:gsub('Invalid expression', '')) == 1, s9)
    wf(mod .. '/vars.tf', 'variable "x" {\n  type = string\n}\n')
    table.insert(chat.messages, { role = 'user', content = 'Real clean.' })
    add_calls({ { 'edit_file', 'mod/vars.tf' } })
    real_res = nil
    tfc.after_turn(chat, { done = function(x) real_res = x end })
    vim.wait(30000, function() return real_res ~= nil end, 50)
    check('real terraform: clean file is clean', real_res == 'clean', real_res)
  else
    print('info terraform_spec: terraform not installed; real-terraform checks skipped')
  end
end, debug.traceback)
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end

pcall(function() srv:kill(15) end)
vim.fn.delete(dir, 'rf')
print(string.format('RESULT terraform_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
