-- A short, fixed slice of the fuzz harness (spec/fuzz.lua), so every test run
-- replays the same few thousand cases. Longer runs: `just fuzz`.
local Fuzz = require("fuzz")

describe("Fuzz slice", function()
    for _, target in ipairs(Fuzz.TARGETS) do
        local cases = Fuzz.SLICE[target] or 1500
        it(target .. " holds its invariants over " .. cases .. " seeded cases", function()
            local failures = Fuzz.run(cases, 1, target)
            local first = failures[1]
            if first then
                error(string.format("case %s/%d/%d: %s\n      replay: luajit tools/fuzz.lua replay %s %d %d",
                    first.target, first.seed, first.index, first.err,
                    first.target, first.seed, first.index))
            end
        end)
    end
end)
