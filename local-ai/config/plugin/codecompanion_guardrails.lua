local ok, guard = pcall(require, "config.codecompanion_guardrails")
if not ok then
  return
end

local function try_apply()
  if package.loaded["codecompanion"] or package.loaded["codecompanion.config"] then
    guard.apply_live()
  end
end

-- 1. If already loaded during init.lua
try_apply()

-- 2. Hook plugin manager & CodeCompanion lifecycle events
local group = vim.api.nvim_create_augroup("CodeCompanionGuardrails", { clear = true })

vim.api.nvim_create_autocmd("User", {
  group = group,
  pattern = {
    "LazyLoad",
    "VeryLazy",
    "CodeCompanionChatCreated",
    "CodeCompanionRequestStarted",
  },
  callback = function(ev)
    if ev.match == "LazyLoad" and ev.data ~= "codecompanion.nvim" then
      return
    end
    try_apply()
  end,
})

vim.api.nvim_create_autocmd({ "VimEnter", "FileType" }, {
  group = group,
  callback = function(ev)
    if ev.event == "FileType" and ev.match ~= "codecompanion" then
      return
    end
    try_apply()
  end,
})

-- 3. Fallback: intercept direct require("codecompanion")
local loaders = package.searchers or package.loaders
if type(loaders) == "table" then
  local my_loader
  my_loader = function(modname)
    if modname ~= "codecompanion" then
      return nil
    end

    for idx, fn in ipairs(loaders) do
      if fn == my_loader then
        table.remove(loaders, idx)
        break
      end
    end

    for _, loader in ipairs(loaders) do
      local res = loader(modname)
      if type(res) == "function" then
        return function(...)
          local mod = res(...)
          guard.apply_live()
          if type(mod) == "table" and type(mod.setup) == "function" and not mod._guardrails_wrapped then
            mod._guardrails_wrapped = true
            local orig_setup = mod.setup
            mod.setup = function(opts)
              local ret = orig_setup(opts)
              guard.apply_live()
              return ret
            end
          end
          return mod
        end
      end
    end
  end
  table.insert(loaders, 1, my_loader)
end
