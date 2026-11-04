local config = require('opencode.config')
local store = require('opencode.state.store')
local Promise = require('opencode.promise')
local rpc = require('opencode.protocols.v2.context_breakdown')
local util = require('opencode.util')

local M = {}

---@class OpencodeContextSessionRef
---@field id string
---@field title? string
---@field parentID? string
---@field location? OpencodeLocation

---@class OpencodeContextSession: OpencodeContextSessionRef
---@field location OpencodeLocation

---@class OpencodeContextWatch
---@field session OpencodeContextSessionRef
---@field ready? OpencodeContextSession
---@field connection OpencodeServer
---@field observation OpencodeObservation
---@field result OpencodeContextResult
---@field listeners table<function, boolean>
---@field release? fun()
---@field revision integer
---@field reconnect boolean
---@field coverage table<string, table<string, string?>?>
---@field counts table<string, table<string, OpencodeContextTotals?>?>

---@type table<string, OpencodeContextWatch?>
local watches = {}
---@type (fun())?
local unsubscribe

---@param watch OpencodeContextWatch
local function notify(watch)
  for callback in pairs(watch.listeners) do
    callback()
  end
end

---@param watch OpencodeContextWatch
local function index(watch)
  watch.coverage, watch.counts = {}, {}
  local snapshot = watch.result.snapshot
  if not snapshot then
    return
  end
  for _, item in ipairs(snapshot.coverage) do
    watch.coverage[item.messageID] = watch.coverage[item.messageID] or {}
    watch.coverage[item.messageID][item.block] = item.state
  end
  for _, category in ipairs(snapshot.categories) do
    for _, leaf in ipairs(category.leaves) do
      local source = leaf.source
      if source.kind == 'message' then
        ---@cast source {kind: 'message', messageID: string, block: string}
        watch.counts[source.messageID] = watch.counts[source.messageID] or {}
        local counts = watch.counts[source.messageID]
        local total = counts[source.block] or { knownTokens = 0, unmeasured = 0 }
        if leaf.measurement.kind == 'estimated' then
          ---@cast leaf.measurement {kind: 'estimated', tokens: integer}
          total.knownTokens = total.knownTokens + leaf.measurement.tokens
        else
          total.unmeasured = total.unmeasured + 1
        end
        counts[source.block] = total
      end
    end
  end
end

---@param watch OpencodeContextWatch
local function request(watch)
  local session = watch.ready
  if not session then
    return
  end
  watch.revision = watch.revision + 1
  local revision = watch.revision
  rpc
    .get(watch.connection, session, util.apply_path_map)
    :and_then(function(result)
      if watches[watch.session.id] ~= watch or watch.revision ~= revision then
        return
      end
      watch.result = result
      index(watch)
      notify(watch)
    end)
    :catch(function()
      if watches[watch.session.id] ~= watch or watch.revision ~= revision then
        return
      end
      watch.result = { status = 'unavailable', reason = 'Context-breakdown plugin unavailable or incompatible' }
      index(watch)
      notify(watch)
    end)
end

---@param session OpencodeContextSessionRef
---@param callback fun()
---@return fun()
local function acquire(session, callback)
  local connection = store.get('opencode_server')
  if not connection or not connection:is_ready() or connection.protocol ~= 'v2' then
    return function() end
  end
  local watch = watches[session.id]
  if watch and watch.connection ~= connection then
    if watch.release then
      watch.release()
    end
    watches[session.id] = nil
    watch = nil
  end
  if not watch then
    watch = {
      session = session,
      connection = connection,
      observation = connection:observe(session),
      result = { status = 'loading' },
      listeners = {},
      revision = 0,
      reconnect = true,
      coverage = {},
      counts = {},
    }
    watches[session.id] = watch
    local owned = watch
    owned.release = owned.observation:watch({ 'session', 'children', 'execution' }, function()
      if watches[session.id] ~= owned then
        return
      end
      local observed = owned.observation:read()
      if observed.sync.session.state == 'current' then
        local native = observed.session --[[@as OpencodeV2Session]]
        owned.ready = { id = native.id, title = native.title, parentID = native.parentID, location = native.location }
        owned.session = owned.ready
      end
      if observed.sync.execution.state == 'error' then
        owned.reconnect = true
        owned.revision = owned.revision + 1
        owned.result = { status = 'unavailable', reason = 'Disconnected; captured data will be reloaded' }
        index(owned)
      elseif owned.reconnect and observed.sync.session.state == 'current' then
        owned.reconnect = false
        request(owned)
      end
      notify(owned)
    end)
  end
  local owned = watch
  owned.listeners[callback] = true
  return function()
    owned.listeners[callback] = nil
    if not next(owned.listeners) and watches[session.id] == owned then
      watches[session.id] = nil
      owned.revision = owned.revision + 1
      if owned.release then
        owned.release()
      end
    end
  end
end

---Watch the selected session and descendants without loading message history.
---Inputs: V2 session ref + replacement notification callback. Returns an idempotent release.
---Failures become explicit result states; no chat failure and no numeric fallback.
---@param root OpencodeContextSessionRef
---@param callback fun()
---@return fun()
function M.watch_tree(root, callback)
  if not config.context_breakdown.enabled then
    return function() end
  end
  if not unsubscribe then
    unsubscribe = rpc.subscribe(function(connection_id, directory, id)
      local watch = watches[id]
      if watch and tostring(watch.connection) == connection_id then
        if watch.ready and util.apply_path_map(watch.ready.location.directory) == directory then
          request(watch)
        end
      end
    end)
  end
  local connection = store.get('opencode_server')
  if not connection or not connection:is_ready() or connection.protocol ~= 'v2' then
    return function() end
  end
  local releases = {}
  ---@type {closed: boolean, scheduled: boolean}
  local lifetime = { closed = false, scheduled = false }
  ---@type fun()
  local reconcile
  local function changed()
    if lifetime.closed or lifetime.scheduled then
      return
    end
    lifetime.scheduled = true
    vim.schedule(function()
      lifetime.scheduled = false
      if not lifetime.closed then
        reconcile()
        callback()
      end
    end)
  end
  reconcile = function()
    local wanted = {}
    local function visit(session)
      if wanted[session.id] then
        return
      end
      wanted[session.id] = true
      if not releases[session.id] then
        releases[session.id] = acquire(session, changed)
      end
      local watch = watches[session.id]
      if watch and watch.connection == connection then
        if watch.ready and watch.ready.parentID then
          visit({ id = watch.ready.parentID })
        end
        local children = watch.observation:read().children
        for _, id in ipairs(children.order) do
          local child = children.by_id[id]
          if child then
            visit(child)
          end
        end
      end
    end
    visit(root)
    for id, release in pairs(releases) do
      if not wanted[id] then
        release()
        releases[id] = nil
      end
    end
  end
  reconcile()
  return function()
    if lifetime.closed then
      return
    end
    lifetime.closed = true
    for _, release in pairs(releases) do
      release()
    end
    if not next(watches) and unsubscribe then
      unsubscribe()
      unsubscribe = nil
    end
  end
end

---@param id string
---@return OpencodeContextResult
function M.get(id)
  local watch = watches[id]
  return watch and watch.result
    or { status = 'unavailable', reason = 'Requires an active V2 connection and context_breakdown.enabled' }
end

---@param root_id string
---@return {session: OpencodeContextSessionRef, depth: integer}[]
function M.tree(root_id)
  local result, seen = {}, {}
  local ancestors = {}
  while watches[root_id] and not ancestors[root_id] do
    ancestors[root_id] = true
    local watch = watches[root_id]
    local parent_id = watch.ready and watch.ready.parentID
    if not parent_id or not watches[parent_id] then
      break
    end
    root_id = parent_id
  end
  local function visit(id, depth)
    local watch = watches[id]
    if not watch or seen[id] then
      return
    end
    seen[id] = true
    result[#result + 1] = { session = watch.session, depth = depth }
    for _, child_id in ipairs(watch.observation:read().children.order) do
      visit(child_id, depth + 1)
    end
  end
  visit(root_id, 0)
  return result
end

---@param id string
function M.refresh(id)
  local watch = watches[id]
  if watch then
    request(watch)
  end
end

---@param id string
---@param capture_id string
---@param node_id string
---@return Promise<OpencodeContextPreview>
function M.preview(id, capture_id, node_id)
  local watch = watches[id]
  if not watch or not watch.ready then
    return Promise.new():resolve({ status = 'snapshot-replaced' })
  end
  return rpc.preview(watch.connection, watch.ready, capture_id, node_id, util.apply_path_map)
end

---@param session_id string
---@param message_id string
---@param block string
---@return string?
function M.block_label(session_id, message_id, block)
  local watch = watches[session_id]
  local snapshot = watch and watch.result.snapshot
  if not watch or not snapshot then
    return
  end
  local counts = watch.counts[message_id]
  local total = counts and counts[block]
  if total then
    if total.unmeasured > 0 then
      return total.knownTokens > 0 and string.format('~%d tok + unknown', total.knownTokens) or 'tokens unknown'
    end
    return string.format('~%d tok', total.knownTokens)
  end
  local coverage = watch.coverage[message_id]
  local status = coverage and coverage[block]
  if status == 'excluded' then
    return 'not in captured request'
  end
end

return M
