local Promise = require('opencode.promise')
local config = require('opencode.config')
local store = require('opencode.state.store')
local rpc = require('opencode.protocols.v2.context_breakdown')
local http = require('opencode.protocols.http')
local contexts = require('opencode.ui.renderer.ctx')

local function snapshot(session_id, capture_id)
  return {
    status = 'captured',
    stale = false,
    snapshot = {
      schemaVersion = 1,
      captureID = capture_id or 'capture-1',
      sessionID = session_id,
      location = '/project',
      capturedAt = 100,
      agent = 'build',
      model = { providerID = 'custom', id = 'any-model' },
      boundary = 'assembled-context-hook',
      estimator = 'opencode-chars4-round-v1',
      warnings = {},
      messageIDs = { 'u', 'answer' },
      totals = { knownTokens = 5, unmeasured = 0 },
      categories = {
        {
          id = 'user',
          label = 'User content',
          totals = { knownTokens = 5, unmeasured = 0 },
          leaves = {
            {
              id = 'leaf-1',
              label = 'User message',
              source = { kind = 'message', messageID = 'u', block = 'text:0' },
              measurement = { kind = 'estimated', tokens = 5, chars = 20, fingerprint = 'fingerprint' },
            },
          },
        },
      },
      coverage = {
        { messageID = 'u', block = 'text:0', state = 'included' },
        { messageID = 'old', block = 'text:0', state = 'excluded' },
        { messageID = 'ambiguous', block = 'text:0', state = 'unattributed' },
      },
    },
  }
end

describe('context breakdown protocol', function()
  local saved_request
  before_each(function()
    saved_request = http.json_request
  end)
  after_each(function()
    http.json_request = saved_request
  end)

  it('uses the existing connection, location query, and V2 RPC envelope', function()
    local owner = {}
    local request
    http.json_request = function(connection, operation, method, path, query, body)
      request = { connection, operation, method, path, query, body }
      return Promise.new():resolve({ output = snapshot('parent') })
    end
    local result
    rpc
      .get(owner, { id = 'parent', location = { directory = '/host/project' } }, function()
        return '/project'
      end)
      :and_then(function(value)
        result = value
      end)
    vim.wait(200, function()
      return result ~= nil
    end)
    assert.equals('captured', result.status)
    assert.equals(owner, request[1])
    assert.equals('/api/rpc/context-breakdown/get', request[4])
    assert.same({ location = { directory = '/project' } }, request[5])
    assert.same({ input = { sessionID = 'parent' } }, request[6])
  end)

  it('rejects incompatible schemas, duplicate identities and inconsistent totals', function()
    for _, corrupt in ipairs({
      function(value)
        value.snapshot.schemaVersion = 2
      end,
      function(value)
        value.snapshot.totals.knownTokens = 100
      end,
      function(value)
        local category = value.snapshot.categories[1]
        table.insert(category.leaves, vim.deepcopy(category.leaves[1]))
      end,
    }) do
      local value = snapshot('parent')
      corrupt(value)
      http.json_request = function()
        return Promise.new():resolve({ output = value })
      end
      local rejected = false
      rpc.get({}, { id = 'parent', location = { directory = '/project' } }):catch(function()
        rejected = true
      end)
      assert.is_true(vim.wait(200, function()
        return rejected
      end))
    end
  end)

  it('forwards plugin events without serializing the cyclic connection or changing core events', function()
    local seen = {}
    local release = rpc.subscribe(function(id, directory, session_id)
      seen = { id, directory, session_id }
    end)
    local owner = { observations = {} }
    owner.self = owner
    require('opencode.protocols.v2.observation.events').route(owner, {
      id = 'event-1',
      created = 10,
      type = 'rpc.context-breakdown.changed',
      location = { directory = '/project' },
      data = { sessionID = 'parent', captureID = 'capture-1' },
    })
    assert.same({ tostring(owner), '/project', 'parent' }, seen)
    release()
  end)
end)

describe('context breakdown service and UI', function()
  local saved_options, saved_state, originals, service, connection, observations, callbacks, releases, values
  local tree_release

  local function observation(id, parent)
    local session = { id = id, parentID = parent, title = id, location = { directory = '/project' } }
    local value = {
      session = session,
      children = { by_id = {}, order = {} },
      sync = { session = { state = 'current' }, children = { state = 'current' }, execution = { state = 'current' } },
    }
    observations[id] = {
      read = function()
        return value
      end,
      watch = function(_, resources, callback)
        assert.same({ 'session', 'children', 'execution' }, resources)
        callbacks[id] = callback
        callback()
        return function()
          releases[id] = (releases[id] or 0) + 1
        end
      end,
    }
    return value
  end

  before_each(function()
    saved_options = vim.deepcopy(config.values)
    saved_state = vim.deepcopy(store.state())
    originals = { get = rpc.get, preview = rpc.preview }
    config.values.context_breakdown = { enabled = true }
    observations, callbacks, releases, values = {}, {}, {}, {}
    connection = {
      protocol = 'v2',
      is_ready = function()
        return true
      end,
      observe = function(_, session)
        return observations[session.id]
      end,
    }
    store.set_raw('opencode_server', connection)
    store.set_raw('active_session', { id = 'parent', location = { directory = '/project' } })
    package.loaded['opencode.services.context_breakdown'] = nil
    package.loaded['opencode.ui.context_tokens'] = nil
    package.loaded['opencode.ui.context_breakdown'] = nil
    service = require('opencode.services.context_breakdown')
    rpc.get = function(_, session)
      return Promise.new():resolve(values[session.id] or snapshot(session.id))
    end
    rpc.preview = function()
      return Promise.new()
        :resolve({ status = 'preview', text = 'captured\27[31m text', source = { kind = 'unattributed' } })
    end
    observation('parent')
  end)

  after_each(function()
    require('opencode.ui.context_breakdown').stop()
    if tree_release then
      tree_release()
      tree_release = nil
    end
    rpc.get, rpc.preview = originals.get, originals.preview
    contexts.select()
    for key, value in pairs(saved_state) do
      store.set_raw(key, value)
    end
    config.values = saved_options
  end)

  local function start()
    tree_release = service.watch_tree({ id = 'parent', location = { directory = '/project' } }, function() end)
    assert.is_true(vim.wait(200, function()
      return service.get('parent').status == 'captured'
    end))
  end

  it('labels captured contributions and leaves uncaptured blocks unlabeled', function()
    start()
    assert.equals('~5 tok', service.block_label('parent', 'u', 'text:0'))
    assert.equals('not in captured request', service.block_label('parent', 'old', 'text:0'))
    assert.is_nil(service.block_label('parent', 'ambiguous', 'text:0'))
    assert.is_nil(service.block_label('parent', 'answer', 'text:0'))
    assert.is_nil(service.block_label('parent', 'new', 'text:0'))
  end)

  it('keeps descendants independent, avoids loading history, and releases all watches', function()
    local parent = observations.parent:read()
    local child = observation('child', 'parent')
    parent.children = { order = { 'child' }, by_id = { child = child.session } }
    start()
    assert.is_true(vim.wait(200, function()
      return service.get('child').status == 'captured'
    end))
    assert.equals(2, #service.tree('parent'))
    assert.equals('child', service.tree('parent')[2].session.id)
    assert.equals(5, service.get('parent').snapshot.totals.knownTokens)
    tree_release()
    assert.equals(1, releases.parent)
    assert.equals(1, releases.child)
  end)

  it('rejects stale responses and refetches after an event-stream gap', function()
    start()
    local delayed = Promise.new()
    rpc.get = function()
      return delayed
    end
    service.refresh('parent')
    rpc.get = function()
      return Promise.new():resolve(snapshot('parent', 'newer'))
    end
    service.refresh('parent')
    assert.is_true(vim.wait(200, function()
      return service.get('parent').snapshot.captureID == 'newer'
    end))
    delayed:resolve(snapshot('parent', 'older'))
    vim.wait(20, function()
      return false
    end)
    assert.equals('newer', service.get('parent').snapshot.captureID)
    observations.parent:read().sync.execution.state = 'error'
    callbacks.parent()
    assert.equals('unavailable', service.get('parent').status)
    observations.parent:read().sync.execution.state = 'current'
    callbacks.parent()
    assert.is_true(vim.wait(200, function()
      return service.get('parent').status == 'captured'
    end))
  end)

  it('includes ancestors when opened directly on a subagent', function()
    local parent = observations.parent:read()
    local child = observation('child', 'parent')
    parent.children = { order = { 'child' }, by_id = { child = child.session } }
    tree_release = service.watch_tree(child.session, function() end)
    assert.is_true(vim.wait(200, function()
      return #service.tree('child') == 2
    end))
    assert.equals('parent', service.tree('child')[1].session.id)
    assert.equals('child', service.tree('child')[2].session.id)
  end)

  it('decorates rendered blocks without changing transcript text and clears on disable', function()
    start()
    local ctx = contexts.current()
    local buf = vim.api.nvim_create_buf(false, true)
    store.set_raw('windows', { output_buf = buf })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'User message' })
    local part = { kind = 'text', text = 'hello' }
    ctx.render_state:set_message({ id = 'u', session_id = 'parent', content = { part } }, 0, 0)
    ctx.render_state:set_part(part, 'u', 'u:content:1', 0, 0)
    assert.is_nil(ctx.output_buf)
    local tokens = require('opencode.ui.context_tokens')
    tokens.render(ctx)
    local ns = vim.api.nvim_get_namespaces().opencode_context_tokens
    local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
    assert.equals(1, #marks)
    assert.equals(0, marks[1][2])
    assert.matches('~5 tok', marks[1][4].virt_text[1][1], 1, true)
    assert.same({ 'User message' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    config.values.context_breakdown.enabled = false
    tokens.render(ctx)
    assert.equals(0, #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it('keeps message, attached-skill and loaded-skill counts on their own rendered blocks', function()
    local result = snapshot('parent')
    local category = result.snapshot.categories[1]
    for i, source in ipairs({
      { kind = 'message', messageID = 'u', block = 'skill:0' },
      { kind = 'message', messageID = 'loaded', block = 'text:0' },
      { kind = 'message', messageID = 'a', block = 'text:0' },
    }) do
      category.leaves[#category.leaves + 1] = {
        id = 'leaf-' .. (i + 1),
        label = 'Block',
        source = source,
        measurement = { kind = 'estimated', tokens = i * 10, chars = i * 40, fingerprint = 'fingerprint' },
      }
    end
    category.totals.knownTokens = 65
    result.snapshot.totals.knownTokens = 65
    values.parent = result
    start()
    local ctx = contexts.current()
    local buf = vim.api.nvim_create_buf(false, true)
    store.set_raw('windows', { output_buf = buf })
    local transcript = { 'User header', 'User message', 'Attached skill', 'Loaded skill', 'Assistant message' }
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, transcript)
    local text = { kind = 'text', text = 'hello' }
    local attached = { kind = 'skill', name = 'attached', text = 'body' }
    local loaded = { kind = 'text', text = 'body' }
    local answer = { id = 'a:text:0', kind = 'text', text = 'answer' }
    ctx.render_state:set_message({ id = 'u', session_id = 'parent', content = { text, attached } }, 0, 0)
    ctx.render_state:set_part(text, 'u', 'u:content:1', 1, 1)
    ctx.render_state:set_part(attached, 'u', 'u:content:2', 2, 2)
    ctx.render_state:set_message({ id = 'loaded', session_id = 'parent', kind = 'skill', content = { loaded } }, 3, 2)
    ctx.render_state:set_part(loaded, 'loaded', 'loaded:content:1', 3, 3)
    ctx.render_state:set_message({ id = 'a', session_id = 'parent', kind = 'assistant', content = { answer } }, 4, 3)
    ctx.render_state:set_part(answer, 'a', answer.id, 4, 4)
    local tokens = require('opencode.ui.context_tokens')
    tokens.render(ctx)
    local ns = vim.api.nvim_get_namespaces().opencode_context_tokens
    local labels = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      labels[mark[2]] = mark[4].virt_text[1][1]
    end
    assert.same({ [1] = '  ~5 tok', [2] = '  ~10 tok', [3] = '  ~20 tok', [4] = '  ~30 tok' }, labels)
    assert.same(transcript, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    contexts.select(contexts.new())
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    tokens.render(ctx)
    assert.equals(0, #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it('does not move hidden skill counts onto a message header', function()
    start()
    local ctx = contexts.current()
    local buf = vim.api.nvim_create_buf(false, true)
    store.set_raw('windows', { output_buf = buf })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'Header' })
    local part = { kind = 'text', text = '' }
    ctx.render_state:set_message({ id = 'u', session_id = 'parent', content = { part } }, 0, 0)
    ctx.render_state:set_part(part, 'u', 'u:content:1', 1, 0)
    require('opencode.ui.context_tokens').render(ctx)
    local ns = vim.api.nvim_get_namespaces().opencode_context_tokens
    assert.equals(0, #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it('opens a read-only inspector with category drill-down and sanitized captured previews', function()
    local captured = snapshot('parent')
    captured.snapshot.warnings = { 'Captured before later hooks and provider transformations; not proof of dispatch.' }
    values.parent = captured
    start()
    require('opencode.ui.context_breakdown').open()
    local win = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_win_get_buf(win)
    assert.is_false(vim.bo[buf].modifiable)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    assert.equals('Sessions', lines[1])
    assert.equals('> parent', lines[2])
    assert.equals('', lines[3])
    assert.equals('custom/any-model · build', lines[4])
    assert.equals('~5 tok known-content estimate', lines[6])
    assert.equals('', lines[7])
    assert.matches('▸ User content', lines[8], 1, true)
    local inspector_text = table.concat(lines, '\n')
    for _, removed in ipairs({
      'Assembled model input',
      'Characters / 4',
      'Percentages:',
      'Captured before later hooks',
    }) do
      assert.is_nil(inspector_text:find(removed, 1, true))
    end
    local category
    for i, line in ipairs(lines) do
      if line:find('User content', 1, true) then
        category = i
      end
    end
    assert.is_not_nil(category)
    vim.api.nvim_win_set_cursor(win, { category, 0 })
    vim.fn.maparg('<CR>', 'n', false, true).callback()
    vim.api.nvim_win_set_cursor(win, { category + 1, 0 })
    vim.fn.maparg('<CR>', 'n', false, true).callback()
    assert.is_true(vim.wait(200, function()
      return vim.api.nvim_get_current_win() ~= win
    end))
    local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
    assert.matches('captured text', text, 1, true)
    assert.matches('Capture: capture-1', text, 1, true)
    assert.is_nil(text:find('\27', 1, true))
    vim.fn.maparg('q', 'n', false, true).callback()
  end)

  it('does not attempt RPC or fabricate counts on V1', function()
    connection.protocol = 'v1'
    local called = false
    rpc.get = function()
      called = true
      return Promise.new():resolve(snapshot('parent'))
    end
    tree_release = service.watch_tree({ id = 'parent' }, function() end)
    assert.is_false(called)
    assert.equals('unavailable', service.get('parent').status)
    assert.is_nil(service.block_label('parent', 'u', 'text:0'))
  end)
end)
