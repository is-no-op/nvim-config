-- Offline IAM policy checks for /review (lib/review.lua): policy JSON files, `jsonencode({ Statement = ...
-- })` and `data "aws_iam_policy_document"` blocks in Terraform. Code only, no AWS calls. It reports what
-- can be told for certain without AWS's action catalogue:
--   - account-level actions (no resource-level permissions, so they need "Resource": "*") scoped to an
--     ARN: the policy is valid but the call is denied. Seen 2026-12-03: Gemma 4 12B scoped
--     ecr:GetAuthorizationToken to the repository ARN, so the ECS task could not pull its image;
--   - malformed ARNs, and S3 ARNs with a region or account (S3 bucket and object ARNs have neither);
--   - Allow with "*" or "<service>:*" actions;
--   - policy JSON that doesn't parse, or has no Statement.
-- Not checked: whether an action or condition key exists (that needs the Service Authorization Reference).
local M = {}

-- Actions with no resource types: only "Resource": "*" works. Only ones known for certain.
M.ACCOUNT_LEVEL = {
  ["ecr:getauthorizationtoken"] = true,
  ["sts:getcalleridentity"] = true,
  ["s3:listallmybuckets"] = true,
  ["cloudwatch:putmetricdata"] = true,
  ["xray:puttracesegments"] = true,
  ["xray:puttelemetryrecords"] = true,
  ["ssm:describeparameters"] = true,
  ["kms:listkeys"] = true,
  ["kms:listaliases"] = true,
  ["kms:createkey"] = true,
  ["sqs:listqueues"] = true,
  ["sns:listtopics"] = true,
  ["dynamodb:listtables"] = true,
  ["lambda:listfunctions"] = true,
  ["secretsmanager:listsecrets"] = true,
  ["secretsmanager:getrandompassword"] = true,
  ["ecs:listclusters"] = true,
  ["ecs:describetaskdefinition"] = true,
  ["ecs:registertaskdefinition"] = true,
  ["ecs:listtaskdefinitions"] = true,
  ["iam:listroles"] = true,
}
-- Every EC2 Describe* action is account-level too.
local function account_level(action)
  local a = action:lower()
  return M.ACCOUNT_LEVEL[a] or a:match("^ec2:describe") ~= nil
end

local function interpolated(s)
  return s:find("${", 1, true) ~= nil or s:find("%(") ~= nil
end

---Problems with one ARN string, or nil.
function M.arn_problem(arn)
  if type(arn) ~= "string" or arn == "*" or not arn:match("^arn:") or interpolated(arn) then
    return nil
  end
  local partition, service, region, account, resource = arn:match("^arn:([^:]*):([^:]*):([^:]*):([^:]*):(.*)$")
  if not partition then
    return ("`%s` is not a valid ARN (arn:partition:service:region:account:resource)"):format(arn)
  end
  if not partition:match("^aws[%w%-]*$") or service == "" or resource == "" then
    return ("`%s` is not a valid ARN (arn:partition:service:region:account:resource)"):format(arn)
  end
  if account ~= "" and account ~= "*" and not account:match("^%d%d%d%d%d%d%d%d%d%d%d%d$") and account ~= "aws" then
    return ("`%s`: the account must be 12 digits"):format(arn)
  end
  if service == "s3" and (region ~= "" or account ~= "") and not resource:match("^accesspoint/") and not resource:match("^job/")
    and not resource:match("^storage%-lens") then
    return ("`%s`: S3 bucket and object ARNs have no region or account (arn:aws:s3:::bucket/key)"):format(arn)
  end
  return nil
end

local function list(v)
  if type(v) == "string" then
    return { v }
  end
  return type(v) == "table" and vim.tbl_filter(function(x) return type(x) == "string" end, v) or {}
end

---Problems in one statement { effect, actions, resources, line }.
---@return table[] issues { line, msg }
function M.check_statement(st)
  local out = {}
  local function add(msg)
    table.insert(out, { line = st.line, msg = msg })
  end
  if (st.effect or "Allow"):lower() ~= "allow" then
    return out
  end
  local any_star = vim.tbl_contains(st.resources, "*")
  for _, a in ipairs(st.actions) do
    if a == "*" then
      add('Action "*" allows every action on every service')
    elseif a:match("^[%w%-]+:%*$") then
      add(('Action "%s" allows every %s action'):format(a, a:match("^([%w%-]+)")))
    end
    if account_level(a) and #st.resources > 0 and not any_star then
      add(('%s has no resource-level permissions: it works only with "Resource": "*", so scoped to %s the call is denied')
        :format(a, st.resources[1]))
    end
  end
  for _, r in ipairs(st.resources) do
    local p = M.arn_problem(r)
    if p then
      add(p)
    end
  end
  return out
end

---Statements of a policy JSON document (each with the line its "Effect" or first key sits on).
---@return table[]? statements, string? error
function M.json_statements(text)
  local ok, doc = pcall(vim.json.decode, text)
  if not ok or type(doc) ~= "table" then
    return nil, "the policy is not valid JSON"
  end
  local sts = doc.Statement
  if sts == nil then
    return nil, "the policy has no Statement"
  end
  if type(sts) == "table" and not vim.islist(sts) then
    sts = { sts }
  end
  -- Lines: the n-th "Effect" (or "Action") in the text is the n-th statement's.
  local lines, n = {}, 0
  for ln, l in ipairs(vim.split(text, "\n", { plain = true })) do
    if l:find('"Effect"', 1, true) then
      n = n + 1
      lines[n] = ln
    end
  end
  local out = {}
  for i, s in ipairs(type(sts) == "table" and sts or {}) do
    if type(s) == "table" then
      table.insert(out, { effect = type(s.Effect) == "string" and s.Effect or "Allow", actions = list(s.Action),
        resources = list(s.Resource), line = lines[i] or 1 })
    end
  end
  return out
end

-- The items of an HCL list value starting at `text`'s position `i` ("[ "a", b.arn ]", or one value):
-- quoted strings without their quotes, references (aws_ecr_repository.web.arn) as written.
local function hcl_strings(text, i)
  local rest = text:sub(i)
  -- a list, else one quoted string or one reference (a one-line object goes on after it)
  local body = rest:match("^%s*%[(.-)%]") or rest:match('^%s*("[^"\n]*")') or rest:match("^%s*([%w_][%w_%.%-%[%]%*]*)")
  local out = {}
  for item in (body or ""):gsub("#[^\n]*", ""):gmatch("[^,\n]+") do
    item = vim.trim(item)
    local q = item:match('^"(.*)"$')
    if q then
      table.insert(out, q)
    elseif item ~= "" and item ~= "[" and item ~= "]" then
      table.insert(out, item)
    end
  end
  return out
end

---Statements in Terraform: `statement { actions = [...] resources = [...] effect = "..." }` blocks of
---aws_iam_policy_document, and `{ Effect = ..., Action = ..., Resource = ... }` objects in jsonencode().
function M.hcl_statements(text)
  local out = {}
  local function line_at(pos)
    return select(2, text:sub(1, pos):gsub("\n", "")) + 1
  end
  local pos = 1
  while true do
    local s, e = text:find("[{]", pos)
    if not s then
      break
    end
    local block = text:match("^%b{}", s)
    if not block then
      break
    end
    -- Only innermost-enough blocks: the ones that name actions themselves.
    local a_at = block:find("[\n{,]%s*actions%s*=") or block:find("[\n{,]%s*Action%s*=")
    local inner = block:sub(2, -2)
    local nested = inner:find("{", 1, true)
    if a_at and (not nested or not inner:sub(nested):find("ctions?%s*=")) then
      local ai = block:find("[%s{,]actions%s*=") or block:find("[%s{,]Action%s*=")
      local ri = block:find("[%s{,]resources%s*=") or block:find("[%s{,]Resource%s*=")
      local ei = block:match('[%s{,][Ee]ffect%s*=%s*"(%a+)"')
      local actions = ai and hcl_strings(block, block:find("=", ai, true) + 1) or {}
      local resources = ri and hcl_strings(block, block:find("=", ri, true) + 1) or {}
      if #actions > 0 then
        table.insert(out, { effect = ei or "Allow", actions = actions, resources = resources, line = line_at(s + (ai or 1)) })
      end
      pos = s + #block
    else
      pos = s + 1
    end
  end
  return out
end

---Does `text` (of a file named `path`) hold an IAM policy?
function M.has_policy(text, path)
  if type(text) ~= "string" then
    return false
  end
  if (path or ""):match("%.json$") then
    return text:find('"Statement"', 1, true) ~= nil and (text:find('"Effect"', 1, true) ~= nil or text:find('"Action"', 1, true) ~= nil)
  end
  return text:find("aws_iam_policy_document", 1, true) ~= nil or (text:find("Statement", 1, true) ~= nil and text:find("Action", 1, true) ~= nil)
end

---Issues in a file's text: { {line, msg} }.
function M.check_text(text, path)
  local sts, err
  if (path or ""):match("%.json$") then
    sts, err = M.json_statements(text)
    if not sts then
      return { { line = 1, msg = err } }
    end
  else
    sts = M.hcl_statements(text)
  end
  local out = {}
  for _, st in ipairs(sts) do
    vim.list_extend(out, M.check_statement(st))
  end
  return out
end

return M
