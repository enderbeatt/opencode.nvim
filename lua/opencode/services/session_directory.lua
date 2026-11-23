local state = require('opencode.state')
local tabs = require('opencode.state.session_tabs')
local shape = require('opencode.shape')

local M = {}
local event = 'OpencodeResolveDirectory'
local path_shape = shape.string():constraint(function(path)
  return path ~= ''
end, 'non-empty path')

---@class OpencodeResolvedDirectory
---@field editor_cwd string
---@field directory string
---@field resolver integer

---@type OpencodeResolvedDirectory?
local cached

---@class OpencodeResolveDirectoryEvent
---@field directory string Original editor cwd
---@field set_directory fun(path: string) Complete synchronously, exactly once

---Resolve a default directory before location-scoped server work. No handler is
---the identity mapping. A single exact-pattern handler must complete once; an
---incomplete/invalid resolution rejects rather than opening the original location.
---@param cwd? string
---@return string
function M.resolve(cwd)
  cwd = vim.fs.normalize(cwd or vim.fn.getcwd())
  local handlers = vim.api.nvim_get_autocmds({ event = 'User', pattern = event })
  if #handlers == 0 then
    cached = nil
    return cwd
  end
  assert(#handlers == 1, event .. ' requires exactly one resolver')
  local resolver = handlers[1].id
  if cached and cached.editor_cwd == cwd and cached.resolver == resolver then
    return cached.directory
  end

  local open, completions = true, 0
  local selected
  local ok, err = pcall(vim.api.nvim_exec_autocmds, 'User', {
    pattern = event,
    modeline = false,
    data = {
      directory = cwd,
      set_directory = function(path)
        assert(open, event .. ' resolution has already closed')
        completions = completions + 1
        selected = path
      end,
    },
  })
  open = false
  assert(ok, err)
  -- Neovim reports callback errors without throwing from nvim_exec_autocmds.
  assert(completions == 1, event .. ' resolver must call set_directory exactly once')
  local directory = vim.fs.normalize(path_shape:parse(selected, event .. ' requires a non-empty directory'))
  if vim.fn.isabsolutepath(directory) == 0 then
    directory = vim.fs.normalize(vim.fs.joinpath(cwd, directory))
  end
  assert(vim.fn.isdirectory(directory) == 1, event .. ' directory does not exist: ' .. directory)
  cached = { editor_cwd = cwd, directory = directory, resolver = resolver }
  return directory
end

---Explicit bindings and existing sessions retain their location. Defaults are
---resolved from the editor, never by feeding an already redirected path back in.
---@return OpencodeLocation
function M.current()
  local runtime = tabs.current()
  if runtime and runtime.bound_directory then
    return { directory = runtime.bound_directory }
  end
  local session = state.active_session
  if session and session.location then
    return session.location
  end
  if #vim.api.nvim_get_autocmds({ event = 'User', pattern = event }) == 0 then
    return { directory = state.current_cwd or vim.fn.getcwd() }
  end
  return { directory = M.resolve() }
end

return M
