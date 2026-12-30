#!/usr/bin/env luajit
-- Entry point for the test suite: `luajit spec/run.lua` from the repo root.

local here = arg[0]:match("^(.*)/[^/]+$") or "."
local root = here:match("^(.*)/spec$") or (here .. "/..")

package.path = table.concat({
    root .. "/shoutkit.koplugin/?.lua",
    root .. "/shoutkit.koplugin/?/init.lua",
    here .. "/?.lua",
    package.path,
}, ";")

local Runner = require("runner")
local Scratch = require("scratch")

-- Exposed as globals so the spec files read like busted's.
describe = Runner.describe
it = Runner.it
assert_ = Runner.assert

local specs = {
    "json_spec",
    "station_spec",
    "playlist_spec",
    "transport_spec",
    "radiobrowser_spec",
    "config_spec",
    "player_spec",
    "util_spec",
    "mpv_headers_spec",
    "mpv_control_spec",
    "gstreamer_spec",
    "session_spec",
    "codecs_spec",
    "playable_spec",
    "sniff_spec",
    "ui_spec",
    "argv_spec",
    "icy_spec",
    "fuzz_spec",
}

Scratch.start()

-- A spec that raises outside an `it` stops the run, but the scratch directory
-- still goes.
local loaded, err = xpcall(function()
    for _, spec in ipairs(specs) do
        io.write("\n", spec, " ")
        require(spec)
    end
end, debug.traceback)

local passed = Runner.report()
if not loaded then print("\nABORTED: " .. tostring(err)) end
Scratch.finish()
os.exit((loaded and passed) and 0 or 1)
