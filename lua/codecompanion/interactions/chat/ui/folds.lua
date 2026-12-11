local config = require("codecompanion.config")
local log = require("codecompanion.utils.log")

local api = vim.api

---@class CodeCompanion.Chat.UI.Folds
local Folds = {}

local CONSTANTS = {
  NS_FOLD_TOOLS = api.nvim_create_namespace("CodeCompanion-tool_fold_marks"),
  NS_FOLD_CONTEXT = api.nvim_create_namespace("CodeCompanion-context_fold_marks"),
  NS_FOLD_REASONING = api.nvim_create_namespace("CodeCompanion-reasoning_fold_marks"),
  NS_FOLD_RANGES = api.nvim_create_namespace("CodeCompanion-fold_ranges"), -- FORK(fold-restore)
}

-- FORK(fold-restore)
---Drop the range marks of the folds that start on `row`
---@param bufnr number
---@param row number (0-based)
local function clear_range_marks(bufnr, row)
  for _, mark in ipairs(api.nvim_buf_get_extmarks(bufnr, CONSTANTS.NS_FOLD_RANGES, { row, 0 }, { row, -1 }, {})) do
    api.nvim_buf_del_extmark(bufnr, CONSTANTS.NS_FOLD_RANGES, mark[1])
  end
end

---Rebuild the folds of a chat window that has left `manual`, whatever switched it
local function watch_foldmethod()
  local group = api.nvim_create_augroup("codecompanion.folds", { clear = true })
  local function restore_current()
    local winnr = api.nvim_get_current_win()
    if vim.wo[winnr].foldmethod ~= "manual" and vim.bo[api.nvim_win_get_buf(winnr)].filetype == "codecompanion" then
      Folds:_restore(winnr)
    end
  end
  local desc = "Rebuild the folds of a CodeCompanion chat window that left manual folding"
  api.nvim_create_autocmd(
    "OptionSet",
    { group = group, pattern = "foldmethod", desc = desc, callback = restore_current }
  )
  -- An option set from another autocmd, such as a project's DirChanged hook run on entering the window, fires no
  -- OptionSet, since autocmds do not nest
  api.nvim_create_autocmd({ "DirChanged", "WinEnter" }, { group = group, desc = desc, callback = restore_current })
end
-- /FORK(fold-restore)

-- Unified fold summaries storage
---@type table<number, table<number, { content: string, type: "tool"|"context"|"reasoning", heading?: string }>>
Folds.fold_summaries = {}

-- Folds requested while the buffer had no window, keyed by buffer and then by
-- start row, so a fold that gets recreated while hidden only queues once
---@type table<number, table<number, number>>
Folds.pending = {}

---@class CodeCompanion.Chat.UI.FoldConfig
---@field type "tool"|"context"|"reasoning"
---@field content string
---@field heading? string FORK(reasoning-fold-heading): a reasoning fold's heading text, when the fold covers it
---@field success_keywords? string[]
---@field failure_keywords? string[]

---Initialize fold settings for a buffer/window
---@param winnr number
function Folds:setup(winnr)
  if winnr and api.nvim_win_is_valid(winnr) then
    -- FORK(fold-restore): leaving `manual` deletes every fold, so a window that arrives with another method, as a
    -- new window inheriting the global value does, gets the chat's folds rebuilt rather than merely switched back
    watch_foldmethod()
    if vim.wo[winnr].foldmethod ~= "manual" then
      self:_restore(winnr)
    end
    -- /FORK(fold-restore)
    api.nvim_set_option_value(
      "foldtext",
      'v:lua.require("codecompanion.interactions.chat.ui.folds").fold_text()',
      { win = winnr }
    )
    self:_flush_pending(winnr)
  end
end

-- FORK(fold-restore)
---Return a chat window to manual folding and recreate every fold its range marks record
---@param winnr number
---@return nil
function Folds:_restore(winnr)
  local bufnr = api.nvim_win_get_buf(winnr)
  local marks = api.nvim_buf_get_extmarks(bufnr, CONSTANTS.NS_FOLD_RANGES, 0, -1, { details = true })
  -- The marks include the folds still pending, which are created here instead
  self.pending[bufnr] = nil

  api.nvim_win_call(winnr, function()
    vim.wo.foldmethod = "manual"
    -- Switching back keeps the folds the other method made, such as those of `{{{` markers in a reply
    vim.cmd("noautocmd normal! zE")
    for _, mark in ipairs(marks) do
      local start_row, details = mark[2], mark[4]
      if details.invalid or details.end_row <= start_row then
        api.nvim_buf_del_extmark(bufnr, CONSTANTS.NS_FOLD_RANGES, mark[1])
      else
        local ok, err = pcall(vim.cmd, string.format("%d,%dfold", start_row + 1, details.end_row + 1))
        if not ok then
          log:trace("[Folds] Failed to restore fold: %s", err)
        end
      end
    end
  end)
end
-- /FORK(fold-restore)

---Create the folds that were requested while the buffer was not displayed
---@param winnr number The window now displaying the buffer
---@return nil
function Folds:_flush_pending(winnr)
  local bufnr = api.nvim_win_get_buf(winnr)
  local pending = self.pending[bufnr]
  if not pending then
    return
  end
  self.pending[bufnr] = nil

  local line_count = api.nvim_buf_line_count(bufnr)
  api.nvim_win_call(winnr, function()
    for start_row, end_row in pairs(pending) do
      -- The buffer may have been cleared since, taking the range with it
      if end_row + 1 <= line_count then
        local ok, err = pcall(vim.cmd, string.format("%d,%dfold", start_row + 1, end_row + 1))
        if not ok then
          log:trace("[Folds] Failed to create deferred fold: %s", err)
        end
      end
    end
  end)
end

---Global method which Neovim calls to display folded text
---@return table|string
function Folds.fold_text()
  local bufnr = api.nvim_get_current_buf()

  if vim.bo[bufnr].filetype ~= "codecompanion" then
    return vim.fn.foldtext()
  end

  local folds = Folds.fold_summaries[bufnr]
  local fold_data = folds and folds[vim.v.foldstart - 1]
  if not fold_data then
    return vim.fn.foldtext()
  end

  -- FORK(mcphub-exec): a summary may render its own chunks, so extensions can show live state on the fold line.
  if fold_data.chunks then
    local ok, chunks = pcall(fold_data.chunks)
    if ok and type(chunks) == "table" then
      return chunks
    end
  end
  -- /FORK(mcphub-exec)

  return Folds._format_fold_text(fold_data.content, fold_data.type, { heading = fold_data.heading })
end

---Format fold text based on type
---@param content string
---@param fold_type "tool"|"context"|"reasoning"
---@param opts? table
---@return table[]
function Folds._format_fold_text(content, fold_type, opts)
  opts = opts or {}
  local chunks = {}
  local icons = config.display.chat.icons

  if fold_type == "tool" then
    local icon_conf = icons.tool_success or ""
    local icon_hl = "CodeCompanionChatToolSuccessIcon"
    local summary_hl = "CodeCompanionChatToolSuccess"
    local failure_words = config.interactions.chat.tools.opts.folds.failure_words or {}
    for _, word in ipairs(failure_words) do
      if content:lower():find(word) then
        icon_conf = icons.tool_failure or ""
        icon_hl = "CodeCompanionChatToolFailureIcon"
        summary_hl = "CodeCompanionChatToolFailure"
        break
      end
    end
    table.insert(chunks, { icon_conf, icon_hl })
    if not opts.show_icon_only then
      table.insert(chunks, { content, summary_hl })
    end
  elseif fold_type == "context" then
    local icon = icons.chat_context or ""
    table.insert(chunks, { icon, "CodeCompanionChatContextIcon" })
    if not opts.show_icon_only then
      table.insert(chunks, { content, "CodeCompanionChatContext" })
    end
  elseif fold_type == "reasoning" then
    -- FORK(reasoning-fold-heading)
    if opts.heading then
      return Folds._reasoning_heading_chunks(opts.heading, content)
    end
    -- /FORK(reasoning-fold-heading)
    table.insert(chunks, { content, "CodeCompanionChatFold" })
  end

  return chunks
end

-- FORK(reasoning-fold-heading)
---Fold text for a reasoning fold that covers its own heading. A closed fold hides the extmarks a markdown renderer
---put on the heading, so the heading is redrawn here as render-markdown.nvim draws an `h3`, after the configured style
---@param heading string The heading's text, without its marker
---@param summary string
---@return table[]
function Folds._reasoning_heading_chunks(heading, summary)
  local style = config.display.chat.reasoning_fold.heading
  local bg = style.background or nil

  ---@param group? string
  ---@return string|string[]
  local function hl(group)
    return bg and { group, bg } or group
  end

  local chunks = {}
  if style.icon and style.icon ~= "" then
    table.insert(chunks, { style.icon, style.foreground and hl(style.foreground) or bg })
  end
  table.insert(chunks, { heading, hl("@markup.heading.3.markdown") })
  table.insert(chunks, { summary, hl("CodeCompanionChatFold") })

  -- The rest of a fold line is filled with 'fillchars' in `Folded`, so extend the background to the window's edge
  -- explicitly, as the renderer's `hl_eol` would
  if bg then
    local used = 0
    for _, chunk in ipairs(chunks) do
      used = used + vim.fn.strdisplaywidth(chunk[1])
    end
    local info = vim.fn.getwininfo(api.nvim_get_current_win())[1]
    local fill = info and (info.width - info.textoff - used) or 0
    if fill > 0 then
      table.insert(chunks, { string.rep(" ", fill), bg })
    end
  end

  return chunks
end
-- /FORK(reasoning-fold-heading)

---Delete a fold exactly at the specified line, without affecting outer folds
---@param bufnr number
---@param line number  -- 0-based start line of the exact fold to remove
function Folds:_delete(bufnr, line)
  local ok, err = pcall(function()
    api.nvim_buf_call(bufnr, function()
      local lnum = line + 1

      -- FORK(fold-modechanged): run from Insert mode, as when a tool finishes while the user types in another
      -- window, every `:normal` flips the mode to Normal and back. Each flip fires ModeChanged, and listeners
      -- that redraw on it stalled the editor on long chats.
      local function normal(keys)
        vim.cmd("noautocmd normal! " .. keys)
      end
      -- /FORK(fold-modechanged)

      -- Ensure outer folds are open so we don't target a parent fold
      vim.fn.cursor(lnum, 1)
      normal("zv")

      -- If the target fold is open, close just that fold at its start
      if vim.fn.foldclosed(lnum) == -1 then
        normal("zc")
      end

      -- Now delete exactly one fold at this line (if present)
      if vim.fn.foldclosed(lnum) ~= -1 then
        normal("zd")
      end
      -- Keep our summaries in sync
      if Folds.fold_summaries[bufnr] then
        Folds.fold_summaries[bufnr][line] = nil
      end
      clear_range_marks(bufnr, line) -- FORK(fold-restore)
    end)
  end)
end

---Create a new fold
---@param bufnr number
---@param start_row number (0-based)
---@param end_row number (0-based)
---@param fold_config CodeCompanion.Chat.UI.FoldConfig
function Folds:_create(bufnr, start_row, end_row, fold_config)
  if start_row >= end_row then
    return
  end

  -- Store fold data with type information
  self.fold_summaries[bufnr] = self.fold_summaries[bufnr] or {}
  self.fold_summaries[bufnr][start_row] = {
    content = fold_config.content,
    type = fold_config.type,
    heading = fold_config.heading, -- FORK(reasoning-fold-heading)
  }

  -- Only add inline extmarks for tool/context. Reasoning gets no extmarks.
  local ns_to_use = nil
  if fold_config.type == "tool" then
    ns_to_use = CONSTANTS.NS_FOLD_TOOLS
  elseif fold_config.type == "context" then
    ns_to_use = CONSTANTS.NS_FOLD_CONTEXT
  end

  if ns_to_use then
    api.nvim_buf_set_extmark(bufnr, ns_to_use, start_row, 0, {
      virt_text = self._format_fold_text(fold_config.content or "", fold_config.type, { show_icon_only = true }),
      virt_text_pos = "inline",
      priority = 200,
    })
  end

  -- FORK(fold-restore): a range mark moves with the text, so the fold can be rebuilt where it now is
  clear_range_marks(bufnr, start_row)
  api.nvim_buf_set_extmark(bufnr, CONSTANTS.NS_FOLD_RANGES, start_row, 0, {
    end_row = end_row,
    end_col = 0,
    invalidate = true,
  })
  -- /FORK(fold-restore)

  -- Folds belong to a window. `nvim_buf_call` on a buffer that is displayed
  -- nowhere runs in a temporary window which is discarded immediately after, so
  -- the fold would be dropped without any error being raised
  local winnr = require("codecompanion.utils.ui").buf_get_win(bufnr)
  if not winnr then
    self.pending[bufnr] = self.pending[bufnr] or {}
    self.pending[bufnr][start_row] = end_row
    log:trace("[Folds] Deferred %s fold: buffer %d is not displayed", fold_config.type, bufnr)
    return
  end

  local ok, err = pcall(function()
    api.nvim_win_call(winnr, function()
      vim.cmd(string.format("%d,%dfold", start_row + 1, end_row + 1))
    end)
  end)
  if not ok then
    log:trace("[Folds] Failed to create %s fold: %s", fold_config.type, err)
  end
end

---Create a fold by deleting any existing folds in the range and recreating
---@param bufnr number
---@param start_row number (0-based)
---@param end_row number (0-based)
---@param fold_config CodeCompanion.Chat.UI.FoldConfig
function Folds:recreate(bufnr, start_row, end_row, fold_config)
  local cursor_pos
  api.nvim_buf_call(bufnr, function()
    cursor_pos = api.nvim_win_get_cursor(0)
  end)

  local ns = nil
  if fold_config.type == "tool" then
    ns = CONSTANTS.NS_FOLD_TOOLS
  elseif fold_config.type == "context" then
    ns = CONSTANTS.NS_FOLD_CONTEXT
  elseif fold_config.type == "reasoning" then
    ns = CONSTANTS.NS_FOLD_REASONING
  end
  if ns then
    api.nvim_buf_clear_namespace(bufnr, ns, start_row, end_row + 1)
  end

  self:_delete(bufnr, start_row)
  self:_create(bufnr, start_row, end_row, fold_config)

  api.nvim_buf_call(bufnr, function()
    api.nvim_win_set_cursor(0, cursor_pos)
  end)
end

---Create a tool fold (backward compatibility method)
---@param bufnr number
---@param start_row number (0-based)
---@param end_row number (0-based)
---@param foldtext string
function Folds:create_tool_fold(bufnr, start_row, end_row, foldtext)
  if not config.interactions.chat.tools.opts.folds.enabled then
    return
  end

  -- Don't fold single lines
  if start_row == end_row then
    -- Still add the extmark for visual indication
    api.nvim_buf_set_extmark(bufnr, CONSTANTS.NS_FOLD_TOOLS, start_row, 0, {
      virt_text = self._format_fold_text(foldtext, "tool", { show_icon_only = true }),
      virt_text_pos = "inline",
      priority = 200,
    })
    return
  end

  self:_create(bufnr, start_row, end_row, {
    type = "tool",
    content = foldtext,
  })
end

---Create a context fold (backward compatibility method)
---@param bufnr number
---@param start_row number (0-based)
---@param end_row number (0-based)
---@param summary_text string
function Folds:create_context_fold(bufnr, start_row, end_row, summary_text)
  if not config.display.chat.fold_context then
    return
  end

  self:recreate(bufnr, start_row, end_row, {
    type = "context",
    content = summary_text,
  })
end

---Fold the most recent reasoning section in the chat buffer
---@param chat CodeCompanion.Chat
---@param start_row number (0-based)
---@param end_row number (0-based)
---@return nil
function Folds:create_reasoning_fold(chat, start_row, end_row)
  if not config.display.chat.fold_reasoning then
    return
  end

  local summary_text = "  " .. config.display.chat.icons.chat_fold .. " ..."

  local bufnr = chat.bufnr
  local parser = chat.parsers and chat.parsers.markdown
  if not (bufnr and parser) then
    return
  end

  local ok, query = pcall(
    vim.treesitter.query.parse,
    "markdown",
    [[
    (section
      (atx_heading
        (atx_h3_marker)
        heading_content: (_) @block_name
      )
      (#eq? @block_name "Reasoning")
    ) @reasoning
  ]]
  )
  if not ok or not query then
    return
  end

  local tree = parser:parse({ start_row, end_row })[1]
  if not tree then
    return
  end
  local root = tree:root()

  local latest_node, latest_range = nil, -1
  for id, node in query:iter_captures(root, bufnr, start_row, end_row) do
    if query.captures[id] == "reasoning" then
      local range = node:range()
      if range >= latest_range then
        latest_node, latest_range = node, range
      end
    end
  end
  if not latest_node then
    return
  end

  local range, _, er = latest_node:range()
  local fold_start = range + 1
  local fold_end = math.max(fold_start, er - 1)

  -- FORK(reasoning-fold-heading): fold from the heading itself and end on the last non-blank row, so the blank line
  -- above `### Response` stays visible below the closed fold, which then redraws the heading
  local heading
  if config.display.chat.reasoning_fold.include_heading then
    local lines = api.nvim_buf_get_lines(bufnr, range, er, false)
    fold_start = range
    fold_end = range + #lines - 1
    while fold_end > fold_start and lines[fold_end - range + 1]:match("^%s*$") do
      fold_end = fold_end - 1
    end
    heading = (lines[1] or ""):gsub("^#+%s*", "")
  end
  -- /FORK(reasoning-fold-heading)

  -- Don't fold if there's no content to fold
  if fold_start >= fold_end then
    return
  end

  self:recreate(bufnr, fold_start, fold_end, {
    type = "reasoning",
    content = summary_text,
    heading = heading, -- FORK(reasoning-fold-heading)
  })
end

---Clean up fold data for a buffer
---@param bufnr number
function Folds:cleanup(bufnr)
  if self.fold_summaries[bufnr] then
    self.fold_summaries[bufnr] = nil
  end
  self.pending[bufnr] = nil

  api.nvim_buf_clear_namespace(bufnr, CONSTANTS.NS_FOLD_TOOLS, 0, -1)
  api.nvim_buf_clear_namespace(bufnr, CONSTANTS.NS_FOLD_CONTEXT, 0, -1)
  api.nvim_buf_clear_namespace(bufnr, CONSTANTS.NS_FOLD_REASONING, 0, -1)
  api.nvim_buf_clear_namespace(bufnr, CONSTANTS.NS_FOLD_RANGES, 0, -1) -- FORK(fold-restore)
end

return Folds
