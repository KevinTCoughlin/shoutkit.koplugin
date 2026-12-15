#!/usr/bin/env luajit
--[[--
Runs the seeded fuzz harness in spec/fuzz.lua for as long as you like.

    luajit tools/fuzz.lua [iterations] [seed] [target]   # default 20000 1 all
    luajit tools/fuzz.lua seeds <from> <to> [iterations] # many seeds
    luajit tools/fuzz.lua replay <target> <seed> <index> # one case, with a traceback

Targets: persisted, session, vote, codec, sniff, icy. Exits non-zero on the first failure of any
target and prints the replay command for it.
]]

local here = arg[0]:match("^(.*)/tools/[^/]+$") or "."
package.path = table.concat({
    here .. "/shoutkit.koplugin/?.lua",
    here .. "/shoutkit.koplugin/?/init.lua",
    here .. "/spec/?.lua",
    package.path,
}, ";")

local Fuzz = require("fuzz")

local function report(failures, iterations, seed)
    for _, failure in ipairs(failures) do
        print(string.format("FAIL %s seed=%d case=%d: %s", failure.target, failure.seed,
            failure.index, failure.err))
        print(string.format("  replay: luajit tools/fuzz.lua replay %s %d %d",
            failure.target, failure.seed, failure.index))
    end
    return #failures == 0
end

if arg[1] == "replay" then
    local ok, err = xpcall(function()
        Fuzz.replay(arg[2], tonumber(arg[3]), tonumber(arg[4]))
    end, debug.traceback)
    print(ok and "case passes" or err)
    os.exit(ok and 0 or 1)
end

local seeds, iterations, only
if arg[1] == "seeds" then
    seeds = { tonumber(arg[2]) or 1, tonumber(arg[3]) or 10 }
    iterations = tonumber(arg[4]) or 20000
else
    iterations = tonumber(arg[1]) or 20000
    local seed = tonumber(arg[2]) or 1
    seeds = { seed, seed }
    only = arg[3]
end

local started = os.clock()
local clean = true
for seed = seeds[1], seeds[2] do
    local failures = Fuzz.run(iterations, seed, only)
    clean = report(failures) and clean
    io.write(string.format("seed %d: %d cases per target, %s\n", seed, iterations,
        #failures == 0 and "clean" or (#failures .. " failing target(s)")))
end
print(string.format("%.1f s", os.clock() - started))
os.exit(clean and 0 or 1)
