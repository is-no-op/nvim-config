-- grep_search for the local model: one `path:line: trimmed text` line per match, at most 50, with a note
-- when results are cut (lib/file_tools.lua). CodeCompanion's builtin returns bare absolute
-- `path:line` entries (up to 100, no note when cut), so the model has to open files to see what matched.
-- Showing context around matches is not added: SWE-agent found it "too confusing" for the model.

local ft = require("local_ai.lib.file_tools")

local function flatten(x)
  local s = type(x) == "table" and vim.iter(x):flatten(math.huge):map(tostring):join("\n") or tostring(x or "")
  return s ~= "" and s or "grep_search returned nothing."
end

---@class LocalAi.Tool.GrepSearch: CodeCompanion.Tools.Tool
return {
  name = "grep_search",
  kind = "search",
  cmds = {
    ---@param args { query: string, is_regexp?: boolean, include_pattern?: string }
    function(self, args, opts)
      if type(args) ~= "table" or type(args.query) ~= "string" or args.query == "" then
        return { status = "error", data = "grep_search needs a non-empty query." }
      end
      if vim.fn.executable("rg") ~= 1 then
        return { status = "error", data = "ripgrep (rg) is not installed or not in PATH." }
      end
      local tool_opts = (self and self.tool and self.tool.opts) or {}
      local cb = vim.schedule_wrap(opts.output_cb)
      local job = vim.system(ft.grep_command(args, tool_opts), { text = true, timeout = ft.GREP_TIMEOUT_MS, cwd = vim.uv.cwd() }, function(res)
        cb(ft.format_grep(args.query, res, { timeout_ms = ft.GREP_TIMEOUT_MS }))
      end)
      if opts.register_job then
        opts.register_job(job)
      end
    end,
  },
  schema = {
    type = "function",
    ["function"] = {
      name = "grep_search",
      description = ("Search the workspace's files for text (case-insensitive). Returns one line per match:"
        .. " path:line: the matching line, trimmed (at most %d matches; a note says when there are more)."
        .. " Line numbers are 1-based, the same as read_file's. A match in a very long line ends with [col N],"
        .. " its byte column, for read_file's start_col."):format(ft.GREP_MAX_RESULTS),
      parameters = {
        type = "object",
        properties = {
          query = {
            type = "string",
            description = "The text to search for (plain text unless is_regexp is true).",
          },
          is_regexp = {
            type = "boolean",
            description = "Treat query as a regular expression. Default false.",
          },
          include_pattern = {
            type = "string",
            description = 'Only search files matching this glob, relative to the workspace, e.g. "modules/**/*.tf".',
          },
        },
        required = { "query" },
      },
    },
  },
  output = {
    cmd_string = function(self)
      return (self.args and self.args.query) or ""
    end,
    success = function(self, stdout, meta)
      meta.tools.chat:add_tool_output(self, { content = flatten(stdout) })
    end,
    error = function(self, stderr, meta)
      meta.tools.chat:add_tool_output(self, { content = flatten(stderr) })
    end,
    rejected = function(self, meta)
      local helpers = require("codecompanion.interactions.chat.tools.builtin.helpers")
      helpers.rejected(self, vim.tbl_extend("force", { message = "The user rejected the grep search tool" }, meta or {}))
    end,
  },
}
