-- Windowed read_file and compact grep_search for the local model (tools/read_file.lua and
-- tools/grep_search.lua wrap these as CodeCompanion tools; codecompanion.lua points the tool config at them).
--
-- Why windows: in SWE-agent a 100-line file viewer solved 18.0% of tasks vs 12.7% for showing the whole
-- file, and context reliability falls with input length in every model tested (Chroma "Context Rot").
-- CodeCompanion's own read_file returns the whole file (up to the 32 KB tool cap, ~13k HCL tokens).
--
-- Window size: 150 lines. The middle of the 100-200 band the evidence supports. At the measured ~35
-- chars per HCL line that is ~5 KB, ~2.4k tokens with the line numbers (about 4% of the chat's
-- 53,248-token share), and it shows most single Terraform files (variables.tf, outputs.tf, a module's
-- main.tf) in one read, so the model rarely pays a second round trip. A token budget (WINDOW_TOKENS)
-- stops a window of long lines early. Every window ends by saying exactly how to get the next one, and
-- a line too long for one window is read in parts with start_col (a 1-based byte column), so every byte
-- of a text file is reachable.
--
-- The file is read in 64 KB chunks and only the bytes the window shows are kept, so a window near the
-- end of a large file never holds the file in memory. Lines after the window are counted (for "of N")
-- only when at most COUNT_LINES_BYTES remain; otherwise the header says the total was not counted.
-- Terminal colour codes (ANSI escapes, e.g. a saved coloured `terraform plan`) and other control
-- characters are removed from what is shown, with a note; lib/text.lua holds the binary test shared
-- with the request guardrails, so a file read_file shows is never blocked there.

local tokens = require("local_ai.lib.tokens")
local text = require("local_ai.lib.text")

local M = {}

M.WINDOW_LINES = 150 -- lines per read_file window (and the most one call returns)
M.WINDOW_TOKENS = 4000 -- token budget for one window's text, line numbers included
M.LONG_LINE_CHARS = 2000 -- longer lines are cut in a multi-line window (a one-line window may use the whole budget)
M.MAX_FILE_BYTES = 50 * 1024 * 1024 -- larger files are refused (search them with grep_search)
M.COUNT_LINES_BYTES = 8 * 1024 * 1024 -- lines after the window are counted only when at most this much remains
M.READ_CHUNK = 64 * 1024

M.GREP_MAX_RESULTS = 50 -- matching lines shown
M.GREP_PER_FILE = 20 -- matching lines shown per file (rg is asked for one more, to know when a file has more)
M.GREP_TEXT_CHARS = 100 -- matched line text is trimmed to this many characters
M.GREP_TIMEOUT_MS = 30000

local FENCE_LANG = { tf = "hcl", tfvars = "hcl", hcl = "hcl", tftest = "hcl", sh = "sh", bash = "bash", py = "python", lua = "lua", js = "javascript", ts = "typescript", json = "json", yaml = "yaml", yml = "yaml", md = "markdown", go = "go", rb = "ruby", rs = "rust", toml = "toml" }

---Absolute path for `path` (relative paths are relative to Neovim's working directory, ~ is expanded).
---@param path string
---@return string
function M.resolve_path(path)
  local ok, fu = pcall(require, "codecompanion.utils.files")
  local p = (ok and fu.validate_and_normalize_path) and fu.validate_and_normalize_path(path) or vim.fs.normalize(path)
  return vim.fs.normalize(vim.fs.abspath(p))
end

---`abs` relative to the working directory when it is inside it (shorter, and what grep_search prints).
---@param abs string
---@return string
function M.display_path(abs)
  local cwd = vim.fs.normalize(vim.uv.cwd() or "")
  if cwd ~= "" and abs:sub(1, #cwd + 1) == cwd .. "/" then
    return abs:sub(#cwd + 2)
  end
  return abs
end

---Cut `s` to at most `max` bytes without splitting a UTF-8 character.
---@param s string
---@param max integer
---@return string
local function utf8_cut(s, max)
  if #s <= max then
    return s
  end
  return s:sub(1, max + math.min(0, vim.str_utf_start(s, max + 1)))
end

---Bytes of `s` from byte `from` (1-based) for at most `len` bytes, on UTF-8 character boundaries.
---@return string piece, integer from the byte the piece really starts at (moved back to a character start)
local function utf8_slice(s, from, len)
  from = math.max(1, from)
  if from > 1 and from <= #s then
    from = from + vim.str_utf_start(s, from) -- back to the start of the character
  end
  return utf8_cut(s:sub(from), len), from
end

---Whole number argument: nil when absent, or an error message.
---@return integer?, string?
local function int_arg(v, name)
  if v == nil or v == vim.NIL or v == "" then
    return nil
  end
  local n = tonumber(v)
  if not n or n ~= n or n == math.huge or n == -math.huge then
    return nil, ("%s must be a whole number, got: %s"):format(name, tostring(v))
  end
  return math.floor(n)
end

local function longest_backtick_run(s)
  local longest = 0
  for run in s:gmatch("`+") do
    longest = math.max(longest, #run)
  end
  return longest
end

local function err(msg)
  return { status = "error", data = msg }
end

local function count_nl(s)
  local _, n = s:gsub("\n", "")
  return n
end

---Read lines s..e of an open file in chunks, keeping only bytes [keep_lo, keep_hi] of each of those lines
---(plus each line's length and last byte), then count the lines after e if little enough remains.
---@return table<integer, { parts: string[], len: integer, last: string }> lines
---@return integer? total lines in the file (nil: not counted)
---@return boolean more a line exists after e (only meaningful when total is nil)
local function scan(f, size, s, e, keep_lo, keep_hi)
  local lines = {}
  local ln, open = 1, false -- the line being read; whether any byte of it was seen
  local consumed = 0
  local rest -- bytes after line e's newline, once the window is complete
  while not rest do
    local chunk = f:read(M.READ_CHUNK)
    if not chunk then
      break
    end
    consumed = consumed + #chunk
    local pos = 1
    -- Whole chunks before the window are only counted.
    if ln < s then
      local n = count_nl(chunk)
      if ln + n < s then
        ln = ln + n
        open = chunk:sub(-1) ~= "\n"
        pos = #chunk + 1
      end
    end
    while pos <= #chunk do
      local nl = chunk:find("\n", pos, true)
      local seg_end = nl and nl - 1 or #chunk
      if ln >= s then
        local cur = lines[ln]
        if not cur then
          cur = { parts = {}, len = 0, last = "" }
          lines[ln] = cur
        end
        local seg_len = seg_end - pos + 1
        if seg_len > 0 then
          local a, b = cur.len + 1, cur.len + seg_len -- this segment's bytes within the line
          local lo, hi = math.max(a, keep_lo), math.min(b, keep_hi)
          if lo <= hi then
            cur.parts[#cur.parts + 1] = chunk:sub(pos + lo - a, pos + hi - a)
          end
          cur.len = b
          cur.last = chunk:sub(seg_end, seg_end)
        end
      end
      if nl then
        if ln == e then
          rest = chunk:sub(nl + 1)
          ln, open = ln + 1, false
          break
        end
        ln, open, pos = ln + 1, false, nl + 1
      else
        open, pos = true, #chunk + 1
      end
    end
  end
  if not rest then -- end of file inside or before the window
    return lines, open and ln or ln - 1, false
  end
  if size - (consumed - #rest) > M.COUNT_LINES_BYTES then
    return lines, nil, #rest > 0 or f:read(1) ~= nil
  end
  local after, last = count_nl(rest), rest:sub(-1)
  while true do
    local chunk = f:read(M.READ_CHUNK)
    if not chunk then
      break
    end
    after, last = after + count_nl(chunk), chunk:sub(-1)
  end
  return lines, e + after + ((last ~= "" and last ~= "\n") and 1 or 0), false
end

---One read_file window, 1-based and inclusive: start_line defaults to 1 (0 or a negative value too),
---end_line to start_line + 149; a larger range is cut to 150 lines. start_col > 1 shows one line,
---start_line, from that byte column on (for lines too long for one window).
---@param args { filepath?: string, start_line?: any, end_line?: any, start_col?: any }
---@return { status: "success"|"error", data: string }
function M.read_window(args)
  args = type(args) == "table" and args or {}
  if type(args.filepath) ~= "string" or vim.trim(args.filepath) == "" then
    return err("read_file needs a filepath.")
  end
  local abs = M.resolve_path(vim.trim(args.filepath))
  local disp = M.display_path(abs)
  local st = vim.uv.fs_stat(abs)
  if not st then
    return err(("`%s` does not exist. Find the right path with file_search."):format(disp))
  end
  if st.type == "directory" then
    return err(("`%s` is a directory, not a file. List its files with file_search."):format(disp))
  end
  if st.size > M.MAX_FILE_BYTES then
    return err(("`%s` is %.0f MB, too large to read in windows. Search it with grep_search instead."):format(disp, st.size / 1048576))
  end

  local s, e_msg = int_arg(args.start_line, "start_line")
  if e_msg then
    return err(e_msg)
  end
  local e
  e, e_msg = int_arg(args.end_line, "end_line")
  if e_msg then
    return err(e_msg)
  end
  local col
  col, e_msg = int_arg(args.start_col, "start_col")
  if e_msg then
    return err(e_msg)
  end
  col = (col and col > 1) and col or nil -- 1, 0 or absent: whole lines
  s = (s == nil or s < 1) and 1 or s
  if col then
    e = s -- a column window shows one line
  end
  if e ~= nil and e >= 1 and e < s then
    return err(("end_line %d comes before start_line %d (line numbers are 1-based and inclusive)."):format(e, s))
  end
  if e == nil or e < 1 then
    e = s + M.WINDOW_LINES - 1
  end
  local capped = e > s + M.WINDOW_LINES - 1
  e = math.min(e, s + M.WINDOW_LINES - 1)

  local f, open_err = io.open(abs, "rb")
  if not f then
    return err(("Could not open `%s`: %s"):format(disp, tostring(open_err)))
  end
  local head = f:read(8192) or ""
  if text.is_binary(head) then
    f:close()
    return err(("`%s` is a binary file (%d bytes); read_file shows text only."):format(disp, st.size))
  end
  f:seek("set", 0)

  local kind = tokens.is_hcl_path(abs) and "hcl" or "unknown"
  local ratio = tokens.RATIO[kind]
  -- Bytes one line may show: LONG_LINE_CHARS in a multi-line window, the whole budget (less the line
  -- number) when the window is one line.
  local one_line = (s == e)
  local cap = one_line and math.floor((M.WINDOW_TOKENS - tokens.line_prefix_tokens(s)) * ratio) or M.LONG_LINE_CHARS
  local from = col or 1
  local lines, total, more = scan(f, st.size, s, e, math.max(1, from - 4), from + cap + 4)
  f:close()

  if total == 0 then
    return { status = "success", data = ("`%s` is empty (0 lines)."):format(disp) }
  end
  if total and s > total then
    return err(("`%s` has %d lines; start_line %d is past the end. The last window is start_line %d, end_line %d."):format(
      disp, total, s, math.max(1, total - M.WINDOW_LINES + 1), total))
  end
  if not total and not lines[s] then -- cannot happen: a file too large to count always reaches its window
    return err(("Could not read line %d of `%s`."):format(s, disp))
  end

  local shown, cut_lines = {}, {}
  local crlf, budget_hit, used, last = false, false, 0, nil
  local ansi_removed, ctrl_removed = false, 0
  local keep_lo = math.max(1, from - 4)
  local col_range -- { from, to, len } in column mode
  for n = s, e do
    local L = lines[n]
    if not L then
      break
    end
    local raw = table.concat(L.parts)
    local len = L.len
    if L.last == "\r" then
      crlf = true
      len = len - 1
      if keep_lo + #raw - 1 > len then -- the kept bytes include the \r
        raw = raw:sub(1, len - keep_lo + 1)
      end
    end
    if col and from > len then
      return err(("Line %d of `%s` has %d columns; start_col %d is past its end."):format(n, disp, len, from))
    end
    local piece, p_from = utf8_slice(raw, from - keep_lo + 1, cap)
    p_from = keep_lo + p_from - 1
    local p_to = p_from + #piece - 1
    local stripped = text.strip_ansi(piece)
    if stripped ~= piece then
      ansi_removed = true
    end
    local clean, removed = text.clean(stripped)
    ctrl_removed = ctrl_removed + removed
    local cut_end = p_to < len
    local line_text = (p_from > 1 and "… " or "") .. clean .. (cut_end and " …" or "")
    local entry = n .. "\t" .. line_text
    local cost = (#line_text + 1) / ratio + tokens.line_prefix_tokens(n)
    if #shown > 0 and used + cost > M.WINDOW_TOKENS then
      budget_hit = true
      break
    end
    shown[#shown + 1] = entry
    used = used + cost
    last = n
    if cut_end and not col then
      table.insert(cut_lines, { n = n, len = len, to = p_to })
    end
    if col then
      col_range = { from = p_from, to = p_to, len = len }
    end
  end

  local body = table.concat(shown, "\n")
  local fence = string.rep("`", math.max(3, longest_backtick_run(body) + 1))
  local ext = (abs:match("%.([%w]+)$") or ""):lower()
  local of = total and ("of %d"):format(total) or ("of ? (lines after the window not counted: the file is %.0f MB)"):format(st.size / 1048576)
  local header
  if col_range then
    header = ("`%s` line %d, columns %d-%d of %d (file has %s lines)%s:"):format(disp, s, col_range.from, col_range.to, col_range.len,
      total and tostring(total) or "?", crlf and " (CRLF line endings, shown without the \\r)" or "")
  else
    header = ("`%s` lines %d-%d %s%s:"):format(disp, s, last, of, crlf and " (CRLF line endings, shown without the \\r)" or "")
  end
  local out = { header, fence .. (FENCE_LANG[ext] or ext), body, fence }
  if ansi_removed or ctrl_removed > 0 then
    table.insert(out, ("[%s removed from the shown text.]"):format(
      (ansi_removed and ctrl_removed > 0) and ("Terminal colour/escape codes and %d other control character%s"):format(ctrl_removed, ctrl_removed == 1 and "" or "s")
        or ansi_removed and "Terminal colour/escape codes"
        or ("%d control character%s"):format(ctrl_removed, ctrl_removed == 1 and "" or "s")))
  end
  for _, c in ipairs(cut_lines) do
    table.insert(out, ('[Line %d has %d columns; columns 1-%d are shown. Next part: read_file with filepath "%s", start_line %d, end_line %d, start_col %d]'):format(
      c.n, c.len, c.to, disp, c.n, c.n, c.to + 1))
  end
  local has_more = (total and last < total) or (not total and (last < e or more))
  if col_range and col_range.to < col_range.len then
    table.insert(out, ('[Next part of line %d: read_file with filepath "%s", start_line %d, end_line %d, start_col %d]'):format(
      s, disp, s, s, col_range.to + 1))
  elseif has_more then
    local next_s = last + 1
    local why = budget_hit and ("Window stopped at line %d to stay under ~%d tokens. "):format(last, M.WINDOW_TOKENS)
      or (capped and ("One call returns at most %d lines. "):format(M.WINDOW_LINES) or "")
    local count = total and ("%d more lines after line %d."):format(total - last, last) or ("More lines after line %d."):format(last)
    table.insert(out, ('[%s%s Next window: read_file with filepath "%s", start_line %d, end_line %d]'):format(
      why, count, disp, next_s, total and math.min(total, next_s + M.WINDOW_LINES - 1) or next_s + M.WINDOW_LINES - 1))
  elseif not (cut_lines[#cut_lines] and cut_lines[#cut_lines].n == last) then
    -- Not when the last line was cut: its note names the next part, and "End of file" would read as done.
    table.insert(out, "[End of file]")
  end
  return { status = "success", data = table.concat(out, "\n") }
end

-- ---------------------------------------------------------------------------------------------
-- grep_search: `path:line: trimmed text` per matching line, capped, with a note when cut.

---The ripgrep command for a search, run in the working directory. Sorted by path so results (and the
---prompt) are the same every time.
---@param args { query: string, is_regexp?: boolean, include_pattern?: string }
---@param opts? { respect_gitignore?: boolean }
---@return string[]
function M.grep_command(args, opts)
  opts = opts or {}
  -- One more than is shown per file, so a file with exactly GREP_PER_FILE matches isn't reported as cut.
  local cmd = { "rg", "--json", "--line-number", "--sort", "path", "--ignore-case", "--max-count", tostring(M.GREP_PER_FILE + 1) }
  if not args.is_regexp then
    table.insert(cmd, "--fixed-strings")
  end
  if opts.respect_gitignore == false then
    table.insert(cmd, "--no-ignore")
  end
  if type(args.include_pattern) == "string" and args.include_pattern ~= "" then
    vim.list_extend(cmd, { "--glob", args.include_pattern })
  end
  vim.list_extend(cmd, { "-e", args.query, "." })
  return cmd
end

---Trim a matched line to GREP_TEXT_CHARS around its first match.
---@param text string the line (no newline), already cleaned of escapes and control characters
---@param match_start? integer 0-based byte offset of the first match in `text`
---@param match_end? integer
---@return string trimmed, boolean from_middle the shown text starts after the line's start
local function trim_match(text, match_start, match_end)
  local lead = #(text:match("^%s*"))
  local t = vim.trim(text)
  local max = M.GREP_TEXT_CHARS
  if #t <= max then
    return t, false
  end
  local ms = math.max(0, (match_start or 0) - lead) -- offset of the match in t
  local me = math.max(ms, (match_end or ms) - lead)
  if me <= max then
    return utf8_cut(t, max) .. "…", false
  end
  local from = ms - math.floor((max - math.min(max, me - ms)) / 2) + 1
  from = math.max(1, math.min(from, #t - max + 1))
  local piece = utf8_slice(t, from, max)
  return "…" .. piece .. ((from + #piece - 1 < #t) and "…" or ""), true
end

---A matched line as the model should see it: escapes and control characters removed, the match offsets
---moved to match. Returns the cleaned line and the 0-based match offsets in it.
local function clean_line(line, ms, me)
  if not line:find("[%z\001-\008\011\012\014-\031\127]") then
    return line, ms, me
  end
  local c = text.clean(line)
  if ms then
    local cms = #text.clean(line:sub(1, ms))
    local cme = me and (cms + #text.clean(line:sub(ms + 1, me))) or nil
    return c, cms, cme
  end
  return c, nil, nil
end

---Turn ripgrep's --json output into the tool's text.
---@param query string
---@param res { code: integer, signal?: integer, stdout?: string, stderr?: string }
---@param opts? { timeout_ms?: integer }
---@return { status: "success"|"error", data: string }
function M.format_grep(query, res, opts)
  opts = opts or {}
  local hits, files, file_hits = {}, {}, {}
  local order, capped_files, long_cols = 0, 0, nil
  for line in (res.stdout or ""):gmatch("[^\n]+") do
    local ok, msg = pcall(vim.json.decode, line)
    if ok and type(msg) == "table" and msg.type == "match" and type(msg.data) == "table" then
      local d = msg.data
      local path = type(d.path) == "table" and d.path.text or "(non-UTF-8 path)"
      path = path:gsub("^%./", "")
      if not file_hits[path] then
        file_hits[path] = 0
        table.insert(files, path)
      end
      file_hits[path] = file_hits[path] + 1
      if file_hits[path] > M.GREP_PER_FILE then
        if file_hits[path] == M.GREP_PER_FILE + 1 then
          capped_files = capped_files + 1
        end
      else
        order = order + 1
        if #hits < M.GREP_MAX_RESULTS then
          local raw = type(d.lines) == "table" and type(d.lines.text) == "string" and d.lines.text:gsub("\r?\n$", "") or nil
          local sub = type(d.submatches) == "table" and d.submatches[1] or nil
          local shown = "(non-UTF-8 line)"
          if raw then
            local ms, me = sub and tonumber(sub.start), sub and tonumber(sub["end"])
            local clean, cms, cme = clean_line(raw, ms, me)
            local trimmed, from_middle = trim_match(clean, cms, cme)
            shown = trimmed
            if from_middle and ms then -- a long line: say where the match is, for read_file's start_col
              shown = ("%s [col %d]"):format(trimmed, ms + 1)
              long_cols = long_cols or { path = path, line = tonumber(d.line_number) or 0, col = ms + 1 }
            end
          end
          table.insert(hits, ("%s:%d: %s"):format(path, tonumber(d.line_number) or 0, shown))
        end
      end
    end
  end
  local first_err = vim.trim(res.stderr or ""):match("^[^\n]*") or ""
  -- rg exits 0 (matches), 1 (none) or 2 (an error, possibly with matches). Anything else, or a signal,
  -- means it was stopped: vim.system's timeout kills it with SIGTERM (exit 124).
  local stopped = (res.signal and res.signal ~= 0) or not (res.code == 0 or res.code == 1 or res.code == 2)
  local stop_why = stopped and ((res.code == 124 or res.signal == 15) and ("timed out after %d s"):format(math.floor((opts.timeout_ms or M.GREP_TIMEOUT_MS) / 1000))
    or ("stopped (exit %s%s)"):format(tostring(res.code), (res.signal and res.signal ~= 0) and (", signal " .. res.signal) or "")) or nil
  if order == 0 then
    if stopped then
      return err(("grep_search `%s` %s before finding any match, so the result is unknown. Narrow the query or set include_pattern (e.g. \"modules/**/*.tf\")."):format(query, stop_why))
    end
    if res.code == 2 then
      return err(("grep_search `%s` failed: %s"):format(query, first_err ~= "" and first_err or "invalid pattern or arguments"))
    end
    return { status = "success", data = ("grep_search `%s`: no matches."):format(query) }
  end
  local out = { ("grep_search `%s`: %d matching line%s in %d file%s (path:line: text, lines 1-based)"):format(
    query, order, order == 1 and "" or "s", #files, #files == 1 and "" or "s") }
  vim.list_extend(out, hits)
  if stopped then
    table.insert(out, ("[Search %s; these results are incomplete. Narrow the query or set include_pattern (e.g. \"modules/**/*.tf\").]"):format(stop_why))
  end
  if order > #hits then
    table.insert(out, ("[Showing the first %d of %d matching lines. Narrow the query or set include_pattern (e.g. \"modules/**/*.tf\") to see the rest.]"):format(#hits, order))
  end
  if capped_files > 0 then
    table.insert(out, ("[%d file%s with more than %d matches show%s only the first %d.]"):format(
      capped_files, capped_files == 1 and "" or "s", M.GREP_PER_FILE, capped_files == 1 and "s" or "", M.GREP_PER_FILE))
  end
  if long_cols then
    table.insert(out, ('[col N: the match starts at byte column N of a long line. To read around it: read_file with filepath "%s", start_line %d, end_line %d, start_col %d]'):format(
      long_cols.path, long_cols.line, long_cols.line, math.max(1, long_cols.col - 200)))
  end
  if res.code == 2 and first_err ~= "" and not stopped then
    table.insert(out, "[Some files could not be searched: " .. first_err .. "]")
  end
  return { status = "success", data = table.concat(out, "\n") }
end

return M
