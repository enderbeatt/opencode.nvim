local http = require('opencode.protocols.http')
local v = require('opencode.shape')

local M = {}

---@class OpencodeContextSource
---@field kind 'message'|'instruction'|'tool-definition'|'unattributed'
---@field messageID? string
---@field block? string
---@field key? string
---@field name? string

---@class OpencodeContextLeaf
---@field id string
---@field label string
---@field source OpencodeContextSource
---@field measurement {kind: 'estimated'|'unmeasured', tokens?: integer, chars?: integer, fingerprint?: string, reason?: string}

---@class OpencodeContextTotals
---@field knownTokens integer
---@field unmeasured integer

---@class OpencodeContextCategory
---@field id string
---@field label string
---@field leaves OpencodeContextLeaf[]
---@field totals OpencodeContextTotals

---@class OpencodeContextSnapshot
---@field schemaVersion integer
---@field captureID string
---@field sessionID string
---@field location string
---@field capturedAt number
---@field agent string
---@field model {providerID: string, id: string, variant?: string}
---@field boundary string
---@field estimator string
---@field categories OpencodeContextCategory[]
---@field totals OpencodeContextTotals
---@field warnings string[]
---@field coverage {messageID: string, block: string, state: 'included'|'excluded'|'unattributed'}[]
---@field messageIDs string[]

---@class OpencodeContextResult
---@field status 'loading'|'unavailable'|'not-captured'|'capture-error'|'captured'
---@field snapshot? OpencodeContextSnapshot
---@field stale? boolean
---@field reason? string

---@class OpencodeContextPreview
---@field status 'preview'|'snapshot-replaced'|'not-found'
---@field text? string
---@field source? OpencodeContextSource

local count = v.integer():min(0)
local totals = v.object({ knownTokens = count, unmeasured = count })
local source = v.union(
  v.object({ kind = v.literal('message'), messageID = 'string', block = 'string' }),
  v.object({ kind = v.literal('instruction'), key = 'string' }),
  v.object({ kind = v.literal('tool-definition'), name = 'string' }),
  v.object({ kind = v.literal('unattributed') })
)
local leaf = v.object({
  id = 'string',
  label = 'string',
  source = source,
  measurement = v.union(
    v.object({ kind = v.literal('estimated'), tokens = count, chars = count, fingerprint = 'string' }),
    v.object({ kind = v.literal('unmeasured'), reason = 'string' })
  ),
})
local snapshot = v.object({
  schemaVersion = v.literal(1),
  captureID = 'string',
  sessionID = 'string',
  location = 'string',
  capturedAt = count,
  agent = 'string',
  model = v.object({ providerID = 'string', id = 'string', variant = v.optional('string') }),
  boundary = v.literal('assembled-context-hook'),
  estimator = v.literal('opencode-chars4-round-v1'),
  categories = v.array(v.object({ id = 'string', label = 'string', leaves = v.array(leaf), totals = totals })),
  totals = totals,
  warnings = v.array('string'),
  coverage = v.array(v.object({
    messageID = 'string',
    block = 'string',
    state = v.enum({ 'included', 'excluded', 'unattributed' }),
  })),
  messageIDs = v.array('string'),
})
local result = v.union(
  v.object({ status = v.literal('not-captured') }),
  v.object({ status = v.literal('capture-error'), reason = 'string' }),
  v.object({ status = v.literal('captured'), snapshot = snapshot, stale = 'boolean' })
)
local preview = v.union(
  v.object({ status = v.literal('snapshot-replaced') }),
  v.object({ status = v.literal('not-found') }),
  v.object({ status = v.literal('preview'), text = 'string', source = source })
)

---@param connection OpencodeServer
---@param location OpencodeLocation
---@param method string
---@param input table
---@param path_map? OpencodePathMap
---@return Promise<any>
local function call(connection, location, method, input, path_map)
  return http
    .json_request(connection, 'context breakdown', 'POST', '/api/rpc/context-breakdown/' .. method, {
      location = { directory = http.location_directory('V2', location, path_map) },
    }, { input = input })
    :and_then(function(value)
      local envelope = v.object({ output = v.any() }):parse(value, 'Invalid context breakdown RPC envelope')
      ---@cast envelope {output: any}
      return envelope.output
    end)
end

---@param connection OpencodeServer
---@param session OpencodeContextSession
---@param path_map? OpencodePathMap
---@return Promise<OpencodeContextResult>
function M.get(connection, session, path_map)
  return call(connection, session.location, 'get', { sessionID = session.id }, path_map):and_then(function(value)
    local parsed = result:parse(value, 'Invalid context breakdown snapshot')
    if parsed.status == 'captured' then
      v.expect(parsed.snapshot.sessionID == session.id, 'Context breakdown session mismatch')
      local known, unknown = 0, 0
      local ids = {}
      for _, category in ipairs(parsed.snapshot.categories) do
        local category_known, category_unknown = 0, 0
        for _, item in ipairs(category.leaves) do
          v.expect(not ids[item.id], 'Duplicate context breakdown leaf')
          ids[item.id] = true
          if item.measurement.kind == 'estimated' then
            category_known = category_known + item.measurement.tokens
          else
            category_unknown = category_unknown + 1
          end
        end
        v.expect(
          category_known == category.totals.knownTokens and category_unknown == category.totals.unmeasured,
          'Context breakdown category totals do not reconcile'
        )
        known, unknown = known + category_known, unknown + category_unknown
      end
      v.expect(
        known == parsed.snapshot.totals.knownTokens and unknown == parsed.snapshot.totals.unmeasured,
        'Context breakdown totals do not reconcile'
      )
    end
    return parsed
  end)
end

---@param connection OpencodeServer
---@param session OpencodeContextSession
---@param capture_id string
---@param node_id string
---@param path_map? OpencodePathMap
---@return Promise<OpencodeContextPreview>
function M.preview(connection, session, capture_id, node_id, path_map)
  return call(connection, session.location, 'preview', {
    sessionID = session.id,
    captureID = capture_id,
    nodeID = node_id,
  }, path_map):and_then(function(value)
    return preview:parse(value, 'Invalid context breakdown preview')
  end)
end

---@param callback fun(connection_id: string, directory: string, session_id: string)
---@return fun()
function M.subscribe(callback)
  local changed = v.object({
    connection_id = 'string',
    location = v.object({ directory = 'string' }),
    event = v.object({ properties = v.object({ sessionID = 'string', captureID = 'string' }) }),
  })
  local id = vim.api.nvim_create_autocmd('User', {
    pattern = 'OpencodeEvent:rpc.context-breakdown.changed',
    callback = function(args)
      local parsed = changed:safe_parse(args.data)
      if parsed.success then
        local event = parsed.data --[[@as {connection_id: string, location: OpencodeLocation, event: {properties: {sessionID: string}}}]]
        callback(event.connection_id, event.location.directory, event.event.properties.sessionID)
      end
    end,
  })
  return function()
    vim.api.nvim_del_autocmd(id)
  end
end

return M
