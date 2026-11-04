local throughput = require('opencode.services.throughput')
local store = require('opencode.state.store')
local tabs = require('opencode.state.session_tabs')
local events = require('opencode.protocols.v2.observation.events')

describe('session throughput', function()
  local saved, connection, clock, hrtime

  local function emit(kind, created, data, owner)
    data = vim.tbl_extend('force', { sessionID = 'parent', assistantMessageID = 'step-1' }, data or {})
    events.route(owner or connection, { type = kind, created = created, data = data })
  end

  local function begin(id)
    emit('session.step.started', 1000, { assistantMessageID = id or 'step-1' })
  end

  local function finish(created, output, reasoning, extra)
    emit('session.step.ended', created, vim.tbl_extend('force', {
      finish = 'stop',
      tokens = { output = output, reasoning = reasoning },
    }, extra or {}))
  end

  before_each(function()
    saved = vim.deepcopy(store.state())
    throughput.stop()
    tabs.reset()
    connection = {
      observations = {},
      protocol = 'v2',
      _observation_stream = {},
      is_ready = function()
        return true
      end,
    }
    store.set_raw('opencode_server', connection)
    tabs.create({ id = 'parent' })
    tabs.create({ id = 'second' })
    clock, hrtime = 10000, vim.uv.hrtime
    vim.uv.hrtime = function()
      return clock * 1e6
    end
    throughput.setup()
  end)

  after_each(function()
    throughput.stop()
    vim.uv.hrtime = hrtime
    tabs.reset()
    store.set_raw('opencode_server', nil)
    for key, value in pairs(saved) do
      store.set_raw(key, value)
    end
  end)

  it('estimates text and reasoning bytes without per-chunk rounding or server clock skew', function()
    begin()
    emit('session.text.delta', 2000, { delta = 'a' })
    emit('session.reasoning.delta', 2001, { delta = 'éé' })
    assert.equals(1, throughput.get('parent').live)
    assert.is_nil(throughput.get('parent').average)
    clock = clock + 1501
    assert.is_nil(throughput.get('parent').live)
  end)

  it('uses a five-second rolling window and never treats empty deltas as tokens', function()
    begin()
    emit('session.text.delta', 2000, { delta = string.rep('a', 50) })
    clock = clock + 3000
    emit('session.text.delta', 5000, { delta = string.rep('b', 50) })
    clock = clock + 3000
    emit('session.text.delta', 8000, { delta = string.rep('c', 50) })
    assert.near(20 / 3, throughput.get('parent').live, 0.001)
    clock = clock + 1501
    emit('session.text.delta', 9501, { delta = '' })
    assert.is_nil(throughput.get('parent').live)
  end)

  it('weights session averages by streaming duration and ignores duplicate completions', function()
    begin()
    emit('session.text.delta', 2000, { delta = 'hello' })
    finish(4000, 80, 20)
    assert.equals(50, throughput.get('parent').average)
    assert.is_nil(throughput.get('parent').live)
    finish(4000, 80, 20)
    begin('step-2')
    emit('session.reasoning.delta', 5000, { assistantMessageID = 'step-2', delta = 'thinking' })
    finish(9000, 100, 20, { assistantMessageID = 'step-2' })
    assert.near(220 / 6, throughput.get('parent').average, 0.001)
  end)

  it('stops live display for tools and excludes tool execution from the average', function()
    begin()
    emit('session.text.delta', 2000, { delta = string.rep('a', 50) })
    emit('session.tool.input.started', 3000)
    assert.is_nil(throughput.get('parent').live)
    emit('session.tool.called', 4000)
    finish(14000, 80, 20, { finish = 'tool-calls' })
    assert.equals(50, throughput.get('parent').average)
  end)

  it('measures tool-only steps from tool input and skips unmeasurable durations', function()
    begin()
    emit('session.tool.input.started', 2000)
    emit('session.tool.called', 4000)
    finish(14000, 80, 20, { finish = 'tool-calls' })
    assert.equals(50, throughput.get('parent').average)
    begin()
    emit('session.text.delta', 2000, { delta = 'hello' })
    finish(2000, 1000, 0)
    assert.equals(50, throughput.get('parent').average)
    begin()
    emit('session.tool.input.started', 2000)
    finish(14000, 1000, 0, { finish = 'tool-calls' })
    assert.equals(50, throughput.get('parent').average)
  end)

  it('isolates inactive sessions, ignores unopened children and rejects foreign connections', function()
    begin()
    emit('session.text.delta', 2000, { delta = string.rep('a', 50) })
    assert.equals(10, throughput.get('parent').live)
    assert.same({}, throughput.get('second'))
    emit('session.step.started', 1000, { sessionID = 'second' })
    emit('session.text.delta', 2000, { sessionID = 'second', delta = string.rep('a', 100) })
    assert.equals(20, throughput.get('second').live)
    emit('session.step.started', 1000, { sessionID = 'child' })
    emit('session.text.delta', 2000, { sessionID = 'child', delta = 'hello' })
    assert.same({}, throughput.get('child'))
    emit('session.execution.failed', 3000, {}, { observations = {} })
    assert.equals(10, throughput.get('parent').live)
  end)

  it('discards partial steps on stream recovery but keeps completed averages', function()
    begin()
    emit('session.text.delta', 2000, { delta = 'hello' })
    finish(4000, 80, 20)
    begin()
    emit('session.text.delta', 2000, { delta = 'hello' })
    connection._observation_stream = nil
    assert.is_nil(throughput.get('parent').live)
    connection._observation_stream = {}
    finish(10000, 1000, 0)
    assert.equals(50, throughput.get('parent').average)
    assert.is_nil(throughput.get('parent').live)
  end)

  it('clears live measurements on failure, interruption and completion', function()
    for _, kind in ipairs({
      'session.step.failed',
      'session.execution.succeeded',
      'session.execution.failed',
      'session.execution.interrupted',
    }) do
      begin()
      emit('session.text.delta', 2000, { delta = 'hello' })
      emit(kind, 3000)
      assert.same({}, throughput.get('parent'))
    end
  end)

  it('ignores malformed telemetry, missing starts and unavailable token counts', function()
    emit('session.text.delta', 2000, { delta = 'hello' })
    finish(3000, 100, 0)
    assert.same({}, throughput.get('parent'))
    begin()
    emit('session.text.delta', 2000, { delta = 'hello' })
    finish(3000, nil, nil)
    assert.is_nil(throughput.get('parent').average)
    emit('session.text.delta', 2500, { delta = 123 })
    assert.equals(1, throughput.get('parent').live)
  end)

  it('prunes closed sessions, resets replaced connections and hides unsupported protocols', function()
    begin()
    emit('session.text.delta', 2000, { delta = 'hello' })
    finish(4000, 80, 20)
    tabs.remove(tabs.owner_of('parent'))
    tabs.create({ id = 'parent' })
    assert.same({}, throughput.get('parent'))
    begin()
    emit('session.text.delta', 2000, { delta = 'hello' })
    finish(4000, 80, 20)
    store.set('opencode_server', vim.tbl_extend('force', connection, { _observation_stream = {} }))
    assert.same({}, throughput.get('parent'))
    store.set_raw('opencode_server', { protocol = 'v1' })
    assert.is_nil(throughput.get('parent'))
    throughput.stop()
    throughput.stop()
  end)
end)
