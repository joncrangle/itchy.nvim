---@class itchy
local M = {}

local config = require 'itchy.config'
local runtimes = require 'itchy.runtimes'
local utils = require 'itchy.utils'
local executor = require 'itchy.executor'
local adapters = require 'itchy.adapters'
local renderer = require 'itchy.renderer'

---@class itchy.ActiveRun
---@field id integer generation
---@field buf integer owning buffer
---@field handle itchy.ExecutionHandle|nil
---@field temp_file? string source tempfile to clean exactly once
---@field cleaned boolean whether temp resources were released
---@field cancelled boolean whether the run was superseded/cleared
---@field namespace integer result namespace
---@field ft string filetype
---@field prepared? itchy.PreparedExecution adapter execution request
---@field adapter_cleaned? boolean whether prepared.cleanup ran

---@type table<integer, itchy.ActiveRun>
local active_runs = {}
local next_run_id = 0
---@type table<integer, boolean>
local lifecycle_attached = {}

-- Test-only introspection (not public API).
M._active_runs = active_runs
M._executor = executor

---@param run itchy.ActiveRun
local function cleanup_run_resources(run)
  if run.cleaned then
    return
  end
  run.cleaned = true
  if run.temp_file then
    utils.remove_temp_file(run.temp_file)
  end
end

--- Release adapter-allocated resources for a run exactly once.
---@param run itchy.ActiveRun
local function cleanup_prepared(run)
  if run.adapter_cleaned then
    return
  end
  run.adapter_cleaned = true
  local prepared = run.prepared
  if prepared and prepared.cleanup then
    pcall(prepared.cleanup)
  end
end

function M._reset_runs()
  for _, run in pairs(active_runs) do
    if run.handle then
      pcall(function()
        run.handle:cancel()
      end)
    end
    cleanup_run_resources(run)
    cleanup_prepared(run)
  end
  for k in pairs(active_runs) do
    active_runs[k] = nil
  end
  for k in pairs(lifecycle_attached) do
    lifecycle_attached[k] = nil
  end
end

---@param run itchy.ActiveRun
---@return boolean
local function is_current_run(run)
  local current = active_runs[run.buf]
  return current ~= nil and current.id == run.id and not run.cancelled
end

M._is_current_run = is_current_run

---@param buf integer
---@return integer concrete buffer handle (0/nil resolve to the current buffer)
local function resolve_buf(buf)
  if buf == nil or buf == 0 then
    return vim.api.nvim_get_current_buf()
  end
  return buf
end

--- Buffer-local autocmd opts with the correct key for this Neovim version.
--- The `buffer` key of nvim_create_autocmd() was renamed to `buf` in 0.13
--- (deprecated-0.13), but `buf` is an invalid key on 0.11/0.12, so the key
--- must be selected by version.
---@param buf integer
---@param opts table<string, any>
---@return table<string, any>
local function buflocal_opts(buf, opts)
  opts[vim.fn.has 'nvim-0.13' == 1 and 'buf' or 'buffer'] = buf
  return opts
end

--- Clear every itchy result namespace (plus Snacks debug for lua) in a buffer.
--- Sweeping by prefix matters when the buffer filetype changed after a run:
--- marks left under the old filetype's namespace would otherwise survive.
---@param buf integer
---@param run? itchy.ActiveRun
local function clear_result_namespaces(buf, run)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if run and run.namespace then
    pcall(vim.api.nvim_buf_clear_namespace, buf, run.namespace, 0, -1)
  end
  for name, ns_id in pairs(vim.api.nvim_get_namespaces()) do
    if name:match '^itchy_.*_result$' then
      pcall(vim.api.nvim_buf_clear_namespace, buf, ns_id, 0, -1)
    end
  end
  local ok, ft = pcall(function()
    return vim.bo[buf].filetype
  end)
  if ok and ft == 'lua' and utils.is_snacks_enabled() then
    local snacks_ns = vim.api.nvim_get_namespaces()['snacks_debug']
    if snacks_ns then
      pcall(vim.api.nvim_buf_clear_namespace, buf, snacks_ns, 0, -1)
    end
  end
end

---@param buf integer
---@param clear_namespace? boolean
local function invalidate_run(buf, clear_namespace)
  local run = active_runs[buf]
  if run then
    run.cancelled = true
    if run.handle then
      pcall(function()
        run.handle:cancel()
      end)
    end
    cleanup_run_resources(run)
    cleanup_prepared(run)
    active_runs[buf] = nil
  end
  if clear_namespace then
    clear_result_namespaces(buf, run)
  end
end

M._invalidate_run = invalidate_run

---@param buf integer
local function ensure_lifecycle(buf)
  if lifecycle_attached[buf] then
    return
  end
  lifecycle_attached[buf] = true
  local group_name = 'itchy_lifecycle_' .. buf
  local group = vim.api.nvim_create_augroup(group_name, { clear = true })
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, buflocal_opts(buf, {
    group = group,
    callback = function()
      invalidate_run(buf, true)
    end,
  }))
  vim.api.nvim_create_autocmd({ 'BufWipeout', 'BufDelete' }, buflocal_opts(buf, {
    group = group,
    callback = function()
      invalidate_run(buf, false)
      lifecycle_attached[buf] = nil
      -- Drop the now-empty per-buffer group instead of leaking one per buffer.
      vim.schedule(function()
        pcall(vim.api.nvim_del_augroup_by_name, group_name)
      end)
    end,
  }))
end

--- Load executable runtimes on demand. The FileType autocmd in setup()
--- populates runtimes asynchronously, so a :Itchy command issued before it
--- fires (or in a buffer whose FileType already fired) would otherwise see
--- an empty table. load_runtimes() is idempotent and re-checks executables.
---@param ft string
local function ensure_runtimes(ft)
  if not runtimes.runtimes[ft] or vim.tbl_count(runtimes.runtimes[ft]) == 0 then
    runtimes.load_runtimes()
  end
end

---@param opts? itchy.Opts
function M.setup(opts)
  if M.did_setup then
    return vim.notify('itchy.nvim is already setup', vim.log.levels.ERROR, { title = 'itchy' })
  end
  M.did_setup = true

  config.cfg = vim.tbl_deep_extend('force', config.cfg, opts or {})

  -- Refresh executables before merging user runtimes, so runtimes
  -- installed after module load are still seen and user options merge
  -- over a complete default definition. Loaded slots stay lazy.
  runtimes.refresh_available_runtimes()

  -- If user provides custom runtimes, ensure they are correctly merged
  -- even if the runtime isn't loaded yet
  if config.cfg.runtimes then
    for ft, ft_runtimes in pairs(config.cfg.runtimes) do
      -- Initialize filetype entry if it doesn't exist
      runtimes.runtimes[ft] = runtimes.runtimes[ft] or {}

      for name, runtime_opts in pairs(ft_runtimes) do
        -- If the runtime already exists, merge with user options
        if runtimes.runtimes[ft][name] then
          runtimes.runtimes[ft][name] = vim.tbl_deep_extend('force', runtimes.runtimes[ft][name], runtime_opts)
        -- If it's in available_runtimes but not loaded (executable missing
        -- at setup), still merge over the complete default definition so
        -- the runtime is not left as a partial table with no cmd.
        elseif runtimes.available_runtimes[ft] and runtimes.available_runtimes[ft][name] then
          local available_runtime = vim.deepcopy(runtimes.available_runtimes[ft][name])
          runtimes.runtimes[ft][name] = vim.tbl_deep_extend('force', available_runtime, runtime_opts)
        -- If it's a completely new user-defined runtime, add it directly
        else
          runtimes.runtimes[ft][name] = runtime_opts
        end
      end
    end
  end

  require 'itchy.commands'

  local augroup = vim.api.nvim_create_augroup('itchy_lazy_load', { clear = true })

  local supported_fts = {}
  for ft, _ in pairs(runtimes.available_runtimes) do
    supported_fts[ft] = true
  end

  if utils.is_snacks_enabled() and package.loaded['snacks'] then
    local snacks = package.loaded['snacks'].config
    local clear_key = (type(config.cfg.integrations.snacks) == 'table'
      and config.cfg.integrations.snacks.keys
      and config.cfg.integrations.snacks.keys.clear) or '<BS>'
    local run_key = (type(config.cfg.integrations.snacks) == 'table'
      and config.cfg.integrations.snacks.keys
      and config.cfg.integrations.snacks.keys.run) or '<CR>'
    local snacks_lua_opts = { scratch = { win_by_ft = {} } }
    snacks_lua_opts.scratch.win_by_ft['lua'] = {
      keys = {
        ['clear'] = {
          clear_key,
          function(self)
            -- Let the public clear path handle an as-yet uninitialized
            -- Snacks debug namespace (and any active Itchy run).
            require('itchy').clear(self.buf)
          end,
          desc = 'Clear',
          mode = { 'n', 'x' },
        },
        ['run'] = {
          run_key,
          function(self)
            require('itchy').run(self.buf)
          end,
          desc = 'Run code',
          mode = { 'n', 'x' },
        },
      },
    }
    snacks:merge(snacks_lua_opts)

    -- Set up initial runtimes that are already loaded
    for ft, _ in pairs(runtimes.runtimes) do
      utils.setup_snacks_for_ft(ft)
    end
  end

  -- Create autocmd to preload runtime when entering a buffer with supported filetype
  vim.api.nvim_create_autocmd('FileType', {
    group = augroup,
    pattern = vim.tbl_keys(supported_fts),
    callback = function(event)
      local ft = vim.bo[event.buf].filetype
      vim.defer_fn(function()
        if runtimes.available_runtimes[ft] then
          runtimes.runtimes[ft] = runtimes.runtimes[ft] or {}
          local loaded_runtime = false

          for name, runtime in pairs(runtimes.available_runtimes[ft]) do
            if runtime and not runtimes.runtimes[ft][name] then
              runtimes.runtimes[ft][name] = runtime
              loaded_runtime = true
              if config.cfg.debug_mode then
                vim.notify('Loaded runtime for ' .. ft .. ': ' .. name, vim.log.levels.DEBUG, { title = 'itchy' })
              end
            end
          end

          -- Update snacks integration if we loaded a runtime
          if loaded_runtime then
            utils.setup_snacks_for_ft(ft)
          end
        end
      end, 100)
    end,
  })
end

--- Exclusive 0-based byte column just after the character starting at col0.
---@param line string
---@param col0 integer
---@return integer
local function char_end_col(line, col0)
  local b = line:byte(col0 + 1)
  if b == nil then
    return col0
  end
  local len = b < 128 and 1 or b < 224 and 2 or b < 240 and 3 or 4
  return math.min(col0 + len, #line)
end

--- Extract the source to run for a buffer: the visual selection when the
--- buffer is current and a visual mode is active, otherwise the whole buffer.
--- Selections preserve original buffer lines by padding omitted leading
--- lines with newlines, so runtime-reported lines map directly.
---@attribution @folke https://github.com/folke/snacks.nvim/blob/main/lua/snacks/debug.lua#L82C3-L101C7 (line-padding idea)
---@param buf integer
---@return string
local function extract_source(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, true)
  local whole = table.concat(lines, '\n')

  -- A visual selection only exists in the current window. Applying marks
  -- from a non-current buffer (they may be unset/stale) crashes or runs the
  -- wrong text, so non-current buffers always run whole.
  if buf ~= vim.api.nvim_get_current_buf() then
    return whole
  end
  local mode = vim.fn.mode()
  if mode ~= 'v' and mode ~= 'V' and mode ~= '\22' then
    return whole
  end

  -- getregion()/getregionpos() (0.11+) handle char/line/blockwise regions,
  -- reversed selections and multibyte end columns, and leave the user's
  -- selection untouched. The old marks path split UTF-8 at the end column
  -- and ignored blockwise selections entirely.
  if vim.fn.exists '*getregion' == 1 then
    local ok, region = pcall(vim.fn.getregion, vim.fn.getpos 'v', vim.fn.getpos '.', { type = mode })
    if ok and type(region) == 'table' then
      local first_row = 1
      local ok_pos, positions =
        pcall(vim.fn.getregionpos, vim.fn.getpos 'v', vim.fn.getpos '.', { type = mode })
      if ok_pos and type(positions) == 'table' and positions[1] and positions[1][1] then
        local lnum = tonumber(positions[1][1][2])
        if lnum ~= nil and lnum >= 1 then
          first_row = lnum
        end
      end
      return string.rep('\n', first_row - 1) .. table.concat(region, '\n')
    end
  end

  -- Fallback for char/linewise only: exit visual to settle marks, hardened
  -- against unset/out-of-range marks and multibyte end columns. Blockwise
  -- without getregion degrades to the whole buffer rather than wrong text.
  if mode == '\22' then
    return whole
  end
  if mode == 'v' then
    vim.cmd 'normal! v'
  elseif mode == 'V' then
    vim.cmd 'normal! V'
  end
  local ok, code = pcall(function()
    local from = vim.api.nvim_buf_get_mark(buf, '<')
    local to = vim.api.nvim_buf_get_mark(buf, '>')
    if from[1] < 1 or to[1] < from[1] or to[1] > #lines then
      return whole
    end
    local first_line = lines[from[1]]
    local last_line = lines[to[1]]
    local start_col = math.min(from[2], #first_line)
    local end_col = mode == 'V' and #last_line or char_end_col(last_line, math.min(to[2], #last_line))
    local text = vim.api.nvim_buf_get_text(buf, from[1] - 1, start_col, to[1] - 1, end_col, {})
    return string.rep('\n', from[1] - 1) .. table.concat(text, '\n')
  end)
  -- Restore the selection even when extraction failed (normal! exited it).
  vim.fn.feedkeys('gv', 'nx')
  if ok then
    return code
  end
  return whole
end

--- Run evaluation of a buffer.
--- Shows the output of logs and errors inlined with the code.
---@param rt? string
---@param buf? integer
function M.run(rt, buf)
  if type(rt) == 'number' and not buf then
    buf = rt
    rt = nil
  end

  buf = resolve_buf(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local ft = vim.bo[buf].filetype

  -- snacks.nvim delegation for lua (lua is not an itchy runtime)
  if ft == 'lua' and utils.is_snacks_enabled() and package.loaded['snacks'] then
    local snacks = package.loaded['snacks']
    snacks.debug.run({ buf = buf })
    return
  end

  ensure_runtimes(ft)

  local runtime, error = runtimes.get_runtime(ft, rt)
  if error then
    return vim.notify(error, vim.log.levels.ERROR)
  end
  assert(runtime ~= nil)

  local namespace = vim.api.nvim_create_namespace('itchy_' .. ft .. '_result')
  vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)

  local code = extract_source(buf)

  local adapter_ok, adapter_or_err = pcall(adapters.resolve, runtime)
  if not adapter_ok then
    vim.notify(tostring(adapter_or_err), vim.log.levels.ERROR, { title = 'itchy' })
    return
  end
  local adapter = adapter_or_err
  ---@type itchy.AdapterContext
  local adapter_ctx = {
    runtime = runtime,
    filetype = ft,
    source = code,
    buf = buf,
    cwd = vim.fn.getcwd(),
  }
  local prep_ok, prepared_or_err = pcall(adapter.prepare, adapter_ctx)
  if not prep_ok then
    vim.notify('itchy: failed to prepare execution: ' .. tostring(prepared_or_err), vim.log.levels.ERROR, { title = 'itchy' })
    return
  end
  local prepared = prepared_or_err

  -- Latest run wins: cancel any previous execution for this buffer.
  invalidate_run(buf, false)
  -- Re-clear after invalidation (invalidate with false keeps extmarks until now).
  if vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_clear_namespace, buf, namespace, 0, -1)
  end

  -- Build argv from prepared.cmd or runtime cmd/args.
  local cmd = {}
  if prepared.cmd then
    for _, arg in ipairs(prepared.cmd) do
      table.insert(cmd, arg)
    end
  else
    table.insert(cmd, runtime.cmd)
    for _, arg in ipairs(runtime.args or {}) do
      table.insert(cmd, arg)
    end
  end

  local temp_file = nil
  local use_temp_file = prepared.temp_file
  if use_temp_file == nil then
    use_temp_file = runtime.temp_file
  end
  if use_temp_file then
    -- Pass the run cwd so the temp file prefers the project directory
    -- (relative imports keep resolving), falling back to OS temp as needed.
    local path, terr = utils.create_temp_code_file(ft, prepared.source, adapter_ctx.cwd)
    if not path then
      if prepared.cleanup then
        pcall(prepared.cleanup)
      end
      vim.notify('itchy: failed to create temp file: ' .. tostring(terr), vim.log.levels.ERROR, { title = 'itchy' })
      return
    end
    temp_file = path
    table.insert(cmd, path)
  elseif not prepared.cmd then
    -- Pass prepared source as the final argument when no cmd override was provided.
    table.insert(cmd, prepared.source)
  end

  next_run_id = next_run_id + 1
  ---@type itchy.ActiveRun
  local run = {
    id = next_run_id,
    buf = buf,
    handle = nil,
    temp_file = temp_file,
    cleaned = false,
    cancelled = false,
    namespace = namespace,
    ft = ft,
    prepared = prepared,
    adapter_cleaned = false,
  }
  active_runs[buf] = run
  ensure_lifecycle(buf)

  local function complete_run(err, result)
    -- Stale results must never publish, even if the backend still invokes
    -- its callback after cancellation.
    if not is_current_run(run) then
      cleanup_run_resources(run)
      cleanup_prepared(run)
      return
    end
    if not vim.api.nvim_buf_is_valid(run.buf) then
      cleanup_run_resources(run)
      cleanup_prepared(run)
      active_runs[run.buf] = nil
      return
    end
    if err then
      cleanup_run_resources(run)
      cleanup_prepared(run)
      active_runs[run.buf] = nil
      if err == 'cancelled' then
        return
      end
      vim.notify('itchy: execution failed: ' .. tostring(err), vim.log.levels.ERROR, { title = 'itchy' })
      return
    end
    assert(result ~= nil)
    -- Adapter normalizes diagnostics into events; decoder errors are handled safely.
    local decode_ok, events_or_err = pcall(adapter.decode, adapter_ctx, prepared, result)
    if not decode_ok then
      cleanup_run_resources(run)
      cleanup_prepared(run)
      active_runs[run.buf] = nil
      vim.notify('itchy: failed to decode execution result: ' .. tostring(events_or_err), vim.log.levels.ERROR, { title = 'itchy' })
      return
    end
    local events = events_or_err

    cleanup_run_resources(run)
    cleanup_prepared(run)
    -- Retain active run ownership until scheduled rendering finishes.
    local guard_buf = run.buf
    renderer.render(buf, namespace, events, {
      is_current = function()
        -- Skip rendering if superseded, cancelled, or cleared.
        if run.cancelled then
          return false
        end
        if active_runs[guard_buf] ~= run then
          return false
        end
        return vim.api.nvim_buf_is_valid(guard_buf)
      end,
    })
    vim.schedule(function()
      if active_runs[guard_buf] == run then
        active_runs[guard_buf] = nil
      end
    end)
  end

  local env = nil
  local prepared_env = prepared.env or runtime.env
  if prepared_env and next(prepared_env) ~= nil then
    env = prepared_env
  end

  local ok, handle_or_err = pcall(executor.execute, {
    cmd = cmd,
    cwd = vim.fn.getcwd(),
    env = env,
  }, complete_run)

  if not ok then
    cleanup_run_resources(run)
    cleanup_prepared(run)
    active_runs[buf] = nil
    vim.notify('itchy: failed to start execution: ' .. tostring(handle_or_err), vim.log.levels.ERROR, { title = 'itchy' })
    return
  end
  run.handle = handle_or_err
  if run.handle == nil then
    cleanup_run_resources(run)
    cleanup_prepared(run)
    active_runs[buf] = nil
    vim.notify('itchy: failed to spawn process', vim.log.levels.ERROR, { title = 'itchy' })
    return
  end
end

--- Clear extmarks from the buffer.
---@param buf? integer
function M.clear(buf)
  buf = resolve_buf(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  -- Cancel/invalidate active work so delayed completions cannot recreate
  -- virtual lines, then clear the namespace.
  invalidate_run(buf, true)
end

--- Print available runtimes for the current buffer.
---@param cmd? boolean
---@param buf? integer
---@return string[]?
function M.list(cmd, buf)
  buf = resolve_buf(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local ft = vim.bo[buf].filetype
  ensure_runtimes(ft)
  local runtime_keys = {}

  for key, _ in pairs(runtimes.runtimes[ft] or {}) do
    table.insert(runtime_keys, key)
  end

  if cmd then
    return runtime_keys
  end

  if #runtime_keys > 0 then
    vim.notify('Available ' .. ft .. ' runtimes:\n' .. table.concat(runtime_keys, '\n'), vim.log.levels.INFO, { title = 'itchy' })
  else
    vim.notify('No ' .. ft .. ' runtimes found', vim.log.levels.INFO, { title = 'itchy' })
  end
end

--- Print current runtime for the current buffer.
---@param buf? integer
function M.current(buf)
  buf = resolve_buf(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local ft = vim.bo[buf].filetype
  ensure_runtimes(ft)

  local runtime, error = runtimes.get_runtime(ft)
  if error then
    return vim.notify(error, vim.log.levels.ERROR)
  end

  if not runtime then
    return vim.notify('No ' .. ft .. ' runtime found', vim.log.levels.INFO, { title = 'itchy' })
  end
  vim.notify('Current ' .. ft .. ' runtime: ' .. runtime.cmd, vim.log.levels.INFO, { title = 'itchy' })
end

--- Get all available runtimes.
---@return table<string, itchy.Runtime[]>
function M.get_runtimes()
  runtimes.load_runtimes()
  return runtimes.runtimes or {}
end

return M
