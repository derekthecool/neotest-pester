-- This plugin implements the neotest adapter interface:
-- https://github.com/nvim-neotest/neotest/blob/master/lua/neotest/adapters/interface.lua

local config = require("neotest-pester.config")

-- Neovim detects *.ps1 as filetype "ps1", but the treesitter parser is named
-- "powershell". nvim-treesitter registers this mapping from its plugin/ files,
-- which don't always run (e.g. plugins appended to 'rtp' after startup).
vim.treesitter.language.register("powershell", "ps1")

---@type neotest.Adapter
local PesterNeotestAdapter = { name = "neotest-pester" }

---Find the project root directory by walking up to find .git.
---Uses neotest's match_root_pattern to ensure path format matches neotest's internal tree.
---@async
---@param dir string @Directory to treat as cwd
---@return string | nil @Absolute root dir of test suite
function PesterNeotestAdapter.root(dir)
  if not dir then
    return nil
  end
  local lib = require("neotest.lib")
  local root = lib.files.match_root_pattern(".git")(dir) or dir
  -- match_root_pattern returns vim.fs.parents() output (forward slashes) when the
  -- root is above `dir`. On Windows neotest compares roots against backslash buffer
  -- paths with vim.startswith, so a "/" root makes it register a second adapter
  -- instance for every open test file. Return OS-native separators.
  if lib.files.sep == "\\" then
    root = root:gsub("/", "\\")
  end
  -- Some Neovim versions keep a trailing separator; neotest roots have none.
  -- Leave filesystem roots ("/", "C:\") alone.
  if not root:match("^%a:[/\\]$") and root ~= "/" then
    root = root:gsub("[/\\]+$", "")
  end
  return root
end

---Filter directories when searching for test files.
---@async
---@param name string Name of directory
---@param rel_path string Path to directory, relative to root
---@param root string Root directory of project
---@return boolean
function PesterNeotestAdapter.filter_dir(name, rel_path, root)
  if name == "bin" or name == "obj" then
    return false
  end
  return true
end

---Check if a file is a Pester test file.
---@async
---@param file_path string
---@return boolean
function PesterNeotestAdapter.is_test_file(file_path)
  return vim.endswith(file_path, ".Tests.ps1")
end

local pester_treesitter_query = [[
;; pester describe blocks
(command
  (command_name)@function_name (#match? @function_name "[Dd][Ee][Ss][Cc][Rr][Ii][Bb][Ee]")
  (command_elements
    (array_literal_expression
      (unary_expression
        (string_literal
          (verbatim_string_characters)@namespace.name
        )
      )
    )
  )
)@namespace.definition

;; pester it blocks
(command
  (command_name)@function_name (#match? @function_name "[Ii][tt]")
  (command_elements
    (array_literal_expression
      (unary_expression
        (string_literal
          (verbatim_string_characters)@test.name
        )
      )
    )
  )
)@test.definition
]]

---Parse a file and split out positions matching `exclude_test_patterns`.
---@async
---@param file_path string
---@return neotest.Tree | nil tree Tree without excluded positions
---@return table[] excluded Positions whose names matched an exclude pattern
local function parse_with_exclusions(file_path)
  local lib = require("neotest.lib")
  local spec_builder = require("neotest-pester.spec_builder")
  local patterns = config.get_config().exclude_test_patterns

  local tree = lib.treesitter.parse_positions(file_path, pester_treesitter_query)
  if not tree or not patterns or #patterns == 0 then
    return tree, {}
  end

  local positions = {}
  for _, pos in tree:iter() do
    local copy = vim.deepcopy(pos)
    copy.id = nil
    positions[#positions + 1] = copy
  end

  local kept, excluded = spec_builder.partition_positions(positions, patterns)
  if #excluded == 0 then
    return tree, {}
  end
  return lib.positions.parse_tree(kept, {}), excluded
end

---Given a file path, parse all the tests within it using treesitter.
---@async
---@param file_path string Absolute file path
---@return neotest.Tree | nil
function PesterNeotestAdapter.discover_positions(file_path)
  local tree = parse_with_exclusions(file_path)
  return tree
end

---Collect Pester ExcludeLine entries for every file a run will touch.
---@async
---@param tree neotest.Tree
---@return string[]
local function collect_exclude_lines(tree)
  local spec_builder = require("neotest-pester.spec_builder")
  local position = tree:data()
  local patterns = config.get_config().exclude_test_patterns
  if position.type == "test" or not patterns or #patterns == 0 then
    return {}
  end

  local files = {}
  if position.type == "dir" then
    for _, pos in tree:iter() do
      if pos.type == "file" then
        files[#files + 1] = pos.path
      end
    end
  else
    files[1] = position.path
  end

  local lines = {}
  for _, file in ipairs(files) do
    local _, excluded = parse_with_exclusions(file)
    vim.list_extend(lines, spec_builder.exclude_lines(excluded))
  end
  return lines
end

---Build the run specification for executing tests.
---@param args neotest.RunArgs
---@return nil | neotest.RunSpec | neotest.RunSpec[]
function PesterNeotestAdapter.build_spec(args)
  local nio = require("nio")
  local logger = require("neotest.logging")
  local spec_builder = require("neotest-pester.spec_builder")

  local tree = args.tree
  if not tree then
    return
  end

  local cfg = config.get_config()
  local position = tree:data()
  local results_path = nio.fn.tempname()
  local exclude_lines = collect_exclude_lines(tree)

  local ps_script = spec_builder.build_script(position, results_path, cfg, exclude_lines)
  logger.debug("neotest-pester: ps_script: ", ps_script)

  local run_spec = {
    command = { cfg.pwsh_path, "-NoProfile", "-Command", ps_script },
    context = {
      results_path = results_path,
      stop_stream = function() end,
    },
  }

  -- DAP debug strategy
  if args.strategy == "dap" then
    local script_file = nio.fn.tempname() .. ".ps1"
    local f = io.open(script_file, "w")
    if f then
      f:write(spec_builder.build_dap_script(position, results_path, cfg, exclude_lines))
      f:close()
    end

    run_spec.strategy = vim.tbl_extend("force", {
      type = "ps1",
      name = "neotest-pester: debug",
      request = "launch",
      script = script_file,
    }, cfg.dap_settings or {})
  end

  return run_spec
end

---Parse test results from the JSON output file.
---@async
---@param spec neotest.RunSpec
---@param result neotest.StrategyResult
---@param tree neotest.Tree
---@return table<string, neotest.Result>
function PesterNeotestAdapter.results(spec, result, tree)
  local types = require("neotest.types")
  local logger = require("neotest.logging")
  local spec_builder = require("neotest-pester.spec_builder")

  logger.info("neotest-pester: waiting for test results")

  ---@type table<string, neotest.Result>
  local results = {}

  spec.context.stop_stream()

  -- Read structured JSON results from the dedicated temp file (not stdout).
  -- Uses io.open (synchronous) so this works regardless of async context.
  local results_path = spec.context.results_path
  local f = io.open(results_path, "r")
  if not f then
    logger.error("neotest-pester: No results file found at ", results_path)
    return {}
  end
  local data = f:read("*a")
  f:close()

  logger.info("neotest-pester: results file contents ", data)

  local ok, parsed = pcall(vim.json.decode, data, { luanil = { object = true } })

  if not ok or type(parsed) ~= "table" then
    logger.error("neotest-pester: Failed to parse results JSON from ", results_path)
    return {}
  end

  logger.info("neotest-pester: parsed json: ", parsed)

  for _, position in tree:iter() do
    if position.type == "test" or position.type == "namespace" then
      local parts = vim.split(position.id, "::")
      local tree_test_name = spec_builder.strip_quotes(parts[#parts])

      for _, test_result in pairs(parsed) do
        if tree_test_name == test_result.ExpandedName then
          logger.debug("neotest-pester: matched tree test name: ", tree_test_name)

          local status
          if test_result.Result == "Passed" then
            status = types.ResultStatus.passed
          elseif test_result.Result == "Failed" then
            status = types.ResultStatus.failed
          elseif test_result.Result == "Skipped" then
            status = types.ResultStatus.skipped
          end

          local err_msg = test_result.ErrorMessage
          results[position.id] = {
            status = status,
            short = err_msg or nil,
            errors = err_msg
                and { { message = err_msg, line = position.range and position.range[1] } }
              or nil,
            output = result.output,
          }
        end
      end
    end
  end

  logger.debug("neotest-pester: final results: ", results)

  return results
end

---Configure the adapter with user options.
---@param opts? neotest-pester.Config
---@return neotest.Adapter
function PesterNeotestAdapter.setup(opts)
  config.setup(opts)
  return PesterNeotestAdapter
end

setmetatable(PesterNeotestAdapter, {
  __call = function(_, opts)
    return PesterNeotestAdapter.setup(opts)
  end,
})

return PesterNeotestAdapter
