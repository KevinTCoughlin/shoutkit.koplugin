--[[--
A listening session: the Player, plus what the radio needs around it.

The koaudio Player is a state machine over one item and knows nothing about
time. Two radio features are about time, and both outlive any single
`player:play()`, so they live here instead:

  * **Reconnect.** A live stream that drops is retried with bounded,
    jittered backoff (see playback/backoff.lua) until it plays again or the
    attempts run out. Only a stream that actually played is retried -- one
    that never got that far has a bad URL, and retrying it six times only
    delays the error. A user's stop always wins: nothing reconnects after it.
  * **The sleep timer** (playback/sleeptimer.lua), which is a wall-clock
    deadline, so a reconnect in the middle of it changes nothing.

The session does not schedule itself. KOReader has no threads; the host calls
`tick()` -- every second while the now-playing screen is up, and every few
seconds in the background otherwise, as `next_wake()` suggests -- and gets
events back through `on_event`. Clock and random source are injected, so the
specs run on a fake clock with a scripted backend.

Events, as `on_event(name, detail)`:
  "reconnecting"  { attempt =, max =, delay =, error = }  a retry is scheduled
  "reconnected"   { attempt = }                           a retry is playing
  "gave_up"       { attempts =, error = }                 stopped for good
  "failed"        { error = [, error_kind =, codec =] }   never played, or
                                                          cannot ever play
  "slept"         {}                                      the timer ran out
]]

local Backoff = require("playback.backoff")
local SleepTimer = require("playback.sleeptimer")

local Session = {}
Session.__index = Session

--- A stream has to play this long before a later drop counts as a fresh one
-- rather than as the next attempt; a stream that flaps every few seconds
-- would otherwise reset its attempt count forever.
Session.STABLE_AFTER = 30
--- A reconnect that has not reached "playing" by now is a failed attempt.
Session.CONNECT_TIMEOUT = 30
--- How often to look while playing with nothing else due. Cheap: one status
-- file read, no screen refresh.
Session.IDLE_WAKE = 5

local function copy(item)
    local out = {}
    for key, value in pairs(item) do out[key] = value end
    return out
end

function Session.new(opts)
    opts = opts or {}
    local clock = opts.clock or os.time
    local self = setmetatable({
        player = assert(opts.player, "Session needs a player"),
        clock = clock,
        backoff = opts.backoff or Backoff.new(opts.backoff_opts),
        sleep = SleepTimer.new{ clock = clock, fade_seconds = opts.fade_seconds },
        stable_after = opts.stable_after or Session.STABLE_AFTER,
        connect_timeout = opts.connect_timeout or Session.CONNECT_TIMEOUT,
        on_event = opts.on_event,
        item = nil,          -- what to reconnect to; nil once the session ends
        played = false,      -- whether this item ever reached "playing"
        attempts = 0,        -- consecutive failed reconnects
        pending = nil,       -- { at =, attempt = } while waiting to retry
        attempt_started = nil,
        playing_since = nil,
        gave_up = nil,       -- { attempts =, error = } after giving up
        _own_stop = 0,
        _sleep_token = 0,
    }, Session)
    -- Someone stopping the player directly, rather than through the session,
    -- is still a user's stop, and it still wins -- even with a retry pending.
    -- Player:stop clears the item and announces "stopped"; a backend that
    -- reports "stopped" by itself leaves the item, so the two cannot be
    -- confused, and the session's own stops are flagged.
    self.player:subscribe(function(state)
        if state == "stopped" and self.player.item == nil and self._own_stop == 0 then
            self:_reset()
            self.sleep:cancel(self.player)
        end
    end)
    return self
end

function Session:_stop_player()
    self._own_stop = self._own_stop + 1
    local ok, err = pcall(self.player.stop, self.player)
    self._own_stop = self._own_stop - 1
    if not ok then error(err, 0) end
end

function Session:_emit(name, detail)
    if self.on_event then
        -- A broken handler is a UI bug; it must not wedge the session.
        pcall(self.on_event, name, detail or {})
    end
end

function Session:_reset()
    self.item = nil
    self.played = false
    self.attempts = 0
    self.pending = nil
    self.attempt_started = nil
    self.playing_since = nil
end

--- Plays an item at the user's request: a fresh session for reconnects, but
-- the sleep timer is left alone -- changing station is not waking up.
function Session:play(item)
    self:_reset()
    self.gave_up = nil
    if type(item) ~= "table" then
        return self.player:play(item)
    end
    local next_item = copy(item)
    self.item = next_item
    local ok, err = self.player:play(item)
    -- A player listener may have stopped the session or started a new item.
    if self.item ~= next_item then return false, err end
    if not ok then
        self.item = nil
        return false, err
    end
    return true
end

--- Stops at the user's request. Cancels the sleep timer and any pending
-- reconnect; nothing restarts playback after this except another `play`.
function Session:stop()
    self:_end()
    return true
end

--- Ends the session without the user asking (timer, give-up, failure).
function Session:_end()
    local sleep_token = self._sleep_token
    self:_reset()
    self:_stop_player()
    -- A player listener may have started a new sleep timer or item during stop().
    if self._sleep_token == sleep_token then
        self.sleep:cancel(self.item == nil and self.player or nil)
    end
end

function Session:set_sleep(minutes)
    local ok = self.sleep:start(minutes, self.player)
    if ok then self._sleep_token = self._sleep_token + 1 end
    return ok
end

function Session:cancel_sleep()
    self._sleep_token = self._sleep_token + 1
    self.sleep:cancel(self.player)
end

function Session:sleep_minutes()
    return self.sleep:remaining_minutes()
end

--- Whether the host should keep ticking.
function Session:is_active()
    return self.item ~= nil or self.sleep:is_active()
end

--- nil, or what the now-playing screen should say about a reconnect:
-- { phase = "waiting" | "connecting", attempt =, max = [, error =] } or
-- { phase = "gave_up", attempts =, error = }.
function Session:reconnect_status()
    if self.pending then
        return {
            phase = "waiting", attempt = self.pending.attempt,
            max = self.backoff.max_attempts, error = self.pending.error,
        }
    end
    if self.attempt_started and self.item then
        return { phase = "connecting", attempt = self.attempts, max = self.backoff.max_attempts }
    end
    if self.gave_up then
        return { phase = "gave_up", attempts = self.gave_up.attempts, error = self.gave_up.error }
    end
    return nil
end

--- Records one failed attempt and either schedules the next or gives up.
function Session:_retry(now, err)
    local attempt = self.attempts + 1
    if not self.backoff:allows(attempt) then
        local attempts = self.attempts
        self:_end()
        -- A player listener may have started a new item during teardown.
        if self.item ~= nil then return nil end
        self.gave_up = { attempts = attempts, error = err }
        self:_emit("gave_up", { attempts = attempts, error = err })
        return "gave_up"
    end
    local item = self.item
    self.attempts = attempt
    -- Whatever is left of the dropped attempt goes now: a pipeline still
    -- buffering in the background would be killed by the next play anyway,
    -- and until then it is a process and a socket doing nothing useful.
    self:_stop_player()
    -- A player listener may have stopped the session or started a new item.
    if self.item ~= item then return nil end
    local delay = self.backoff:delay(attempt)
    self.pending = { at = now + delay, started_at = now, delay = delay, attempt = attempt, error = err }
    self.attempt_started = nil
    self.playing_since = nil
    self:_emit("reconnecting", {
        attempt = attempt, max = self.backoff.max_attempts, delay = delay, error = err,
    })
    return "reconnecting"
end

--- Advances everything by one look. Returns the event it emitted, if any.
function Session:tick()
    local now = self.clock()

    if self.sleep:is_active() then
        if self.sleep:tick(self.player) == "expired" then
            self:_end()
            if self.item ~= nil then return nil end
            self:_emit("slept")
            return "slept"
        end
    end

    if not self.item then
        -- Nothing of ours is playing, but keep the player's own state fresh
        -- for whoever reads it.
        self.player:tick()
        return nil
    end

    local item = self.item
    if self.pending then
        if self.pending.started_at and now < self.pending.started_at then
            self.pending.started_at = now
            self.pending.at = now + self.pending.delay
        end
        if now < self.pending.at then return nil end
        self.pending = nil
        self.attempt_started = now
        local ok, err = self.player:play(copy(item))
        -- A player listener may have stopped the session or started a new item.
        if self.item ~= item then return nil end
        if not ok then return self:_retry(now, err) end
        return nil
    end

    local state = self.player:tick()
    if self.item ~= item then return nil end

    if state == "playing" then
        if not self.played then self.played = true end
        if self.attempt_started then
            self.attempt_started = nil
            self:_emit("reconnected", { attempt = self.attempts })
        end
        if self.attempts > 0 then
            if not self.playing_since or now < self.playing_since then
                self.playing_since = now
            elseif now - self.playing_since >= self.stable_after then
                self.attempts = 0
                self.playing_since = nil
            end
        end
        return nil
    end

    if state == "error" or state == "stopped" then
        local status = self.player.status or {}
        local err = status.error or "stream ended"
        local is_stream = (self.item.kind or "stream") == "stream"
        -- A backend that says retrying is pointless (an unsupported codec:
        -- the same URL sends the same bytes) is believed, whether or not
        -- the stream got as far as playing.
        local fatal = state == "error" and (status.fatal == "1" or status.fatal == true)
        if fatal or not self.played or not is_stream then
            -- Never played, or a file that ended: nothing to reconnect to.
            self:_end()
            if self.item ~= nil then return nil end
            if state == "error" then
                self:_emit("failed", {
                    error = err,
                    error_kind = type(status.error_kind) == "string" and status.error_kind or nil,
                    codec = type(status.codec) == "string" and status.codec ~= "" and status.codec or nil,
                })
                return "failed"
            end
            return nil
        end
        return self:_retry(now, err)
    end

    -- opening or buffering: a reconnect that never gets anywhere is a failure.
    if self.attempt_started and (state == "opening" or state == "buffering") then
        if now < self.attempt_started then
            self.attempt_started = now
        elseif now - self.attempt_started >= self.connect_timeout then
            return self:_retry(now, "timed out connecting")
        end
    end
    return nil
end

--- Seconds until the next tick matters, for a host scheduling background
-- wake-ups. Never below one second.
function Session:next_wake()
    local now = self.clock()
    local wake = self.item and Session.IDLE_WAKE or nil
    local function earliest(seconds)
        if seconds and (not wake or seconds < wake) then wake = seconds end
    end
    if self.pending then
        if self.pending.started_at and now < self.pending.started_at then
            earliest(self.pending.delay)
        else
            earliest(self.pending.at - now)
        end
    end
    earliest(self.sleep:next_wake(self.player))
    if not wake then return nil end
    return math.max(1, wake)
end

return Session
