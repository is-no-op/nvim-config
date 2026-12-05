-- overwrite_file for the local model: CodeCompanion's builtin, except that a write which would not
-- change the file is refused by code (lib/write_guard.lua) instead of showing a no-change diff.
-- codecompanion.lua points interactions.chat.tools.overwrite_file at this module.

return require("local_ai.lib.write_guard").wrap(require("codecompanion.interactions.chat.tools.builtin.overwrite_file"))
