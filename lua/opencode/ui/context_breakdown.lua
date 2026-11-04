local config = require('opencode.config')
local state = require('opencode.state')
local service = require('opencode.services.context_breakdown')
local contexts = require('opencode.ui.renderer.ctx')
local tokens = require('opencode.ui.context_tokens')
local flush = require('opencode.ui.renderer.flush')

local M = {}

---@class OpencodeContextInspector
---@field buf integer
---@field win integer
---@field root string
---@field selected string
---@field expanded table<string, boolean>
---@field rows table<integer, {session_id?: string, category_id?: string, leaf?: OpencodeContextLeaf}>
---@field preview_win? integer
---@field preview_revision integer
---@field preview_capture? string

---@type OpencodeContextInspector?
local inspector
---@type (fun())?
local release
local watched_id, watched_connection
local signatures = {}

---@param text string
---@return string
local function clean(text)
  return (
    text
      :gsub('\27%][^\7\27]*\7', '')
      :gsub('\27%][^\27]*\27\\', '')
      :gsub('\27%[[0-?]*[ -/]*[@-~]', '')
      :gsub('[%z\1-\8\11\12\14-\31\127]', '')
  )
end

---@param text string
---@return string
local function single_line(text)
  return (clean(text):gsub('[\r\n]', ' '))
end

local function close()
  local view = inspector
  inspector = nil
  if not view then
    return
  end
  if view.preview_win and vim.api.nvim_win_is_valid(view.preview_win) then
    vim.api.nvim_win_close(view.preview_win, true)
  end
  if vim.api.nvim_win_is_valid(view.win) then
    vim.api.nvim_win_close(view.win, true)
  end
end

---@param value OpencodeContextTotals
---@param total integer
---@return string
local function amount(value, total)
  local ratio = total > 0 and string.format('  %5.1f%%', 100 * value.knownTokens / total) or ''
  return string.format(
    '~%d tok%s%s',
    value.knownTokens,
    ratio,
    value.unmeasured > 0 and string.format(' + %d unmeasured', value.unmeasured) or ''
  )
end

local function render()
  local view = inspector
  if not view or not vim.api.nvim_win_is_valid(view.win) then
    return
  end
  local lines = { 'Sessions' }
  view.rows = {}
  for _, item in ipairs(service.tree(view.root)) do
    local id = item.session.id
    lines[#lines + 1] = string.rep('  ', item.depth)
      .. (id == view.selected and '> ' or '  ')
      .. single_line(item.session.title or id)
    view.rows[#lines] = { session_id = id }
  end
  lines[#lines + 1] = ''
  local result = service.get(view.selected)
  local snapshot = result.snapshot
  if view.preview_capture and (not snapshot or snapshot.captureID ~= view.preview_capture) then
    if view.preview_win and vim.api.nvim_win_is_valid(view.preview_win) then
      vim.api.nvim_win_close(view.preview_win, true)
    end
    view.preview_capture = nil
  end
  if snapshot then
    lines[#lines + 1] = single_line(snapshot.model.providerID .. '/' .. snapshot.model.id .. ' · ' .. snapshot.agent)
    lines[#lines + 1] = os.date('%Y-%m-%d %H:%M:%S', math.floor(snapshot.capturedAt / 1000))
    lines[#lines + 1] = amount(snapshot.totals, 0) .. ' known-content estimate'
    if result.stale then
      lines[#lines + 1] = 'Session changed since capture; this is the previous assembled input.'
    end
    lines[#lines + 1] = ''
    for _, category in ipairs(snapshot.categories) do
      local expanded = view.expanded[category.id]
      lines[#lines + 1] = (expanded and '▾ ' or '▸ ')
        .. category.label
        .. '  '
        .. amount(category.totals, snapshot.totals.knownTokens)
      view.rows[#lines] = { category_id = category.id }
      if expanded then
        local leaves = vim.list_extend({}, category.leaves)
        table.sort(leaves, function(a, b)
          local at, bt = a.measurement.tokens or 0, b.measurement.tokens or 0
          return at > bt or (at == bt and a.id < b.id)
        end)
        for _, leaf in ipairs(leaves) do
          local measurement = leaf.measurement
          local count = measurement.kind == 'estimated' and string.format('~%d tok', measurement.tokens)
            or 'tokens unknown'
          lines[#lines + 1] = '    ' .. single_line(leaf.label) .. '  ' .. count
          view.rows[#lines] = { leaf = leaf }
        end
      end
    end
  else
    lines[#lines + 1] = single_line(
      result.reason
        or (result.status == 'not-captured' and 'Not captured: wait for a normal agent request.' or result.status)
    )
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = 'Enter: expand/preview · r: refresh · g: jump to loaded source · q/Esc: close'
  vim.bo[view.buf].modifiable = true
  vim.api.nvim_buf_set_lines(view.buf, 0, -1, false, lines)
  vim.bo[view.buf].modifiable = false
end

local function changed()
  local ctx = contexts.current()
  tokens.render(ctx)
  local dirty = false
  for _, item in ipairs(state.active_session and service.tree(state.active_session.id) or {}) do
    local result = service.get(item.session.id)
    local signature = result.snapshot and (result.snapshot.captureID .. tostring(result.stale)) or result.status
    if signatures[item.session.id] ~= signature then
      signatures[item.session.id] = signature
      dirty = true
    end
  end
  if dirty then
    for id, rendered in pairs(ctx.render_state._parts) do
      if rendered.part.child_session then
        flush.mark_part_dirty(id, rendered.message_id, ctx)
      end
    end
  end
  render()
end

local function update_session()
  local session, connection = state.active_session, state.opencode_server
  local id = session and session.id
  if id == watched_id and connection == watched_connection then
    return
  end
  if release then
    release()
    release = nil
  end
  watched_id, watched_connection = id, connection
  signatures = {}
  if inspector then
    close()
  end
  if session and config.context_breakdown.enabled then
    release = service.watch_tree(session, changed)
  end
  changed()
end

local function activate()
  local view = inspector
  if not view then
    return
  end
  local row = view.rows[vim.api.nvim_win_get_cursor(view.win)[1]]
  if not row then
    return
  end
  if row.session_id then
    view.selected = row.session_id
    view.preview_revision = view.preview_revision + 1
    view.preview_capture = nil
    if view.preview_win and vim.api.nvim_win_is_valid(view.preview_win) then
      vim.api.nvim_win_close(view.preview_win, true)
    end
    service.refresh(view.selected)
    render()
  elseif row.category_id then
    view.expanded[row.category_id] = not view.expanded[row.category_id]
    render()
  elseif row.leaf then
    local snapshot = service.get(view.selected).snapshot
    if not snapshot then
      return
    end
    view.preview_revision = view.preview_revision + 1
    local revision = view.preview_revision
    service
      .preview(view.selected, snapshot.captureID, row.leaf.id)
      :and_then(function(result)
        if inspector ~= view or revision ~= view.preview_revision then
          return
        end
        local current = service.get(view.selected).snapshot
        if not current or current.captureID ~= snapshot.captureID then
          return
        end
        if result.status ~= 'preview' then
          service.refresh(view.selected)
          return
        end
        ---@cast result {status: 'preview', text: string, source: OpencodeContextSource}
        if view.preview_win and vim.api.nvim_win_is_valid(view.preview_win) then
          vim.api.nvim_win_close(view.preview_win, true)
        end
        local buf = vim.api.nvim_create_buf(false, true)
        local lines = { 'Source: ' .. clean(vim.json.encode(result.source)), 'Capture: ' .. snapshot.captureID, '' }
        vim.list_extend(lines, vim.split(clean(result.text), '\n', { plain = true }))
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.bo[buf].modifiable = false
        vim.bo[buf].bufhidden = 'wipe'
        view.preview_win = vim.api.nvim_open_win(buf, true, {
          relative = 'editor',
          style = 'minimal',
          border = 'rounded',
          width = math.max(1, math.min(100, vim.o.columns - 6)),
          height = math.max(1, math.min(30, vim.o.lines - 6)),
          row = 2,
          col = 3,
          title = ' Captured context preview ',
        })
        view.preview_capture = snapshot.captureID
        for _, key in ipairs({ 'q', '<Esc>' }) do
          vim.keymap.set('n', key, function()
            if view.preview_win and vim.api.nvim_win_is_valid(view.preview_win) then
              vim.api.nvim_win_close(view.preview_win, true)
            end
          end, { buffer = buf, nowait = true })
        end
      end)
      :catch(function()
        if inspector == view then
          vim.notify('Context preview unavailable', vim.log.levels.WARN)
        end
      end)
  end
end

local function jump()
  local view = inspector
  if not view or not state.active_session or view.selected ~= state.active_session.id then
    return
  end
  local row = view.rows[vim.api.nvim_win_get_cursor(view.win)[1]]
  local source = row and row.leaf and row.leaf.source
  if not source or source.kind ~= 'message' then
    return
  end
  ---@cast source {kind: 'message', messageID: string, block: string}
  local rendered = contexts.current().render_state._messages[source.messageID]
  local win = state.windows and state.windows.output_win
  if rendered and rendered.line_start and win and vim.api.nvim_win_is_valid(win) then
    local line = rendered.line_start
    close()
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(win, { line, 0 })
  end
end

function M.open()
  if not config.context_breakdown.enabled then
    vim.notify('Enable context_breakdown.enabled to inspect captured context', vim.log.levels.WARN)
    return
  end
  update_session()
  if not state.active_session then
    vim.notify('Select an OpenCode session first', vim.log.levels.WARN)
    return
  end
  close()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    style = 'minimal',
    border = 'rounded',
    width = math.max(1, math.min(110, vim.o.columns - 4)),
    height = math.max(1, math.min(36, vim.o.lines - 6)),
    row = 1,
    col = 2,
    title = ' Context breakdown ',
  })
  inspector = {
    buf = buf,
    win = win,
    root = state.active_session.id,
    selected = state.active_session.id,
    expanded = {},
    rows = {},
    preview_revision = 0,
  }
  local view = inspector
  for _, key in ipairs({ 'q', '<Esc>' }) do
    vim.keymap.set('n', key, close, { buffer = buf, nowait = true })
  end
  vim.keymap.set('n', '<CR>', activate, { buffer = buf })
  vim.keymap.set('n', 'g', jump, { buffer = buf, nowait = true })
  vim.keymap.set('n', 'r', function()
    service.refresh(view.selected)
  end, { buffer = buf, nowait = true })
  service.refresh(inspector.selected)
  render()
end

function M.setup()
  if not config.context_breakdown.enabled then
    return
  end
  state.store.subscribe('active_session', update_session)
  state.store.subscribe('opencode_server', update_session)
  state.store.subscribe('active_session_tab', update_session)
  update_session()
end

function M.stop()
  state.store.unsubscribe('active_session', update_session)
  state.store.unsubscribe('opencode_server', update_session)
  state.store.unsubscribe('active_session_tab', update_session)
  if release then
    release()
    release = nil
  end
  watched_id, watched_connection = nil, nil
  close()
end

return M
