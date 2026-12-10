local health = require 'itchy.health'
local itchy = require 'itchy'
local assert = require 'luassert'

local eq = assert.are.equal
local truthy = assert.is_true

describe('itchy.health', function()
  it('warns when no runtimes are loaded', function()
    local orig_get_runtimes = itchy.get_runtimes
    local orig_warn = vim.health.warn
    local orig_start = vim.health.start
    local warns = {}

    itchy.get_runtimes = function()
      return {}
    end
    vim.health.warn = function(msg)
      table.insert(warns, msg)
    end
    vim.health.start = function() end

    local ok, err = pcall(health.check)

    itchy.get_runtimes = orig_get_runtimes
    vim.health.warn = orig_warn
    vim.health.start = orig_start

    if not ok then
      error(err, 0)
    end
    truthy(#warns == 1)
    eq(warns[1], 'No supported runtimes found')
  end)
end)
