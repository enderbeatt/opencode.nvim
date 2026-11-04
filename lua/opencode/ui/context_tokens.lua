local config = require('opencode.config')
local state = require('opencode.state')
local breakdown = require('opencode.services.context_breakdown')

local M = {}
local namespace = vim.api.nvim_create_namespace('opencode_context_tokens')

---@param ctx RendererCtx
function M.render(ctx)
  -- Renderer writes use the active window state; ctx.output_buf is only a rebind cache.
  local windows = state.windows
  local buf = windows and windows.output_buf
  if not ctx:is_active() or not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  local connection = state.opencode_server
  if
    not config.context_breakdown.enabled
    or not state.active_session
    or not connection
    or connection.protocol ~= 'v2'
  then
    return
  end
  local lines = vim.api.nvim_buf_line_count(buf)
  ---@type table<integer, string[]>
  local labels = {}
  for _, rendered in pairs(ctx.render_state._messages) do
    local message = rendered.message
    local ordinals = {}
    for i, part in ipairs(message.content) do
      local kind = part.kind == 'editor_context' and 'file' or part.kind
      local ordinal = ordinals[kind] or 0
      ordinals[kind] = ordinal + 1
      local block = kind == 'tool' and ('tool:' .. part.call_id) or (kind .. ':' .. ordinal)
      local label = breakdown.block_label(message.session_id or state.active_session.id, message.id, block)
      local part_id = part.id or string.format('%s:content:%d', message.id, i)
      local rendered_part = ctx.render_state._parts[part_id]
      local row = rendered_part and rendered_part.line_start
      -- Only painted content has a range; hidden attachments must not label a different block.
      if label and row and rendered_part.line_end >= row and row >= 0 and row < lines then
        labels[row] = labels[row] or {}
        labels[row][#labels[row] + 1] = label
      end
    end
  end
  for row, values in pairs(labels) do
    vim.api.nvim_buf_set_extmark(buf, namespace, row, 0, {
      virt_text = { { '  ' .. table.concat(values, ' · '), 'Comment' } },
      virt_text_pos = 'eol',
      priority = 90,
    })
  end
end

return M
