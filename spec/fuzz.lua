--[[--
Seeded property fuzzing for the parts that read data the plugin did not write
itself, or that run as a state machine over time.

  persisted   the saved lists (recently played, search history, favourites,
              last station) read back from a corrupt or hand-edited settings
              file, then updated
  session     random play/stop/drop/sleep/volume/speed sequences against a
              fake backend and a fake clock, checking the reconnect and sleep
              timer promises, and that a live stream always plays at 1x
  vote        mangled vote replies and HTTP statuses through the directory
              client and the vote wording
  codec       codec strings from the directory, MIME types and decoder names
              through koaudio/codecs.lua, the list filter and the saved
              codec notes
  sniff       byte streams -- real MPEG and ADTS frames, junk, truncations,
              magic numbers -- through the GStreamer backend's awk sniffer,
              many cases per awk process
  icy         ICY titles built from fields, quotes, separators, cue markers
              and junk bytes, through the now-playing title parser

Every case is a pure function of (target, seed, index), so a failure prints
the exact command that replays it. A short fixed slice runs in `just test`
(spec/fuzz_spec.lua); `just fuzz` runs as long as you like:

    luajit tools/fuzz.lua [iterations] [seed] [target]
]]

local Backoff = require("playback.backoff")
local Codecs = require("koaudio.codecs")
local Config = require("config")
local Frames = require("audio_frames")
local Icy = require("playback.icy")
local Playable = require("directory.playable")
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
    -- Neighbouring seeds start xorshift in neighbouring states, and its first
    -- few outputs barely move: without this, the first draw of cases 1-2048
    -- was the same number, so a slice of 1500 only ever took one branch of
    -- whatever a target decided first. A few discarded rounds spread them.
    for _ = 1, 8 do r.next() end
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
        url = r.chance(0.8) and r.pick({ "http://a/", "http://b/", "http://a/" })
            or r.chance(0.3) and r.pick({ "--script=/x.lua", "-o/x", " http://a/ ", "http://a/\n1 stop",
                "file:///etc/passwd", "HTTPS://a/", "rtsp://a/" })
            or random_scalar(r),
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
    -- A URL reaches mpv, curl and wget as an argument and the command files as
    -- a line: never an option, never a second line.
    check(Station.stream_url(station.url) == station.url, where .. ": not a stream URL: " .. station.url)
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

    -- Settings with a default read back as the default's type, whatever the
    -- file holds: a string volume used to raise in the backend's clamp.
    for key, default in pairs({ volume = 60, result_limit = 60, show_all_codecs = false,
        auto_connect = false, mtk_bluetooth_warning = true }) do
        if r.chance(0.5) then config:set(key, random_value(r)) end
        local value = config:get(key)
        check(type(value) == type(default), key .. " read as a " .. type(value))
        if type(value) == "number" then
            check(value == value and value ~= 1 / 0 and value ~= -1 / 0, key .. " not finite")
        end
    end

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
        capabilities = { pause = r.chance(0.8), volume = r.chance(0.7), speed = r.chance(0.5) },
        status = nil, plays = 0, running = false, fail_play = nil, item = nil,
    }
    function backend:play(item, opts)
        if not item or type(item.url) ~= "string" then return false, "no URL" end
        if self.fail_play then return false, self.fail_play end
        local speed = opts and opts.speed
        check(type(speed) == "number" and speed >= Player.SPEED_MIN and speed <= Player.SPEED_MAX,
            "play() got a rate out of range: " .. tostring(speed))
        -- A live stream always plays at 1x, and so does a backend without speed.
        if item.kind == "stream" or not self.capabilities.speed then
            check(speed == 1, "played a stream or a speedless backend at " .. tostring(speed))
        end
        self.plays = self.plays + 1
        self.running = true
        self.status = nil
        self.item = item
        return true
    end
    function backend:set_speed(rate)
        check(self.capabilities.speed, "set_speed on a backend without the capability")
        check(not (self.item and self.item.kind == "stream"), "set_speed on a live stream")
        check(type(rate) == "number" and rate >= Player.SPEED_MIN and rate <= Player.SPEED_MAX,
            "speed out of range: " .. tostring(rate))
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
        local action = r.int(1, 13)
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
        elseif action == 13 then
            -- The radio never offers speed, but a stray call must not reach a
            -- live stream, and a file must keep a rate in range.
            local rate = r.chance(0.7) and (r.next() * 5 - 0.5) or random_scalar(r)
            local ok = player:set_speed(rate)
            if (player.item and player.item.kind == "stream") or not backend.capabilities.speed then
                check(not ok, "set_speed accepted for a stream or a speedless backend")
            end
            check(player.speed >= Player.SPEED_MIN and player.speed <= Player.SPEED_MAX,
                "player speed out of range: " .. tostring(player.speed))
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

local CODEC_STRINGS = {
    "MP3", "mp3", "AAC", "AAC+", "aacp", "HE-AAC", "OGG", "OPUS", "FLAC", "WMA", "UNKNOWN",
    "", " ", "MP3,H.264", "AAC+,H.264", "H.264", "h264,aac", "audio/mpeg", "audio/aacp",
    "audio/x-m4a", "audio/mpeg; charset=x", "mp3float", "vorbis", "MPEG", "mp2", "hls",
    "aac,,mp3", ",", ";;", "audio/", "/", "+", "mp3 ", " aac", "AAC\0", "m p 3",
    string.rep("mp3,", 60), string.rep("x", 250),
}

local VERDICTS = { playable = true, unplayable = true, unknown = true }

local function random_codec(r)
    local roll = r.int(1, 4)
    if roll <= 2 then return r.pick(CODEC_STRINGS) end
    if roll == 3 then
        -- Two picks glued with a separator, in either case.
        local a, b = r.pick(CODEC_STRINGS), r.pick(CODEC_STRINGS)
        local glued = a .. r.pick({ ",", ";", "|", " ", "" }) .. b
        return r.chance(0.5) and glued:upper() or glued
    end
    return random_scalar(r)
end

local function random_accepts(r)
    local roll = r.int(1, 5)
    if roll == 1 then return nil end
    if roll == 2 then return { mp3 = true } end
    local list = {}
    for i = 1, r.int(0, 4) do list[i] = random_codec(r) end
    return Codecs.set(list)
end

function targets.codec(r)
    local value = random_codec(r)
    local name = Codecs.normalize(value)
    check(name == nil or Codecs.LABELS[name] ~= nil, "normalize gave an unlabelled name " .. tostring(name))
    check(name == nil or Codecs.normalize(name) == name, "normalize is not idempotent for " .. tostring(name))
    check(Codecs.label(value) == (name and Codecs.LABELS[name] or nil), "label disagrees with normalize")
    check(Codecs.verdict(value, nil) == "playable", "no codec set must mean playable")

    local accepts = random_accepts(r)
    if accepts then
        for key, flag in pairs(accepts) do
            check(Codecs.LABELS[key] and flag == true, "set holds " .. tostring(key))
        end
        local described = Codecs.describe(accepts)
        check(described == nil or is_text(described), "describe returned a non-string")
    end
    local verdict = Codecs.verdict(value, accepts)
    check(VERDICTS[verdict], "verdict " .. tostring(verdict))
    if accepts and not name then check(verdict == "unknown", "an unnamed codec was judged") end
    if accepts and name then
        check(verdict == (accepts[name] and "playable" or "unplayable"), "verdict disagrees with the set")
    end

    -- The list filter over saved-looking stations, with damaged codec notes.
    local config = Config.new()
    config:set("codec_notes", r.chance(0.5) and random_list(r, function(g)
        return g.chance(0.7) and { key = "uuid:" .. g.pick({ "uuid-1", "uuid-2", "uuid-3" }), codec = random_codec(g) }
            or random_value(g)
    end) or nil)
    local stations = {}
    for _ = 1, r.int(0, 12) do
        local record = random_record(r)
        if type(record) == "table" and r.chance(0.7) then record.codec = random_codec(r) end
        local station = Station.deserialize(record)
        if station then stations[#stations + 1] = station end
    end
    for _ = 1, r.int(0, 3) do
        local target = stations[r.int(1, math.max(1, #stations))]
        local codec = random_codec(r)
        if config:note_codec(target or random_value(r), codec) then
            local stored = config:get("codec_notes")
            check(type(stored) == "table" and #stored <= Config.CODEC_NOTES_LIMIT, "stored notes unbounded")
            if target then
                check(config:station_codec(target) == Codecs.normalize(codec), "a note did not take")
            end
        end
    end
    check(#config:_codec_notes() <= Config.CODEC_NOTES_LIMIT, "codec notes over the limit")

    local keep, show_all = r.chance(0.3), r.chance(0.3)
    local rows, hidden = Playable.sort(stations, {
        accepts = accepts, keep = keep, show_all = show_all, codec_of = config:codec_reader(),
    })
    check(#rows + hidden == #stations, "rows and hidden do not add up")
    if keep or show_all or accepts == nil then check(hidden == 0, "hid a station it should have kept") end
    local reader = config:codec_reader()
    for i, row in ipairs(rows) do
        check(VERDICTS[row.verdict], "row verdict")
        if not keep and not show_all then check(row.verdict ~= "unplayable", "an unplayable row survived") end
        check(row.codec == Codecs.normalize(reader(row.station)), "row " .. i .. " codec disagrees")
    end
end

--- One sniffer case: the bytes, and the verdict they must get (or nil when
-- any well-formed verdict will do).
local SNIFF_VERDICTS = { mp3 = true, aac = true, mp4 = true, ogg = true, flac = true, hls = true,
    empty = true, unknown = true }

local function junk(r, allow_ff)
    local bytes = {}
    for i = 1, r.int(0, 120) do
        local b = r.int(0, 255)
        if not allow_ff and b == 255 then b = 254 end
        bytes[i] = string.char(b)
    end
    return table.concat(bytes)
end

local function sniff_case(r)
    local roll = r.int(1, 8)
    if roll == 1 or roll == 2 then
        -- An MPEG audio stream, perhaps joined after some junk that holds no
        -- sync byte. Whatever its payload, it must never read as AAC.
        local opts = {
            version = r.pick({ 3, 2, 0 }), layer = r.pick({ 1, 2, 3 }),
            bitrate = r.int(1, 14), rate = r.int(0, 2), padding = r.int(0, 1),
            fill = r.chance(0.5) and r.pick({ 0, 0xF1, 0xFF, 0x55 }) or r.int(0, 255),
        }
        local count = r.int(2, 4)
        local body = Frames.run(Frames.mpeg, count, opts)
        if #body > 6000 then body = Frames.run(Frames.mpeg, 2, opts) end
        local prefix = r.chance(0.5) and junk(r, false) or ""
        return prefix .. body, "mp3"
    elseif roll == 3 or roll == 4 then
        local count = r.int(3, 6)
        local frames = {}
        for i = 1, count do
            frames[i] = Frames.adts{ length = r.int(7, 300), rate = r.int(0, 12), profile = r.int(0, 3),
                fill = r.chance(0.7) and 0 or r.int(0, 254) }
        end
        local prefix = r.chance(0.5) and junk(r, false) or ""
        return prefix .. table.concat(frames), "aac"
    elseif roll == 5 then
        -- A real stream cut short or corrupted: any verdict, but a verdict.
        local body = r.chance(0.5) and Frames.run(Frames.mpeg, 3, { bitrate = r.int(1, 6) })
            or Frames.run(Frames.adts, 4, { length = r.int(7, 120) })
        local cut = r.int(0, #body)
        body = body:sub(1, cut)
        if r.chance(0.5) and #body > 0 then
            local at = r.int(1, #body)
            body = body:sub(1, at - 1) .. string.char(r.int(0, 255)) .. body:sub(at + 1)
        end
        return body, nil
    elseif roll == 6 then
        local magic = r.pick({ "OggS", "fLaC", "ADIF", "   ftyp", "#EXTM3U", "98791#EXTM3U",
            "ID3     ", "ID3 WWWW", "ID3" })
        return magic .. junk(r, true), nil
    elseif roll == 7 then
        return random_string(r), nil
    end
    return junk(r, true) .. junk(r, true), nil
end

--- Runs a batch of sniffer cases through one awk process. Returns the first
-- failing index and its error, or nil.
local function sniff_batch(cases)
    local inputs = {}
    for i, case in ipairs(cases) do inputs[i] = case[1] end
    local ok, verdicts = pcall(Frames.classify, inputs)
    if not ok then return 1, tostring(verdicts) end
    for i, case in ipairs(cases) do
        local verdict = verdicts[i]
        if not SNIFF_VERDICTS[verdict] then return i, "verdict " .. tostring(verdict) end
        if case[2] and verdict ~= case[2] then
            return i, string.format("expected %s, got %s (%d bytes)", case[2], verdict, #case[1])
        end
        if #case[1] == 0 and verdict ~= "empty" then return i, "no bytes but " .. verdict end
    end
    return nil
end

function targets.sniff(r)
    local failed, err = sniff_batch({ { sniff_case(r) } })
    if failed then error(err) end
end

--- ICY titles: what mpv puts in `title=`, built from the pieces stations use.
local ICY_WORDS = { "Ada", "Night Drive", "Earth, Wind & Fire", "Don't Stop", "Guns N' Roses",
    "E=MC2", "Sólstöður", "Café", "AC/DC", "a;b", "x,y", "-", " - ", "" }
local ICY_KEYS = { "StreamTitle", "text", "title", "artist", "song_spot", "MediaBaseId",
    "amgTrackId", "length", "StreamUrl", "TPID", "x" }

local function icy_soup(r)
    local parts = {}
    for i = 1, r.int(0, 12) do
        local roll = r.int(1, 9)
        if roll == 1 then parts[i] = r.pick(ICY_KEYS) .. "="
        elseif roll == 2 then parts[i] = r.pick({ '"', "'", '="', "='" })
        elseif roll == 3 then parts[i] = r.pick({ ";", ",", " ", " - ", "\t", "\0" })
        elseif roll == 4 then parts[i] = r.pick({ "Spot Block End", "Spot Block Start", "spot block end" })
        elseif roll == 5 then parts[i] = random_string(r)
        else parts[i] = r.pick(ICY_WORDS) end
    end
    return table.concat(parts)
end

--- A name with nothing in it that means structure to the parser.
local function icy_name(r)
    local name = r.pick({ "Ada", "Night Drive", "Earth, Wind & Fire", "Don't Stop", "AC/DC",
        "Sólstöður", "Café del Mar", "Boards of Canada", "Vašo", "X" })
    if r.chance(0.3) then name = name .. " " .. r.pick({ "Remix", "(Live)", "2", "Ω" }) end
    return name
end

local function check_shown(shown, raw)
    if shown == nil then return end
    check(type(shown) == "string" and shown ~= "", "shown a blank title")
    check(not shown:find("^%s") and not shown:find("%s$"), "untrimmed: " .. shown)
    check(not shown:find('="', 1, true) and not shown:find("='", 1, true), "wire format shown: " .. shown)
    check(not shown:find("%z"), "NUL shown")
    check(#shown <= #raw, "title longer than its input")
end

function targets.icy(r)
    local roll = r.int(1, 6)
    if roll <= 2 then
        -- Anything at all: no raise, nothing unfit shown, and quick.
        local raw = icy_soup(r)
        if r.chance(0.05) then raw = string.rep(raw ~= "" and raw or ";", r.int(50, 400)):sub(1, 4080) end
        local started = os.clock()
        local ok, shown = pcall(Icy.title, raw)
        check(ok, "raised: " .. tostring(shown))
        check(os.clock() - started < 0.5, "slow on a " .. #raw .. "-byte title")
        check_shown(shown, raw)
        check(Icy.title(raw) == shown, "not deterministic")
        return
    end
    local artist, title = icy_name(r), icy_name(r)
    local expected = artist .. " - " .. title
    local raw
    if roll == 3 then
        raw = expected
    elseif roll == 4 then
        -- Triton: the song in text=, then cue fields.
        raw = 'text="' .. expected .. '" song_spot="M" MediaBaseId="' .. r.int(1, 1e6) .. '"'
        if r.chance(0.5) then raw = " - " .. raw end -- iHeart's empty artist
    elseif roll == 5 then
        raw = 'title="' .. title .. '",artist="' .. artist .. '"'
    else
        -- An ad cue in any of the wrappings: never a song.
        local cue = r.pick({ "Spot Block End", "Spot Block Start" })
        raw = r.pick({ 'text="' .. cue .. '" amgTrackId="' .. r.int(1, 1e6) .. '"',
            ' - text="' .. cue .. '" amgTrackId="1"', cue })
        check(Icy.title(raw) == nil, "ad cue shown as a song: " .. raw)
        return
    end
    if r.chance(0.3) then raw = raw .. string.rep("\0", r.int(1, 15)) end
    local shown = Icy.title(raw)
    check(shown == expected, string.format("%q shown as %s", raw, tostring(shown)))
end

--- Targets that are cheaper run many cases at a time; `run` hands them every
-- case of a slice at once. Each still replays alone through `targets`.
local batch_targets = {
    sniff = function(rngs)
        local cases = {}
        for i, r in ipairs(rngs) do cases[i] = { sniff_case(r) } end
        return sniff_batch(cases)
    end,
}

Fuzz.TARGETS = { "persisted", "session", "vote", "codec", "sniff", "icy" }

--- How many cases `just test` runs per target; the default is 1500. The
-- sniffer's cases each cost awk a few kilobytes of input, so it gets fewer.
Fuzz.SLICE = { sniff = 400 }

--- Runs `iterations` cases per target from `seed`. Returns the failures as
-- { target =, seed =, index =, err = }, stopping each target at its first.
function Fuzz.run(iterations, seed, only)
    local failures = {}
    for _, name in ipairs(Fuzz.TARGETS) do
        if (not only or only == name) and batch_targets[name] then
            -- In chunks, so one awk process never holds more than a few MB.
            local chunk = 500
            for first = 1, iterations, chunk do
                local rngs = {}
                for index = first, math.min(iterations, first + chunk - 1) do
                    rngs[#rngs + 1] = rng(seed * 1000003 + index)
                end
                local ok, failed, err = pcall(batch_targets[name], rngs)
                if not ok then failed, err = 1, tostring(failed) end
                if failed then
                    failures[#failures + 1] = { target = name, seed = seed, index = first + failed - 1, err = err }
                    break
                end
            end
        elseif not only or only == name then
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
