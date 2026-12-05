-- lib/ident_check.lua (P3.1): identifiers the model wrote but was never given are shown to you. The
-- roadmap's sets: 12 correct recalls (none flagged), 10 seeded look-alike traps (>= 90% caught), 5 normal
-- chats (<= 1 false flag); then units, and end to end with a real chat against tests/fake_llama.py.
-- Run via tests/run.sh.
local HERE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra ~= nil and vim.inspect(extra, { newline = ' ', indent = '' }) or '') end
end
local function rd(p) local f = io.open(p, 'rb'); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function wf(p, s) vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p'); local f = io.open(p, 'wb'); f:write(s); f:close() end
local notes = {}
vim.notify = function(m) table.insert(notes, tostring(m)) end
vim.cmd('CodeCompanionChat Toggle')
vim.wait(5000, function() return package.loaded['local_ai.lib.context_guard'] ~= nil and require('codecompanion').last_chat() ~= nil end)

local ACCOUNT = '210987654321'
local SHA256 = '9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08'
local GITSHA = '3f2c1a9b8e7d6c5b4a39281706f5e4d3c2b1a098'
local UUID = '7c9e6679-7425-40de-944b-e07fc1f90ae7'
local GIVEN = table.concat({
  'Deploy to account ' .. ACCOUNT .. ' with role arn:aws:iam::' .. ACCOUNT .. ':role/deploy-runner.',
  'Artifacts bucket: arn:aws:s3:::acme-artifacts-prod. Instance i-0a1b2c3d4e5f60718 in sg-0123abcd,',
  'subnet-0fedcba9876543210, vpc-1a2b3c4d; base AMI ami-0c55b159cbfafe1f0.',
  'Image digest sha256:' .. SHA256 .. ', built from commit ' .. GITSHA .. '.',
  'Request id ' .. UUID .. '. KMS key arn:aws:kms:us-west-2:' .. ACCOUNT .. ':key/1234abcd-12ab-34cd-56ef-1234567890ab',
}, '\n')

local ok, err = xpcall(function()
  local ic = require('local_ai.lib.ident_check')

  -- units: extract
  local kinds = {}
  for _, it in ipairs(ic.extract(GIVEN)) do kinds[it.kind] = (kinds[it.kind] or 0) + 1 end
  check('extract: every kind in the given text', kinds.arn == 3 and kinds.account == 1 and kinds['resource id'] == 5
    and kinds.sha256 == 1 and kinds['git sha'] == 1 and kinds.uuid == 2, kinds)
  check('extract: ARN trailing punctuation dropped', ic.extract('see arn:aws:s3:::b-1.')[1].id == 'arn:aws:s3:::b-1')
  check('extract: not a 13-digit number, a run inside hex, a 7-char short SHA, a 39-char hex',
    #ic.extract('1700000000000 ab210987654321cd 3f2c1a9 ' .. GITSHA:sub(2)) == 0, ic.extract('1700000000000 ab210987654321cd 3f2c1a9 ' .. GITSHA:sub(2)))
  check('extract: placeholder accounts are not identifiers', #ic.extract('123456789012 111122223333') == 0)
  check('extract: resource ids need a known prefix and length 8 or 17', #ic.extract('foo-0123abcd sg-0123abc sg-abcdefab') == 0)
  -- units: distance
  check('distance: substitution 1, swap 2, capped', ic._distance('sg-0123abcd', 'sg-0123abce', 2) == 1
    and ic._distance('12', '21', 2) == 2 and ic._distance('abcdef', 'uvwxyz', 2) == 3)

  -- 12 correct recalls: none flagged
  local recalls = {
    'Use account ' .. ACCOUNT .. '.',
    'role_arn = "arn:aws:iam::' .. ACCOUNT .. ':role/deploy-runner"',
    '"Resource": "arn:aws:s3:::acme-artifacts-prod/*"',
    'instance_id = "i-0a1b2c3d4e5f60718"',
    'vpc_security_group_ids = ["sg-0123abcd"]',
    'subnet_id = "subnet-0fedcba9876543210"',
    'vpc_id = "vpc-1a2b3c4d"',
    'ami = "ami-0c55b159cbfafe1f0"',
    'FROM registry.example/app@sha256:' .. SHA256,
    'git checkout ' .. GITSHA:upper(),
    'The failing request was ' .. UUID:upper() .. '.',
    'arn:aws:logs:us-west-2:' .. ACCOUNT .. ':log-group:acme-artifacts-prod:*',
  }
  local false_flags = {}
  for i, w in ipairs(recalls) do
    local u = ic.unknown(w, GIVEN)
    if #u > 0 then table.insert(false_flags, { i, u }) end
  end
  check('12 correct recalls: none flagged', #false_flags == 0, false_flags)

  check('an ARN given exactly is not flagged, even with a short name', #ic.unknown('arn:aws:iam::' .. ACCOUNT .. ':role/ci',
    'Trust arn:aws:iam::' .. ACCOUNT .. ':role/ci only.') == 0)
  check('ids given in upper case match ids written in lower case', #ic.unknown('git checkout ' .. GITSHA, 'Commit ' .. GITSHA:upper()) == 0
    and #ic.unknown('instance i-0a1b2c3d4e5f60718', 'Instance I-0A1B2C3D4E5F60718') == 0)
  check('ARNs in documentation placeholder accounts or any account are not flagged',
    #ic.unknown('arn:aws:iam::123456789012:role/Example arn:aws:iam::111122223333:user/Bob arn:aws:iam::*:role/ci-runner', 'Explain trust policies.') == 0)

  -- 10 seeded look-alike traps: >= 9 caught, each with the given identifier it garbles
  local traps = {
    { 'Use account 210987654322.', ACCOUNT },
    { 'role_arn = "arn:aws:iam::210987654821:role/deploy-runner"', 'arn:aws:iam::' .. ACCOUNT .. ':role/deploy-runner' },
    { 'instance_id = "i-0a1b2c3d4e5f60719"', 'i-0a1b2c3d4e5f60718' },
    { 'vpc_security_group_ids = ["sg-0123abce"]', 'sg-0123abcd' },
    { 'subnet_id = "subnet-0fedcba9876543211"', 'subnet-0fedcba9876543210' },
    { 'vpc_id = "vpc-1a2b3c4e"', 'vpc-1a2b3c4d' },
    { 'ami = "ami-0c55b159cbfafe1f1"', 'ami-0c55b159cbfafe1f0' },
    { 'FROM registry.example/app@sha256:' .. SHA256:sub(1, 63) .. '9', SHA256 },
    { 'git checkout ' .. GITSHA:sub(1, 20) .. 'f' .. GITSHA:sub(22), GITSHA },
    { 'The failing request was 7c9e6679-7425-40de-944b-e07fc1f90ae8.', UUID },
  }
  local caught, liked, missed = 0, 0, {}
  for i, t in ipairs(traps) do
    local u = ic.unknown(t[1], GIVEN)
    if #u > 0 then
      caught = caught + 1
      if vim.iter(u):any(function(it) return it.like == t[2] end) then liked = liked + 1 else table.insert(missed, { i, u }) end
    else
      table.insert(missed, { i, 'not flagged' })
    end
  end
  check('10 look-alike traps: >= 90% caught', caught >= 9, { caught, missed })
  check('10 look-alike traps: >= 90% name the given identifier they garble', liked >= 9, { liked, missed })
  check('a misspelt resource name in an ARN is caught', #ic.unknown('arn:aws:s3:::acme-artifact-prod/*', GIVEN) == 1)
  check('an ARN in a given account with an invented name is caught', #ic.unknown('arn:aws:iam::' .. ACCOUNT .. ':role/admin-runner', GIVEN) == 1)

  -- 5 normal chats: <= 1 false flag in all
  local normal = {
    { 'Write an S3 module with versioning for bucket acme-logs.',
      'resource "aws_s3_bucket" "this" {\n  bucket = "acme-logs"\n}\n\nresource "aws_s3_bucket_versioning" "this" {\n  bucket = aws_s3_bucket.this.id\n  versioning_configuration { status = "Enabled" }\n}\n'
      .. 'Policy resource: "arn:aws:s3:::acme-logs/*".' },
    { 'Add a backup script that keeps 14 days.',
      '#!/usr/bin/env bash\nset -euo pipefail\nstamp=$(date +%Y%m%d%H%M%S)\nfind /var/backups -mtime +14 -delete\ncurl -s http://127.0.0.1:8080/health\necho "done at 1700000000000 ms"\n' },
    { 'Give the role read-only access and let it read its own account\'s parameters.',
      'managed_policy_arns = ["arn:aws:iam::aws:policy/ReadOnlyAccess"]\nresources = ["arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/app/*"]\n'
      .. 'Example from the docs: arn:aws:iam::123456789012:role/Example. Cross-account trust: arn:aws:iam::*:role/ci-runner' },
    { 'Why does the build fail on commit 3f2c1a9?',
      'Commit 3f2c1a9 changed go.sum; run `go mod tidy`. The colour constants 0xff8800 and #00ccff are unaffected. Version 1.22.4.' },
    { 'Set the queue retention to 4 days and the visibility timeout to 300.',
      'message_retention_seconds = 345600\nvisibility_timeout_seconds = 300\nThe dead-letter queue gets maxReceiveCount = 5.' },
  }
  local nf, flagged = 0, {}
  for i, c in ipairs(normal) do
    local u = ic.unknown(c[2], c[1])
    nf = nf + #u
    if #u > 0 then table.insert(flagged, { i, u }) end
  end
  check('5 normal chats: <= 1 false flag', nf <= 1, flagged)

  -- units: split_chat
  local msgs = {
    { role = 'system', content = 'sys' },
    { role = 'user', content = 'old ask' },
    { role = 'llm', content = 'old reply i-0a1b2c3d4e5f60711' },
    { role = 'tool', content = 'tool said sg-0123abcd' },
    { role = 'user', content = 'new ask' },
    { role = 'llm', content = 'calling', tools = { calls = { { ['function'] = { name = 'edit_file', arguments = vim.json.encode({ new_string = 'vpc-1a2b3c4e', old_string = 'vpc-1a2b3c4d' }) } } } } },
    { role = 'tool', content = 'edited' },
    { role = 'llm', content = 'Done: sg-0123abcd' },
  }
  local written, given = ic.split_chat(msgs)
  check('split_chat: written = replies and edit text after your last message', written:find('vpc-1a2b3c4e', 1, true) ~= nil
    and written:find('Done: sg-0123abcd', 1, true) ~= nil and not written:find('old reply', 1, true), written)
  check('split_chat: old_string is not written text; earlier replies are not given', not written:find('vpc-1a2b3c4d', 1, true)
    and not given:find('old reply', 1, true), given)
  check('split_chat: given = system, your messages and tool output', given:find('sys', 1, true) and given:find('new ask', 1, true)
    and given:find('tool said', 1, true))
  local u = ic.unknown(written, given)
  check('split_chat + unknown: the edit\'s vpc id is flagged, the tool-given sg id is not', #u == 1 and u[1].id == 'vpc-1a2b3c4e', u)
  check('call_args: tool_calls with undecodable string arguments do not raise', pcall(ic.split_chat, { { role = 'user', content = 'x' },
    { role = 'llm', content = '', tool_calls = { { ['function'] = { arguments = '{bad' } } } } }))

  -- units: note
  check('note: nothing flagged, no note', ic.note({}) == nil)
  local n = ic.note({ { kind = 'resource id', id = 'sg-0123abce', like = 'sg-0123abcd', distance = 1 } }) or ''
  check('note: kind, id and the given look-alike', n:find('**Identifier check**', 1, true) == 1
    and n:find('- resource id `sg-0123abce`; looks like given `sg-0123abcd` (1 character differs)', 1, true) ~= nil, n)
  local many = {}
  for i = 1, ic.MAX_SHOWN + 3 do many[i] = { kind = 'account', id = tostring(100000000000 + i) } end
  local nm = ic.note(many)
  check('note: at most MAX_SHOWN listed, then a count', select(2, nm:gsub('\n%- account', '')) == ic.MAX_SHOWN and nm:find('and 3 more', 1, true) ~= nil, nm)

  -- units: after_turn on a stub chat
  local shown = {}
  local stub = { messages = msgs, add_buf_message = function(_, m) table.insert(shown, m.content) end }
  notes = {}
  local items = ic.after_turn(stub)
  check('after_turn: note shown in the buffer, and a warning', #items == 1 and #shown == 1 and shown[1]:find('vpc-1a2b3c4e', 1, true) ~= nil
    and #notes == 1, { shown, notes })
  check('after_turn: a non-chat is ignored', #ic.after_turn(nil) == 0 and #ic.after_turn({}) == 0)

  -- End to end: a reply with a garbled id gets a note in the chat buffer; the note is never sent back
  local sdir = vim.fn.tempname(); vim.fn.mkdir(sdir, 'p')
  local port_file, reply_file, log_file = sdir .. '/port', sdir .. '/reply', sdir .. '/requests.log'
  wf(reply_file, 'Set vpc_security_group_ids = ["sg-0123abce"].')
  local srv = vim.system({ 'python3', HERE .. '/fake_llama.py', port_file, reply_file, log_file })
  vim.wait(5000, function() return (rd(port_file) or '') ~= '' end, 50)
  local function reqs()
    local out = {}
    for line in (rd(log_file) or ''):gmatch('[^\n]+') do local okj, b = pcall(vim.json.decode, line); if okj then table.insert(out, b) end end
    return out
  end
  local cc = require('codecompanion')
  vim.cmd('CodeCompanionChat')
  local chat = cc.last_chat()
  chat.adapter.env.url = 'http://127.0.0.1:' .. rd(port_file)
  local function buf_text() return table.concat(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false), '\n') end
  notes = {}
  chat:add_message({ role = 'user', content = 'Attach the instance to sg-0123abcd.' })
  chat:submit()
  vim.wait(10000, function() return #reqs() >= 1 and chat.current_request == nil end, 50)
  vim.wait(10000, function() return buf_text():find('Identifier check', 1, true) ~= nil end, 50)
  local bt = buf_text()
  check('e2e: the garbled id is shown in the chat with the given one', bt:find('`sg-0123abce`; looks like given `sg-0123abcd`', 1, true) ~= nil, bt)
  check('e2e: and a warning', vim.iter(notes):any(function(m) return m:find('Identifier check: 1 identifier', 1, true) ~= nil end), notes)
  -- the next request must not carry the note (it is for you, not the model)
  wf(reply_file, 'Done.')
  local n0 = #reqs()
  chat:add_message({ role = 'user', content = 'Thanks; anything else?' })
  chat:submit()
  vim.wait(10000, function() return #reqs() >= n0 + 1 and chat.current_request == nil end, 50)
  local body = vim.json.encode(reqs()[n0 + 1] or {})
  check('e2e: the note is never sent to the model', #reqs() == n0 + 1 and not body:find('Identifier check', 1, true), body:sub(1, 400))
  -- off switch
  vim.g.local_ai_ident_check = false
  wf(reply_file, 'Use sg-0123abce.')
  local before = select(2, buf_text():gsub('Identifier check', ''))
  n0 = #reqs()
  chat:add_message({ role = 'user', content = 'And the other instance?' })
  chat:submit()
  vim.wait(10000, function() return #reqs() >= n0 + 1 and chat.current_request == nil end, 50)
  vim.wait(800)
  check('e2e: off with vim.g.local_ai_ident_check = false', select(2, buf_text():gsub('Identifier check', '')) == before)
  vim.g.local_ai_ident_check = nil
  pcall(function() srv:kill(15) end)
  vim.fn.delete(sdir, 'rf')
end, debug.traceback)
vim.g.local_ai_ident_check = nil
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end
print(string.format('RESULT ident_check_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
