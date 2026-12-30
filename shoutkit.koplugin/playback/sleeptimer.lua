--[[--
The sleep timer: stop the radio after N minutes.

Falling asleep with the radio on is the use case, so two details matter more
than they look:

  * **The deadline is wall-clock.** It is a time, not a countdown that only
    runs while something ticks it, so a reconnect, a closed now-playing screen
    or a device that slept through the deadline all end the same way: stopped
    the next time anything looks.
  * **The fade is optional.** The last minute ramps the volume down, but only
    on a backend that can change volume live. GStreamer bakes the volume into
    its pipeline, and stepping it there would mean restarting the stream every
    tick, so on that backend the timer simply stops at the deadline.

The timer never stops anything itself; `tick` reports "expired" and the
session decides. That keeps it testable with nothing but a fake clock.
]]

local SleepTimer = {}
SleepTimer.__index = SleepTimer

--- The fade length, or the whole timer if that is shorter.
SleepTimer.FADE_SECONDS = 60
--- Longer than this is not a sleep timer.
SleepTimer.MAX_MINUTES = 24 * 60
--- The choices the now-playing screen offers.
SleepTimer.CHOICES = { 15, 30, 45, 60, 90 }

function SleepTimer.new(opts)
    opts = opts or {}
    return setmetatable({
        clock = opts.clock or os.time,
        fade_seconds = opts.fade_seconds or SleepTimer.FADE_SECONDS,
        deadline = nil,
        last_now = nil,
        fade_length = 0,
        -- The volume when the fade began, restored afterwards so the next
        -- station does not start silent.
        fade_base = nil,
        last_set = nil,
    }, SleepTimer)
end

--- Current clock time, rebasing any active deadline if the wall clock jumped
-- backward so remaining time never inflates past what was left.
function SleepTimer:_now()
    local now = self.clock()
    if self.deadline and self.last_now and now < self.last_now then
        self.deadline = now + math.max(0, self.deadline - self.last_now)
    end
    self.last_now = now
    return now
end

--- Starts, or restarts, the timer. Returns false for a duration that is not a
-- positive number of minutes within MAX_MINUTES.
function SleepTimer:start(minutes, player)
    minutes = tonumber(minutes)
    if not minutes or minutes ~= minutes or minutes <= 0 or minutes > SleepTimer.MAX_MINUTES then
        return false
    end
    -- Restarting mid-fade puts the volume back first.
    self:_restore(player)
    local seconds = minutes * 60
    local now = self.clock()
    self.last_now = now
    self.deadline = now + seconds
    self.fade_length = math.min(self.fade_seconds, seconds)
    return true
end

function SleepTimer:is_active()
    return self.deadline ~= nil
end

--- Seconds left, or nil when the timer is off. Never negative.
function SleepTimer:remaining()
    if not self.deadline then return nil end
    local now = self:_now()
    return math.max(0, self.deadline - now)
end

--- Whole minutes left, rounded up, for display: "1 min" stays up until the
-- end rather than turning into "0 min" with a minute to go. Rounding up also
-- means the label changes once a minute, which is one e-ink refresh a minute.
function SleepTimer:remaining_minutes()
    local seconds = self:remaining()
    if not seconds then return nil end
    return math.ceil(seconds / 60)
end

function SleepTimer:is_fading()
    return self.fade_base ~= nil
end

function SleepTimer:_restore(player)
    if self.fade_base and player then
        player:set_volume(self.fade_base)
    end
    self.fade_base = nil
    self.last_set = nil
end

--- Turns the timer off and undoes any fade.
function SleepTimer:cancel(player)
    self:_restore(player)
    self.deadline = nil
    self.last_now = nil
    self.fade_length = 0
end

local function can_fade(player)
    if not player or not player.capabilities then return false end
    local caps = player:capabilities()
    return type(caps) == "table" and caps.volume == true
end

--- Advances the fade. Returns "expired" once the deadline has passed (the
-- caller stops playback first and then calls cancel(player) to clear the timer
-- and restore the volume without raising it on a still-playing stream),
-- "fading" while ramping down, or nil.
function SleepTimer:tick(player)
    if not self.deadline then return nil end
    local remaining = self:remaining()
    if remaining <= 0 then
        return "expired"
    end
    if remaining > self.fade_length or not can_fade(player) then return nil end

    if not self.fade_base then
        self.fade_base = tonumber(player.volume) or 0
    end
    local level = math.floor(self.fade_base * remaining / self.fade_length)
    -- One command per change, not per tick: a backend command is a file write.
    if level ~= self.last_set then
        self.last_set = level
        player:set_volume(level)
    end
    return "fading"
end

--- Seconds until the timer next needs a tick: one while fading, otherwise the
-- fade start or, on a backend that cannot fade, the deadline itself.
function SleepTimer:next_wake(player)
    local remaining = self:remaining()
    if not remaining then return nil end
    if not can_fade(player) then return remaining end
    if self.fade_base then return math.min(1, remaining) end
    return math.max(0, remaining - self.fade_length)
end

return SleepTimer
