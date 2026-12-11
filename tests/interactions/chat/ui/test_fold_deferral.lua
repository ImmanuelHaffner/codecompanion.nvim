local h = require("tests.helpers")

local new_set = MiniTest.new_set
local child = MiniTest.new_child_neovim()

local T = new_set({
  hooks = {
    pre_case = function()
      h.child_start(child)
      child.lua([[
        h = require('tests.helpers')
        -- The test config ships tool folds disabled
        h.setup_plugin(vim.tbl_deep_extend('force', require('tests.config'), {
          interactions = { chat = { tools = { opts = { folds = { enabled = true } } } } },
        }))
        folds = require('codecompanion.interactions.chat.ui.folds')

        -- A buffer with enough lines to fold, displayed nowhere
        function _G.scratch()
          local bufnr = vim.api.nvim_create_buf(false, true)
          local lines = {}
          for i = 1, 12 do
            lines[i] = 'line ' .. i
          end
          vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
          return bufnr
        end

        function _G.display(bufnr)
          vim.cmd('tabnew')
          local winnr = vim.api.nvim_get_current_win()
          vim.api.nvim_win_set_buf(winnr, bufnr)
          return winnr
        end
      ]])
    end,
    post_once = child.stop,
  },
})

T["Folds"] = new_set()

T["Folds"]["a fold requested while the buffer has no window is deferred"] = function()
  local result = child.lua_get([[(function()
    local bufnr = _G.scratch()

    folds:create_tool_fold(bufnr, 1, 5, 'Tool output')
    local queued = folds.pending[bufnr] and folds.pending[bufnr][1]

    folds:setup(_G.display(bufnr))

    return {
      queued = queued,
      drained = folds.pending[bufnr] == nil,
      foldlevel = vim.fn.foldlevel(3),
      foldclosed = vim.fn.foldclosed(3),
    }
  end)()]])

  h.eq(5, result.queued)
  h.eq(true, result.drained)
  h.eq(1, result.foldlevel)
  h.eq(2, result.foldclosed)
end

T["Folds"]["a fold requested while the buffer is displayed is created at once"] = function()
  local result = child.lua_get([[(function()
    local bufnr = _G.scratch()
    folds:setup(_G.display(bufnr))

    folds:create_tool_fold(bufnr, 1, 5, 'Tool output')

    return {
      pending = folds.pending[bufnr] == nil,
      foldlevel = vim.fn.foldlevel(3),
      foldclosed = vim.fn.foldclosed(3),
    }
  end)()]])

  h.eq(true, result.pending)
  h.eq(1, result.foldlevel)
  h.eq(2, result.foldclosed)
end

T["Folds"]["a region requested repeatedly while hidden is queued once"] = function()
  local queued = child.lua_get([[(function()
    local bufnr = _G.scratch()
    for _ = 1, 3 do
      folds:create_tool_fold(bufnr, 1, 5, 'Tool output')
    end
    return vim.tbl_count(folds.pending[bufnr])
  end)()]])

  h.eq(1, queued)
end

T["Folds"]["cleanup drops deferred folds"] = function()
  local result = child.lua_get([[(function()
    local bufnr = _G.scratch()
    folds:create_tool_fold(bufnr, 1, 5, 'Tool output')
    local queued = folds.pending[bufnr] ~= nil

    folds:cleanup(bufnr)

    return { queued = queued, drained = folds.pending[bufnr] == nil }
  end)()]])

  h.eq(true, result.queued)
  h.eq(true, result.drained)
end

T["Folds"]["recreating a fold fires no ModeChanged for a user in Insert mode"] = function()
  local result = child.lua_get([[(function()
    local bufnr = _G.scratch()
    folds:setup(_G.display(bufnr))
    folds:create_tool_fold(bufnr, 1, 5, 'Tool output')

    -- Registered before entering Insert mode: Neovim tracks the last reported mode only while a
    -- ModeChanged autocmd exists, and would otherwise not see the flip back to Normal as a change
    local counting, changes = false, 0
    local au = vim.api.nvim_create_autocmd('ModeChanged', {
      callback = function()
        if counting then
          changes = changes + 1
        end
      end,
    })

    -- The tool finishes while the user types in another window
    local other = vim.api.nvim_create_buf(false, true)
    local float = vim.api.nvim_open_win(other, true, { relative = 'editor', row = 0, col = 0, width = 20, height = 1 })
    local mode
    vim.keymap.set('i', '<Plug>(recreate)', function()
      mode, counting = vim.api.nvim_get_mode().mode, true
      folds:recreate(bufnr, 1, 5, { type = 'tool', content = 'Tool output' })
      counting = false
    end, { buffer = other })
    vim.api.nvim_feedkeys(vim.keycode('i<Plug>(recreate)<Esc>'), 'mx', false)
    vim.api.nvim_del_autocmd(au)
    vim.api.nvim_win_close(float, true)

    local winnr = vim.fn.bufwinid(bufnr)
    return {
      mode = mode,
      changes = changes,
      foldclosed = vim.api.nvim_win_call(winnr, function()
        return vim.fn.foldclosed(3)
      end),
    }
  end)()]])

  h.eq("i", result.mode)
  h.eq(0, result.changes)
  h.eq(2, result.foldclosed)
end

T["Folds"]["a chat window set to another foldmethod gets its folds back where the text moved"] = function()
  local result = child.lua_get([[(function()
    local bufnr = _G.scratch()
    vim.bo[bufnr].filetype = 'codecompanion'
    local winnr = _G.display(bufnr)
    folds:setup(winnr)
    folds:create_tool_fold(bufnr, 1, 5, 'Tool output')
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { 'above', 'above' })

    -- As a DirChanged hook does when the chat window is entered
    vim.opt.foldmethod = 'marker'

    return { foldmethod = vim.wo[winnr].foldmethod, foldclosed = vim.fn.foldclosed(5) }
  end)()]])

  h.eq("manual", result.foldmethod)
  h.eq(4, result.foldclosed)
end

T["Folds"]["a chat window entered through a DirChanged hook that sets foldmethod keeps its folds"] = function()
  local result = child.lua_get([[(function()
    local bufnr = _G.scratch()
    vim.bo[bufnr].filetype = 'codecompanion'
    local code = vim.api.nvim_get_current_win()
    local winnr = _G.display(bufnr)
    folds:setup(winnr)
    folds:create_tool_fold(bufnr, 1, 5, 'Tool output')
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, 'p')
    vim.cmd('lcd ' .. vim.fn.fnameescape(dir))

    -- Set from inside another autocmd, so no OptionSet fires
    vim.api.nvim_create_autocmd('DirChanged', { callback = function() vim.opt.foldmethod = 'marker' end })
    vim.api.nvim_set_current_win(code)
    vim.api.nvim_set_current_win(winnr)

    return { foldmethod = vim.wo[winnr].foldmethod, foldclosed = vim.fn.foldclosed(3) }
  end)()]])

  h.eq("manual", result.foldmethod)
  h.eq(2, result.foldclosed)
end

T["Folds"]["a fold deleted before the foldmethod changes is NOT rebuilt"] = function()
  local foldlevel = child.lua_get([[(function()
    local bufnr = _G.scratch()
    vim.bo[bufnr].filetype = 'codecompanion'
    folds:setup(_G.display(bufnr))
    folds:create_tool_fold(bufnr, 1, 5, 'Tool output')
    folds:_delete(bufnr, 1)

    vim.opt.foldmethod = 'marker'

    return vim.fn.foldlevel(3)
  end)()]])

  h.eq(0, foldlevel)
end

return T
