local directory = require('opencode.services.session_directory')
local state = require('opencode.state')
local config = require('opencode.config')
local runtime = require('opencode.services.session_runtime')
local persistence = require('opencode.services.session_tab_persistence')
local config_file = require('opencode.config_file')
local Promise = require('opencode.promise')
local stub = require('luassert.stub')
local support = require('tests.unit.services_spec_support')

describe('default session directory resolution', function()
  local base, source, plane, other, cwd, original, original_enabled, original_lock, group
  local stubs, connection, calls, resolutions

  local function replace(object, key, fn)
    local item = stub(object, key, fn)
    table.insert(stubs, item)
    return item
  end

  local function resolver(fn)
    vim.api.nvim_clear_autocmds({ group = group })
    vim.api.nvim_create_autocmd('User', {
      group = group,
      pattern = 'OpencodeResolveDirectory',
      callback = fn,
    })
  end

  local function route()
    resolver(function(ev)
      resolutions = resolutions + 1
      ev.data.set_directory(vim.startswith(ev.data.directory, source .. '/') and plane or ev.data.directory)
    end)
  end

  before_each(function()
    original = vim.deepcopy(state.store.state())
    original_enabled = config.ui.restore_tabs_on_startup
    original_lock = config.lock_session_to_directory
    config.ui.restore_tabs_on_startup = false
    config.lock_session_to_directory = false
    base = vim.fn.tempname()
    source, plane, other = base .. '/source', base .. '/plane', base .. '/other'
    for _, path in ipairs({ source .. '/a', source .. '/b', plane, other }) do
      vim.fn.mkdir(path, 'p')
    end
    cwd = source .. '/a'
    stubs, calls, resolutions = {}, {}, 0
    group = vim.api.nvim_create_augroup('OpencodeDirectorySpec', { clear = true })
    replace(vim.fn, 'getcwd', function()
      return cwd
    end)
    replace(vim.fn, 'stdpath', function()
      return base
    end)
    state.session_tabs.reset()
    state.session.clear_active()
    state.context.set_current_cwd(cwd)
    state.ui.set_windows(nil)
    state.session.set_locked(nil)
    connection = support.mock_connection()
    replace(require('opencode.server_job'), 'ensure_server', function()
      return Promise.new():resolve(connection)
    end)
    connection.operations.get_current_project = function(_, location)
      table.insert(calls, { kind = 'project', directory = location.directory })
      return Promise.new():resolve({ id = 'global' })
    end
    connection.operations.list_sessions_project = function(_, location)
      table.insert(calls, { kind = 'list', directory = location.directory })
      return Promise.new():resolve({})
    end
    connection.operations.create_session = function(_, location, input)
      table.insert(calls, { kind = 'create', directory = location.directory })
      return Promise.new():resolve({
        id = input.title or ('new-' .. #calls),
        title = input.title or 'New session',
        location = location,
        time = { updated = 1 },
      })
    end
    connection.operations.list_primary_agents = function(_, location)
      table.insert(calls, { kind = 'agents', directory = location.directory })
      return Promise.new():resolve({ 'build' })
    end
    connection.operations.get_config = function(_, location)
      table.insert(calls, { kind = 'config', directory = location.directory })
      return Promise.new():resolve({ model = 'fixture/model' })
    end
    replace(require('opencode.context'), 'load', function() end)
    replace(require('opencode.ui.ui'), 'prepare_windows', function()
      return true
    end)
    replace(require('opencode.ui.ui'), 'is_output_empty', function()
      return true
    end)
    persistence.setup()
  end)

  after_each(function()
    persistence.setup()
    state.session_tabs.reset()
    vim.api.nvim_del_augroup_by_id(group)
    for i = #stubs, 1, -1 do
      stubs[i]:revert()
    end
    config.ui.restore_tabs_on_startup = original_enabled
    config.lock_session_to_directory = original_lock
    for key in pairs(state.store.state()) do
      state.store.set_raw(key, nil)
    end
    for key, value in pairs(original) do
      state.store.set_raw(key, value)
    end
    vim.fn.delete(base, 'rf')
  end)

  it('preserves defaults with no resolver', function()
    assert.equals(cwd, directory.resolve())
    assert.equals(cwd, directory.current().directory)
  end)

  it('resolves once per editor directory without changing editor cwd', function()
    route()
    local editor = cwd
    assert.equals(plane, directory.resolve())
    assert.equals(plane, directory.current().directory)
    assert.equals(1, resolutions)
    assert.equals(editor, vim.fn.getcwd())
    cwd = source .. '/b'
    assert.equals(plane, directory.resolve())
    assert.equals(2, resolutions)
    cwd = other
    assert.equals(other, directory.resolve())
  end)

  it('normalizes relative overrides against the captured editor directory', function()
    resolver(function(ev)
      ev.data.set_directory('../../plane/.')
    end)
    assert.equals(plane, directory.resolve())
  end)

  it('invalidates a cached result when the handler is replaced', function()
    route()
    assert.equals(plane, directory.resolve())
    resolver(function(ev)
      ev.data.set_directory(other)
    end)
    assert.equals(other, directory.resolve())
  end)

  it('rejects more than one resolver before executing either', function()
    route()
    vim.api.nvim_create_autocmd('User', {
      group = group,
      pattern = 'OpencodeResolveDirectory',
      callback = function() end,
    })
    assert.is_false(pcall(directory.resolve))
    assert.equals(0, resolutions)
  end)

  it('requires explicit completion rather than mutation of copied event data', function()
    resolver(function(ev)
      ev.data.directory = plane
    end)
    assert.is_false(pcall(directory.resolve))
  end)

  it('rejects an autocmd exception instead of falling back to the source directory', function()
    resolver(function()
      error('fixture resolver failure')
    end)
    assert.is_false(pcall(directory.resolve))
    assert.equals(cwd, state.current_cwd)
    assert.equals(0, #calls)
  end)

  it('rejects duplicate completion, invalid paths and missing directories', function()
    resolver(function(ev)
      ev.data.set_directory(plane)
      ev.data.set_directory(other)
    end)
    assert.is_false(pcall(directory.resolve))
    for _, path in ipairs({ '', 42, plane .. '/missing' }) do
      resolver(function(ev)
        ev.data.set_directory(path)
      end)
      assert.is_false(pcall(directory.resolve))
    end
  end)

  it('closes the setter after the synchronous resolution', function()
    local setter
    resolver(function(ev)
      setter = ev.data.set_directory
      setter(plane)
    end)
    assert.equals(plane, directory.resolve())
    assert.is_false(pcall(setter, other))
    assert.equals(plane, directory.resolve())
  end)

  it('routes config and agent queries even before the panel opens', function()
    route()
    config_file.get_opencode_config():wait()
    config_file.get_opencode_agents():wait()
    assert.equals(2, #calls)
    for _, call in ipairs(calls) do
      assert.equals(plane, call.directory)
    end
    assert.equals(1, resolutions)
  end)

  it('invalidates cached config when the resolved location changes on the same server', function()
    route()
    config_file.get_opencode_config():wait()
    cwd = other
    config_file.get_opencode_config():wait()
    assert.same({ { kind = 'config', directory = plane }, { kind = 'config', directory = other } }, calls)
  end)

  for _, persistent in ipairs({ false, true }) do
    it('opens a routed draft and materializes it in the plane, persistence: ' .. tostring(persistent), function()
      route()
      config.ui.restore_tabs_on_startup = persistent
      runtime.open({ new_session = true }):wait()
      assert.is_nil(state.active_session)
      assert.equals(plane, state.current_cwd)
      local lease = runtime.ensure_session():wait()
      assert.is_not_nil(lease)
      assert.equals(plane, lease.session.location.directory)
      lease.release()
      for _, call in ipairs(calls) do
        assert.equals(plane, call.directory)
      end
      assert.equals(1, resolutions)
    end)
  end

  it('routes named creation, detached sessions and named and unnamed tabs', function()
    route()
    assert.equals(plane, runtime.create_new_session('named'):wait().location.directory)
    assert.equals(plane, runtime.create_detached_session('detached'):wait().session.location.directory)
    runtime.open_session_tab('tab'):wait()
    assert.equals(plane, state.active_session.location.directory)
    runtime.open_session_tab():wait()
    assert.is_nil(state.active_session)
    assert.equals(plane, state.current_cwd)
    for _, call in ipairs(calls) do
      assert.equals(plane, call.directory)
    end
  end)

  for _, persistent in ipairs({ false, true }) do
    it('keeps one group inside the source and follows outside it, persistence: ' .. tostring(persistent), function()
      route()
      config.ui.restore_tabs_on_startup = persistent
      runtime.open({ new_session = true }):wait()
      local lease = runtime.ensure_session():wait()
      local id, tab = lease.session.id, state.session_tabs.current()
      lease.release()
      cwd = source .. '/b'
      runtime.handle_directory_change(cwd):wait()
      assert.equals(id, state.active_session.id)
      assert.equals(tab, state.session_tabs.current())
      assert.equals(plane, state.current_cwd)
      cwd = other
      runtime.handle_directory_change(cwd):wait()
      assert.equals(other, state.current_cwd)
      assert.is_true(not state.active_session or state.active_session.id ~= id)
      cwd = source .. '/a'
      runtime.handle_directory_change(cwd):wait()
      assert.equals(plane, state.current_cwd)
      if persistent then
        assert.equals(id, state.active_session.id)
        assert.equals(tab, state.session_tabs.current())
      end
    end)
  end

  it('preserves an explicitly requested directory without resolving defaults', function()
    resolver(function()
      error('Explicit directory selection must bypass the default resolver')
    end)
    runtime.open_session({ directory = source .. '/a', new = true, title = 'explicit' }):wait()
    assert.equals(cwd, state.current_cwd)
    assert.equals(cwd, directory.current().directory)
  end)

  local function open_old_binding()
    runtime.open_session({ directory = source .. '/b', new = true, title = 'old' }):wait()
    state.model.clear()
    calls = {}
    assert.equals(source .. '/b', state.session_tabs.current().bound_directory)
  end

  local function assert_plane_requests()
    assert.is_true(#calls > 0)
    for _, call in ipairs(calls) do
      assert.equals(plane, call.directory, call.kind)
    end
  end

  for _, persistent in ipairs({ false, true }) do
    for _, locked in ipairs({ false, true }) do
      it('replaces a bound session using editor cwd, persistence/lock: ' .. tostring(persistent) .. '/' .. tostring(locked), function()
        route()
        config.ui.restore_tabs_on_startup = persistent
        open_old_binding()
        runtime.set_session_lock(locked)
        runtime.open({ new_session = true }):wait()
        assert.is_nil(state.active_session)
        assert.is_nil(state.session_tabs.current().bound_directory)
        assert.equals(plane, state.current_cwd)
        local lease = runtime.ensure_session():wait()
        assert.equals(plane, lease.session.location.directory)
        lease.release()
        assert_plane_requests()
      end)
    end
  end

  for _, title in ipairs({ false, 'fresh' }) do
    it('does not inherit the old binding in a new tab, named: ' .. tostring(title ~= false), function()
      route()
      open_old_binding()
      local old = state.session_tabs.current()
      runtime.open_session_tab(title or nil):wait()
      local fresh = state.session_tabs.current()
      assert.is_not_equal(old.id, fresh.id)
      assert.is_nil(fresh.bound_directory)
      assert.equals(plane, state.current_cwd)
      if not title then
        local lease = runtime.ensure_session():wait()
        assert.equals(plane, lease.session.location.directory)
        lease.release()
      else
        assert.equals(plane, state.active_session.location.directory)
      end
      assert.equals(source .. '/b', old.bound_directory)
      assert.equals(source .. '/b', old.active_session.location.directory)
      assert_plane_requests()
    end)
  end

  it('resolves unactivated and detached creation independently of the bound active session', function()
    route()
    open_old_binding()
    local old = state.active_session
    assert.equals(plane, runtime.create_new_session('fresh'):wait().location.directory)
    assert.equals(plane, runtime.create_detached_session('detached'):wait().session.location.directory)
    assert.equals(old, state.active_session)
    assert.equals(source .. '/b', directory.current().directory)
    assert_plane_requests()
  end)

  it('replaces an old binding through the named new-input action', function()
    route()
    open_old_binding()
    require('opencode.commands.handlers.session').actions.open_input_new_session_with_title('fresh'):wait()
    assert.equals('fresh', state.active_session.id)
    assert.equals(plane, state.active_session.location.directory)
    assert.equals(plane, state.current_cwd)
    assert.is_nil(state.session_tabs.current().bound_directory)
    assert_plane_requests()
  end)

  it('scopes catalog fallback to the fresh target while keeping the resumed session bound', function()
    route()
    open_old_binding()
    state.model.set_mode('build')
    state.model.set_model(nil)
    connection.operations.get_config = function(_, location)
      table.insert(calls, { kind = 'config', directory = location.directory })
      return Promise.new():resolve({})
    end
    connection.operations.get_model_catalog = function(_, location)
      table.insert(calls, { kind = 'models', directory = location.directory })
      return Promise.new():resolve({ default = { fixture = 'model' } })
    end
    runtime.create_new_session('fresh'):wait()
    assert.equals(source .. '/b', directory.current().directory)
    assert_plane_requests()
  end)

  it('uses ordinary editor cwd for fresh creation outside the redirected source', function()
    route()
    open_old_binding()
    cwd = other
    assert.equals(other, runtime.create_new_session('fresh'):wait().location.directory)
    for _, call in ipairs(calls) do
      assert.equals(other, call.directory)
    end
  end)

  it('does not replace an intentional draft with a saved bound session in the plane group', function()
    route()
    config.ui.restore_tabs_on_startup = true
    runtime.open({ new_session = true }):wait()
    runtime.switch_session({ id = 'old', location = { directory = source .. '/b' } }):wait()
    assert.is_true(persistence.save())
    state.session_tabs.reset()
    state.session.clear_active()
    state.context.set_current_cwd(cwd)
    persistence.setup()
    connection.operations.get_session = function(_, id, location)
      return Promise.new():resolve({ id = id, location = location })
    end
    runtime.open_session_tab():wait()
    assert.is_nil(state.active_session)
    assert.is_nil(state.session_tabs.current().bound_directory)
    assert.equals(plane, state.current_cwd)
    local lease = runtime.ensure_session():wait()
    assert.equals(plane, lease.session.location.directory)
    lease.release()
  end)

  it('preserves explicitly selected old sessions', function()
    resolver(function()
      error('Explicit session selection must bypass the default resolver')
    end)
    runtime.switch_session({ id = 'old', location = { directory = source .. '/a' } }):wait()
    runtime.check_cwd()
    assert.equals('old', state.active_session.id)
    assert.equals(cwd, directory.current().directory)
    assert.equals(cwd, state.session_tabs.current().bound_directory)
  end)

  it('opens an explicitly selected old session in a bound tab', function()
    resolver(function()
      error('Explicit tab selection must bypass the default resolver')
    end)
    connection.operations.get_session = function(_, id)
      return Promise.new():resolve({ id = id, location = { directory = source .. '/a' } })
    end
    runtime.open_session_in_tab_by_id('old'):wait()
    assert.equals('old', state.active_session.id)
    assert.equals(cwd, state.session_tabs.current().bound_directory)
  end)

  it('restores plane history rather than the old source group after restart', function()
    route()
    config.ui.restore_tabs_on_startup = true
    runtime.open({ new_session = true }):wait()
    local lease = runtime.ensure_session():wait()
    local id = lease.session.id
    lease.release()
    assert.is_true(persistence.save())
    state.session_tabs.reset()
    state.session.clear_active()
    state.context.set_current_cwd(source .. '/a')
    persistence.setup()
    cwd = source .. '/b'
    connection.operations.get_session = function(_, session_id, location)
      assert.equals(plane, location.directory)
      return Promise.new():resolve({ id = session_id, location = location, time = { updated = 1 } })
    end
    runtime.open():wait()
    assert.equals(id, state.active_session.id)
    assert.equals(plane, state.current_cwd)
  end)

  it('does not activate a stale group after editor cwd changes during lookup', function()
    route()
    config.ui.restore_tabs_on_startup = true
    local pending = Promise.new()
    connection.operations.get_current_project = function()
      return pending
    end
    local opening = runtime.open()
    cwd = other
    pending:resolve({ id = 'global' })
    assert.is_false(pcall(function()
      opening:wait()
    end))
    assert.is_false(persistence.is_initialized())
    assert.is_nil(state.active_session)
  end)

  it('rejects creation if the editor moves while resolving the model', function()
    route()
    local pending = Promise.new()
    replace(require('opencode.services.agent_model'), 'resolve_session_selection', function()
      return pending
    end)
    local creating = runtime.create_new_session('stale')
    cwd = other
    pending:resolve({ mode = 'build' })
    assert.is_false(pcall(function()
      creating:wait()
    end))
    for _, call in ipairs(calls) do
      assert.is_not_equal('create', call.kind)
    end
  end)

  it('retries a pending restore when two editor directories share the same target', function()
    route()
    config.ui.restore_tabs_on_startup = true
    local pending = {}
    connection.operations.get_current_project = function(_, location)
      assert.equals(plane, location.directory)
      local request = Promise.new()
      table.insert(pending, request)
      return request
    end
    local first = runtime.open()
    cwd = source .. '/b'
    local second = runtime.handle_directory_change(cwd)
    assert.equals(2, #pending)
    pending[2]:resolve({ id = 'global' })
    second:wait()
    pending[1]:resolve({ id = 'global' })
    assert.is_false(pcall(function()
      first:wait()
    end))
    assert.is_true(persistence.is_initialized())
    assert.equals(plane, state.current_cwd)
  end)

  it('discards its unactivated session if the editor moves during creation', function()
    route()
    local pending = Promise.new()
    local started = false
    connection.operations.create_session = function()
      started = true
      return pending
    end
    local deleted
    connection.operations.delete_session = function(_, id, location)
      deleted = { id = id, directory = location.directory }
      return Promise.new():resolve(true)
    end
    local creating = runtime.create_new_session('stale')
    assert.is_true(vim.wait(1000, function()
      return started
    end))
    cwd = other
    pending:resolve({ id = 'stale', location = { directory = plane } })
    assert.is_false(pcall(function()
      creating:wait()
    end))
    assert.same({ id = 'stale', directory = plane }, deleted)
    assert.is_nil(state.active_session)
  end)
end)
