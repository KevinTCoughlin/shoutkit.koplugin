local Backoff = require("playback.backoff")
local Player = require("koaudio.player")
local Session = require("playback.session")
local SleepTimer = require("playback.sleeptimer")

--- A backend the test steers by hand: `status` is whatever poll() reports
--- next, and every play, stop and volume change is recorded.
local function fake_backend(capabilities)
    local backend = {
        name = "fake",
        capabilities = capabilities or { pause = true, volume = true },
        status = nil,
        plays = {},
        stops = 0,
        volumes = {},
        running = false,
        fail_play = nil,
    }
    function backend:play(item, opts)
        if self.fail_play then return false, self.fail_play end
        self.plays[#self.plays + 1] = item.url
        self.volume = opts and opts.volume
        self.status = nil
        self.running = true
        return true
    end
    function backend:stop()
        self.stops = self.stops + 1
        self.running = false
        return true
    end
    function backend:poll() return self.status end
    function backend:is_running() return self.running end
    function backend:pause() return true end
    function backend:resume() return true end
    function backend:set_volume(level)
        self.volumes[#self.volumes + 1] = level
        self.volume = level
        return true
    end
    return backend
end

--- A session on a fake clock, with no jitter so delays are exact, and every
--- event it emits collected in order.
local function rig(opts)
    opts = opts or {}
    local clock = { now = 1000 }
    local backend = fake_backend(opts.capabilities)
    local player = Player.new{ backend_instance = backend, volume = opts.volume or 60 }
    local events = {}
    local session = Session.new{
        player = player,
        clock = function() return clock.now end,
        backoff = Backoff.new{ random = function() return 0 end, max_attempts = opts.max_attempts },
        on_event = function(name, detail) events[#events + 1] = { name = name, detail = detail } end,
    }
    local function advance(seconds)
        clock.now = clock.now + seconds
        return session:tick()
    end
    return session, backend, player, events, advance, clock
end

local STREAM = { url = "http://radio/stream", title = "Radio", kind = "stream" }

--- Plays STREAM until the backend reports "playing".
local function start_playing(session, backend, advance)
    assert(session:play(STREAM))
    backend.status = { state = "playing" }
    advance(1)
end

local function event_names(events)
    local names = {}
    for _, event in ipairs(events) do names[#names + 1] = event.name end
    return table.concat(names, ",")
end

describe("Backoff", function()
    it("grows exponentially and stops at the cap", function()
        local backoff = Backoff.new{ base = 2, factor = 2, cap = 60, random = function() return 0 end }
        local delays = {}
        for attempt = 1, 7 do delays[#delays + 1] = backoff:delay(attempt) end
        assert_.equal("2,4,8,16,32,60,60", table.concat(delays, ","))
    end)

    it("jitters each wait down by at most the jitter fraction", function()
        local backoff = Backoff.new{ base = 8, cap = 60, jitter = 0.5, random = function() return 1 end }
        assert_.equal(4, backoff:delay(1))
        backoff.random = function() return 0.5 end
        assert_.equal(6, backoff:delay(1))
    end)

    it("never goes negative or past the cap, whatever the random source says", function()
        for _, roll in ipairs({ -5, 0, 0.3, 1, 7, 0 / 0, math.huge }) do
            local backoff = Backoff.new{ cap = 60, random = function() return roll end }
            for _, attempt in ipairs({ 1, 2, 6, 100, 1e9, -3, 0 / 0 }) do
                local delay = backoff:delay(attempt)
                assert_.truthy(delay >= 0 and delay <= 60,
                    "delay " .. tostring(delay) .. " for roll " .. tostring(roll))
            end
        end
    end)

    it("does not spin on a base that cannot grow", function()
        local started = os.clock()
        local backoff = Backoff.new{ base = 0, factor = 1, random = function() return 0 end }
        assert_.equal(0, backoff:delay(1e9))
        assert_.truthy(os.clock() - started < 0.1)
    end)

    it("ignores nonsense options rather than producing nonsense waits", function()
        local backoff = Backoff.new{ base = 0 / 0, factor = -2, cap = math.huge, max_attempts = "x",
            jitter = 9, random = function() return 0 end }
        assert_.equal(2, backoff:delay(1))
        assert_.equal(Backoff.DEFAULTS.max_attempts, backoff.max_attempts)
    end)
end)

describe("Session reconnect", function()
    it("retries a dropped stream after the backoff delay", function()
        local session, backend, _player, events, advance = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error", error = "connection reset" }
        assert_.equal("reconnecting", advance(1))
        assert_.equal(2, events[1].detail.delay)
        assert_.equal("connection reset", events[1].detail.error)

        advance(1)
        assert_.len(1, backend.plays, "must wait out the delay")
        advance(1)
        assert_.len(2, backend.plays, "retries once the delay has passed")
        assert_.equal("http://radio/stream", backend.plays[2])

        backend.status = { state = "playing" }
        advance(1)
        assert_.equal("reconnecting,reconnected", event_names(events))
    end)

    it("treats a stream that ends on its own as a drop", function()
        local session, backend, _player, _events, advance = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "stopped" }
        assert_.equal("reconnecting", advance(1))
    end)

    it("backs off further on each consecutive failure, then gives up", function()
        local session, backend, player, events, advance = rig{ max_attempts = 3 }
        start_playing(session, backend, advance)
        local waits = {}
        for _ = 1, 3 do
            backend.status = { state = "error", error = "down" }
            advance(1)
            waits[#waits + 1] = events[#events].detail.delay
            advance(events[#events].detail.delay)
        end
        assert_.equal("2,4,8", table.concat(waits, ","))
        backend.status = { state = "error", error = "still down" }
        assert_.equal("gave_up", advance(1))

        local last = events[#events]
        assert_.equal("gave_up", last.name)
        assert_.equal(3, last.detail.attempts)
        assert_.equal("still down", last.detail.error)
        assert_.equal("stopped", player.state)
        assert_.falsy(session:is_active())
        local status = session:reconnect_status()
        assert_.equal("gave_up", status.phase)

        local plays = #backend.plays
        advance(600)
        assert_.len(plays, backend.plays, "nothing after giving up")
    end)

    it("counts a backend that refuses to start as a failed attempt", function()
        local session, backend, _player, events, advance = rig{ max_attempts = 2 }
        start_playing(session, backend, advance)
        backend.status = { state = "error", error = "drop" }
        advance(1)
        backend.fail_play = "no network"
        advance(2)
        assert_.equal("reconnecting", events[#events].name)
        assert_.equal(2, events[#events].detail.attempt)
        assert_.equal("no network", events[#events].detail.error)
        advance(4)
        assert_.equal("gave_up", events[#events].name)
    end)

    it("counts a reconnect stuck buffering as a failed attempt", function()
        local session, backend, _player, events, advance = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error" }
        advance(1)
        advance(2)
        backend.status = { state = "buffering" }
        advance(Session.CONNECT_TIMEOUT - 1)
        assert_.equal(1, events[#events].detail.attempt, "not yet")
        advance(1)
        assert_.equal(2, events[#events].detail.attempt)
        assert_.equal("timed out connecting", events[#events].detail.error)
    end)

    it("starts counting again once a reconnected stream has been stable", function()
        local session, backend, _player, events, advance = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error" }
        advance(1)
        advance(2)
        backend.status = { state = "playing" }
        advance(1)
        advance(Session.STABLE_AFTER)
        backend.status = { state = "error" }
        advance(1)
        assert_.equal(1, events[#events].detail.attempt, "a fresh drop starts at attempt 1")
    end)

    it("does not reset the count for a stream that flaps", function()
        local session, backend, _player, events, advance = rig()
        start_playing(session, backend, advance)
        for expected = 1, 3 do
            backend.status = { state = "error" }
            advance(1)
            assert_.equal(expected, events[#events].detail.attempt)
            advance(events[#events].detail.delay)
            backend.status = { state = "playing" }
            advance(5)
        end
    end)

    it("never reconnects after the user presses stop", function()
        local session, backend, _player, _events, advance = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error" }
        advance(1)
        session:stop()
        advance(600)
        assert_.len(1, backend.plays)
        assert_.nil_(session:reconnect_status())
        assert_.falsy(session:is_active())
    end)

    it("ignores a late error from a stream the user stopped", function()
        local session, backend, _player, events, advance = rig()
        start_playing(session, backend, advance)
        session:stop()
        backend.status = { state = "error", error = "late" }
        advance(1)
        advance(600)
        assert_.len(1, backend.plays)
        assert_.len(0, events)
    end)

    it("treats stopping the player directly as the user's stop", function()
        local session, backend, player, _events, advance = rig()
        start_playing(session, backend, advance)
        player:stop()
        advance(1)
        advance(600)
        assert_.len(1, backend.plays)
        assert_.falsy(session:is_active())
    end)

    it("treats a direct stop during a pending retry as the user's stop", function()
        local session, backend, player, _events, advance = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error" }
        advance(1)
        assert_.truthy(session:reconnect_status())
        player:stop()
        advance(600)
        assert_.len(1, backend.plays)
        assert_.falsy(session:is_active())
    end)

    it("reports a stream that never played instead of retrying it", function()
        local session, backend, player, events, advance = rig()
        assert_.truthy(session:play(STREAM))
        backend.status = { state = "error", error = "404" }
        assert_.equal("failed", advance(1))
        assert_.equal("404", events[1].detail.error)
        assert_.equal("stopped", player.state)
        advance(600)
        assert_.len(1, backend.plays)
    end)

    it("does not reconnect a file that finished", function()
        local session, backend, _player, events, advance = rig()
        assert_.truthy(session:play{ url = "file:///ep.mp3", kind = "file" })
        backend.status = { state = "playing" }
        advance(1)
        backend.status = { state = "stopped" }
        advance(1)
        advance(600)
        assert_.len(1, backend.plays)
        assert_.len(0, events)
    end)

    it("starts over when the user picks a station while a retry is pending", function()
        local session, backend, _player, _events, advance = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error" }
        advance(1)
        assert_.truthy(session:play{ url = "http://other/", kind = "stream" })
        advance(600)
        assert_.len(2, backend.plays, "the old retry must not fire")
        assert_.equal("http://other/", backend.plays[2])
    end)

    it("says which attempt it is on for the now-playing screen", function()
        local session, backend, _player, _events, advance = rig()
        start_playing(session, backend, advance)
        assert_.nil_(session:reconnect_status())
        backend.status = { state = "error", error = "drop" }
        advance(1)
        local status = session:reconnect_status()
        assert_.equal("waiting", status.phase)
        assert_.equal(1, status.attempt)
        assert_.equal(Backoff.DEFAULTS.max_attempts, status.max)
        advance(2)
        assert_.equal("connecting", session:reconnect_status().phase)
        backend.status = { state = "playing" }
        advance(1)
        assert_.nil_(session:reconnect_status())
    end)

    it("wakes the host in time for the next retry", function()
        local session, backend, _player, _events, advance = rig()
        start_playing(session, backend, advance)
        assert_.equal(Session.IDLE_WAKE, session:next_wake())
        backend.status = { state = "error" }
        advance(1)
        assert_.equal(2, session:next_wake())
    end)

    it("survives an event handler that raises", function()
        local session, backend, _player, _events, advance = rig()
        session.on_event = function() error("widget bug") end
        start_playing(session, backend, advance)
        backend.status = { state = "error" }
        assert_.equal("reconnecting", advance(1))
    end)
end)

describe("Sleep timer", function()
    it("refuses a duration that is not a sensible number of minutes", function()
        local session = rig()
        for _, bad in ipairs({ 0, -5, 0 / 0, "soon", SleepTimer.MAX_MINUTES + 1, math.huge }) do
            assert_.falsy(session:set_sleep(bad), "accepted " .. tostring(bad))
        end
        assert_.nil_(session:sleep_minutes())
    end)

    it("shows whole minutes left, rounded up", function()
        local session, backend, _player, _events, advance = rig()
        start_playing(session, backend, advance)
        assert_.truthy(session:set_sleep(30))
        assert_.equal(30, session:sleep_minutes())
        advance(1)
        assert_.equal(30, session:sleep_minutes())
        advance(29 * 60 - 2)
        assert_.equal(2, session:sleep_minutes(), "61 seconds is still two minutes")
        advance(1)
        assert_.equal(1, session:sleep_minutes())
    end)

    it("stops playback at the deadline and says so", function()
        local session, backend, player, events, advance = rig()
        start_playing(session, backend, advance)
        session:set_sleep(15)
        advance(15 * 60 - 1)
        assert_.equal("playing", player.state)
        assert_.equal("slept", advance(1))
        assert_.equal("stopped", player.state)
        assert_.equal("slept", events[#events].name)
        assert_.falsy(session:is_active())
        assert_.nil_(session:sleep_minutes())
    end)

    it("fades out over the last minute and restores the volume afterwards", function()
        local session, backend, player, _events, advance = rig{ volume = 60 }
        start_playing(session, backend, advance)
        session:set_sleep(2)
        advance(59)
        assert_.len(0, backend.volumes, "no fade before the last minute")
        local previous = 60
        for _ = 1, 60 do
            advance(1)
            assert_.truthy(player.volume <= previous, "the fade must only go down")
            previous = player.volume
        end
        assert_.truthy(player.volume <= 1, "nearly silent at the end, got " .. player.volume)
        advance(1)
        assert_.equal("stopped", player.state)
        assert_.equal(60, player.volume, "the next station must not start silent")
    end)

    it("does not fade on a backend that cannot change volume live", function()
        local session, backend, player, _events, advance = rig{ capabilities = { volume = false } }
        start_playing(session, backend, advance)
        session:set_sleep(1)
        for _ = 1, 59 do advance(1) end
        assert_.len(0, backend.volumes)
        assert_.equal("playing", player.state)
        assert_.equal("slept", advance(1))
        assert_.equal("stopped", player.state)
    end)

    it("keeps its deadline across a reconnect", function()
        local session, backend, player, _events, advance = rig()
        start_playing(session, backend, advance)
        session:set_sleep(5)
        advance(60)
        backend.status = { state = "error" }
        advance(1)
        advance(2)
        backend.status = { state = "playing" }
        advance(1)
        assert_.len(2, backend.plays, "reconnected")
        assert_.equal(4, session:sleep_minutes(), "64 seconds in, the deadline has not moved")
        advance(5 * 60 - 64)
        assert_.equal("stopped", player.state)
    end)

    it("ends a pending reconnect when it runs out", function()
        local session, backend, _player, events, advance = rig()
        start_playing(session, backend, advance)
        session:set_sleep(1)
        advance(58)
        backend.status = { state = "error" }
        advance(1)
        assert_.equal("slept", advance(2))
        advance(600)
        assert_.len(1, backend.plays, "no retry after the timer stopped everything")
        assert_.equal("reconnecting,slept", event_names(events))
    end)

    it("continues a fade on the reconnected stream rather than jumping back up", function()
        local session, backend, player, _events, advance = rig{ volume = 80 }
        start_playing(session, backend, advance)
        session:set_sleep(1)
        advance(30)
        local faded = player.volume
        assert_.truthy(faded < 80)
        backend.status = { state = "error" }
        advance(1)
        advance(2)
        assert_.truthy(backend.volume <= faded, "replayed at " .. tostring(backend.volume))
    end)

    it("is cancelled by stop, and stop puts a faded volume back", function()
        local session, backend, player, _events, advance = rig{ volume = 50 }
        start_playing(session, backend, advance)
        session:set_sleep(1)
        advance(30)
        assert_.truthy(player.volume < 50)
        session:stop()
        assert_.nil_(session:sleep_minutes())
        assert_.equal(50, player.volume)
    end)

    it("stops playback before restoring faded volume on expiry and on stop", function()
        local session, backend, player, _events, advance = rig{ volume = 60 }
        local events_order = {}
        local orig_stop = backend.stop
        local orig_set_volume = backend.set_volume
        function backend:stop()
            events_order[#events_order + 1] = "stop"
            return orig_stop(self)
        end
        function backend:set_volume(level)
            events_order[#events_order + 1] = (self.running and "live_vol:" or "stopped_vol:") .. level
            return orig_set_volume(self, level)
        end

        start_playing(session, backend, advance)
        session:set_sleep(1)
        advance(59)
        events_order = {}
        assert_.equal("slept", advance(1))
        assert_.equal("stop,stopped_vol:60", table.concat(events_order, ","))
        assert_.equal(60, player.volume)

        -- User stop mid-fade must also stop before restoring volume.
        start_playing(session, backend, advance)
        session:set_sleep(1)
        advance(30)
        events_order = {}
        session:stop()
        assert_.equal("stop,stopped_vol:60", table.concat(events_order, ","))
        assert_.equal(60, player.volume)
    end)

    it("can be turned off mid-fade, restoring the volume", function()
        local session, backend, player, _events, advance = rig{ volume = 40 }
        start_playing(session, backend, advance)
        session:set_sleep(1)
        advance(45)
        session:cancel_sleep()
        assert_.equal(40, player.volume)
        advance(600)
        assert_.equal("playing", player.state)
    end)

    it("survives a station change", function()
        local session, backend, _player, _events, advance = rig()
        start_playing(session, backend, advance)
        session:set_sleep(10)
        session:play{ url = "http://other/", kind = "stream" }
        assert_.equal(10, session:sleep_minutes())
    end)

    it("wakes the host for the fade, then every second through it", function()
        local session, backend, _player, _events, advance = rig()
        start_playing(session, backend, advance)
        session:set_sleep(1)
        assert_.equal(1, session:next_wake())
        session:set_sleep(10)
        assert_.equal(Session.IDLE_WAKE, session:next_wake())
        advance(9 * 60)
        advance(1)
        assert_.equal(1, session:next_wake())
    end)
end)

describe("Session and a backend that says retrying is pointless", function()
    it("reports an unsupported codec once instead of reconnecting", function()
        local session, backend, _player, events, advance = rig()
        assert(session:play(STREAM))
        -- The GStreamer control script calls a stream playing as soon as its
        -- first bytes arrive, so a codec refusal can follow a "playing".
        backend.status = { state = "playing" }
        advance(1)
        backend.status = { state = "error", error = "unsupported codec: aac",
            error_kind = "unsupported_codec", codec = "aac", fatal = "1" }
        assert_.equal("failed", advance(1))
        assert_.equal("failed", event_names(events))
        local detail = events[#events].detail
        assert_.equal("unsupported_codec", detail.error_kind)
        assert_.equal("aac", detail.codec)
        assert_.falsy(session:is_active())
        advance(600)
        assert_.len(1, backend.plays)
    end)

    it("still reconnects an ordinary drop", function()
        local session, backend, _player, events, advance = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error", error = "the stream ended" }
        assert_.equal("reconnecting", advance(1))
        assert_.equal("reconnecting", events[#events].name)
    end)
end)

describe("Session reentrant stops", function()
    it("does not crash when a player listener stops during error handling", function()
        local session, backend, player, events, advance = rig()
        assert_.truthy(session:play(STREAM))
        player:subscribe(function(state)
            if state == "error" then player:stop() end
        end)
        backend.status = { state = "error", error = "boom" }
        assert_.nil_(advance(1))
        assert_.falsy(session:is_active())
        assert_.len(0, events)
    end)

    it("does not reschedule a reconnect when a listener stops during retry play", function()
        local session, backend, player, events, advance = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error", error = "drop" }
        assert_.equal("reconnecting", advance(1))

        backend.fail_play = "no network"
        player:subscribe(function(state)
            if state == "opening" then player:stop() end
        end)
        assert_.nil_(advance(2))
        assert_.falsy(session:is_active())
        assert_.nil_(session:reconnect_status())
        assert_.equal("reconnecting", event_names(events))
    end)

    it("does not reschedule a reconnect when a listener stops during retry teardown", function()
        local session, backend, player, events, advance = rig()
        start_playing(session, backend, advance)
        local stopped = false
        player:subscribe(function(state)
            if state == "stopped" and not stopped then
                stopped = true
                session:stop()
            end
        end)
        backend.status = { state = "error", error = "drop" }
        assert_.nil_(advance(1))
        assert_.falsy(session:is_active())
        assert_.nil_(session:reconnect_status())
        assert_.len(0, events)
    end)

    it("does not arm a stale reconnect when a listener swaps items during retry teardown", function()
        local session, backend, player, events, advance = rig()
        start_playing(session, backend, advance)
        local other = { url = "http://example.com/other.mp3", title = "Other", kind = "stream" }
        local swapped = false
        player:subscribe(function(state)
            if state == "stopped" and not swapped then
                swapped = true
                session:play(other)
            end
        end)
        backend.status = { state = "error", error = "drop" }
        assert_.nil_(advance(1))
        assert_.equal(other.url, session.item.url)
        assert_.nil_(session:reconnect_status())
        assert_.len(0, events)
        assert_.len(2, backend.plays)
        advance(10)
        assert_.len(2, backend.plays)
    end)

    it("does not emit gave_up when a listener swaps items during give-up teardown", function()
        local session, backend, player, events, advance = rig{ max_attempts = 0 }
        start_playing(session, backend, advance)
        local other = { url = "http://example.com/other.mp3", title = "Other", kind = "stream" }
        local swapped = false
        player:subscribe(function(state)
            if state == "stopped" and not swapped then
                swapped = true
                session:play(other)
            end
        end)
        backend.status = { state = "error", error = "drop" }
        assert_.nil_(advance(1))
        assert_.equal(other.url, session.item.url)
        assert_.nil_(session:reconnect_status())
        assert_.len(0, events)
    end)

    it("does not emit failed when a listener swaps items during fatal teardown", function()
        local session, backend, player, events, advance = rig()
        assert_.truthy(session:play(STREAM))
        local other = { url = "http://example.com/other.mp3", title = "Other", kind = "stream" }
        local swapped = false
        player:subscribe(function(state)
            if state == "stopped" and not swapped then
                swapped = true
                session:play(other)
            end
        end)
        backend.status = { state = "error", error = "bad stream", fatal = "1" }
        assert_.nil_(advance(1))
        assert_.equal(other.url, session.item.url)
        assert_.len(0, events)
    end)

    it("does not emit slept when a listener swaps items during sleep teardown", function()
        local session, backend, player, events, advance = rig()
        start_playing(session, backend, advance)
        assert_.truthy(session:set_sleep(1))
        local other = { url = "http://example.com/other.mp3", title = "Other", kind = "stream" }
        local swapped = false
        player:subscribe(function(state)
            if state == "stopped" and not swapped then
                swapped = true
                session:play(other)
            end
        end)
        assert_.nil_(advance(60))
        assert_.equal(other.url, session.item.url)
        assert_.len(0, events)
    end)

    it("does not resurrect a session when a listener stops during play()", function()
        local session, backend, player = rig()
        local stopped = false
        player:subscribe(function(state)
            if state == "opening" and not stopped then
                stopped = true
                session:stop()
            end
        end)
        assert_.falsy(session:play(STREAM))
        assert_.falsy(session:is_active())
        assert_.nil_(session.item)
        assert_.equal("stopped", player.state)
        assert_.len(0, backend.plays)
    end)

    it("does not clobber a swapped item when a listener calls play() during opening", function()
        local session, backend, player = rig()
        local other = { url = "http://example.com/other.mp3", title = "Other", kind = "stream" }
        local swapped = false
        player:subscribe(function(state)
            if state == "opening" and not swapped then
                swapped = true
                session:play(other)
            end
        end)
        assert_.falsy(session:play(STREAM))
        assert_.equal(other.url, session.item.url)
        assert_.deep_equal({ other.url }, backend.plays)
    end)

    it("handles non-table item in Session:play without raising", function()
        local session, backend, player = rig()
        backend.fail_play = "no URL"
        local ok, err = session:play(nil)
        assert_.falsy(ok)
        assert_.equal("no URL", err)
        assert_.nil_(session.item)
        assert_.equal("error", player.state)
        assert_.len(0, backend.plays)
    end)

    it("preserves a sleep timer started reentrantly during stop() or teardown", function()
        local session, _backend, player, _events, advance = rig()
        start_playing(session, _backend, advance)
        assert_.truthy(session:set_sleep(15))
        local restarted = false
        player:subscribe(function(state)
            if state == "stopped" and not restarted then
                restarted = true
                -- Same duration at the same clock tick as the old timer.
                session:set_sleep(15)
            end
        end)
        session:stop()
        assert_.equal(15, session:sleep_minutes())
        assert_.truthy(session:is_active())

        local session2, backend2, player2, _events2, advance2 = rig()
        start_playing(session2, backend2, advance2)
        assert_.truthy(session2:set_sleep(1))
        local other = { url = "http://example.com/other.mp3", title = "Other", kind = "stream" }
        local swapped = false
        player2:subscribe(function(state)
            if state == "stopped" and not swapped then
                swapped = true
                session2:play(other)
                session2:set_sleep(20)
            end
        end)
        assert_.nil_(advance2(60))
        assert_.equal(other.url, session2.item.url)
        assert_.equal(20, session2:sleep_minutes())
    end)

    it("cancels an old fading sleep timer without raising volume on a reentrantly started stream", function()
        local session, backend, player, events, advance = rig{ volume = 60 }
        start_playing(session, backend, advance)
        assert_.truthy(session:set_sleep(1))
        advance(59)
        local faded = player.volume
        assert_.truthy(faded < 60)

        local other = { url = "http://example.com/other.mp3", title = "Other", kind = "stream" }
        local swapped = false
        player:subscribe(function(state)
            if state == "stopped" and not swapped then
                swapped = true
                session:play(other)
            end
        end)
        assert_.nil_(advance(1))
        assert_.equal(other.url, session.item.url)
        assert_.equal(faded, player.volume)
        assert_.nil_(session:sleep_minutes())
        assert_.len(0, events)

        -- The expired old timer must not fire on the next tick and stop `other`.
        backend.status = { state = "playing" }
        assert_.nil_(advance(1))
        assert_.equal(other.url, session.item.url)
        assert_.equal("playing", player.state)
    end)

    it("keeps _own_stop active across nested stop() calls in player listeners", function()
        local backend = fake_backend()
        local player = Player.new{ backend_instance = backend, volume = 60 }
        local session
        local nested = false
        player:subscribe(function(state)
            if state == "stopped" and not nested and session then
                nested = true
                session:stop()
                session:set_sleep(25)
            end
        end)
        session = Session.new{
            player = player,
            clock = function() return 1000 end,
        }
        assert_.truthy(session:play(STREAM))
        backend.status = { state = "playing" }
        session:tick()
        session:stop()
        assert_.equal(25, session:sleep_minutes())
    end)
end)

describe("Session wall-clock rollback", function()
    it("rebases pending reconnect backoff when the clock rolls back", function()
        local session, backend, _player, _events, advance, clock = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error", error = "drop" }
        assert_.equal("reconnecting", advance(1))
        assert_.equal(2, session:next_wake())

        clock.now = clock.now - 3600
        assert_.equal(2, session:next_wake())
        advance(0)
        assert_.len(1, backend.plays)
        advance(1)
        assert_.len(1, backend.plays)
        advance(1)
        assert_.len(2, backend.plays)
    end)

    it("rebases connect timeout when the clock rolls back", function()
        local session, backend, _player, events, advance, clock = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error", error = "drop" }
        assert_.equal("reconnecting", advance(1))
        advance(2)
        backend.status = { state = "buffering" }
        advance(1)

        clock.now = clock.now - 3600
        assert_.nil_(advance(0))
        assert_.equal("connecting", session:reconnect_status().phase)
        assert_.nil_(advance(Session.CONNECT_TIMEOUT - 1))
        assert_.equal("reconnecting", advance(1))
        assert_.equal("timed out connecting", events[#events].detail.error)
    end)

    it("rebases playing stability window when the clock rolls back", function()
        local session, backend, _player, events, advance, clock = rig()
        start_playing(session, backend, advance)
        backend.status = { state = "error", error = "drop" }
        assert_.equal("reconnecting", advance(1))
        advance(2)
        backend.status = { state = "playing" }
        assert_.nil_(advance(1))
        assert_.equal("reconnected", events[#events].name)
        assert_.equal(1, session.attempts)

        clock.now = clock.now - 3600
        assert_.nil_(advance(0))
        assert_.equal(1, session.attempts)
        assert_.nil_(advance(Session.STABLE_AFTER - 1))
        assert_.equal(1, session.attempts)
        assert_.nil_(advance(1))
        assert_.equal(0, session.attempts)
    end)

    it("rebases sleep timer deadline and preserves fade when the clock rolls back", function()
        local session, backend, player, _events, advance, clock = rig{ volume = 60 }
        start_playing(session, backend, advance)
        assert_.truthy(session:set_sleep(1))
        advance(30)
        local faded = player.volume
        assert_.truthy(faded < 60, "expected fade to have lowered volume")
        assert_.equal(30, session.sleep:remaining())

        -- Simulate wall-clock rollback mid-fade.
        clock.now = clock.now - 3600
        assert_.equal(30, session.sleep:remaining())
        assert_.equal(1, session:sleep_minutes())
        assert_.equal(1, session:next_wake())
        assert_.equal(faded, player.volume)

        -- Timer keeps fading and expires after the remaining 30 seconds.
        advance(29)
        assert_.equal("playing", player.state)
        assert_.truthy(player.volume < faded, "expected fade to continue after rollback")
        assert_.equal("slept", advance(1))
        assert_.equal("stopped", player.state)
        assert_.equal(60, player.volume)
    end)
end)
