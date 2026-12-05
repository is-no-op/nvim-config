-- Shared text checks for tool output: ANSI escape stripping and the binary test. read_file, grep_search
-- (lib/file_tools.lua) and the request guardrails (config/codecompanion_guardrails.lua) use the same
-- functions, so a file read_file shows is never replaced by the guardrails' "[Blocked binary ...]" message.

local M = {}

-- Text whose control characters (other than tab, newline and carriage return) exceed this share, after
-- ANSI escapes are removed, is treated as binary or corrupted.
M.CONTROL_LIMIT = 0.01

-- Control characters counted by the binary test and removed from shown text: everything below 0x20
-- except \t \n \r, and DEL.
M.CONTROL_CLASS = "[%z\001-\008\011\012\014-\031\127]"

---Remove ANSI/VT100 escape sequences: colours and cursor moves (CSI, e.g. ESC[32m), window titles and
---links (OSC, ended by BEL or ESC \), charset switches (ESC ( B) and other two-byte escapes (ESC =).
---@param s string
---@return string
function M.strip_ansi(s)
  if type(s) ~= "string" or not s:find("\27", 1, true) then
    return s
  end
  s = s:gsub("\27%[[0-?]*[ -/]*[@-~]", "")
  s = s:gsub("\27%][^\7\27]*\7", "")
  s = s:gsub("\27%][^\7\27]*\27\\", "")
  s = s:gsub("\27[%(%)%*%+][%w]", "")
  s = s:gsub("\27[0-~]", "") -- other two-byte escapes (ESC = keypad mode, ESC 7 save cursor, ESC M ...)
  return s
end

---Control characters in `s` (after ANSI stripping is the caller's choice).
---@param s string
---@return integer nul, integer control
function M.control_counts(s)
  local _, nul = s:gsub("%z", "")
  local _, ctrl = s:gsub(M.CONTROL_CLASS, "")
  return nul, ctrl
end

---Is `s` binary or corrupted? Any NUL byte, or more than CONTROL_LIMIT control characters once ANSI
---escapes are removed.
---@param s string
---@return boolean binary, integer nul, integer control (counts after ANSI stripping)
function M.is_binary(s)
  if type(s) ~= "string" or s == "" then
    return false, 0, 0
  end
  local clean = M.strip_ansi(s)
  local nul, ctrl = M.control_counts(clean)
  return nul > 0 or (#clean > 0 and ctrl / #clean > M.CONTROL_LIMIT), nul, ctrl
end

---Text as the model should see it: ANSI escapes removed, other control characters (not \t \n \r) removed.
---@param s string
---@return string text, integer removed control characters (not counting ANSI sequences)
function M.clean(s)
  if type(s) ~= "string" or s == "" then
    return s, 0
  end
  local out, n = M.strip_ansi(s):gsub(M.CONTROL_CLASS, "")
  return out, n
end

return M
