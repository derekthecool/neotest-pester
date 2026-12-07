local M = {}

---Strip surrounding single or double quotes if present.
---@param s string
---@return string
function M.strip_quotes(s)
  if #s >= 2 then
    local first, last = s:sub(1, 1), s:sub(-1)
    if (first == "'" and last == "'") or (first == '"' and last == '"') then
      return s:sub(2, -2)
    end
  end
  return s
end

---Extract name parts from a position ID, stripping the file path prefix.
---Position IDs look like: "file_path::Describe::It name"
---Names may be wrapped in single quotes from treesitter capture.
---@param position_id string
---@return string[] name parts without the file path
function M.extract_name_parts(position_id)
  local parts = vim.split(position_id, "::")
  local names = {}
  for i = 2, #parts do
    names[#names + 1] = M.strip_quotes(parts[i])
  end
  return names
end

---True when a Describe/It name (quotes stripped) matches any Lua pattern.
---@param name string
---@param patterns? string[]
---@return boolean
function M.is_excluded_name(name, patterns)
  if not patterns or #patterns == 0 then
    return false
  end
  local bare = M.strip_quotes(name)
  for _, pattern in ipairs(patterns) do
    if bare:find(pattern) then
      return true
    end
  end
  return false
end

---True when `inner`'s range lies within `outer`'s range in the same file.
---Ranges are treesitter style: { start_row, start_col, end_row, end_col }.
local function range_within(outer, inner)
  if outer.path ~= inner.path or not outer.range or not inner.range then
    return false
  end
  local o, i = outer.range, inner.range
  local starts_after = i[1] > o[1] or (i[1] == o[1] and i[2] >= o[2])
  local ends_before = i[3] < o[3] or (i[3] == o[3] and i[4] <= o[4])
  return starts_after and ends_before
end

---Split a flat, document-ordered list of positions into kept and excluded.
---`excluded` holds only positions whose own name matched; descendants of an
---excluded namespace are dropped from `kept` but not listed (excluding the
---parent block already excludes them in Pester).
---@param positions table[] neotest positions (file first, then namespaces/tests)
---@param patterns? string[]
---@return table[] kept, table[] excluded
function M.partition_positions(positions, patterns)
  local kept, excluded = {}, {}
  for _, pos in ipairs(positions) do
    local inside_excluded = false
    for _, ex in ipairs(excluded) do
      if ex.type == "namespace" and range_within(ex, pos) then
        inside_excluded = true
        break
      end
    end
    if not inside_excluded then
      if (pos.type == "test" or pos.type == "namespace") and M.is_excluded_name(pos.name, patterns) then
        excluded[#excluded + 1] = pos
      else
        kept[#kept + 1] = pos
      end
    end
  end
  return kept, excluded
end

---Convert excluded positions to Pester ExcludeLine entries ("path:line", 1-based).
---@param excluded table[]
---@return string[]
function M.exclude_lines(excluded)
  local lines = {}
  for _, pos in ipairs(excluded) do
    lines[#lines + 1] = string.format("%s:%d", pos.path, pos.range[1] + 1)
  end
  return lines
end

---Build a PesterConfiguration table for the given position.
---@param position table neotest position data (type, path, id)
---@param config neotest-pester.Config
---@param exclude_lines? string[] Pester ExcludeLine entries ("path:line")
---@return table PesterConfiguration as a Lua table
function M.build_pester_config(position, config, exclude_lines)
  local pester_cfg = {
    Run = {
      Path = { position.path },
      PassThru = true,
    },
    Output = {
      Verbosity = "Detailed",
    },
  }

  if position.type == "test" then
    local names = M.extract_name_parts(position.id)
    if #names >= 1 then
      pester_cfg.Filter = { FullName = { table.concat(names, ".") } }
    end
  elseif position.type == "namespace" then
    local names = M.extract_name_parts(position.id)
    if #names >= 1 then
      pester_cfg.Filter = { FullName = { table.concat(names, ".") .. "*" } }
    end
  end

  if exclude_lines and #exclude_lines > 0 then
    pester_cfg.Filter = pester_cfg.Filter or {}
    pester_cfg.Filter.ExcludeLine = exclude_lines
  end

  -- Merge user's pester_configuration overrides
  if config.pester_configuration and next(config.pester_configuration) then
    pester_cfg = vim.tbl_deep_extend("force", pester_cfg, config.pester_configuration)
  end

  return pester_cfg
end

---Build the PowerShell script for running Pester tests.
---Writes JSON results to results_path; stdout carries Pester's verbose output.
---@param position table neotest position data (type, path, id)
---@param results_path string path to write ConvertTo-Json output to
---@param config neotest-pester.Config
---@param exclude_lines? string[] Pester ExcludeLine entries ("path:line")
---@return string PowerShell script suitable for passing to pwsh -Command
function M.build_script(position, results_path, config, exclude_lines)
  local pester_cfg = M.build_pester_config(position, config, exclude_lines)
  local json = vim.json.encode(pester_cfg)
  -- Escape single quotes for PowerShell single-quoted string
  local escaped_json = json:gsub("'", "''")

  return string.format(
    "$cfg = '%s' | ConvertFrom-Json -AsHashtable; "
      .. "$T = Invoke-Pester -Configuration (New-PesterConfiguration -Hashtable $cfg); "
      .. "$T.Tests | Select-Object Result, ExpandedName, "
      .. "@{N='ErrorMessage';E={if ($_.ErrorRecord) { $_.ErrorRecord.Exception.Message } else { $null }}} | "
      .. "ConvertTo-Json -Compress | Set-Content -Path '%s'",
    escaped_json,
    results_path
  )
end

---Build a multi-line PowerShell script for DAP debugging.
---Same logic as build_script but formatted as a .ps1 file.
---@param position table neotest position data
---@param results_path string path to write results JSON
---@param config neotest-pester.Config
---@param exclude_lines? string[] Pester ExcludeLine entries ("path:line")
---@return string PowerShell script content
function M.build_dap_script(position, results_path, config, exclude_lines)
  local pester_cfg = M.build_pester_config(position, config, exclude_lines)
  local json = vim.json.encode(pester_cfg)
  local escaped_json = json:gsub("'", "''")

  return table.concat({
    string.format("$cfg = '%s' | ConvertFrom-Json -AsHashtable", escaped_json),
    "$pesterConfig = New-PesterConfiguration -Hashtable $cfg",
    "$T = Invoke-Pester -Configuration $pesterConfig",
    "$T.Tests | Select-Object Result, ExpandedName, "
      .. "@{N='ErrorMessage';E={if ($_.ErrorRecord) { $_.ErrorRecord.Exception.Message } else { $null }}} | "
      .. string.format("ConvertTo-Json -Compress | Set-Content -Path '%s'", results_path),
  }, "\n")
end

return M
