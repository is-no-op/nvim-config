-- terraform_schema tool: the real arguments and blocks of one Terraform resource or data source, from
-- the provider version this project has downloaded. Models invent arguments: in a Dec 2025 study (GPT-4o
-- on 458 Terraform tasks, arXiv 2512.14792) 94.5% of validation failures were schema errors, mostly
-- made-up or missing arguments and blocks, and retrieving the provider schema more than doubled valid
-- configs; a 12B model recalls these names less reliably still.
--
-- Offline and read-only. The schema comes from `terraform providers schema -json`, run in a scratch
-- directory against the provider binaries already in the project's `.terraform/providers` (so the
-- project's backend and its own .terraform are never touched; a changed backend block or a partial init
-- doesn't matter). One build per provider version (~10 s for hashicorp/aws), cached as one small JSON
-- file per type under stdpath("cache")/local-ai/tf-schema/; later lookups read one file.
local M = {}

M.MAX_CHARS = 6000 -- ~2.4k tokens of HCL-like text: the retrieval size that did best in the study above
M.DEPTH = 2 -- nested block levels shown; deeper ones are summarised (ask again with `block`)
M.BUILD_TIMEOUT_MS = 180000
M.SCAN_DEPTH = 3 -- directory levels below the project root searched for .terraform/providers

local building = {} -- [cache key] = { callbacks }

---Cache directory (tests point this elsewhere).
function M.cache_root()
  return M._cache_root or (vim.fn.stdpath("cache") .. "/local-ai/tf-schema")
end

---Provider local name of a type: the part before the first underscore ("aws_s3_bucket" -> "aws").
---@param type_name string
---@return string?
function M.provider_of(type_name)
  return type(type_name) == "string" and type_name:match("^([%w%-]+)_") or nil
end

---Compare dotted versions numerically ("6.68.0" < "6.9.1" is false). Pre-release tags sort first.
local function vparts(v)
  local core, pre = tostring(v):match("^([^%-+]*)([%-]?)")
  local nums = {}
  for n in (core or ""):gmatch("%d+") do
    table.insert(nums, tonumber(n))
  end
  return nums, pre == "-"
end
function M.version_less(a, b)
  local pa, pre_a = vparts(a)
  local pb, pre_b = vparts(b)
  for i = 1, math.max(#pa, #pb) do
    local x, y = pa[i] or 0, pb[i] or 0
    if x ~= y then
      return x < y
    end
  end
  return pre_a and not pre_b
end

---Downloaded providers under `root`: every `.terraform/providers/<host>/<ns>/<name>/<version>/<os_arch>`
---up to SCAN_DEPTH directory levels down (multi-root repos keep one .terraform per root module).
---@param root string
---@return table[] list of { host, ns, name, version, plugin_dir, root_dir }
function M.find_providers(root)
  local out = {}
  local function scan(dir, depth)
    local pdir = dir .. "/.terraform/providers"
    if vim.fn.isdirectory(pdir) == 1 then
      for _, host in ipairs(vim.fn.readdir(pdir)) do
        for _, ns in ipairs(vim.fn.isdirectory(pdir .. "/" .. host) == 1 and vim.fn.readdir(pdir .. "/" .. host) or {}) do
          local nsdir = pdir .. "/" .. host .. "/" .. ns
          for _, name in ipairs(vim.fn.isdirectory(nsdir) == 1 and vim.fn.readdir(nsdir) or {}) do
            for _, ver in ipairs(vim.fn.isdirectory(nsdir .. "/" .. name) == 1 and vim.fn.readdir(nsdir .. "/" .. name) or {}) do
              if ver:match("^%d") then
                table.insert(out, { host = host, ns = ns, name = name, version = ver, plugin_dir = pdir, root_dir = dir })
              end
            end
          end
        end
      end
    end
    if depth >= M.SCAN_DEPTH then
      return
    end
    local ok, entries = pcall(vim.fn.readdir, dir)
    for _, e in ipairs(ok and entries or {}) do
      if e:sub(1, 1) ~= "." and e ~= "node_modules" and vim.fn.isdirectory(dir .. "/" .. e) == 1 then
        scan(dir .. "/" .. e, depth + 1)
      end
    end
  end
  scan(root, 0)
  return out
end

---Version pinned for <host>/<ns>/<name> in `root`/.terraform.lock.hcl, if any.
function M.lock_version(root, host, ns, name)
  local ok, lines = pcall(vim.fn.readfile, root .. "/.terraform.lock.hcl")
  if not ok then
    return nil
  end
  local want, inside = ('provider "%s/%s/%s"'):format(host, ns, name), false
  for _, l in ipairs(lines) do
    if l:find(want, 1, true) then
      inside = true
    elseif inside then
      local v = l:match('^%s*version%s*=%s*"([^"]+)"')
      if v then
        return v
      end
      if l:match("^}") then
        inside = false
      end
    end
  end
  return nil
end

---Off switch for both Terraform features (they start the project's provider plugins):
---`:let g:local_ai_terraform = v:false` before working in a checkout whose `.terraform` you don't trust.
function M.disabled()
  local v = vim.g.local_ai_terraform
  return v == false or v == 0
end

---Is `dir` `anc` or inside it?
local function within(dir, anc)
  return anc ~= nil and dir ~= nil and (anc == dir or anc:sub(1, #dir + 1) == dir .. "/")
end

---Choose the provider for a type. In order: the root module that contains `anchor` (the file being
---worked on; the nearest one wins), the project root's module, a version its own
---.terraform.lock.hcl pins, then the newest version. hashicorp/<name> wins over other namespaces of the same name.
---@param anchor? string directory of the file being worked on
---@return table? provider
function M.pick(found, provider_name, root, anchor)
  local cands = vim.tbl_filter(function(p)
    return p.name == provider_name
  end, found)
  if #cands == 0 then
    return nil
  end
  local hashi = vim.tbl_filter(function(p)
    return p.ns == "hashicorp"
  end, cands)
  if #hashi > 0 then
    cands = hashi
  end
  local score = {}
  for _, p in ipairs(cands) do
    local pin = M.lock_version(p.root_dir, p.host, p.ns, p.name)
    score[p] = {
      near = within(p.root_dir, anchor) and #p.root_dir or -1,
      pinned = pin == p.version and 1 or 0,
      at_root = p.root_dir == root and 1 or 0,
    }
  end
  table.sort(cands, function(a, b)
    local x, y = score[a], score[b]
    if x.near ~= y.near then
      return x.near > y.near
    elseif x.at_root ~= y.at_root then
      return x.at_root > y.at_root
    elseif x.pinned ~= y.pinned then
      return x.pinned > y.pinned
    end
    return M.version_less(b.version, a.version)
  end)
  return cands[1]
end

local function key_of(p)
  return ("%s_%s_%s"):format(p.ns, p.name, p.version):gsub("[^%w%._%-]", "_")
end

local function safe_name(t)
  return (t:gsub("[^%w_%-]", "_"))
end

---Write the per-type cache for one provider from a decoded `providers schema -json` document.
---@return boolean ok, string? err
function M.write_cache(dir, doc, p)
  local addr_suffix = "/" .. p.ns .. "/" .. p.name
  local schema
  for addr, s in pairs((doc and doc.provider_schemas) or {}) do
    if addr:sub(-#addr_suffix) == addr_suffix then
      schema = s
    end
  end
  if not schema then
    return false, "the schema output has no " .. p.ns .. "/" .. p.name
  end
  local tmp = dir .. ".tmp" .. vim.uv.hrtime()
  vim.fn.mkdir(tmp .. "/resource", "p")
  vim.fn.mkdir(tmp .. "/data", "p")
  local index = { resource = {}, data = {}, provider = p.ns .. "/" .. p.name, version = p.version }
  for kind, key in pairs({ resource = "resource_schemas", data = "data_source_schemas" }) do
    for t, s in pairs(schema[key] or {}) do
      table.insert(index[kind], t)
      vim.fn.writefile({ vim.json.encode(s.block or {}) }, tmp .. "/" .. kind .. "/" .. safe_name(t) .. ".json")
    end
    table.sort(index[kind])
  end
  vim.fn.writefile({ vim.json.encode(index) }, tmp .. "/index.json")
  vim.fn.delete(dir, "rf")
  local ok, err = os.rename(tmp, dir)
  if not ok then
    vim.fn.delete(tmp, "rf")
    return false, "could not write the schema cache: " .. tostring(err)
  end
  return true
end

---Build the cache for provider `p` (async). cb(err?) on the main loop.
function M.build(p, cb)
  local dir = M.cache_root() .. "/" .. key_of(p)
  local key = dir
  if building[key] then
    table.insert(building[key], cb)
    return
  end
  building[key] = { cb }
  local function done(err)
    local cbs = building[key] or {}
    building[key] = nil
    for _, f in ipairs(cbs) do
      f(err)
    end
  end
  local work = vim.fn.tempname()
  vim.fn.mkdir(work, "p")
  vim.fn.writefile({
    "terraform {",
    "  required_providers {",
    ('    %s = { source = "%s/%s/%s", version = "%s" }'):format(p.name, p.host, p.ns, p.name, p.version),
    "  }",
    "}",
  }, work .. "/main.tf")
  local tf = M.terraform_bin or "terraform"
  local env = { TF_IN_AUTOMATION = "1", CHECKPOINT_DISABLE = "1", TF_CLI_CONFIG_FILE = "/dev/null", TFENV_AUTO_INSTALL = "false" }
  local function finish(err) -- may be called from a process callback (no vim.fn there)
    vim.schedule(function()
      vim.fn.delete(work, "rf")
      done(err)
    end)
  end
  local ok_spawn, spawn_err = pcall(vim.system, { tf, "init", "-backend=false", "-input=false", "-no-color", "-plugin-dir=" .. p.plugin_dir },
    { cwd = work, env = env, text = true, timeout = M.BUILD_TIMEOUT_MS }, function(init)
      if init.code ~= 0 then
        return finish("terraform init (offline, from " .. p.plugin_dir .. ") failed: " .. vim.trim((init.stderr or "") .. (init.stdout or "")):sub(1, 400))
      end
      local ok2, err2 = pcall(vim.system, { tf, "providers", "schema", "-json" }, { cwd = work, env = env, text = true, timeout = M.BUILD_TIMEOUT_MS }, function(res)
        if res.code ~= 0 then
          return finish("terraform providers schema failed: " .. vim.trim(res.stderr or ""):sub(1, 400))
        end
        vim.schedule(function()
          local okj, doc = pcall(vim.json.decode, res.stdout or "")
          if not okj or type(doc) ~= "table" then
            return finish("terraform providers schema printed something that isn't JSON")
          end
          local okw, werr = M.write_cache(dir, doc, p)
          finish(not okw and werr or nil)
        end)
      end)
      if not ok2 then
        finish("could not run terraform providers schema: " .. tostring(err2))
      end
    end)
  if not ok_spawn then
    finish("could not run terraform: " .. tostring(spawn_err))
  end
end

local function read_json(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or #lines == 0 then
    return nil
  end
  local okj, v = pcall(vim.json.decode, table.concat(lines, "\n"))
  return okj and v or nil
end

---Names in `names` closest to `q` (shared prefix, then shared words), at most n.
function M.closest(names, q, n)
  n = n or 10
  local words = {}
  for w in q:lower():gmatch("[%w]+") do
    words[w] = true
  end
  local scored = {}
  for _, name in ipairs(names) do
    local l, pre = name:lower(), 0
    while pre < #l and pre < #q and l:sub(pre + 1, pre + 1) == q:lower():sub(pre + 1, pre + 1) do
      pre = pre + 1
    end
    local shared = 0
    for w in l:gmatch("[%w]+") do
      if words[w] then
        shared = shared + 1
      end
    end
    local score = pre + shared * 6 + (l:find(q:lower(), 1, true) and 20 or 0)
    if score > #(M.provider_of(q) or "") + 1 then
      table.insert(scored, { name = name, score = score })
    end
  end
  table.sort(scored, function(a, b)
    return a.score > b.score or (a.score == b.score and a.name < b.name)
  end)
  local out = {}
  for i = 1, math.min(n, #scored) do
    table.insert(out, scored[i].name)
  end
  return out
end

local function typestr(t)
  if type(t) == "string" then
    return t
  end
  if type(t) == "table" then
    if t[1] == "object" and type(t[2]) == "table" then
      local keys = vim.tbl_keys(t[2])
      table.sort(keys)
      return "object{" .. table.concat(keys, ",") .. "}"
    end
    return t[1] .. "(" .. typestr(t[2]) .. ")"
  end
  return "?"
end

---How a nested attribute (plugin-framework providers) is written: `name = { ... }` or `name = [{ ... }]`.
function M.nested_syntax(name, nested)
  local mode = nested.nesting_mode or "single"
  local shape = (mode == "list" or mode == "set") and "[{ ... }]" or mode == "map" and "{ key = { ... } }" or "{ ... }"
  return ("%s = %s  nested attribute (%s; an argument, not a block)"):format(name, shape, mode)
end

local function count_of(bt)
  local min, max, mode = bt.min_items or 0, bt.max_items or 0, bt.nesting_mode or "list"
  if mode == "single" or mode == "group" then
    return "single block"
  end
  local n
  if min == 1 and max == 1 then
    n = "exactly 1"
  elseif min == 0 and max == 1 then
    n = "at most 1"
  elseif min > 0 and max == 0 then
    n = min .. " or more"
  elseif max > 0 then
    n = min .. " to " .. max
  else
    n = "any number"
  end
  return n .. (mode == "set" and ", set" or mode == "map" and ", map" or "")
end

local function sorted_keys(t)
  local k = vim.tbl_keys(t or {})
  table.sort(k)
  return k
end

---Render a schema block as compact text.
---@param block table  the `block` object of one type (or a nested block)
---@param opts? { depth?: integer, max_chars?: integer, path?: string }
---@return string
function M.render(block, opts)
  opts = opts or {}
  local depth_limit = opts.depth or M.DEPTH
  local lines = {}
  local folded -- path of the first block shown as { ... }, for the hint at the end
  local nested_attrs
  local function attrs(b, indent)
    local req, optl, ro = {}, {}, {}
    nested_attrs = {}
    for _, name in ipairs(sorted_keys(b.attributes)) do
      local a = b.attributes[name]
      local tags = {}
      if a.deprecated then
        table.insert(tags, "DEPRECATED")
      end
      if a.sensitive then
        table.insert(tags, "sensitive")
      end
      local nested = type(a.nested_type) == "table" and a.nested_type or nil
      local tstr = nested and M.nested_syntax(name, nested) or typestr(a.type or "?")
      local line = ("%s%s  %s%s"):format(indent, nested and "" or name, tstr, #tags > 0 and ("  (" .. table.concat(tags, ", ") .. ")") or "")
      if nested then
        line = line:gsub("^(%s*)  ", "%1")
        nested_attrs[#nested_attrs + 1] = { name = name, nested = nested, indent = indent }
      end
      if a.required then
        table.insert(req, line)
      elseif a.optional then
        table.insert(optl, line .. (a.computed and "  [default from provider]" or ""))
      elseif a.computed then
        table.insert(ro, name)
      end
    end
    if #req > 0 then
      table.insert(lines, indent .. "required:")
      vim.list_extend(lines, vim.tbl_map(function(l) return "  " .. l end, req))
    end
    if #optl > 0 then
      table.insert(lines, indent .. "optional:")
      vim.list_extend(lines, vim.tbl_map(function(l) return "  " .. l end, optl))
    end
    if #ro > 0 then
      table.insert(lines, indent .. "read-only (set by the provider, never in config): " .. table.concat(ro, ", "))
    end
    local mine = nested_attrs
    for _, na in ipairs(mine) do
      local inner = na.nested.attributes or {}
      local parts = {}
      for _, k in ipairs(sorted_keys(inner)) do
        local ia = inner[k]
        table.insert(parts, k .. (ia.required and "*" or "") .. " " .. (ia.nested_type and "object" or typestr(ia.type or "?")))
      end
      table.insert(lines, ("%s  %s members (* = required): %s"):format(na.indent, na.name, table.concat(parts, ", ")))
    end
  end
  local function blocks(b, indent, level, path)
    for _, name in ipairs(sorted_keys(b.block_types)) do
      local bt = b.block_types[name]
      local inner = bt.block or {}
      local sub = path and (path .. "." .. name) or name
      if level >= depth_limit then
        folded = folded or sub
        table.insert(lines, ("%s%s { ... }  %s; %d attributes, %d blocks"):format(indent, name, count_of(bt),
          #sorted_keys(inner.attributes), #sorted_keys(inner.block_types)))
      else
        table.insert(lines, ("%s%s {  %s%s"):format(indent, name, count_of(bt), bt.deprecated and ", DEPRECATED" or ""))
        attrs(inner, indent .. "  ")
        blocks(inner, indent .. "  ", level + 1, sub)
        table.insert(lines, indent .. "}")
      end
    end
  end
  attrs(block, "")
  if next(block.block_types or {}) then
    table.insert(lines, "blocks:")
    blocks(block, "  ", 0, opts.path)
  end
  local hint = folded and ('To see a block shown as { ... }, ask again with its dotted path, e.g. block="%s".'):format(folded) or nil
  local text = table.concat(lines, "\n")
  local cap = (opts.max_chars or M.MAX_CHARS) - (hint and (#hint + 1) or 0)
  if #text > cap then
    local cut = text:sub(1, cap):match("^(.*)\n") or text:sub(1, cap)
    text = cut .. "\n... (cut: ask for one nested block with its dotted path in `block`)"
  end
  return hint and (text .. "\n" .. hint) or text
end

---Dotted paths in `block` where `name` is an argument or a block (depth-limited), e.g.
---paths_of(aws_lb_listener, "status_code") -> { "default_action.fixed_response", "default_action.redirect" }.
---@return string[] paths ("" = top level)
function M.paths_of(block, name, max_depth)
  max_depth = max_depth or 4
  local out = {}
  local function walk(b, path, depth)
    if (b.attributes and b.attributes[name]) or (b.block_types and b.block_types[name]) then
      table.insert(out, path)
    end
    if depth >= max_depth then
      return
    end
    for _, k in ipairs(sorted_keys(b.block_types)) do
      walk(b.block_types[k].block or {}, path == "" and k or (path .. "." .. k), depth + 1)
    end
  end
  walk(block or {}, "", 0)
  table.sort(out)
  return out
end

---Follow a dotted block path ("rule.statement") into a type's block.
---@return table? block, string? err
function M.descend(block, path)
  if not path or path == "" then
    return block
  end
  local cur = block
  for part in path:gmatch("[^%.]+") do
    local bt = cur.block_types and cur.block_types[part]
    local attr = not bt and cur.attributes and cur.attributes[part]
    if attr and type(attr.nested_type) == "table" then
      cur = { attributes = attr.nested_type.attributes or {} }
      goto continue
    end
    if attr then
      -- Seen live: asked for block="container_properties" (a JSON string argument) nine times in a row
      -- when the answer was only "no block here".
      local t = typestr(attr.type or (attr.nested_type and "nested object") or "?")
      return nil, ("%q is an argument of type %s, not a nested block: there is no schema below it. Set it directly as %s = ...%s"):format(
        part, t, part, t == "string" and " (if it holds a JSON document, use jsonencode({ ... }))." or ".")
    end
    if not bt then
      local names = sorted_keys(cur.block_types)
      return nil, ("no block or argument %q here; blocks: %s"):format(part, #names > 0 and table.concat(names, ", ") or "none")
    end
    cur = bt.block or {}
    ::continue::
  end
  return cur
end

M.MAX_SAME = 2 -- identical lookups answered per message of yours; the next one is refused

---Repeat guard: record one call in `store` (one per chat) and return a refusal when the same lookup has
---already been answered MAX_SAME times since the user's last message (`said`).
---@return string? refusal
function M.guard(store, said, args)
  local gname, gkind, gblock = M.normalize_args(args)
  if store.said ~= said then
    store.said, store.counts = said, {}
  end
  local key = ("%s|%s|%s"):format(gname, gkind, gblock or "")
  local n = (store.counts[key] or 0) + 1
  store.counts[key] = n
  if n > M.MAX_SAME then
    return ("you have already asked for exactly this %d times since the user's last message, and the answer has "
      .. "not changed (see above). Do not call terraform_schema with these arguments again: write the "
      .. "configuration now with what you have."):format(n - 1)
  end
end

local guards = {} -- [chat bufnr] = store

---Look up one type. cb(text?, err?) on the main loop.
---@param args { name: string, kind?: "resource"|"data", block?: string }
---@param root string project root
---Arguments as the model sent them -> name, kind, block. JSON null arrives as vim.NIL (CodeCompanion
---decodes tool arguments without luanil); addresses ("aws_s3_bucket.logs", "data.aws_iam_policy_document.x",
---`resource "aws_s3_bucket"`) are reduced to the type.
function M.normalize_args(args)
  args = type(args) == "table" and args or {}
  local function str(v)
    return type(v) == "string" and vim.trim(v) or nil
  end
  local name = (str(args.name) or ""):gsub('^resource%s+"?', ""):gsub('"', "")
  local kind = str(args.kind) == "data" and "data" or "resource"
  local dname = name:match('^data%s+"?(.*)') or name:match("^data%.(.*)")
  if dname then
    name, kind = dname, "data"
  end
  name = name:gsub("%..*$", "")
  local block = str(args.block)
  return name, kind, (block ~= "" and block or nil)
end

---Providers in the root modules from `anchor` up to `root` (cheap), else the whole scan under `root`.
local function providers_for(root, anchor)
  if anchor and within(root, anchor) then
    local d, found = anchor, {}
    while d and within(root, d) do
      if vim.fn.isdirectory(d .. "/.terraform/providers") == 1 then
        local saved = M.SCAN_DEPTH
        M.SCAN_DEPTH = 0
        found = M.find_providers(d)
        M.SCAN_DEPTH = saved
        if #found > 0 then
          return found
        end
      end
      if d == root then
        break
      end
      d = vim.fs.dirname(d)
    end
  end
  return M.find_providers(root)
end

---The schema block of one type if its provider's cache is already built (no build, no waiting): for
---tf_check's hints. `dir` is the module directory of the file.
---@return table? block
function M.cached_block(type_name, kind, dir)
  local pname = M.provider_of(type_name)
  if not pname or not dir then
    return nil
  end
  local d = dir
  for _ = 0, 3 do
    if vim.fn.isdirectory(d .. "/.terraform/providers") == 1 then
      local p = M.pick(providers_for(d, d), pname, d, dir)
      if p then
        return read_json(M.cache_root() .. "/" .. key_of(p) .. "/" .. (kind == "data" and "data" or "resource") .. "/" .. safe_name(type_name) .. ".json")
      end
    end
    local up = vim.fs.dirname(d)
    if not up or up == d then
      break
    end
    d = up
  end
  return nil
end

function M.lookup(raw_args, root, cb, anchor)
  local name, kind, block_path = M.normalize_args(raw_args)
  local args = { block = block_path }
  local pname = M.provider_of(name)
  if not pname then
    local got = type(raw_args) == "table" and raw_args.name or raw_args
    return cb(nil, "name must be a full type such as \"aws_s3_bucket\" (got " .. vim.inspect(got ~= vim.NIL and got or nil) .. ")")
  end
  local found = providers_for(root, anchor)
  local p = M.pick(found, pname, root, anchor)
  if not p then
    local have = {}
    for _, f in ipairs(found) do
      have[f.ns .. "/" .. f.name .. " " .. f.version] = true
    end
    return cb(nil, ("no downloaded %q provider under %s (looked for .terraform/providers up to %d levels down). %s"):format(pname, root, M.SCAN_DEPTH,
      next(have) and ("Downloaded: " .. table.concat(sorted_keys(have), ", ") .. ".")
        or "Run `terraform init -backend=false` in the root module once (it needs the network), then ask again."))
  end
  local dir = M.cache_root() .. "/" .. key_of(p)
  local function answer()
    local index = read_json(dir .. "/index.json")
    if not index then
      return cb(nil, "the schema cache at " .. dir .. " is unreadable; delete it and ask again")
    end
    local block = read_json(dir .. "/" .. kind .. "/" .. safe_name(name) .. ".json")
    local header = ('%s "%s" in %s/%s %s'):format(kind, name, p.ns, p.name, p.version)
    if not block then
      local other = kind == "resource" and "data" or "resource"
      local also = vim.tbl_contains(index[other] or {}, name) and (" It exists as a " .. (other == "data" and "data source" or "resource") .. ": ask with kind=\"" .. other .. "\".") or ""
      local near = M.closest(index[kind] or {}, name, 10)
      return cb(nil, ("%s does not exist.%s%s"):format(header, also,
        #near > 0 and (" Closest " .. kind .. " types: " .. table.concat(near, ", ") .. ".") or ""))
    end
    local sub, err = M.descend(block, args.block)
    if not sub then
      return cb(nil, header .. ": " .. err)
    end
    local body = M.render(sub, { path = args.block })
    local where = ""
    if args.block then
      local opens, closes = {}, {}
      for part in args.block:gmatch("[^%.]+") do
        table.insert(opens, part .. " {")
        table.insert(closes, "}")
      end
      where = (", inside %s (written as: %s ... %s)"):format(args.block:gsub("%.", " > "), table.concat(opens, " "), table.concat(closes, " "))
    end
    cb(header .. where .. "\n" .. body)
  end
  if vim.fn.filereadable(dir .. "/index.json") == 1 then
    return answer()
  end
  M.build(p, function(err)
    if err then
      return cb(nil, err)
    end
    answer()
  end)
end

local function emit(meta, tool, out, prefix)
  local chat = meta and meta.tools and meta.tools.chat
  if not (chat and chat.add_tool_output) then
    return
  end
  local text = type(out) == "table" and table.concat(vim.tbl_map(tostring, out), "\n") or tostring(out or "")
  pcall(chat.add_tool_output, chat, tool, { content = prefix .. text })
end

---Directory of the most recently used .tf/.tfvars buffer under `root`: the module being worked on.
---@return string?
function M.anchor(root)
  local best, when
  for _, b in ipairs(vim.fn.getbufinfo({ buflisted = 1 })) do
    local n = b.name ~= "" and vim.fs.normalize(b.name) or nil
    if n and (n:match("%.tf$") or n:match("%.tfvars$")) and within(root, n) and (not when or b.lastused > when) then
      best, when = vim.fs.dirname(n), b.lastused
    end
  end
  return best
end

---CodeCompanion tool definition.
function M.tool_def()
  return {
    name = "terraform_schema",
    cmds = {
      function(self, args, opts)
        local cb = opts and opts.output_cb and vim.schedule_wrap(opts.output_cb) -- as read_file does
        args = type(args) == "table" and args or {}
        if M.disabled() then
          if cb then
            cb({ status = "error", data = "terraform_schema is turned off in this editor (g:local_ai_terraform = false). Do not call it again; work from the files." })
          end
          return
        end
        local chat = type(self) == "table" and self.chat or nil
        if chat and chat.bufnr then
          local okp, ps = pcall(require, "local_ai.lib.plan_store")
          local said = okp and select(2, ps._latest_user_text(chat)) or 0
          guards[chat.bufnr] = guards[chat.bufnr] or {}
          local refusal = M.guard(guards[chat.bufnr], said, args)
          if refusal then
            if cb then
              cb({ status = "error", data = refusal })
            end
            return
          end
        end
        local ok_root, root = pcall(function()
          return require("local_ai.lib.plan_store").resolve_root()
        end)
        root = vim.fs.normalize(ok_root and root or vim.fn.getcwd())
        local ok, err = pcall(M.lookup, args, root, function(text, lerr)
          if not cb then
            return
          end
          if text then
            cb({ status = "success", data = text })
          else
            cb({ status = "error", data = lerr })
          end
        end, M.anchor(root))
        if not ok and cb then
          cb({ status = "error", data = "terraform_schema failed: " .. tostring(err) })
        end
      end,
    },
    schema = {
      type = "function",
      ["function"] = {
        name = "terraform_schema",
        description = "Show the real arguments and nested blocks of one Terraform resource or data source type, "
          .. "from the provider version this project uses (offline). Call it before writing or changing a resource "
          .. "whose arguments you are not certain of, and whenever terraform validate reports an unsupported or "
          .. "missing argument. Never guess argument names.",
        parameters = {
          type = "object",
          properties = {
            name = { type = "string", description = "Full type name, e.g. \"aws_s3_bucket_versioning\"." },
            kind = { type = "string", enum = { "resource", "data" }, description = "\"resource\" (default) or \"data\" for a data source." },
            block = { type = "string", description = "Optional dotted path of a nested block to show in full, e.g. \"rule.statement\"." },
          },
          required = { "name" },
        },
      },
    },
    output = {
      success = function(self, stdout, meta)
        emit(meta, self, stdout, "")
      end,
      error = function(self, stderr, meta)
        emit(meta, self, stderr, "terraform_schema: ")
      end,
    },
  }
end

return M
