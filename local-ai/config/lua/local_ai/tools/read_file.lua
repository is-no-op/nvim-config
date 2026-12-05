-- read_file for the local model: 150-line numbered windows (lib/file_tools.lua) instead of
-- CodeCompanion's whole-file read. Same tool name and shape as the builtin, so prompts, groups,
-- approvals and the chat UI treat it the same; codecompanion.lua points interactions.chat.tools.read_file
-- at this module (`path` wins over the builtin's path in the merged config).

local ft = require("local_ai.lib.file_tools")

local function add_output(self, meta, content)
  meta.tools.chat:add_tool_output(self, { content = content })
end

local function flatten(x)
  local s = type(x) == "table" and vim.iter(x):flatten(math.huge):map(tostring):join("\n") or tostring(x or "")
  return s ~= "" and s or "read_file returned nothing."
end

---@class LocalAi.Tool.ReadFile: CodeCompanion.Tools.Tool
return {
  name = "read_file",
  kind = "read",
  cmds = {
    ---@param args { filepath: string, start_line?: integer, end_line?: integer, start_col?: integer }
    function(_, args, _)
      return ft.read_window(args)
    end,
  },
  schema = {
    type = "function",
    ["function"] = {
      name = "read_file",
      description = ("Read a window of up to %d lines of a text file. Line numbers are 1-based and inclusive."
        .. " Each line is shown as its number, a tab, then the text (the number and tab are not part of the file)."
        .. " A window that does not reach the end of the file ends with the exact start_line/end_line of the next window;"
        .. " call again with those to keep reading. A line too long for one window is read in parts with start_col;"
        .. " the window says which start_col comes next. Paths may be absolute or relative to the working directory."):format(ft.WINDOW_LINES),
      parameters = {
        type = "object",
        properties = {
          filepath = {
            type = "string",
            description = "Path to an existing file, absolute or relative to the working directory.",
          },
          start_line = {
            type = "integer",
            description = "First line to show, 1-based. Default 1.",
          },
          end_line = {
            type = "integer",
            description = ("Last line to show, inclusive. Default start_line + %d; at most %d lines are returned per call."):format(
              ft.WINDOW_LINES - 1, ft.WINDOW_LINES),
          },
          start_col = {
            type = "integer",
            description = "Only for a line too long for one window: show line start_line from this 1-based byte column on (end_line is then ignored). Leave it out otherwise.",
          },
        },
        required = { "filepath" },
      },
    },
  },
  output = {
    cmd_string = function(self)
      local a = self.args or {}
      local range = (a.start_line or a.end_line) and (" " .. tostring(a.start_line or 1) .. "-" .. tostring(a.end_line or "")) or ""
      local col = (tonumber(a.start_col) or 1) > 1 and (" col " .. tostring(a.start_col)) or ""
      return tostring(a.filepath or "") .. range .. col
    end,
    success = function(self, stdout, meta)
      add_output(self, meta, flatten(stdout))
    end,
    error = function(self, stderr, meta)
      add_output(self, meta, flatten(stderr))
    end,
    rejected = function(self, meta)
      local helpers = require("codecompanion.interactions.chat.tools.builtin.helpers")
      helpers.rejected(self, vim.tbl_extend("force", { message = "The user rejected the read file tool" }, meta or {}))
    end,
  },
}
