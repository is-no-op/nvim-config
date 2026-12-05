-- lib/iam_check.lua (P3.3): actions checked against AWS's Service Authorization Reference: unknown service
-- prefixes, invented action names (with the closest real ones), wildcards that match nothing; skipped when
-- no reference is installed. A small fixture first (deterministic), then the real reference when this
-- machine has it. Run via tests/run.sh.
local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then pass = pass + 1 else fail = fail + 1; print('FAIL', name, extra ~= nil and vim.inspect(extra, { newline = ' ', indent = '' }) or '') end
end
local function wf(p, s) vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p'); local f = io.open(p, 'wb'); f:write(s); f:close() end
vim.wait(5000, function() return package.loaded['codecompanion'] ~= nil end)

local ok, err = xpcall(function()
  local iam = require('local_ai.lib.iam_check')
  local fx = vim.fn.tempname()
  wf(fx .. '/_index.json', vim.json.encode({ services = { { service = 'ecr' }, { service = 'sqs' } } }))
  wf(fx .. '/ecr.json', vim.json.encode({ Name = 'ecr', Actions = { { Name = 'GetAuthorizationToken' }, { Name = 'GetDownloadUrlForLayer' }, { Name = 'BatchGetImage' } } }))
  wf(fx .. '/sqs.json', vim.json.encode({ Name = 'sqs', Actions = { { Name = 'ReceiveMessage' }, { Name = 'SendMessage' }, { Name = 'DeleteMessage' } } }))

  -- no reference anywhere: skipped
  vim.g.local_ai_iam_refs = fx .. '/missing'
  local saved = iam.REFS_DIRS
  iam.REFS_DIRS = function() return { vim.g.local_ai_iam_refs } end
  iam._reset_refs()
  check('no reference: nothing reported, nothing loaded', iam.action_problem('ecr:GetDownloadUrl') == nil and iam.refs_dir() == nil)
  iam.REFS_DIRS = saved

  vim.g.local_ai_iam_refs = fx
  iam._reset_refs()
  check('refs: vim.g.local_ai_iam_refs comes first', iam.refs_dir() == fx, iam.refs_dir())
  local p = iam.action_problem('ecr:GetDownloadUrl') or ''
  check('invented action: named, with the closest real one first', p:find('"ecr:GetDownloadUrl" is not a ecr action', 1, true) == 1
    and p:find('closest real ones: ecr:GetDownloadUrlForLayer', 1, true) ~= nil, p)
  check('real action, any case: fine', iam.action_problem('ecr:getdownloadurlforlayer') == nil and iam.action_problem('sqs:ReceiveMessage') == nil)
  check('unknown service prefix', (iam.action_problem('sqss:ReceiveMessage') or ''):find('"sqss" is not an AWS service prefix', 1, true) ~= nil)
  check('a wildcard that matches: fine; service:*: fine (reported elsewhere as broad)', iam.action_problem('sqs:*Message') == nil
    and iam.action_problem('ecr:Batch?etImage') == nil and iam.action_problem('ecr:*') == nil)
  check('a wildcard that matches nothing', (iam.action_problem('sqs:Purge*') or ''):find('matches no sqs action', 1, true) ~= nil)
  check('"*", interpolations and non-actions are not judged', iam.action_problem('*') == nil and iam.action_problem('${var.action}') == nil
    and iam.action_problem('not-an-action') == nil)
  check('a service without a file in the index: not judged', iam.action_problem('kms:Decrypt') ~= nil) -- kms not in the fixture index: unknown prefix
  local issues = iam.check_text('{"Statement":[{"Effect":"Allow","Action":["sqs:GetMessage","sqs:SendMessage"],"Resource":"arn:aws:sqs:us-east-1:111122223333:q"}]}', 'p.json')
  check('check_text: the invented action is one issue on its statement', #issues == 1 and issues[1].msg:find('sqs:GetMessage', 1, true) ~= nil and issues[1].line == 1, issues)
  local deny = iam.check_text('{"Statement":[{"Effect":"Deny","Action":"sqs:DeleteMesage","Resource":"*"}]}', 'p.json')
  check('check_text: an invented action in a Deny is reported too (the deny would not apply)', #deny == 1, deny)
  local tf = iam.check_text('data "aws_iam_policy_document" "d" {\n  statement {\n    actions   = ["ecr:GetDownloadUrl", "ecr:BatchGetImage"]\n    resources = ["*"]\n  }\n}\n', 'iam.tf')
  check('check_text: Terraform policy documents too', #tf == 1 and tf[1].line == 3, tf)

  -- the real reference, when installed or cached
  vim.g.local_ai_iam_refs = nil
  iam._reset_refs()
  -- regression: with no override the defaults must still be searched (a nil first entry once ended ipairs)
  local cached = vim.fn.filereadable(vim.fn.expand('~/Library/Caches/eval-refs/iam/_index.json')) == 1
    or vim.fn.filereadable(vim.fn.stdpath('data') .. '/refs/iam/_index.json') == 1
  check('refs: with no override, the default locations are searched', (iam.refs_dir() ~= nil) == cached, { iam.refs_dir(), cached })
  if iam.refs_dir() then
    check('real refs: ecr:GetDownloadUrl is invented', (iam.action_problem('ecr:GetDownloadUrl') or ''):find('ecr:GetDownloadUrlForLayer', 1, true) ~= nil)
    check('real refs: sqs:GetMessage is invented', iam.action_problem('sqs:GetMessage') ~= nil)
    check('real refs: common real actions pass', iam.action_problem('s3:GetObject') == nil and iam.action_problem('iam:PassRole') == nil
      and iam.action_problem('kms:Decrypt') == nil and iam.action_problem('logs:CreateLogStream') == nil and iam.action_problem('ec2:Describe*') == nil)
    local t0 = vim.uv.hrtime()
    iam._reset_refs()
    iam.action_problem('ec2:DescribeInstances')
    local ms = (vim.uv.hrtime() - t0) / 1e6
    check('real refs: loading one large service (ec2) takes under 500 ms', ms < 500, ms)
  else
    print('info iam_catalog_spec: no IAM reference on this machine; real-reference checks skipped')
  end
  vim.fn.delete(fx, 'rf')
end, debug.traceback)
vim.g.local_ai_iam_refs = nil
if not ok then fail = fail + 1; print('FAIL script error: ' .. tostring(err)) end
print(string.format('RESULT iam_catalog_spec: %d passed, %d failed', pass, fail))
vim.cmd('cquit ' .. (fail > 0 and 1 or 0))
