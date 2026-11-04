local store = require('opencode.state.store')
local tabs = require('opencode.state.session_tabs')
local shape = require('opencode.shape')

local M = {}

---@class OpencodeThroughputStep
---@field id string
---@field first? number Server timestamp of the first response
---@field tool_called? number
---@field samples {at: number, bytes: integer}[] Local monotonic timestamps

---@class OpencodeThroughputSession
---@field owner OpencodeSessionTabRuntime
---@field connection string
---@field stream string
---@field step? OpencodeThroughputStep
---@field tokens number
---@field duration number

---@class OpencodeThroughputMetrics
---@field live? number Estimated text/reasoning tokens per second
---@field average? number Reported output + reasoning tokens per streaming second

---@class OpencodeThroughputEvent
---@field connection_id string
---@field stream_id string
---@field created number
---@field event {type: string, properties: {sessionID: string, assistantMessageID?: string, delta?: string, finish?: string, tokens?: {output: number, reasoning: number}}}

local WINDOW_MS = 5000
local STALE_MS = 1500
---@type table<string, OpencodeThroughputSession?>
local sessions = {}
---@type integer?
local autocmd

local count = shape.number():min(0)
local identity = { sessionID = 'string', assistantMessageID = 'string' }
---@type table<string, OpencodeShapeSchema<any>>
local payloads = {
  ['session.step.started'] = shape.object(identity),
  ['session.text.delta'] = shape.object(vim.tbl_extend('force', identity, { delta = 'string' })),
  ['session.reasoning.delta'] = shape.object(vim.tbl_extend('force', identity, { delta = 'string' })),
  ['session.tool.input.started'] = shape.object(identity),
  ['session.tool.called'] = shape.object(identity),
  ['session.step.ended'] = shape.object(vim.tbl_extend('force', identity, {
    finish = 'string',
    tokens = shape.object({ output = count, reasoning = count }),
  })),
  ['session.step.failed'] = shape.object(identity),
  ['session.execution.succeeded'] = shape.object({ sessionID = 'string' }),
  ['session.execution.failed'] = shape.object({ sessionID = 'string' }),
  ['session.execution.interrupted'] = shape.object({ sessionID = 'string' }),
}
---@type table<string, OpencodeShapeSchema<any>>
local envelopes = {}
for name, payload in pairs(payloads) do
  envelopes['OpencodeEvent:' .. name] = shape.object({
    connection_id = 'string',
    stream_id = 'string',
    created = 'number',
    event = shape.object({ type = shape.literal(name), properties = payload }),
  })
end

local function now()
  return vim.uv.hrtime() / 1e6
end

---@param samples {at: number, bytes: integer}[]
---@param at number
---@return {at: number, bytes: integer}[]
local function recent(samples, at)
  return vim.tbl_filter(function(sample)
    return at - sample.at <= WINDOW_MS
  end, samples)
end

---@param id string
---@param connection OpencodeServer
---@return OpencodeThroughputSession?
local function owned_record(id, connection)
  local record = sessions[id]
  if record and (record.owner ~= tabs.owner_of(id) or record.connection ~= tostring(connection)) then
    sessions[id] = nil
    return nil
  end
  return record
end

---@param event OpencodeThroughputEvent
local function ingest(event)
  local connection = store.get('opencode_server')
  local data = event.event.properties
  local owner = tabs.owner_of(data.sessionID)
  if not connection or event.connection_id ~= tostring(connection) or not owner then
    return
  end
  local record = owned_record(data.sessionID, connection)
  if not record then
    record = {
      owner = owner,
      connection = event.connection_id,
      stream = event.stream_id,
      tokens = 0,
      duration = 0,
    }
    sessions[data.sessionID] = record
  elseif record.stream ~= event.stream_id then
    -- Never pair a post-reconnect completion with a partially observed step.
    record.stream, record.step = event.stream_id, nil
  end
  local kind = event.event.type
  if kind == 'session.step.started' then
    ---@cast data {assistantMessageID: string}
    record.step = { id = data.assistantMessageID, samples = {} }
    return
  end
  if kind:match('^session%.execution%.') then
    record.step = nil
    return
  end
  local step = record.step
  if not step or step.id ~= data.assistantMessageID then
    return
  end
  if kind == 'session.text.delta' or kind == 'session.reasoning.delta' then
    ---@cast data {delta: string}
    if data.delta == '' then
      return
    end
    step.first = step.first or event.created
    local at = now()
    step.samples = recent(step.samples, at)
    step.samples[#step.samples + 1] = { at = at, bytes = #data.delta }
  elseif kind == 'session.tool.input.started' then
    step.first = step.first or event.created
    step.samples = {}
  elseif kind == 'session.tool.called' then
    step.tool_called = event.created
    step.samples = {}
  elseif kind == 'session.step.ended' then
    ---@cast data {finish: string, tokens: {output: number, reasoning: number}}
    ---@type number?
    local ended = event.created
    if data.finish == 'tool-calls' then
      ended = step.tool_called
    end
    if step.first and ended and ended > step.first then
      local tokens = data.tokens.output + data.tokens.reasoning
      if tokens > 0 then
        record.tokens = record.tokens + tokens
        record.duration = record.duration + ended - step.first
      end
    end
    record.step = nil
  elseif kind == 'session.step.failed' then
    record.step = nil
  end
end

local function reset()
  sessions = {}
end

local function prune()
  local connection = store.get('opencode_server')
  for id, record in pairs(sessions) do
    ---@cast record OpencodeThroughputSession
    if record.owner ~= tabs.owner_of(id) or record.connection ~= tostring(connection) then
      sessions[id] = nil
    end
  end
end

---Read metrics for an open V2 session. Missing measurements stay absent, not zero.
---Only live events captured by this Neovim instance contribute; nothing is persisted.
---@param session_id string
---@return OpencodeThroughputMetrics?
function M.get(session_id)
  local connection = store.get('opencode_server')
  if not connection or connection.protocol ~= 'v2' or not connection:is_ready() then
    return nil
  end
  local record = owned_record(session_id, connection)
  if not record then
    return {}
  end
  ---@type OpencodeThroughputMetrics
  local result = {}
  if record.duration > 0 then
    result.average = record.tokens / (record.duration / 1000)
  end
  local step = record.step
  -- The stream owner changes on recovery even when the Connection stays the same.
  if step and record.stream == tostring(connection._observation_stream) then
    local at = now()
    step.samples = recent(step.samples, at)
    local last = step.samples[#step.samples]
    if last and at - last.at <= STALE_MS then
      local bytes = 0
      for _, sample in ipairs(step.samples) do
        bytes = bytes + sample.bytes
      end
      result.live = (bytes / 5) / (math.max(at - step.samples[1].at, 1000) / 1000)
    end
  end
  return result
end

function M.stop()
  if autocmd then
    vim.api.nvim_del_autocmd(autocmd)
    autocmd = nil
  end
  store.unsubscribe('opencode_server', prune)
  store.unsubscribe('session_tabs_changed', prune)
  store.unsubscribe('active_session', prune)
  reset()
end

---Start one connection-scoped event consumer. Malformed telemetry is ignored at
---the autocmd boundary; it must never break chat or manufacture a numeric rate.
function M.setup()
  M.stop()
  local patterns = vim.tbl_keys(envelopes)
  autocmd = vim.api.nvim_create_autocmd('User', {
    pattern = patterns,
    callback = function(args)
      local parsed = envelopes[args.match]:safe_parse(args.data)
      if parsed.success then
        ingest(parsed.data --[[@as OpencodeThroughputEvent]])
      end
    end,
  })
  store.subscribe('opencode_server', prune)
  store.subscribe('session_tabs_changed', prune)
  store.subscribe('active_session', prune)
end

return M
