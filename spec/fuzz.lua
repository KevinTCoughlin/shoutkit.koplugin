--[[--
Seeded property fuzzing for the parts that read data the plugin did not write
itself, or that run as a state machine over time.

  persisted   the saved lists (recently played, search history, favourites,
              last station) read back from a corrupt or hand-edited settings
              file, then updated
  session     random play/stop/drop/sleep/volume sequences against a fake
              backend and a fake clock, checking the reconnect and sleep
              timer promises
  vote        mangled vote replies and HTTP statuses through the directory
              client and the vote wording

Every case is a pure function of (target, seed, index), so a failure prints
the exact command that replays it. A short fixed slice runs in `just test`
(spec/fuzz_spec.lua); `just fuzz` runs as long as you like:

    luajit tools/fuzz.lua [iterations] [seed] [target]
]]

local Backoff = require("playback.backoff")
local Config = require("config")
local Player = require("koaudio.player")
local RadioBrowser = require("directory.radiobrowser")
local Session = require("playback.session")
local Station = require("directory.station")
local Votes = require("directory.votes")

local Fuzz = {}

-- A small, portable PRNG (xorshift32 over doubles), so a seed replays the same
-- case on every LuaJIT build regardless of what math.random is underneath.
local function rng(seed)
    local state = (math.floor(seed) % 4294967295) + 1
    local bit = require("bit")
    local r = {}
    function r.next()
        state = bit.bxor(state, bit.lshift(state, 13))
        state = bit.bxor(state, bit.rshift(state, 17))
        state = bit.bxor(state, bit.lshift(state, 5))
        return (state % 4294967296) / 4294967296
    end
    function r.int(lo, hi) return lo + math.floor(r.next() * (hi - lo + 1)) end
    function r.pick(list) return list[r.int(1, #list)] end
    function r.chance(p) return r.next() < p end
    return r
end
Fuzz.rng = rng

local INTERESTING_STRINGS = {
    "", " ", "  \t\n ", "http://ok/", "https://s/x.m3u8", "jazz", "JAZZ", "Jazz ",
    "\0", "\r\nstate=error", "é", "\195", "\226\130", "\239\187\191jazz", "%s%d",
    "uuid-1", "uuid-2", "UUID-1", string.rep("a", 300), string.rep("é", 150),
    string.rep(" ", 500) .. "x", "(unnamed station)", "file:///etc/passwd",
}

local INTERESTING_NUMBERS = { 0, -0.0, -1, 1, 0.5, 2 ^ 53, -2 ^ 63, 1 / 0, -1 / 0, 0 / 0, 1e308, 128 }

local function random_string(r)
    if r.chance(0.6) then return r.pick(INTERESTING_STRINGS) end
    local bytes = {}
    for i = 1, r.int(0, 40) do bytes[i] = string.char(r.int(0, 255)) end
    return table.concat(bytes)
end

local function random_scalar(r)
    local kind = r.int(1, 4)
    if kind == 1 then return random_string(r) end
    if kind == 2 then return r.pick(INTERESTING_NUMBERS) end
    if kind == 3 then return r.chance(0.5) end
    return r.int(-5, 500)
end

--- Anything LuaSettings could have written or a person could have typed:
-- nested tables with mixed keys, holes, wrong types. No functions or cycles,
-- which a settings file cannot hold.
local function random_value(r, depth)
    depth = depth or 0
    if depth > 3 or r.chance(0.4) then return random_scalar(r) end
    local t = {}
    for _ = 1, r.int(0, 6) do
        local key
        local roll = r.int(1, 4)
        if roll == 1 then key = r.int(-1, 8)
        elseif roll == 2 then key = random_string(r)
        else key = #t + 1 end
        if key ~= nil and key == key then t[key] = random_value(r, depth + 1) end
    end
    return t
end

--- A saved station that is right, nearly right, or wrong.
local function random_record(r)
    if r.chance(0.15) then return random_value(r) end
    local record = {
        uuid = r.chance(0.8) and r.pick({ "uuid-1", "uuid-2", "uuid-3", "" }) or random_scalar(r),
        url = r.chance(0.8) and r.pick({ "http://a/", "http://b/", "http://a/" }) or random_scalar(r),
        name = r.chance(0.7) and random_string(r) or random_value(r, 2),
        tags = r.chance(0.6) and { random_string(r), random_scalar(r) } or random_value(r, 2),
        bitrate = random_scalar(r),
        votes = random_scalar(r),
        countrycode = random_scalar(r),
        codec = random_scalar(r),
        working = random_scalar(r),
        is_hls = random_scalar(r),
    }
    for key in pairs(record) do
        if r.chance(0.1) then record[key] = nil end
    end
    return record
end

local function random_list(r, make)
    local roll = r.int(1, 10)
    if roll == 1 then return random_scalar(r) end
    if roll == 2 then return nil end
    local list = {}
    local length = r.chance(0.1) and r.int(20, 120) or r.int(0, 8)
    for i = 1, length do list[i] = make(r) end
    if r.chance(0.2) then list[r.int(1, length + 2)] = nil end   -- a hole
    if r.chance(0.1) then list[0] = make(r) end
    if r.chance(0.1) then list.extra = make(r) end
    return list
end

local function check(condition, message)
    if not condition then error(message, 2) end
end

local function is_text(value) return type(value) == "string" end

local function check_station(station, where)
    check(getmetatable(station) == Station, where .. ": not a Station")
    check(is_text(station.url) and station.url ~= "", where .. ": bad url")
    check(is_text(station.name) and station.name ~= "", where .. ": bad name")
    check(station.uuid == nil or (is_text(station.uuid) and station.uuid ~= ""), where .. ": bad uuid")
    for _, field in ipairs({ "bitrate", "votes", "clickcount" }) do
        local n = station[field]
        check(type(n) == "number" and n == n and n >= 0 and n ~= 1 / 0, where .. ": bad " .. field)
    end
    check(is_text(station:describe()), where .. ": describe")
    local item = station:to_item()
    check(item.url == station.url and item.kind == "stream", where .. ": to_item")
end

--- Two entries the lists must not both hold.
local function same(a, b)
    if a.uuid ~= nil and b.uuid ~= nil then return a.uuid == b.uuid end
    if a.uuid == nil and b.uuid == nil then return a.url == b.url end
    return false
end

local function check_unique(stations, where)
    for i = 1, #stations do
        for j = i + 1, #stations do
            check(not same(stations[i], stations[j]), where .. ": duplicate at " .. i .. "," .. j)
        end
    end
end

local function check_searches(searches)
    check(#searches <= Config.SEARCH_LIMIT, "searches over the limit")
    local seen = {}
    for _, query in ipairs(searches) do
        check(is_text(query) and query:find("%S"), "blank or non-text query")
        check(#query <= Config.SEARCH_MAX_LENGTH, "query over the length cap")
        check(not query:find("^%s") and not query:find("%s$"), "untrimmed query")
        check(not seen[query:lower()], "duplicate query " .. query)
        seen[query:lower()] = true
    end
end

local targets = {}

function targets.persisted(r)
    local config = Config.new()
    config:set("recently_played", random_list(r, random_record))
    config:set("favourites", random_list(r, random_record))
    config:set("search_history", random_list(r, function(g)
        return g.chance(0.7) and random_string(g) or random_scalar(g)
    end))
    config:set("last_station", r.chance(0.7) and random_record(r) or random_value(r))

    local recent = config:recent()
    check(#recent <= Config.RECENT_LIMIT, "recent over the limit")
    for i, station in ipairs(recent) do check_station(station, "recent[" .. i .. "]") end
    check_unique(recent, "recent")

    for i, station in ipairs(config:favourites()) do check_station(station, "favourite[" .. i .. "]") end
    local last = config:last_station()
    if last then check_station(last, "last_station") end
    check_searches(config:searches())

    -- Then use the lists the way the plugin does, and check they stay sound.
    for _ = 1, r.int(1, 6) do
        local action = r.int(1, 6)
        local wrote_recent = false
        if action == 1 then
            local candidate = Station.deserialize(random_record(r))
            if candidate then
                wrote_recent = true
                config:remember(candidate)
                local head = config:recent()[1]
                check(head and same(head, candidate), "remember did not put the station first")
                check(config:last_station().url == candidate.url, "last_station not updated")
            end
        elseif action == 2 then
            local query = r.chance(0.7) and random_string(r) or random_scalar(r)
            config:add_search(query)
            local head = config:searches()[1]
            if is_text(query) and query:find("%S") then
                local expected = query:gsub("%s+", " "):match("^ ?(.-) ?$")
                check(head and expected:sub(1, #head):lower() == head:lower(),
                    "add_search did not put the query first")
            end
        elseif action == 3 then
            local candidate = Station.deserialize(random_record(r))
            if candidate then
                local now = config:toggle_favourite(candidate)
                check(config:is_favourite(candidate) == now, "toggle and is_favourite disagree")
            end
        elseif action == 4 then
            config:clear_recent()
            wrote_recent = true
            check(#config:recent() == 0, "clear_recent left entries")
        elseif action == 5 then
            config:clear_searches()
            check(#config:searches() == 0, "clear_searches left entries")
        else
            config:is_favourite(Station.deserialize(random_record(r)))
        end
        recent = config:recent()
        check(#recent <= Config.RECENT_LIMIT, "recent over the limit after an update")
        if wrote_recent then
            local stored = config:get("recently_played")
            check(type(stored) == "table" and #stored <= Config.RECENT_LIMIT, "stored recent list unbounded")
        end
        check_unique(recent, "recent after an update")
        check_searches(config:searches())
    end
end

--- A backend a fuzz case steers: status, play failure and capabilities are
-- all chosen by the generator.
local function fuzz_backend(r)
    local backend = {
        name = "fuzz",
        capabilities = { pause = r.chance(0.8), volume = r.chance(0.7) },
        status = nil, plays = 0, running = false, fail_play = nil,
    }
    function backend:play(item)
        if not item or type(item.url) ~= "string" then return false, "no URL" end
        if self.fail_play then return false, self.fail_play end
        self.plays = self.plays + 1
        self.running = true
        self.status = nil
        return true
    end
    function backend:stop() self.running = false return true end
    function backend:poll() return self.status end
    function backend:is_running() return self.running end
    function backend:pause() return true end
    function backend:resume() return true end
    function backend:set_volume(level)
        check(type(level) == "number" and level >= 0 and level <= 100, "volume out of range: " .. tostring(level))
        return true
    end
    return backend
end

local STATES = { "playing", "playing", "playing", "error", "stopped", "buffering", "opening", "paused", "bogus" }

function targets.session(r)
    local now = r.int(0, 1e6)
    local backend = fuzz_backend(r)
    local player = Player.new{ backend_instance = backend, volume = r.int(0, 100) }
    local max_attempts = r.int(0, 6)
    local events = {}
    local session = Session.new{
        player = player,
        clock = function() return now end,
        backoff = Backoff.new{ max_attempts = max_attempts, random = r.next },
        on_event = function(name, detail) events[#events + 1] = { name = name, detail = detail } end,
    }

    local stopped = true          -- by the user, the timer or a give-up
    local manual_volume = false   -- the user touched volume since the timer started
    local volume_at_sleep = nil
    local item = { url = "http://s/" .. r.int(1, 3), kind = r.chance(0.9) and "stream" or "file" }

    -- The last few actions, for the failure message.
    local trail = {}
    for step = 1, r.int(5, 120) do
        local before_plays = backend.plays
        local event_count = #events
        local action = r.int(1, 12)
        trail[#trail + 1] = action .. ":" .. tostring(player.state) .. (session.pending and "+p" or "")
        if #trail > 8 then table.remove(trail, 1) end
        if action == 1 then
            if session:play(item) then stopped = false end
        elseif action == 2 then
            session:stop()
            stopped = true
            check(not session:is_active(), "active after stop")
            check(session:sleep_minutes() == nil, "sleep timer survived stop")
            if volume_at_sleep and not manual_volume then
                check(player.volume == volume_at_sleep, "stop did not restore the faded volume")
            end
            volume_at_sleep = nil
        elseif action == 3 then
            local minutes = r.chance(0.8) and r.int(1, 3) or random_scalar(r)
            local was = session:sleep_minutes()
            if session:set_sleep(minutes) then
                if was and volume_at_sleep and not manual_volume then
                    check(player.volume == volume_at_sleep, "restart did not restore the volume")
                end
                volume_at_sleep = player.volume
                manual_volume = false
            end
        elseif action == 4 then
            session:cancel_sleep()
            if volume_at_sleep and not manual_volume then
                check(player.volume == volume_at_sleep, "cancel did not restore the volume")
            end
            volume_at_sleep = nil
        elseif action == 5 then
            player:set_volume(r.int(-20, 120))
            manual_volume = true
        elseif action == 6 then
            backend.fail_play = r.chance(0.5) and "refused" or nil
        elseif action == 7 then
            -- Someone stops the player without going through the session.
            player:stop()
            stopped = true
            session:tick()
            check(not session.item, "a direct stop left something to reconnect")
        elseif action == 8 then
            player:toggle()
        else
            backend.status = r.chance(0.9) and { state = r.pick(STATES), error = random_scalar(r) } or nil
            now = now + (r.chance(0.8) and r.int(0, 20) or r.int(0, 4000))
            session:tick()
        end

        for i = event_count + 1, #events do
            local event = events[i]
            if event.name == "slept" then
                stopped = true
                if volume_at_sleep and not manual_volume then
                    check(player.volume == volume_at_sleep, "the timer left the volume faded")
                end
                volume_at_sleep = nil
            elseif event.name == "gave_up" or event.name == "failed" then
                stopped = true
                check(session:sleep_minutes() == nil, "sleep timer survived the end of the session")
            elseif event.name == "reconnecting" then
                check(event.detail.attempt >= 1 and event.detail.attempt <= max_attempts,
                    "attempt " .. tostring(event.detail.attempt) .. " of " .. max_attempts)
                check(event.detail.delay >= 0 and event.detail.delay <= Backoff.DEFAULTS.cap,
                    "delay out of bounds")
            end
        end

        -- Play and Pause/Resume are the user starting things; nothing else may.
        if stopped and action ~= 1 and action ~= 8 then
            check(backend.plays == before_plays, "played after a stop (step " .. step .. ", actions " .. table.concat(trail, " ") .. ")")
            check(not session:is_active() or session:sleep_minutes() ~= nil, "active with nothing to do")
        end
        check(session.attempts <= max_attempts, "attempts past the limit")
        check(player.volume >= 0 and player.volume <= 100, "player volume out of range")
        local wake = session:next_wake()
        check(wake == nil or (wake >= 1 and wake == wake), "bad wake hint " .. tostring(wake))
    end
end

local VOTE_BODIES = {
    '{"ok":true,"message":"voted for station successfully"}',
    '{"ok":false,"message":"you are voting for the same station too often"}',
    '{"ok":"true"}', '{"ok":false}', '{"ok":false,"message":null}', '{"ok":1}',
    '[]', '1', 'null', '"x"', '', '{', '<html>', '{"ok":true,"message":{}}',
}

function targets.vote(r)
    local statuses = {}
    local transport = {
        get = function()
            local roll = r.int(1, 4)
            if roll == 1 then return nil, "timeout" end
            if roll == 2 then
                local status = r.pick({ 429, 500, 503, 404, 0 })
                statuses[#statuses + 1] = status
                return nil, "HTTP " .. status, status
            end
            local body = r.pick(VOTE_BODIES)
            if r.chance(0.3) then
                local at = r.int(1, #body + 1)
                body = body:sub(1, at - 1) .. random_string(r) .. body:sub(at + r.int(0, 3))
            end
            return body, nil, 200
        end,
    }
    local directory = RadioBrowser.new{ transport = transport, mirrors = { "a.test", "b.test", "c.test" } }
    local uuid = r.chance(0.8) and r.pick({ "uuid-1", "uuid-2" }) or random_scalar(r)
    local ok, message, reason = directory:vote(uuid)
    check(type(ok) == "boolean", "vote returned a non-boolean")
    check(is_text(message), "vote returned no message")
    if not ok then
        local known = { already_voted = 1, rate_limited = 1, rejected = 1, network = 1, invalid = 1 }
        check(known[reason], "unknown reason " .. tostring(reason))
    end

    local clock = { now = 0 }
    local votes = Votes.new{ clock = function() return clock.now end }
    for _ = 1, r.int(1, 4) do
        local station = { uuid = uuid, name = r.chance(0.8) and random_string(r) or random_scalar(r) }
        local voted, text = votes:vote(directory, station)
        check(type(voted) == "boolean" and is_text(text), "Votes:vote broke its contract")
        clock.now = clock.now + r.int(0, 900)
    end
end

Fuzz.TARGETS = { "persisted", "session", "vote" }

--- Runs `iterations` cases per target from `seed`. Returns the failures as
-- { target =, seed =, index =, err = }, stopping each target at its first.
function Fuzz.run(iterations, seed, only)
    local failures = {}
    for _, name in ipairs(Fuzz.TARGETS) do
        if not only or only == name then
            for index = 1, iterations do
                local r = rng(seed * 1000003 + index)
                local ok, err = pcall(targets[name], r)
                if not ok then
                    failures[#failures + 1] = { target = name, seed = seed, index = index, err = tostring(err) }
                    break
                end
            end
        end
    end
    return failures
end

--- Replays one case by its coordinates, raising on failure.
function Fuzz.replay(name, seed, index)
    targets[name](rng(seed * 1000003 + index))
end

return Fuzz
