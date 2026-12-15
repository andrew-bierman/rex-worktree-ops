-- Execute the repository's database helper. Lifecycle and ownership decisions
-- belong to the caller. The helper verifies resource identity before deletion.
local config = require("rex_worktree_ops.config")

local M = {}

local function nonempty_env_string(value)
  return type(value) == "string" and value ~= "" and not value:find("%z")
end

local function run_hook(cfg, entry, owner, phase, argv, receipt)
  if not nonempty_env_string(owner) then
    return nil, "database hooks require a valid registration owner"
  end
  local timeout = cfg.git_timeout
  if type(timeout) ~= "number" or not (timeout > 0 and timeout < math.huge) then
    return nil, "database hooks require a finite positive git_timeout"
  end

  local env = {
    DB_NAME = entry.db_name,
    WORKTREE_PATH = entry.path,
    WORKTREE_REPO = entry.repo,
    WORKTREE_DB_OWNER = owner,
    WORKTREE_DB_RECEIPT = receipt or false,
  }
  -- Keep the program and all arguments separate from environment assignments.
  -- Rex errors and output can contain arguments, credentials, or a receipt.
  local ok, result = pcall(rex.exec, argv, { cwd = entry.repo, env = env, timeout = timeout })
  local prefix = "database " .. phase .. " hook "
  if not ok or not result then return nil, prefix .. "could not run" end
  if result.timed_out then return nil, prefix .. "timed out" end
  if not result.ok then
    -- Transport failures and signal-derived statuses leave the operation
    -- uncertain. An ordinary exit lets the caller release the retry claim.
    local exited = not result.cancelled and type(result.code) == "number"
      and result.code > 0 and result.code <= 128
    return nil, prefix .. "failed", exited
  end
  return result
end

-- Return { status = "created", receipt = ... }, { status = "unowned" },
-- or nil and a redacted error. An absent setup performs no external work.
function M.setup(cfg, entry, owner)
  local hooks = config.database_hooks_for(cfg, entry.repo)
  if not hooks or not hooks.setup then return { status = "unowned" } end
  local result, err = run_hook(cfg, entry, owner, "setup", hooks.setup)
  if not result then return nil, err end

  if type(result.stdout) == "string" then
    local ok, response = pcall(rex.json.decode, result.stdout)
    if ok and type(response) == "table" then
      if response.status == "created" and nonempty_env_string(response.receipt) then
        return { status = "created", receipt = response.receipt }
      end
      if response.status == "unowned" and response.receipt == nil then
        return { status = "unowned" }
      end
    end
  end
  return nil, "database setup hook returned an invalid result"
end

-- Call only after lifecycle checks have matched the recorded and current
-- teardown argv and established that the registration owns the resource.
function M.teardown(cfg, entry, owner, receipt)
  if not nonempty_env_string(receipt) then return nil, "database teardown requires a valid receipt" end
  local hooks = config.database_hooks_for(cfg, entry.repo)
  if not hooks or not hooks.teardown then return nil, "database teardown hook is not configured" end
  local result, err, exited = run_hook(cfg, entry, owner, "teardown", hooks.teardown, receipt)
  if not result then return nil, err, exited end
  return true
end

return M
