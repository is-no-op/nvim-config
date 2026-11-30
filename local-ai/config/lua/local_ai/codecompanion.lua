-- nvim-local: right-hand chat pane backed by a local model (llama-server in router mode, started by
-- the nvim-local wrapper in local-ai/bin). Replaces agentic.nvim / claudecode.nvim from the main config.
-- Model ids must match the section names in local-ai/server/presets.ini.
--
-- Hot-swap models: <leader>am (picker), :LocalModel [ministral|gemma], or ga inside a chat. Only models
-- with a section in local-ai/server/presets.ini are offered (Gemma's is commented out by default).
-- The switch applies to open chats and new ones, and the new model starts loading right away in the
-- background (a few seconds); llama-server kills the old child process (--models-max 1), so only one
-- model is in memory at a time.

local PORT = vim.env.NVIM_LOCAL_PORT or "8484"

-- Preset names from local-ai/server/presets.ini. Sampling follows each vendor's published guidance.
local MODELS = {
  ["ministral-3-14b"] = {
    short = "ministral",
    formatted_name = "Ministral 3 14B (Mistral, UD-Q4_K_XL) - fast, direct tools",
    temperature = 0.15,
    top_p = 0.95,
  },
  ["gemma-4-12b"] = {
    short = "gemma",
    formatted_name = "Gemma 4 12B (Google, Q6_K) - reasoning mode, ~9.8 GB",
    temperature = 1.0,
    top_p = 0.95,
  },
}
-- Default: matches load-on-startup = true in local-ai/server/presets.ini.
local DEFAULT_MODEL = "ministral-3-14b"
-- The model new chats use; hot-swapping changes it for this Neovim session.
local state = { current = DEFAULT_MODEL, warming = 0, busy = {} }

-- Read local-ai/server/presets.ini: ctx-size ([*] default + optional per-model override) and which
-- model sections exist (a commented-out section, e.g. "; [gemma-4-12b]", is not offered).
local function load_presets()
  -- Found from this file's real location (<repo>/local-ai/config/lua/local_ai/), not a fixed path:
  -- the repo may be cloned anywhere (seen in CI: a fresh home has no ~/.config/nvim).
  local src = debug.getinfo(1, "S").source:sub(2)
  local here = vim.uv.fs_realpath(src) or src
  local path = vim.fn.fnamemodify(here, ":h:h:h:h") .. "/server/presets.ini"
  local ok, lines = pcall(vim.fn.readfile, path)
  local ctx, sections = {}, {}
  if not ok or type(lines) ~= "table" then
    return ctx, sections
  end
  local section = nil
  for _, line in ipairs(lines) do
    local s = line:match("^%s*%[([^%]]+)%]%s*$")
    if s then
      section = vim.trim(s)
      sections[section] = true
    elseif section and not line:match("^%s*[;#]") then
      local k, v = line:match("^%s*([%w%-_]+)%s*=%s*(%d+)%s*$")
      if k == "ctx-size" and v then
        ctx[section] = tonumber(v)
      end
    end
  end
  return ctx, sections
end

local PRESET_CTX, PRESET_SECTIONS = load_presets()
-- Offer only the models the server has a preset for (all of them if presets.ini can't be read).
if next(PRESET_SECTIONS) then
  for id in pairs(vim.deepcopy(MODELS)) do
    if not PRESET_SECTIONS[id] and id ~= DEFAULT_MODEL then
      MODELS[id] = nil
    end
  end
end

local function model_ctx(id)
  return PRESET_CTX[id] or PRESET_CTX["*"] or (MODELS[id] and MODELS[id].ctx) or 16384
end

local function fmt_tokens(n)
  if n >= 1000 then
    return string.format("%.1fk", n / 1000)
  end
  return tostring(n)
end

local function current_model(adapter)
  local ok, utils = pcall(require, "codecompanion.adapters.utils")
  local id = ok and adapter and utils.resolve_model and utils.resolve_model(adapter) or nil
  return MODELS[id] and id or state.current
end

local function label(id)
  return MODELS[id] and MODELS[id].formatted_name or id
end

-- Ask the server to load `id` now (a 1-token request), so the next real message doesn't wait.
local function warm(id)
  state.warming = state.warming + 1
  local token, started = state.warming, vim.uv.now()
  vim.notify("Local model: loading " .. label(id) .. " ...")
  local body = vim.json.encode({
    model = id,
    max_tokens = 1,
    messages = { { role = "user", content = "hi" } },
  })
  vim.system({
    "curl",
    "-s",
    "-o",
    "/dev/null",
    "-w",
    "%{http_code}",
    "--max-time",
    "180",
    "-H",
    "Content-Type: application/json",
    "-d",
    body,
    "http://127.0.0.1:" .. PORT .. "/v1/chat/completions",
  }, { text = true }, function(res)
    vim.schedule(function()
      if token ~= state.warming then
        return -- superseded by a later switch
      end
      if res.code == 0 and vim.trim(res.stdout or "") == "200" then
        vim.notify(("Local model: %s ready (%.1fs)"):format(label(id), (vim.uv.now() - started) / 1000))
      else
        vim.notify(
          "Local model: couldn't load " .. label(id) .. " (is nvim-local's server running? see the server log)",
          vim.log.levels.WARN
        )
      end
    end)
  end)
end

-- Switch every open chat and future chats to `id`, and start loading it.
local function set_model(id)
  if not MODELS[id] then
    return vim.notify("Unknown local model: " .. tostring(id), vim.log.levels.ERROR)
  end
  local changed = id ~= state.current
  state.current = id
  if package.loaded["codecompanion"] then
    for _, entry in ipairs(require("codecompanion.interactions.chat").buf_get_chat()) do
      local chat = entry.chat
      if chat and chat.adapter and chat.adapter.name == "llama" and current_model(chat.adapter) ~= id then
        chat:change_model({ model = id })
        changed = true
      end
    end
  end
  if changed then
    warm(id)
  else
    vim.notify("Local model: already using " .. label(id))
  end
end

local function find_model(name)
  name = (name or ""):lower()
  for id, m in pairs(MODELS) do
    if m.short == name or id:lower() == name then
      return id
    end
  end
end

local function chat_win()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "codecompanion" then
      return win
    end
  end
end

local function switch_model()
  local ids = vim.tbl_keys(MODELS)
  table.sort(ids)
  vim.ui.select(ids, {
    prompt = "Local model",
    format_item = function(id)
      return (id == state.current and "* " or "  ") .. MODELS[id].formatted_name
    end,
  }, function(id)
    if id then
      set_model(id)
    end
  end)
end

local function merge_content(a, b)
  if a == nil or a == "" then
    return b
  end
  if b == nil or b == "" then
    return a
  end
  if type(a) == "string" and type(b) == "string" then
    return a .. "\n\n" .. b
  end
  local list = type(a) == "table" and vim.deepcopy(a) or { { type = "text", text = tostring(a) } }
  if type(b) == "table" then
    vim.list_extend(list, vim.deepcopy(b))
  else
    table.insert(list, { type = "text", text = tostring(b) })
  end
  return list
end

-- Ministral and Gemma Jinja templates require at most one leading system message and
-- strictly alternating user/assistant roles (except tool results after assistant tool_calls).
local function normalize_messages(messages)
  local sys_parts, rest = {}, {}
  for _, m in ipairs(messages) do
    if m.role == "system" then
      if m.content and m.content ~= "" then
        table.insert(sys_parts, type(m.content) == "string" and m.content or vim.json.encode(m.content))
      end
    else
      table.insert(rest, vim.deepcopy(m))
    end
  end

  local out = {}
  if #sys_parts > 0 then
    table.insert(out, { role = "system", content = table.concat(sys_parts, "\n\n") })
  end

  local function last_non_sys()
    local last = out[#out]
    return (last and last.role ~= "system") and last or nil
  end

  for _, m in ipairs(rest) do
    local last = last_non_sys()
    if m.role == "user" then
      if last and last.role == "user" then
        last.content = merge_content(last.content, m.content)
      else
        if last and last.role == "tool" then
          table.insert(out, { role = "assistant", content = "OK." })
        end
        table.insert(out, m)
      end
    elseif m.role == "assistant" then
      if not last then
        table.insert(out, { role = "user", content = "Continue." })
        table.insert(out, m)
      elseif last.role == "assistant" then
        last.content = merge_content(last.content, m.content)
        if m.tool_calls then
          last.tool_calls = last.tool_calls or {}
          vim.list_extend(last.tool_calls, m.tool_calls)
        end
      else
        table.insert(out, m)
      end
    elseif m.role == "tool" then
      if last and ((last.role == "assistant" and last.tool_calls) or last.role == "tool") then
        table.insert(out, m)
      elseif last and last.role == "user" then
        last.content = merge_content(last.content, m.content)
      else
        table.insert(out, { role = "user", content = m.content or "" })
      end
    else
      table.insert(out, m)
    end
  end

  return out
end

return {
  -- The Claude panes from the main config are off in this instance.
  { "carlos-algms/agentic.nvim", enabled = false },
  { "coder/claudecode.nvim", enabled = false },

  {
    "olimorris/codecompanion.nvim",
    dependencies = { "nvim-lua/plenary.nvim" },
    cmd = { "CodeCompanion", "CodeCompanionChat", "CodeCompanionActions", "CodeCompanionCmd" },
    init = function()
      -- :LocalModel             pick a model
      -- :LocalModel ministral   switch directly (also: gemma)
      vim.api.nvim_create_user_command("LocalModel", function(cmd)
        if cmd.args == "" then
          return switch_model()
        end
        local id = find_model(cmd.args)
        if not id then
          return vim.notify("Unknown local model: " .. cmd.args .. " (models with a section in local-ai/server/presets.ini: " .. table.concat(vim.tbl_map(function(m) return m.short end, vim.tbl_values(MODELS)), ", ") .. ")", vim.log.levels.ERROR)
        end
        set_model(id)
      end, {
        nargs = "?",
        desc = "Switch the local chat model",
        complete = function()
          local names = {}
          for _, m in pairs(MODELS) do
            table.insert(names, m.short)
          end
          table.sort(names)
          return names
        end,
      })

      -- :LocalHandoff           write the handoff (separate small request) & roll over to a fresh chat
      vim.api.nvim_create_user_command("LocalHandoff", function()
        local ok, cg = pcall(require, "local_ai.lib.context_guard")
        if not ok then
          return vim.notify("LocalHandoff: local_ai.lib.context_guard not found", vim.log.levels.ERROR)
        end
        cg.handoff(nil, { manual = true, reason = "manual handoff" })
      end, { desc = "Write the handoff and roll over to a fresh local AI chat" })

      -- :LocalPlan              open the active project plan file
      vim.api.nvim_create_user_command("LocalPlan", function()
        local ok, ps = pcall(require, "local_ai.lib.plan_store")
        if not ok then
          return vim.notify("LocalPlan: local_ai.lib.plan_store not found", vim.log.levels.ERROR)
        end
        local info = ps.get_plan_info()
        vim.cmd.edit(vim.fn.fnameescape(info.plan_path))
        -- 4.5: plans left behind by branches that are gone (listed only; :LocalPlanClean deletes them).
        local stale = ps.stale_plans(info.root)
        if #stale > 0 then
          vim.notify("Plans for branches that no longer exist: " .. table.concat(stale, ", ") .. " (:LocalPlanClean deletes them)", vim.log.levels.INFO)
        end
      end, { desc = "Open the active local AI plan file" })

      -- :LocalPlanClean[!]      delete plans for branches that no longer exist (asks first; ! doesn't)
      vim.api.nvim_create_user_command("LocalPlanClean", function(cmd)
        local ok, ps = pcall(require, "local_ai.lib.plan_store")
        if not ok then
          return vim.notify("LocalPlanClean: local_ai.lib.plan_store not found", vim.log.levels.ERROR)
        end
        local stale = ps.stale_plans()
        if #stale == 0 then
          return vim.notify("LocalPlanClean: no plans for branches that no longer exist.", vim.log.levels.INFO)
        end
        if not cmd.bang and vim.fn.confirm("Delete " .. #stale .. " plan(s)?\n" .. table.concat(stale, "\n"), "&Delete\n&Cancel", 2) ~= 1 then
          return vim.notify("LocalPlanClean: nothing deleted.", vim.log.levels.INFO)
        end
        local deleted = ps.clean_stale_plans(nil, stale)
        vim.notify("LocalPlanClean: deleted " .. table.concat(deleted, ", "), vim.log.levels.INFO)
      end, { bang = true, desc = "Delete local AI plans for branches that no longer exist" })

      -- :LocalPlanAttach        attach the active plan to the current chat buffer
      vim.api.nvim_create_user_command("LocalPlanAttach", function()
        local ok_ps, ps = pcall(require, "local_ai.lib.plan_store")
        if not ok_ps then
          return vim.notify("LocalPlanAttach: local_ai.lib.plan_store not found", vim.log.levels.ERROR)
        end
        local ok_cc, cc = pcall(require, "codecompanion")
        local chat = ok_cc and cc.buf_get_chat and cc.buf_get_chat(vim.api.nvim_get_current_buf())
        if not chat then
          return vim.notify("LocalPlanAttach: current buffer is not a CodeCompanion chat.", vim.log.levels.WARN)
        end
        ps.attach_to_chat(chat)
        vim.notify("Attached active plan to current chat.", vim.log.levels.INFO)
      end, { desc = "Attach the active plan to the current chat buffer" })

      -- :LocalDone [n]          mark plan step n done yourself (no model involved); picker without n
      -- :LocalReview [spec-or-ticket]  two-pass review of the diff (same as :CodeCompanion /review)
      vim.api.nvim_create_user_command("LocalReview", function(cmd)
        require("local_ai.lib.review").run({ target = cmd.args ~= "" and cmd.args or nil })
      end, { nargs = "?", complete = "file", desc = "Review the diff in two passes (standards, spec)" })

      vim.api.nvim_create_user_command("LocalDone", function(cmd)
        local ok_ps, ps = pcall(require, "local_ai.lib.plan_store")
        if not ok_ps then
          return vim.notify("LocalDone: local_ai.lib.plan_store not found", vim.log.levels.ERROR)
        end
        local ok_cc, cc = pcall(require, "codecompanion")
        local chat = ok_cc and cc.buf_get_chat and cc.buf_get_chat(vim.api.nvim_get_current_buf())
        if not chat and ok_cc and cc.last_chat then
          chat = cc.last_chat()
        end
        local bufnr = chat and chat.bufnr or nil
        local function done(number)
          local ok, msg = ps.mark_step_done(number, bufnr)
          vim.notify("LocalDone: " .. msg, ok and vim.log.levels.INFO or vim.log.levels.WARN)
          if ok then
            local ok_cg, cg = pcall(require, "local_ai.lib.context_guard")
            if ok_cg and cg.after_manual_step then
              cg.after_manual_step(bufnr)
            end
          end
        end
        if cmd.args ~= "" then
          local number = ps.step_number(cmd.args)
          if not number then
            return vim.notify("LocalDone: give a step number, e.g. :LocalDone 2", vim.log.levels.WARN)
          end
          return done(number)
        end
        local steps = ps.unchecked_steps()
        if #steps == 0 then
          return vim.notify("LocalDone: no unfinished steps in " .. ps.get_plan_info().rel_plan_path, vim.log.levels.INFO)
        end
        vim.ui.select(steps, {
          prompt = "Mark step done",
          format_item = function(it)
            return it.number .. ". " .. it.text
          end,
        }, function(choice)
          if choice then
            done(choice.number)
          end
        end)
      end, { nargs = "?", desc = "Mark a step of the active local AI plan done" })

      -- Label the prompt box so it's clear where to type.
      vim.api.nvim_create_autocmd("FileType", {
        pattern = "codecompanion_chat_input",
        callback = function(ev)
          vim.schedule(function()
            for _, win in ipairs(vim.fn.win_findbuf(ev.buf)) do
              vim.wo[win].winbar = "%#Comment# Message · Ctrl-S to send"
            end
          end)
        end,
      })

      -- A switch made inside a chat with `ga` also becomes the default for new chats and starts loading.
      vim.api.nvim_create_autocmd("User", {
        pattern = "CodeCompanionChatModel",
        callback = function(ev)
          local id = ev.data and ev.data.model
          if MODELS[id] and id ~= state.current then
            state.current = id
            warm(id)
          end
        end,
      })

      -- Track live chat status (thinking / running tools / compacting) in the winbar.
      local status_events = {
        CodeCompanionChatSubmitted = "thinking…",
        CodeCompanionToolsStarted = "running tools…",
        CodeCompanionToolsFinished = "thinking…",
        CodeCompanionChatCompacting = "compacting…",
        CodeCompanionChatDone = false,
        CodeCompanionChatStopped = false,
        CodeCompanionChatClosed = false,
      }
      vim.api.nvim_create_autocmd("User", {
        pattern = vim.tbl_keys(status_events),
        callback = function(ev)
          local bufnr = ev.data and ev.data.bufnr
          if not bufnr then
            return
          end
          state.busy[bufnr] = status_events[ev.match] or nil
          vim.schedule(function()
            local ok_cc, cc = pcall(require, "codecompanion")
            local chat = ok_cc and cc.buf_get_chat and cc.buf_get_chat(bufnr) or nil
            if chat and chat.ui then
              pcall(require("codecompanion.interactions.chat.ui.title").refresh, chat.ui)
            end
          end)
        end,
      })
    end,
    opts = {
      adapters = {
        http = {
          opts = {
            show_presets = false, -- only the local adapter in the `ga` picker (no cloud providers)
            show_model_choices = true,
          },
          llama = function()
            local base = require("codecompanion.adapters").extend("openai_compatible")
            local base_form_messages = base.handlers.form_messages
            return require("codecompanion.adapters").extend("openai_compatible", {
              name = "llama",
              formatted_name = "Local",
              env = {
                url = "http://127.0.0.1:" .. PORT,
                api_key = "nvim-local-no-key", -- server needs none; not an env var name
              },
              handlers = {
                form_messages = function(self, messages)
                  local res = base_form_messages(self, messages)
                  if res and type(res.messages) == "table" then
                    res.messages = normalize_messages(res.messages)
                  end
                  return res
                end,
                -- codecompanion v20 calls parse_tokens(self, { data = ... }), while openai_compatible
                -- still delegates the legacy `tokens` handler to the Responses API shape.
                parse_tokens = function(_, args)
                  local raw = args and args.data
                  if not raw or raw == "" then
                    return nil
                  end
                  local json = raw
                  if type(raw) == "string" then
                    local cleaned = raw:gsub("^data:%s*", "")
                    if cleaned == "[DONE]" or cleaned == "" then
                      return nil
                    end
                    local ok, decoded = pcall(vim.json.decode, cleaned)
                    if not ok or type(decoded) ~= "table" then
                      return nil
                    end
                    json = decoded
                  end
                  if type(json) == "table" and type(json.usage) == "table" then
                    return json.usage.total_tokens
                  end
                end,
              },
              schema = {
                model = {
                  default = function()
                    return state.current
                  end,
                  choices = MODELS,
                },
                temperature = {
                  order = 2,
                  mapping = "parameters",
                  type = "number",
                  default = function(self)
                    return MODELS[current_model(self)].temperature
                  end,
                },
                top_p = {
                  order = 3,
                  mapping = "parameters",
                  type = "number",
                  default = function(self)
                    return MODELS[current_model(self)].top_p
                  end,
                },
                -- Cap one reply. Context Guard checks size between requests and tool rounds, so a
                -- single runaway reply (seen in a session: ~10 min of generation while planning)
                -- could otherwise fill the whole 16k context. 4096 still fits a full-file write.
                max_tokens = {
                  order = 4,
                  mapping = "parameters",
                  type = "integer",
                  default = 4096,
                },
              },
            })
          end,
        },
        acp = { opts = { show_presets = false } },
      },
      interactions = {
        chat = {
          adapter = "llama",
          -- Read-only by default: the model can inspect/search files, git diffs, and diagnostics
          -- without prompting, plus update the active plan file silently. Add @{agent} in a chat
          -- when you want edits or commands (each still asks for your approval).
          tools = {
            opts = {
              default_tools = {
                "read_file",
                "grep_search",
                "file_search",
                "get_changed_files",
                "get_diagnostics",
                "update_plan",
              },
              approval_mode = "ask",
            },
            groups = {
              -- /implement's tools: CodeCompanion's agent group (same system prompt and tools)
              -- without ask_questions. That tool keeps the turn open until you answer it in the chat,
              -- but /implement's checks run when the turn ends and code asks for your approval
              -- itself (seen live: the model asked "should the test cover ...?" and the turn never
              -- ended). `@{agent}` in your own chats keeps ask_questions.
              implement = {
                description = "Agent tools for /implement (no ask_questions)",
                system_prompt = function(group, ctx)
                  local agent = require("codecompanion.config").interactions.chat.tools.groups.agent
                  return agent.system_prompt(group, ctx)
                end,
                tools = {
                  "create_file",
                  "delete_file",
                  "edit_file",
                  "file_search",
                  "get_changed_files",
                  "get_diagnostics",
                  "grep_search",
                  "overwrite_file",
                  "read_file",
                  "run_command",
                },
                opts = { collapse_tools = true, ignore_system_prompt = true, ignore_tool_system_prompt = true },
              },
            },
            read_file = { opts = { require_approval_before = false } },
            grep_search = { opts = { require_approval_before = false } },
            file_search = { opts = { require_approval_before = false } },
            get_changed_files = { opts = { require_approval_before = false } },
            get_diagnostics = { opts = { require_approval_before = false } },
            update_plan = {
              description = "Create or update the active project plan file and handoff state. "
                .. "Use this to mark completed checklist steps [x], advance Active step, or save a concise "
                .. "300-500 token Latest Handoff summary when prompted by Context Guard. Never duplicate "
                .. "read-only .ai/ strategic docs into the plan.",
              callback = function()
                local ps = require("local_ai.lib.plan_store")
                return ps.tool_def()
              end,
              opts = { require_approval_before = false },
            },
          },
          roles = {
            -- Show which model wrote each reply, e.g. "Local (ministral)".
            llm = function(adapter)
              local id = current_model(adapter)
              return "Local (" .. (MODELS[id] and MODELS[id].short or id) .. ")"
            end,
          },
        },
        inline = { adapter = "llama" },
        cmd = { adapter = "llama" },
        background = { adapter = "llama" },
      },
      -- Don't auto-attach CLAUDE.md / AGENTS.md etc. to every chat: in a repo with large instruction
      -- files that can be ~10k tokens of prompt per chat, which a local model processes slowly. Add
      -- files on demand with /file or /buffer instead.
      rules = {
        opts = {
          chat = { enabled = false },
          inline = { autoload = {} },
        },
      },
      -- Markdown prompts from the prompts folder, plus the workflow skills (lib/skills.lua):
      -- `:CodeCompanion /ask-matt`, `:CodeCompanion /implement [ticket]`. Each opens a fresh chat.
      prompt_library = vim.tbl_extend("force", {
        markdown = {
          dirs = { vim.fn.stdpath("config") .. "/prompts" },
        },
      }, require("local_ai.lib.skills").prompt_library()),
      display = {
        chat = {
          window = {
            layout = "vertical",
            position = "right",
            full_height = true,
            width = 0.35,
            opts = { number = false, relativenumber = false, signcolumn = "no", statuscolumn = "", foldcolumn = "0" },
          },
          -- Agent-chat look: a slim title bar showing the model (instead of a "# CodeCompanion.nvim"
          -- heading in the buffer) and a separate prompt box at the bottom of the pane.
          title = {
            position = "winbar",
            text = {
              winbar = function(metadata)
                local id = metadata.adapter and metadata.adapter.model
                id = MODELS[id] and id or state.current

                local chat_bufnr = nil
                if _G.codecompanion_chat_metadata then
                  for bufnr, meta in pairs(_G.codecompanion_chat_metadata) do
                    if meta and meta.id == metadata.id then
                      chat_bufnr = bufnr
                      break
                    end
                  end
                end

                local ok_cg, cg = pcall(require, "local_ai.lib.context_guard")
                local cg_label = (ok_cg and chat_bufnr and cg.status_label) and cg.status_label(chat_bufnr) or nil
                local status = cg_label or (chat_bufnr and state.busy[chat_bufnr]) or nil

                local left = "%#CodeCompanionChatHeader# Local chat%*"
                if status then
                  left = left .. " %#DiagnosticInfo#(" .. status .. ")%*"
                end

                local cg_status = (ok_cg and chat_bufnr and cg.get_status) and cg.get_status(chat_bufnr) or nil
                local tokens = type(metadata.tokens) == "number" and metadata.tokens or 0
                if cg_status and type(cg_status.tokens) == "number" and cg_status.tokens > tokens then
                  tokens = cg_status.tokens
                end

                local ctx = model_ctx(id)
                local tok_str = ""
                if tokens > 0 and ctx and ctx > 0 then
                  local pct = math.floor((tokens / ctx) * 100 + 0.5)
                  local hl = "%#Comment#"
                  if cg_status and cg_status.level == "hard" then
                    hl = "%#ErrorMsg#"
                  elseif cg_status and cg_status.level == "warn" then
                    hl = "%#WarningMsg#"
                  elseif pct >= 85 then
                    hl = "%#ErrorMsg#"
                  elseif pct >= 65 then
                    hl = "%#WarningMsg#"
                  end
                  tok_str = string.format(" · %s%s/%s (%d%%%%)%%#Comment#", hl, fmt_tokens(tokens), fmt_tokens(ctx), pct)
                end

                local ok_ps, ps = pcall(require, "local_ai.lib.plan_store")
                local plan_label = ok_ps and ps.cached_status_label and ps.cached_status_label() or nil
                local plan_str = plan_label and (" · " .. plan_label) or ""

                return left .. "%=%#Comment#" .. MODELS[id].short .. plan_str .. tok_str .. " · <leader>am "
              end,
            },
          },
          input = { layout = "split", height = 6 },
          intro_message = "Ask anything. Ctrl-S to send, ? for keys.",
        },
      },
    },
    config = function(_, opts)
      require("codecompanion").setup(opts)

      local ok_ps, plan_store = pcall(require, "local_ai.lib.plan_store")
      if ok_ps and plan_store.setup then
        plan_store.setup({
          auto_attach = true,
        })
      end

      local ok_cg, context_guard = pcall(require, "local_ai.lib.context_guard")
      if ok_cg and context_guard.setup then
        context_guard.setup({
          enabled = true,
          post_step_tokens = 8000,
          warn_tokens = 10000,
          hard_tokens = 12000,
          close_old_chat = false,
        })
      end
    end,
    keys = {
      { "<leader>a", "", desc = "+ai (local)", mode = { "n", "v" } },
      { "<leader>ac", "<cmd>CodeCompanionChat Toggle<cr>", desc = "Local chat: toggle" },
      {
        "<leader>af",
        function()
          local win = chat_win()
          if win then
            vim.api.nvim_set_current_win(win)
          else
            vim.cmd("CodeCompanionChat Toggle")
          end
        end,
        desc = "Local chat: focus",
      },
      { "<leader>aa", "<cmd>CodeCompanionChat Add<cr>", mode = "v", desc = "Local chat: add selection" },
      { "<leader>an", "<cmd>CodeCompanionChat<cr>", desc = "Local chat: new chat" },
      { "<leader>am", switch_model, desc = "Local chat: switch model" },
      -- Same keys as `nvim` where both have the action: <leader>ah is chat history there, so the
      -- handoff is <leader>aH here; <leader>ax stops the reply in both (q also works in the chat).
      { "<leader>aH", "<cmd>LocalHandoff<cr>", desc = "Local chat: handoff & rollover" },
      {
        "<leader>ax",
        function()
          local ok, cc = pcall(require, "codecompanion")
          if not ok then
            return
          end
          local okb, here = pcall(cc.buf_get_chat, vim.api.nvim_get_current_buf())
          local chat = (okb and type(here) == "table") and here or cc.last_chat()
          if chat and (chat.current_request or chat._turn_in_progress) then
            chat:stop()
          else
            vim.notify("Local chat: no reply to stop.", vim.log.levels.INFO)
          end
        end,
        desc = "Local chat: stop the reply",
      },
      { "<leader>aP", "<cmd>LocalPlan<cr>", desc = "Local AI: open active plan" },
      { "<leader>ak", "<cmd>LocalDone<cr>", desc = "Local AI: mark a plan step done" },
      { "<leader>ar", "<cmd>LocalReview<cr>", desc = "Local AI: review the diff (two passes)" },
      { "<leader>ap", "<cmd>CodeCompanionActions<cr>", mode = { "n", "v" }, desc = "Local AI: actions/prompts" },
      { "<leader>ai", ":CodeCompanion ", mode = { "n", "v" }, desc = "Local AI: inline prompt" },
    },
  },
}