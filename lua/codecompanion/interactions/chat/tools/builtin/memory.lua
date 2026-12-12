local file_utils = require("codecompanion.utils.files")
local helpers = require("codecompanion.interactions.chat.tools.builtin.helpers")
local log = require("codecompanion.utils.log")
local memory = require("codecompanion.memory")

local fmt = string.format

local CONSTANTS = {
  -- Anthropic's memory tool truncates at this point, so we match it
  MAX_VIEW_CHARS = 16000,
}

-- FORK(memory-cwd): /memories maps to the calling chat's root rather than the current cwd
---Build a lookup of allowed path prefixes and their absolute roots
---@param whitelist? { path: string, as: string }[]
---@param root string The absolute directory /memories refers to
---@return { prefix: string, root: string }[]
local function get_allowed_paths(whitelist, root)
  local allowed = {
    { prefix = memory.PREFIX, root = root },
    -- /FORK(memory-cwd)
  }
  for _, entry in ipairs(whitelist or {}) do
    if type(entry.path) == "string" and entry.path ~= "" and type(entry.as) == "string" and entry.as ~= "" then
      local prefix = vim.startswith(entry.as, "/") and entry.as or ("/" .. entry.as)
      table.insert(allowed, { prefix = prefix, root = vim.fs.normalize(entry.path) })
    end
  end

  -- Sort by prefix length descending so longer prefixes match first.
  -- This prevents "/memories" from false-matching "/memoriesbackup"
  table.sort(allowed, function(a, b)
    return #a.prefix > #b.prefix
  end)

  return allowed
end

-- FORK(memory-cwd): pass the chat's root on
---Validate and normalize a memory path to prevent directory traversal
---@param path string The path to validate
---@param whitelist? { path: string, as: string }[]
---@param root string The absolute directory /memories refers to
---@return string normalized_path
local function validate_path(path, whitelist, root)
  -- /FORK(memory-cwd)
  if type(path) ~= "string" or path == "" then
    error("Path must be a non-empty string")
  end

  path = vim.trim(path)

  -- Reject null bytes which could bypass security checks
  if path:find("%z") then
    error("Path contains invalid characters")
  end

  -- FORK(memory-cwd): pass the chat's root on
  local allowed = get_allowed_paths(whitelist, root)
  -- /FORK(memory-cwd)

  -- Find which allowed prefix this path matches
  local matched_root
  for _, entry in ipairs(allowed) do
    if vim.startswith(path, entry.prefix) then
      local rest = path:sub(#entry.prefix + 1)

      -- The character after the prefix must be "/" or end-of-string.
      -- This prevents "/memories" from matching "/memoriesbackup/file.txt"
      if rest ~= "" and not vim.startswith(rest, "/") then
        goto continue
      end

      local relative_path = rest
      if relative_path == "" or relative_path == "/" then
        matched_root = vim.fs.normalize(entry.root)
      else
        matched_root = vim.fs.normalize(vim.fs.joinpath(entry.root, relative_path))
      end
      -- REF: https://docs.claude.com/en/docs/agents-and-tools/tool-use/memory-tool#path-traversal-protection
      if matched_root:match("%.%.") then
        error("Path contains invalid directory traversal sequences")
      end
      local root_normalized = vim.fs.normalize(entry.root)
      if not vim.startswith(matched_root, root_normalized) then
        error(fmt("Invalid path: Must reside within the %s directory", entry.prefix))
      end
      return matched_root
    end

    ::continue::
  end

  -- Build a user-friendly list of valid prefixes
  local prefixes = {}
  for _, entry in ipairs(allowed) do
    table.insert(prefixes, entry.prefix)
  end
  error(fmt("Path must start with one of: %s", table.concat(prefixes, ", ")))
end

---@param path string
---@return boolean
local function is_ignored(path)
  for segment in vim.gsplit(path, "/", { plain = true }) do
    if vim.startswith(segment, ".") or segment == "node_modules" then
      return true
    end
  end

  return false
end

---List a directory two levels deep, as the tool's description promises
---@param root string
---@return string[]
local function list_directory(root)
  local entries = {}
  for name, entry_type in vim.fs.dir(root, { depth = 2 }) do
    if not is_ignored(name) then
      table.insert(entries, entry_type == "directory" and (name .. "/") or name)
    end
  end
  table.sort(entries)

  return entries
end

-- FORK(memory-cwd): pass the chat's root on
---Shows directory contents or file contents with optional line ranges
---@param path string
---@param view_range? [number, number] The range of lines to view (start_line, end_line)
---@param whitelist? { path: string, as: string }[]
---@param root string The absolute directory /memories refers to
---@return string content
local function view(path, view_range, whitelist, root)
  local normalized_path = validate_path(path, whitelist, root)
  -- /FORK(memory-cwd)

  if not file_utils.exists(normalized_path) then
    error(fmt("Path does not exist: %s", path))
  end

  if file_utils.is_dir(normalized_path) then
    local entries = list_directory(normalized_path)
    if #entries == 0 then
      return fmt("Directory: %s\n(empty)", path)
    end

    local output = { fmt("Directory: %s", path) }
    for _, entry in ipairs(entries) do
      table.insert(output, "- " .. entry)
    end
    return table.concat(output, "\n")
  end

  local lines, err = file_utils.read_lines(normalized_path)
  if not lines then
    error(err)
  end

  local start_line = view_range and view_range[1] or 1
  local end_line = view_range and view_range[2] or #lines
  -- FORK(memory-no-clobber): a negative end reads to the end, as the schema documents for -1
  if end_line < 0 then
    end_line = #lines
  end
  -- /FORK(memory-no-clobber)

  -- Validate line range
  if start_line < 1 then
    start_line = 1
  end
  if end_line > #lines then
    end_line = #lines
  end
  if start_line > end_line then
    error("Invalid line range: start_line must be <= end_line")
  end

  local scoped_lines = {}
  for i = start_line, end_line do
    table.insert(scoped_lines, lines[i])
  end

  local content = table.concat(scoped_lines, "\n")
  if vim.fn.strcharlen(content) > CONSTANTS.MAX_VIEW_CHARS then
    return vim.fn.strcharpart(content, 0, CONSTANTS.MAX_VIEW_CHARS)
      .. fmt(
        "\n\n[Truncated at %d characters. Use view_range to read a specific range of lines]",
        CONSTANTS.MAX_VIEW_CHARS
      )
  end

  return content
end

-- FORK(memory-cwd): pass the chat's root on
---Create a new file with content, refusing a path that already exists
---@param path string The file path to create
---@param file_text string The content to write
---@param whitelist? { path: string, as: string }[]
---@param root string The absolute directory /memories refers to
---@return nil
local function create(path, file_text, whitelist, root)
  local normalized_path = validate_path(path, whitelist, root)
  -- /FORK(memory-cwd)

  -- Ensure parent directories exist
  local parent_dir = vim.fn.fnamemodify(normalized_path, ":h")
  local create_dir, err = file_utils.create_dir_recursive(parent_dir)
  if not create_dir then
    error(err)
  end

  -- FORK(memory-no-clobber): never replace an existing memory. "wx" refuses atomically, so nothing can land
  -- between a check and the write
  local fd, _, code = vim.uv.fs_open(normalized_path, "wx", 420) -- 0644
  if not fd then
    if code == "EEXIST" then
      error(fmt("%s already exists. To change it, view it and edit it with str_replace or insert", path))
    end
    error(fmt("Failed to create file: %s", path))
  end
  local written = vim.uv.fs_write(fd, file_text or "", 0)
  vim.uv.fs_close(fd)
  if not written then
    -- A half-written file would make every retry fail as already existing
    vim.uv.fs_unlink(normalized_path)
    error(fmt("Failed to create file: %s", path))
  end
  -- /FORK(memory-no-clobber)
end

-- FORK(memory-cwd): pass the chat's root on
---Replace text in a file
---@param path string The file path
---@param old_str string The text to find
---@param new_str string The text to replace with
---@param whitelist? { path: string, as: string }[]
---@param root string The absolute directory /memories refers to
---@return nil
local function str_replace(path, old_str, new_str, whitelist, root)
  local normalized_path = validate_path(path, whitelist, root)
  -- /FORK(memory-cwd)

  if not file_utils.exists(normalized_path) then
    error(fmt("File does not exist: %s", path))
  end

  if file_utils.is_dir(normalized_path) then
    error(fmt("Cannot perform str_replace on a directory: %s", path))
  end

  local content = file_utils.read(normalized_path)
  if not content:find(old_str, 1, true) then
    error(fmt("String not found in file: %s", old_str))
  end

  -- FORK(memory-no-clobber): an ambiguous old_str fails, as the schema promises, instead of editing the first match
  local first_match = content:find(old_str, 1, true)
  if content:find(old_str, first_match + 1, true) then
    error(fmt("old_str must be unique, but appears more than once in %s. Include more surrounding text", path))
  end
  -- /FORK(memory-no-clobber)

  -- Escape the old string for pattern matching and the new string for replacement
  -- We use plain text find above, but need to escape for gsub
  local escaped_old = vim.pesc(old_str)

  -- Escape % in replacement string (gsub interprets % as special)
  local escaped_new = new_str:gsub("%%", "%%%%")

  local new_content = content:gsub(escaped_old, escaped_new, 1)

  file_utils.write_to_path(normalized_path, new_content)
end

-- FORK(memory-cwd): pass the chat's root on
---Insert text at a specific line
---@param path string The file path
---@param insert_line number The line number to insert at (1-indexed)
---@param insert_text string The text to insert
---@param whitelist? { path: string, as: string }[]
---@param root string The absolute directory /memories refers to
---@return nil
local function insert(path, insert_line, insert_text, whitelist, root)
  local normalized_path = validate_path(path, whitelist, root)
  -- /FORK(memory-cwd)

  if not file_utils.exists(normalized_path) then
    error(fmt("File does not exist: %s", path))
  end
  if file_utils.is_dir(normalized_path) then
    error(fmt("Cannot perform insert on a directory: %s", path))
  end

  local lines, read_err = file_utils.read_lines(normalized_path)
  if not lines then
    error(read_err)
  end
  -- FORK(memory-no-clobber): insert_line N places the text after line N and 0 at the top, as the schema documents.
  -- A file ending in a newline splits into a last, empty element that is not a line of its own
  local line_count = lines[#lines] == "" and #lines - 1 or #lines
  if insert_line < 0 or insert_line > line_count then
    error(fmt("Invalid line number %d for file with %d lines", insert_line, line_count))
  end

  -- The text always forms lines of its own, so a trailing newline ends its last line rather than adding one
  local new_lines = vim.split((insert_text:gsub("\n$", "")), "\n", { plain = true })
  for offset, line in ipairs(new_lines) do
    table.insert(lines, insert_line + offset, line)
  end
  -- /FORK(memory-no-clobber)

  local new_content = table.concat(lines, "\n")
  file_utils.write_to_path(normalized_path, new_content)
end

-- FORK(memory-cwd): pass the chat's root on
---Delete a file or directory
---@param path string The path to delete
---@param whitelist? { path: string, as: string }[]
---@param root string The absolute directory /memories refers to
---@return nil
local function delete(path, whitelist, root)
  local normalized_path = validate_path(path, whitelist, root)

  -- Prevent deletion of any root directory (memories or whitelisted)
  local allowed = get_allowed_paths(whitelist, root)
  -- /FORK(memory-cwd)
  for _, entry in ipairs(allowed) do
    if normalized_path == vim.fs.normalize(entry.root) then
      error(fmt("Cannot delete the root directory: %s", entry.prefix))
    end
  end

  if not file_utils.exists(normalized_path) then
    error(fmt("Path does not exist: %s", path))
  end

  local deleted, err = file_utils.delete(normalized_path)
  if not deleted then
    error(err)
  end
end

-- FORK(memory-cwd): pass the chat's root on
---Rename or move a file or directory
---@param old_path string The current path
---@param new_path string The new path
---@param whitelist? { path: string, as: string }[]
---@param root string The absolute directory /memories refers to
---@return nil
local function rename(old_path, new_path, whitelist, root)
  local normalized_old = validate_path(old_path, whitelist, root)
  local normalized_new = validate_path(new_path, whitelist, root)
  -- /FORK(memory-cwd)

  if not file_utils.exists(normalized_old) then
    error(fmt("Source path does not exist: %s", old_path))
  end

  if file_utils.exists(normalized_new) then
    error(fmt("Destination path already exists: %s", new_path))
  end

  local success, err = file_utils.rename(normalized_old, normalized_new)
  if not success then
    error(err)
  end
end

---@class CodeCompanion.Tool.Memory: CodeCompanion.Tools.Tool
return {
  name = "memory",
  cmds = {
    ---Execute the memory commands
    ---@param self CodeCompanion.Tool.Memory
    ---@param args table The arguments from the LLM's tool call
    ---@param input? any The output from the previous function call
    ---@return { status: "success"|"error", data: string }
    function(self, args, input)
      local function output_msg(status, msg)
        return { status = status, data = msg }
      end

      local command = args.command
      if not command then
        return output_msg("error", "No command specified")
      end

      local tool_opts = self.tool and self.tool.opts
      local whitelist = tool_opts and tool_opts.whitelist
      -- FORK(memory-cwd): resolve against the calling chat. The runner passes the chat's tools as
      -- `self`; a caller invoking the command on the tool table itself has no chat, and gets the cwd
      local root = memory.get_root(self.chat)
      -- A call's `cwd` points /memories at another directory's memory. Outside the chat's working directory it
      -- runs only with the approval the orchestrator recorded for that directory, so a caller that skips the
      -- orchestrator fails closed
      local resolved, cwd_err = memory.resolve_cwd(self.chat, args.cwd)
      if cwd_err then
        return output_msg("error", cwd_err)
      end
      if resolved then
        if not resolved.inside and not (self.tool and self.tool.granted_scope == resolved.real) then
          return output_msg(
            "error",
            fmt(
              "Memory in `%s` is outside the chat's working directory `%s`; it needs the user's approval, which this caller did not obtain.",
              vim.fn.fnamemodify(resolved.real, ":~"),
              vim.fn.fnamemodify(vim.fs.dirname(root), ":~")
            )
          )
        end
        root = resolved.root
      end
      -- /FORK(memory-cwd)

      log:trace("[Memory Tool] Executing command: %s", command)

      if command == "view" then
        if not args.path then
          return output_msg("error", "The 'view' command requires a 'path' parameter")
        end
        -- FORK(memory-cwd): pass the chat's root on
        local ok, output = pcall(view, args.path, args.view_range, whitelist, root)
        -- /FORK(memory-cwd)
        if not ok then
          log:debug("[Memory Tool] View error: %s", output)
          return output_msg("error", output)
        end
        return output_msg("success", output)
      end

      if command == "create" then
        if not args.path then
          return output_msg("error", "The 'create' command requires a 'path' parameter")
        end
        -- FORK(memory-cwd): pass the chat's root on
        local ok, output = pcall(create, args.path, args.file_text, whitelist, root)
        -- /FORK(memory-cwd)
        if not ok then
          log:debug("[Memory Tool] Create error: %s", output)
          return output_msg("error", output)
        end
        return output_msg("success", fmt("Created file: %s", args.path))
      end

      if command == "str_replace" then
        if not args.path then
          return output_msg("error", "The 'str_replace' command requires a 'path' parameter")
        end
        if not args.old_str then
          return output_msg("error", "The 'str_replace' command requires an 'old_str' parameter")
        end
        -- FORK(memory-cwd): pass the chat's root on
        local ok, output = pcall(str_replace, args.path, args.old_str, args.new_str or "", whitelist, root)
        -- /FORK(memory-cwd)
        if not ok then
          log:debug("[Memory Tool] String replace error: %s", output)
          return output_msg("error", output)
        end
        return output_msg("success", fmt("Replaced text in file: %s", args.path))
      end

      if command == "insert" then
        if not args.path then
          return output_msg("error", "The 'insert' command requires a 'path' parameter")
        end
        if not args.insert_line then
          return output_msg("error", "The 'insert' command requires an 'insert_line' parameter")
        end
        if not args.insert_text then
          return output_msg("error", "The 'insert' command requires an 'insert_text' parameter")
        end
        -- FORK(memory-cwd): pass the chat's root on
        local ok, output = pcall(insert, args.path, args.insert_line, args.insert_text, whitelist, root)
        -- /FORK(memory-cwd)
        if not ok then
          log:debug("[Memory Tool] Insert error: %s", output)
          return output_msg("error", output)
        end
        return output_msg("success", fmt("Inserted text in file: %s", args.path))
      end

      if command == "delete" then
        if not args.path then
          return output_msg("error", "The 'delete' command requires a 'path' parameter")
        end
        -- FORK(memory-cwd): pass the chat's root on
        local ok, output = pcall(delete, args.path, whitelist, root)
        -- /FORK(memory-cwd)
        if not ok then
          log:debug("[Memory Tool] Delete error: %s", output)
          return output_msg("error", output)
        end
        return output_msg("success", fmt("Deleted: %s", args.path))
      end

      if command == "rename" then
        if not args.old_path then
          return output_msg("error", "The 'rename' command requires an 'old_path' parameter")
        end
        if not args.new_path then
          return output_msg("error", "The 'rename' command requires a 'new_path' parameter")
        end
        -- FORK(memory-cwd): pass the chat's root on
        local ok, output = pcall(rename, args.old_path, args.new_path, whitelist, root)
        -- /FORK(memory-cwd)
        if not ok then
          log:debug("[Memory Tool] Rename error: %s", output)
          return output_msg("error", output)
        end
        return output_msg("success", fmt("Renamed %s to %s", args.old_path, args.new_path))
      end

      return output_msg("error", fmt("Unknown command: %s", command))
    end,
  },
  schema = {
    type = "function",
    ["function"] = {
      name = "memory",
      -- FORK(memory-no-clobber): create never overwrites, and every command is described as it behaves
      description = "Tool for reading, writing, and managing files in a memory system that lives under /memories. This system records your own memory and persists between conversations. What it already contains has been listed for you, so you do not need to explore the directory to find out. This tool can only change files under /memories. This is your memory, you are free to structure this directory as you see fit.\n* The view command supports the following cases:\n  - Directories: Lists files and directories up to 2 levels deep, ignoring hidden items and node_modules\n  - Text files: Displays the file's content, lines separated by \\n. If the content is longer than 16000 characters, the output will be truncated; read the rest with view_range.\n* The create command creates a NEW text file with the content specified in the file_text parameter. It refuses a path that already exists: to change an existing file, view it and edit it with str_replace or insert. Never delete a file in order to recreate it with new content.\n* The str_replace command replaces text in a file. Requires an exact, unique match of old_str (whitespace sensitive)\n  - Will fail if old_str doesn't exist or appears multiple times\n  - Omitting new_str deletes the matched text\n* The insert command inserts the text insert_text as new lines after line insert_line.\n* The delete command deletes a file or directory (including all contents if a directory).\n* The rename command renames a file or directory. Both old_path and new_path must be provided.\n* All operations are restricted to files and directories within /memories.\n* You cannot delete or rename /memories itself, only its contents.\n* Note: when editing your memory folder, always try to keep the content up-to-date, coherent and organized. You can rename or delete files that are no longer relevant. Do not create new files unless necessary.",
      -- /FORK(memory-no-clobber)
      parameters = {
        type = "object",
        properties = {
          command = {
            type = "string",
            enum = { "view", "create", "str_replace", "insert", "delete", "rename" },
            description = "The operation to perform. Choose from: view, create, str_replace, insert, delete, rename. See the usage notes below for details.",
          },
          path = {
            type = "string",
            description = "Required for view, create, str_replace, insert, and delete commands. Absolute path to file or directory.",
          },
          view_range = {
            type = "array",
            items = { type = "integer" },
            description = "Optional parameter for the view command (text files only). Format: [start_line, end_line] where lines are indexed starting at 1. Use [start_line, -1] to view from start_line to the end of the file.",
          },
          file_text = {
            type = "string",
            -- FORK(memory-no-clobber): create never overwrites
            description = "Required for create command. Contains the complete text content of the new file.",
            -- /FORK(memory-no-clobber)
          },
          old_str = {
            type = "string",
            description = "Required parameter of str_replace command, with string to be replaced. Must be an EXACT and UNIQUE match in the file (be mindful of whitespaces). Tool will fail if multiple matches or no matches are found.",
          },
          new_str = {
            type = "string",
            description = "Optional for str_replace command. The text that will replace old_str. If omitted, old_str will be deleted without replacement.",
          },
          insert_line = {
            type = "integer",
            -- FORK(memory-no-clobber): lines are split on \n, not by Python's splitlines
            description = "Required parameter of insert command with line position for insertion: 0 places text at the beginning of the file, N places text after line N, and using the total number of lines in the file places text at the end. Lines are separated by \\n.",
            -- /FORK(memory-no-clobber)
          },
          insert_text = {
            type = "string",
            -- FORK(memory-no-clobber): the text always forms lines of its own
            description = "Required parameter of insert command, containing the text to insert. It always becomes one or more whole lines of its own; a trailing newline is optional.",
            -- /FORK(memory-no-clobber)
          },
          old_path = {
            type = "string",
            description = "Required for rename command. The current path of the file or directory to rename.",
          },
          new_path = {
            type = "string",
            description = "Required for rename command. The new path for the file or directory.",
          },
          -- FORK(memory-cwd): another directory's memory
          cwd = {
            type = "string",
            description = "Optional, for any command. An absolute or ~ path to an existing directory; for this call, /memories then refers to that directory's memories directory instead of your own. Its memory is not listed for you: view /memories with this cwd to see it. Omit it for your own memory. A subdirectory of your working directory needs no approval; any other directory needs the user's.",
          },
          -- /FORK(memory-cwd)
        },
        required = { "command" },
      },
    },
  },
  -- FORK(memory-cwd): index the root of the chat the tool is added to
  system_prompt = function(_, ctx)
    return memory.get_prompt(ctx and ctx.chat)
  end,
  -- /FORK(memory-cwd)
  -- FORK(memory-cwd): memory outside the chat's working directory needs the user's approval, whatever
  -- `require_approval_before` says; an approval covers that whole memory directory
  gates = {
    ---@param tool CodeCompanion.Tool.Memory
    ---@param meta { tools: CodeCompanion.Tools }
    ---@return CodeCompanion.Tools.ForcedApproval|nil
    forced_approval = function(tool, meta)
      -- A bad `cwd` is the command's error to report
      local resolved = memory.resolve_cwd(meta.tools and meta.tools.chat, tool.args and tool.args.cwd)
      if resolved and not resolved.inside then
        return { key = resolved.real }
      end
    end,
  },
  -- /FORK(memory-cwd)
  handlers = {
    ---@param self CodeCompanion.Tool.Memory
    ---@param meta { tools: CodeCompanion.Tools }
    ---@return nil
    on_exit = function(self, meta)
      memory.refresh_prompt(meta.tools.chat)
    end,
  },
  output = {
    ---The message shared with the user when asking for approval
    ---@param self CodeCompanion.Tools.Tool
    ---@param meta { tools: CodeCompanion.Tools }
    ---@return nil|string
    prompt = function(self, meta)
      local args = self.args
      local command = args.command

      -- FORK(memory-cwd): name the physical directory a call's `cwd` points /memories at
      local resolved = memory.resolve_cwd(meta and meta.tools and meta.tools.chat, args.cwd)
      local function ask(action)
        if resolved then
          return fmt("%s in `%s`?", action, vim.fn.fnamemodify(resolved.real, ":~"))
        end
        return action .. "?"
      end

      if command == "view" then
        return ask(fmt("View %s", args.path))
      elseif command == "create" then
        return ask(fmt("Create file at %s", args.path))
      elseif command == "str_replace" then
        return ask(fmt("Replace text in %s", args.path))
      elseif command == "insert" then
        return ask(fmt("Insert text at line %d in %s", args.insert_line or 0, args.path))
      elseif command == "delete" then
        return ask(fmt("Delete %s", args.path))
      elseif command == "rename" then
        return ask(fmt("Rename %s to %s", args.old_path, args.new_path))
      end

      return ask("Execute memory command")
      -- /FORK(memory-cwd)
    end,

    ---@param self CodeCompanion.Tool.Memory
    ---@param stdout table The output from the command
    ---@param meta { tools: CodeCompanion.Tools, cmd: table }
    success = function(self, stdout, meta)
      local chat = meta.tools.chat
      local cmd = meta.cmd

      -- FORK(memory-cwd): tell the LLM which directory a call's `cwd` reached
      local resolved = memory.resolve_cwd(chat, cmd.cwd)
      local where = resolved and fmt(" in `%s`", vim.fn.fnamemodify(resolved.root, ":~")) or ""
      local llm_output = ""

      if cmd.command == "view" then
        local attr = resolved and fmt(' cwd="%s"', vim.fn.fnamemodify(vim.fs.dirname(resolved.root), ":~")) or ""
        llm_output =
          fmt('<memoryTool filepath="%s"%s>%s</memoryTool>', cmd.path, attr, vim.iter(stdout):flatten():join("\n"))
      elseif cmd.command == "create" then
        llm_output = fmt("<memoryTool>Created file at %s%s</memoryTool>", cmd.path, where)
      elseif cmd.command == "str_replace" then
        llm_output = fmt("<memoryTool>Replaced text in %s%s</memoryTool>", cmd.path, where)
      elseif cmd.command == "insert" then
        llm_output = fmt("<memoryTool>Inserted text at line %d in %s%s</memoryTool>", cmd.insert_line, cmd.path, where)
      elseif cmd.command == "delete" then
        llm_output = fmt("<memoryTool>Deleted %s%s</memoryTool>", cmd.path, where)
      elseif cmd.command == "rename" then
        llm_output = fmt("<memoryTool>Renamed %s to %s%s</memoryTool>", cmd.old_path, cmd.new_path, where)
      end
      -- /FORK(memory-cwd)

      chat:add_tool_output(self, llm_output, "")
    end,

    ---@param self CodeCompanion.Tool.Memory
    ---@param stderr table The error output from the command
    ---@param meta { tools: CodeCompanion.Tools, cmd: table }
    error = function(self, stderr, meta)
      local chat = meta.tools.chat

      local errors
      if type(stderr) == "table" then
        errors = table.concat(stderr, "\n")
      end
      if not errors or errors == "" then
        errors = "An unknown error occurred"
      end

      log:debug("[Memory Tool] Error output: %s", errors)

      chat:add_tool_output(self, errors, fmt("Error: %s", errors))
    end,

    ---Rejection message back to the LLM
    ---@param self CodeCompanion.Tool.Memory
    ---@param opts {tools: CodeCompanion.Tools, cmd: string, opts: table }
    ---@return nil
    rejected = function(self, opts)
      local message = "The user rejected the memory operation"
      opts = vim.tbl_extend("force", { message = message }, opts or {})
      helpers.rejected(self, opts)
    end,
  },
}
