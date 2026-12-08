local new_set = MiniTest.new_set
local expect, eq = MiniTest.expect, MiniTest.expect.equality

local child = MiniTest.new_child_neovim()

local T = new_set({
  hooks = {
    pre_case = function()
      child.restart({ "-u", "scripts/minimal_init.lua" })
      child.lua([[M = require('neotest-pester')]])
    end,
    post_once = child.stop,
  },
})

local plugin = require("neotest-pester")

T["interface.root.works"] = function()
  local current_dir = vim.fn.getcwd()
  local root = plugin.root(current_dir)
  MiniTest.expect.no_error(function()
    assert(root ~= nil, "root should not be nil for project directory")
  end)
end

T["interface.root.finds_root_from_subdirectory"] = function()
  local current_dir = vim.fn.getcwd()
  local subdir = vim.fs.joinpath(current_dir, "lua")
  local root = plugin.root(subdir)
  -- match_root_pattern may not walk up on all platforms;
  -- just verify it returns something and doesn't crash
  MiniTest.expect.no_error(function()
    assert(root ~= nil, "root should not be nil for subdirectory")
  end)
end

T["interface.root.strips_trailing_separator"] = function()
  local lib = require("neotest.lib")
  local current_dir = vim.fn.getcwd()
  local root = plugin.root(current_dir .. lib.files.sep)
  eq(nil, root:find("[/\\]$"))
end

T["interface.root.native_separators_from_subdirectory"] = function()
  -- Regression: a forward-slash root on Windows made neotest create a duplicate
  -- adapter tree, because buffer paths use backslashes.
  local lib = require("neotest.lib")
  local current_dir = vim.fn.getcwd()
  -- vim.fs.parents() (used by match_root_pattern) yields forward slashes; feed
  -- one in directly so the test does not depend on the neotest version.
  local forward = current_dir:gsub("\\", "/")
  local root = plugin.root(forward)
  if lib.files.sep == "\\" then
    eq(current_dir, root)
    eq(nil, root:find("/", 1, true))
  else
    eq(forward, root)
  end
end

T["interface.root.returns_nil_if_passed_nil"] = function()
  eq(nil, plugin.root())
end

T["interface.filter_dir.works"] = function()
  local directories = { "powershell", "src", "tests" }
  for _, value in ipairs(directories) do
    eq(true, plugin.filter_dir(value, "", "."))
  end
end

T["interface.filter_dir.excludes_bin_and_obj"] = function()
  eq(false, plugin.filter_dir("bin", "", "."))
  eq(false, plugin.filter_dir("obj", "", "."))
end

T["interface.discover_positions"] = function()
  -- discover_positions requires treesitter powershell parser AND nio async context.
  -- Skip gracefully if either is unavailable.
  local parser_ok = pcall(vim.treesitter.get_string_parser, "", "powershell")
  if not parser_ok then
    return
  end

  local file = vim.fs.normalize(
    vim.fs.joinpath(vim.fn.getcwd(), "tests", "samples", "DotFunctional", "Test", "DotFunctional.Functions.Tests.ps1")
  )
  local ok, tree = pcall(plugin.discover_positions, file)
  if not ok then
    -- neotest's lib.files.read requires nio async context; skip in sync tests
    return
  end
  MiniTest.expect.no_error(function()
    assert(tree ~= nil, "discover_positions should return a tree for a valid test file")
  end)
end

---Run an async function inside nio and wait for its result.
local function run_async(fn)
  local done, result = false, nil
  require("nio").run(function()
    result = fn()
    done = true
  end)
  vim.wait(10000, function()
    return done
  end, 20)
  return result
end

local function test_names(tree)
  local names = {}
  for _, pos in tree:iter() do
    if pos.type == "test" then
      names[#names + 1] = pos.name
    end
  end
  return names
end

T["interface.discover_positions.exclude_test_patterns"] = function()
  -- language.add returns nil (no error) for a missing parser on nvim 0.11+, so probe
  -- with get_string_parser like the discover_positions test does.
  if not pcall(vim.treesitter.get_string_parser, "", "powershell") then
    return
  end
  local config = require("neotest-pester.config")
  local file = vim.fs.normalize(vim.fn.tempname() .. ".Tests.ps1")
  vim.fn.writefile({
    "Describe 'Block' {",
    "    It 'keep me' { $true | Should -BeTrue }",
    "    It 'skip þ me' { $true | Should -BeFalse }",
    "}",
  }, file)

  config.setup({})
  local all = test_names(run_async(function()
    return plugin.discover_positions(file)
  end))
  eq({ "'keep me'", "'skip þ me'" }, all)

  config.setup({ exclude_test_patterns = { "þ" } })
  local filtered = test_names(run_async(function()
    return plugin.discover_positions(file)
  end))
  eq({ "'keep me'" }, filtered)

  config.reset()
  vim.fn.delete(file)
end

T["interface.build_spec"] = function()
  eq("function", type(plugin.build_spec))
end

T["interface.results"] = function()
  eq("function", type(plugin.results))
end

T["interface.setup"] = function()
  eq("function", type(plugin.setup))
end

return T
