std = "luajit"
read_globals = { "rex" } -- provided by the Rex runtime
max_line_length = false
-- Fixtures stand in for Rex and replace parts of it.
files["test/"] = { globals = { "rex" } }
-- The unit tests inject I/O failures by swapping io and os functions.
files["test/unit.lua"] = { ignore = { "122" } }
