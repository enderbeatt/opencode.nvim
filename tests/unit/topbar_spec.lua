local helpers = require('tests.helpers')
local state = require('opencode.state')
local store = require('opencode.state.store')
local config_file = require('opencode.config_file')
local topbar = require('opencode.ui.topbar')
local Promise = require('opencode.promise')
local stub = require('luassert.stub')
local throughput = require('opencode.services.throughput')
local config = require('opencode.config')

describe('topbar model metrics', function()
  local original_state
  local providers_stub
  local throughput_stub
  local display_tps

  before_each(function()
    original_state = vim.deepcopy(store.state())
    helpers.replay_setup()
    providers_stub = stub(config_file, 'get_opencode_providers')
    throughput_stub = stub(throughput, 'get')
    display_tps = config.ui.display_tps
    vim.wait(50, function()
      return false
    end)
  end)

  after_each(function()
    providers_stub:revert()
    throughput_stub:revert()
    config.ui.display_tps = display_tps
    topbar.close()
    if state.windows then
      require('opencode.ui.ui').close_windows(state.windows)
    end
    for key, value in pairs(original_state) do
      store.set_raw(key, value)
    end
  end)

  it('rerenders context percentage after the provider catalog loads', function()
    local providers = Promise.new()
    providers_stub.returns(providers)
    state.model.set_model('anthropic/claude')
    state.renderer.set_stats(100, 1.25)

    topbar.render()
    vim.wait(50, function()
      return false
    end)

    providers:resolve({
      providers = {
        {
          id = 'anthropic',
          models = { claude = { limit = { context = 1000 } } },
        },
      },
    })

    assert.is_true(vim.wait(1000, function()
      local winbar = vim.wo[state.windows.output_win].winbar or ''
      return winbar:find('10.0%%', 1, true) ~= nil
    end))
  end)

  it('shows the fallback title when the active session has no title', function()
    state.session.set_active({ id = 'new-session' })

    topbar.render()

    assert.is_true(vim.wait(1000, function()
      return vim.wo[state.windows.output_win].winbar == 'New session%='
    end))
  end)

  it('shows live and average rates alongside existing context and cost', function()
    store.set_raw('active_session', { id = 'parent', title = 'Session' })
    state.model.set_model('anthropic/claude')
    state.renderer.set_stats(24000, 0.03)
    throughput_stub.returns({ live = 42.2, average = 38.1 })
    topbar.render()
    local rendered = vim.wait(1000, function()
      local text = vim.wo[state.windows.output_win].winbar
      return text:find('~42 tok/s | AVG 38', 1, true) ~= nil
        and text:find('24', 1, true) ~= nil
        and text:find('$0.03', 1, true) ~= nil
    end)
    assert.is_true(rendered, vim.wo[state.windows.output_win].winbar)
    local text = vim.wo[state.windows.output_win].winbar
    assert.is_nil(text:find('TTFT', 1, true))
    throughput_stub.returns({ average = 38 })
    topbar.render()
    assert.is_true(vim.wait(1000, function()
      return vim.wo[state.windows.output_win].winbar:find('TPS — | AVG 38', 1, true) ~= nil
    end))
  end)

  it('keeps missing rates explicit and allows disabling the widget', function()
    store.set_raw('active_session', { id = 'parent', title = 'Session' })
    throughput_stub.returns({})
    topbar.render()
    assert.is_true(vim.wait(1000, function()
      return vim.wo[state.windows.output_win].winbar:find('TPS — | AVG —', 1, true) ~= nil
    end))
    config.ui.display_tps = false
    topbar.render()
    assert.is_true(vim.wait(1000, function()
      return vim.wo[state.windows.output_win].winbar == 'Session%='
    end))
  end)

  it('refreshes rates every second only while the top bar is open', function()
    store.set_raw('active_session', { id = 'parent', title = 'Session' })
    throughput_stub.returns({ live = 42 })
    topbar.setup()
    assert.is_true(vim.wait(1000, function()
      return vim.wo[state.windows.output_win].winbar:find('~42 tok/s', 1, true) ~= nil
    end))
    throughput_stub.returns({ average = 38 })
    assert.is_true(vim.wait(2000, function()
      return vim.wo[state.windows.output_win].winbar:find('TPS — | AVG 38', 1, true) ~= nil
    end))
    topbar.close()
    local calls = #throughput_stub.calls
    vim.wait(1100, function()
      return false
    end)
    assert.equals(calls, #throughput_stub.calls)
  end)
end)
