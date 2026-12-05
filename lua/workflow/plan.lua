-- The branch plan (.ai/plans/<branch>.md), shared by `nvim` (Claude Code) and `nvim-local`: where it
-- is, its checklist, progress, and marking a step done. Pure helpers: no chat state, no notifications.
-- nvim-local's plan store (local-ai/config/lua/local_ai/lib/plan_store.lua) builds on these, so both
-- setups read and write the same file the same way (formats: claude/conventions.md).
local M = {}

M.AI_DIR = ".ai"

local function norm(path)
  return (vim.fs.normalize(path):gsub("/+$", ""))
end

local function git(cwd, args)
  local cmd = vim.list_extend({ "git", "-C", cwd }, args)
  local ok, obj = pcall(function()
    return vim.system(cmd, { text = true }):wait(2000)
  end)
  if not ok or not obj or obj.code ~= 0 then
    return nil
  end
  local out = vim.trim(obj.stdout or "")
  return out ~= "" and out or nil
end

---A branch name as a file name stem ("feat/foo" -> "feat-foo"). claude/hooks/plan-context.sh does the
---same in shell; local-ai/tests/plan_store_spec.lua checks they agree.
---@param branch string
---@return string
function M.sanitize_branch(branch)
  local s = (branch or ""):gsub("[/\\:%s]+", "-"):gsub("[^%w%-_%.]", "-"):gsub("%-+", "-")
  s = s:gsub("^[%.%-]+", ""):gsub("[%.%-]+$", "")
  return s ~= "" and s or "plan"
end

---The project root: the git top level if inside a repository, else the folder itself.
---@param cwd? string
---@return string root, boolean in_git
function M.resolve_root(cwd)
  local dir = norm(cwd or vim.fn.getcwd())
  local top = git(dir, { "rev-parse", "--show-toplevel" })
  if top then
    return norm(top), true
  end
  return dir, false
end

---The current branch, "detached-<short sha>" on a detached HEAD, nil when there is none (no commits).
---@param root string
---@return string?
function M.current_branch(root)
  local branch = git(root, { "rev-parse", "--abbrev-ref", "HEAD" })
  if not branch then
    return nil
  end
  if branch == "HEAD" then
    local sha = git(root, { "rev-parse", "--short", "HEAD" })
    return sha and ("detached-" .. sha) or nil
  end
  return branch
end

---Where the plan is: .ai/plans/<branch>.md, or .ai/plan.md outside git or without a branch.
---@param cwd? string
---@return { root: string, in_git: boolean, branch?: string, rel: string, path: string }
function M.locate(cwd)
  local root, in_git = M.resolve_root(cwd)
  local branch = in_git and M.current_branch(root) or nil
  local rel = (in_git and branch) and (M.AI_DIR .. "/plans/" .. M.sanitize_branch(branch) .. ".md") or (M.AI_DIR .. "/plan.md")
  return { root = root, in_git = in_git, branch = branch, rel = rel, path = norm(root .. "/" .. rel) }
end

---Line range (inclusive) of the "## Checklist" section, or the whole text when there is none. Only
---checklist lines are steps (a "- [x]" under Active Decisions is not one).
---@param lines string[]
---@return integer first, integer last
function M.checklist_range(lines)
  local first, last
  for i, l in ipairs(lines) do
    if not first and l:match("^##%s+Checklist") then
      first = i + 1
    elseif first and l:match("^##%s") then
      last = i - 1
      break
    end
  end
  if not first then
    return 1, #lines
  end
  return first, last or #lines
end

---Checklist items, numbered by their `**N**` label or, failing that, by position.
---@param text string
---@return { line: integer, checked: boolean, number: integer, text: string }[]
function M.checklist_items(text)
  local items = {}
  local all = vim.split(text or "", "\n", { plain = true })
  local first, last = M.checklist_range(all)
  for i = first, last do
    local mark, rest = all[i]:match("^%s*[-*]%s*%[([ xX])%]%s*(.*)$")
    if mark then
      local label, body = rest:match("^%*%*(%d+)%*%*%s*(.*)$")
      table.insert(items, {
        line = i,
        checked = mark ~= " ",
        number = label and tonumber(label) or (#items + 1),
        text = vim.trim((body or rest):gsub("[`*]", "")),
      })
    end
  end
  return items
end

---Steps done and in all.
---@param text string
---@return integer done, integer total
function M.progress(text)
  local done, total = 0, 0
  for _, it in ipairs(M.checklist_items(text)) do
    total = total + 1
    if it.checked then
      done = done + 1
    end
  end
  return done, total
end

---Value of a `- **<label>:** ...` line (whitespace squashed), or nil.
---@param text string
---@param label string e.g. "Active step"
---@return string?
function M.field_value(text, label)
  for line in (text or ""):gmatch("[^\n]+") do
    local v = line:match("^%s*[-*]%s*%*%*" .. label:gsub("%s", "%%s") .. ":%*%*%s*(.-)%s*$")
    if v then
      return (v:gsub("%s+", " "))
    end
  end
  return nil
end

---The plan text with step `number` marked `[x]` and Active step moved to the first unfinished step
---("all steps done" when none is left). Nothing else changes.
---@param text string
---@param number integer
---@return string? text, string? error
function M.mark_done(text, number)
  local lines = vim.split(text or "", "\n", { plain = true })
  local target, nxt
  for _, it in ipairs(M.checklist_items(text)) do
    if it.number == number then
      target = it
    elseif not it.checked then
      nxt = nxt or it
    end
  end
  if not target then
    return nil, "no step " .. tostring(number) .. " in the checklist"
  end
  if target.checked then
    return nil, "step " .. number .. " is already done"
  end
  lines[target.line] = lines[target.line]:gsub("%[ %]", "[x]", 1)
  local active = nxt and (nxt.number .. " " .. nxt.text) or "all steps done"
  for i, l in ipairs(lines) do
    local prefix = l:match("^(%s*[-*]%s*%*%*Active step:%*%*)")
    if prefix then
      lines[i] = prefix .. " " .. active
      break
    end
  end
  return table.concat(lines, "\n")
end

local label_cache = { at = 0, cwd = nil, value = nil }

---"plan:2/5" for the current folder's branch plan, or nil when there is none. Cached for 2 s: window
---headers redraw often.
---@return string?
function M.label()
  local cwd = vim.fn.getcwd()
  local now = vim.uv.now()
  if label_cache.cwd == cwd and now - label_cache.at < 2000 then
    return label_cache.value
  end
  local value
  local loc = M.locate(cwd)
  local f = io.open(loc.path, "r")
  if f then
    local text = f:read("*a")
    f:close()
    local done, total = M.progress(text)
    if total > 0 then
      value = string.format("plan:%d/%d", done, total)
    end
  end
  label_cache = { at = now, cwd = cwd, value = value }
  return value
end

---A window for editing files: the current one if it holds a normal file, else another normal window
---in this tab (pressed from the chat pane, the plan must not replace the chat), else a new split.
local function editing_window()
  local function normal(win)
    local buf = vim.api.nvim_win_get_buf(win)
    local ft = vim.bo[buf].filetype or ""
    return vim.bo[buf].buftype == "" and not ft:find("^[Aa]gentic") and not ft:find("^codecompanion")
      and vim.api.nvim_win_get_config(win).relative == "" and not vim.wo[win].winfixbuf
  end
  local cur = vim.api.nvim_get_current_win()
  if normal(cur) then
    return cur
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if normal(win) then
      return win
    end
  end
  vim.cmd("topleft vsplit")
  return vim.api.nvim_get_current_win()
end

---Open the plan file (created by the workflow, never here) in a window for editing files.
function M.open()
  local loc = M.locate()
  if vim.fn.filereadable(loc.path) == 0 then
    vim.notify("No plan for this branch yet (" .. loc.rel .. "). /to-tickets or /implement creates one.", vim.log.levels.INFO)
    return false
  end
  vim.cmd("stopinsert")
  vim.api.nvim_set_current_win(editing_window())
  -- Already loaded (perhaps with unsaved edits): show that buffer instead of re-reading the file.
  local loaded = vim.fn.bufnr(loc.path)
  local ok, err = pcall(function()
    if loaded > 0 then
      vim.api.nvim_win_set_buf(0, loaded)
    else
      vim.cmd.edit(vim.fn.fnameescape(loc.path))
    end
  end)
  if not ok then
    vim.notify("Plan: couldn't open " .. loc.rel .. ": " .. tostring(err), vim.log.levels.WARN)
    return false
  end
  return true
end

---Pick an unfinished step and mark it done (your say-so; Active step moves on).
---@param number? integer skip the picker
function M.pick_done(number)
  local loc = M.locate()
  local loaded = vim.fn.bufnr(loc.path)
  if loaded > 0 and vim.bo[loaded].modified then
    -- Writing the file under unsaved edits would lose the mark at your next :w.
    return vim.notify("Plan: " .. loc.rel .. " has unsaved edits; save or undo them first.", vim.log.levels.WARN)
  end
  local f = io.open(loc.path, "r")
  if not f then
    return vim.notify("No plan for this branch yet (" .. loc.rel .. ").", vim.log.levels.INFO)
  end
  local text = f:read("*a")
  f:close()
  local function mark(n)
    local updated, err = M.mark_done(text, n)
    if not updated then
      return vim.notify("Plan: " .. err .. ".", vim.log.levels.WARN)
    end
    local out = io.open(loc.path, "w")
    if not out then
      return vim.notify("Plan: couldn't write " .. loc.rel .. ".", vim.log.levels.ERROR)
    end
    -- Ends with one newline, as nvim-local writes the plan.
    out:write((updated:gsub("\n*$", "")) .. "\n")
    out:close()
    label_cache.at = 0
    if loaded > 0 then
      pcall(vim.cmd, "checktime " .. loaded) -- show the change in an open plan buffer
    end
    vim.notify("Plan: step " .. n .. " marked done.", vim.log.levels.INFO)
  end
  if number then
    return mark(number)
  end
  local open = vim.tbl_filter(function(it) return not it.checked end, M.checklist_items(text))
  if #open == 0 then
    return vim.notify("Plan: every step is already done.", vim.log.levels.INFO)
  end
  vim.ui.select(open, {
    prompt = "Mark done:",
    format_item = function(it) return it.number .. " " .. it.text end,
  }, function(it)
    if it then
      mark(it.number)
    end
  end)
end

return M
