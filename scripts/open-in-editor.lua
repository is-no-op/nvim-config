-- Client for terminal-bin/open (the `open` command in the IDE's bottom terminal).
-- Run as `nvim -l open-in-editor.lua <path>...`: asks the Neovim that owns the terminal ($NVIM,
-- its RPC address) to open the paths in its editor pane, via require("config.ide").open_files().
-- Paths are made absolute here, against the shell's cwd (which can differ from Neovim's), and
-- sent as a list over RPC, so no quoting or escaping is involved.
local addr = os.getenv("NVIM") or ""
if addr == "" then
  io.stderr:write("open: $NVIM is not set (not inside a Neovim terminal)\n")
  os.exit(2)
end
if #arg == 0 then
  io.stderr:write("usage: open <file>...\n")
  os.exit(2)
end

local cwd = assert(vim.uv.cwd())
local paths = {}
for _, a in ipairs(arg) do
  local abs = a:sub(1, 1) == "/" and a or (cwd .. "/" .. a)
  paths[#paths + 1] = vim.fs.normalize(abs, { expand_env = false })
end

-- $NVIM is a socket path, or host:port for a TCP server
local mode = addr:match("^[^/]+:%d+$") and "tcp" or "pipe"
local ok, chan = pcall(vim.fn.sockconnect, mode, addr, { rpc = true })
if not ok or chan == 0 then
  io.stderr:write(("open: can't connect to Neovim at %s: %s\n"):format(addr, ok and "failed" or chan))
  os.exit(1)
end
local code = [[
local ok, ide = pcall(require, "config.ide")
if not ok or type(ide) ~= "table" or not ide.open_files then
  error("that Neovim isn't running the IDE config (no config.ide.open_files)", 0)
end
return ide.open_files(...)
]]
local sent, err = pcall(vim.rpcrequest, chan, "nvim_exec_lua", code, { paths })
if not sent then
  -- first line only; strip the RPC wrapper's "Lua: " / "Vim:" prefixes
  local msg = tostring(err):match("^[^\n]*"):gsub("^Lua: ", ""):gsub("^Vim:", "")
  io.stderr:write("open: " .. msg .. "\n")
  os.exit(1)
end
