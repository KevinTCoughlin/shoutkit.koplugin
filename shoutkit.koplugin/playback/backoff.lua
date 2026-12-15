--[[--
How long to wait before the next reconnect attempt, and when to stop trying.

Bounded exponential backoff with jitter. Bounded twice: each delay is capped,
and so is the number of attempts, because an e-reader on a dead access point
must not spend the night waking its Wi-Fi to retry. The jitter is there for the
station's sake rather than ours -- a server that dropped a thousand listeners
at once should not get them all back in the same second.

Pure arithmetic: the random source is injected, so tests pin it.
]]

local Backoff = {}
Backoff.__index = Backoff

Backoff.DEFAULTS = {
    base = 2,          -- seconds before the first retry
    factor = 2,
    cap = 60,          -- no single wait is longer than this
    max_attempts = 6,  -- 2 + 4 + 8 + 16 + 32 + 60: about two minutes in all
    jitter = 0.5,      -- each wait is scaled into [1 - jitter, 1] of itself
}

local function finite(value, fallback)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge then
        return fallback
    end
    return value
end

function Backoff.new(opts)
    opts = opts or {}
    local d = Backoff.DEFAULTS
    local self = setmetatable({
        base = math.max(0, finite(opts.base, d.base)),
        factor = math.max(1, finite(opts.factor, d.factor)),
        cap = math.max(0, finite(opts.cap, d.cap)),
        max_attempts = math.max(0, math.floor(finite(opts.max_attempts, d.max_attempts))),
        jitter = math.min(1, math.max(0, finite(opts.jitter, d.jitter))),
        random = opts.random or math.random,
    }, Backoff)
    return self
end

--- The wait before attempt `attempt` (1-based), in seconds. Never negative,
-- never above `cap`.
function Backoff:delay(attempt)
    attempt = math.max(1, math.floor(finite(attempt, 1)))
    -- Computed in steps and stopped at the cap, so attempt 2000 cannot
    -- overflow to infinity on the way there.
    local delay = self.base
    for _ = 2, attempt do
        -- Also stops when the delay can no longer grow (a zero base, a
        -- factor of one), or this loop would run `attempt` times for nothing.
        if delay >= self.cap or delay <= 0 or self.factor == 1 then break end
        delay = delay * self.factor
    end
    if delay > self.cap then delay = self.cap end

    local roll = finite(self.random(), 0)
    if roll < 0 then roll = 0 elseif roll > 1 then roll = 1 end
    return delay * (1 - self.jitter * roll)
end

--- Whether attempt `attempt` (1-based) is still allowed.
function Backoff:allows(attempt)
    return attempt <= self.max_attempts
end

return Backoff
