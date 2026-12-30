--[[--
The KOReader-facing modules, against stand-ins for KOReader's widgets.

The emulator smoke test (`just emulator-smoke`) is what proves these modules
call KOReader correctly. This spec checks what they decide -- which buttons,
which text, how often they wake and repaint -- quickly and in CI's unit job,
with every KOReader module replaced by a recorder. The stand-ins are removed
again at the end of the file so no other spec sees them.
]]

local NullBackend = require("koaudio.backends.null")
local Player = require("koaudio.player")
local Session = require("playback.session")
local Station = require("directory.station")
local Config = require("config")

local STUBBED = {
    "ui/uimanager", "ui/widget/buttondialog", "ui/widget/confirmbox", "ui/widget/infomessage",
    "ui/widget/inputdialog", "ui/widget/menu", "ui/network/manager", "ui/trapper", "gettext",
    "device", "logger", "ui/widget/container/widgetcontainer",
}
local UNDER_TEST = { "ui/nowplaying", "ui/browse", "ui/mtkwarning", "playback.radio", "main" }

-- Records everything shown, closed and scheduled.
local UI = { shown = {}, closed = 0, scheduled = {}, quits = 0 }
function UI:show(widget) self.shown[#self.shown + 1] = widget end
function UI:close() self.closed = self.closed + 1 end
function UI:scheduleIn(seconds, fn) self.scheduled[#self.scheduled + 1] = { seconds = seconds, fn = fn } end
function UI:nextTick(fn) return self:scheduleIn(0, fn) end
function UI:unschedule(fn)
    for i = #self.scheduled, 1, -1 do
        if self.scheduled[i].fn == fn then table.remove(self.scheduled, i) end
    end
end
-- KOReader's quit; the radio wraps it once per process.
function UI:quit() self.quits = self.quits + 1 end
function UI:reset()
    self.shown, self.closed, self.scheduled = {}, 0, {}
end
--- How many scheduled tasks are this function.
function UI:count(fn)
    local count = 0
    for _, task in ipairs(self.scheduled) do
        if fn and task.fn == fn then count = count + 1 end
    end
    return count
end
--- The last widget shown, or the last one built by `kind`.
function UI:last(kind)
    for i = #self.shown, 1, -1 do
        if not kind or self.shown[i].kind == kind then return self.shown[i] end
    end
end

local function widget(kind)
    return { new = function(_class, fields)
        fields = fields or {}
        fields.kind = kind
        return fields
    end }
end

local device = { kobo = false, mtk = false, kindle = false }
local stubs = {
    ["ui/uimanager"] = UI,
    ["ui/widget/buttondialog"] = widget("ButtonDialog"),
    ["ui/widget/confirmbox"] = widget("ConfirmBox"),
    ["ui/widget/infomessage"] = widget("InfoMessage"),
    ["ui/widget/inputdialog"] = widget("InputDialog"),
    ["ui/widget/menu"] = widget("Menu"),
    ["ui/network/manager"] = { runWhenOnline = function(_self, fn) fn() end },
    ["ui/trapper"] = { wrap = function(_self, fn) fn() end, info = function() end, clear = function() end },
    ["gettext"] = function(text) return text end,
    ["logger"] = { dbg = function() end, warn = function() end },
    ["device"] = {
        screen = { getWidth = function() return 600 end, getHeight = function() return 800 end },
        isKobo = function() return device.kobo end,
        isMTK = function() return device.mtk end,
        isKindle = function() return device.kindle end,
        isEmulator = function() return false end,
    },
    ["ui/widget/container/widgetcontainer"] = {
        extend = function(base, class)
            class.__index = class
            return setmetatable(class, { __index = base })
        end,
        new = function(class, fields)
            local object = setmetatable(fields or {}, class)
            if object.init then object:init() end
            return object
        end,
    },
}
for name, stub in pairs(stubs) do
    package.loaded[name] = nil
    package.preload[name] = function() return stub end
end

local NowPlaying = require("ui/nowplaying")
local Browse = require("ui/browse")
local MtkWarning = require("ui/mtkwarning")
local GstBackend = require("koaudio.backends.gstreamer")

local function station(uuid, codec)
    return Station.from_api{ stationuuid = uuid, name = "Station " .. uuid,
        url = "http://s/" .. uuid, codec = codec, bitrate = 128 }
end

--- A playing session on a fake clock, over a null backend with the given
-- capabilities.
local function playing(capabilities, status)
    local clock = { now = 1000 }
    local backend = NullBackend.new{ scripted = { status or { state = "playing" } } }
    backend.capabilities = capabilities
    local player = Player.new{ backend_instance = backend }
    local session = Session.new{ player = player, clock = function() return clock.now end }
    assert(session:play{ url = "http://s/x", title = "X", kind = "stream" })
    session:tick()
    return session, player, clock, backend
end

local GSTREAMER_LIKE = { pause = true, seek = true, volume = false, metadata = false }
local MPV_LIKE = { pause = true, seek = true, volume = true, metadata = true }

local function screen(session, config)
    UI:reset()
    return NowPlaying.new{ session = session, config = config or Config.new(), station = station("np", "MP3") }:show()
end

--- Runs the screen's own poll `count` times, advancing the clock by whatever
-- interval it asked for. Returns the intervals.
local function poll(clock, count)
    local intervals = {}
    for _ = 1, count do
        local next_poll = table.remove(UI.scheduled, 1)
        if not next_poll then break end
        intervals[#intervals + 1] = next_poll.seconds
        clock.now = clock.now + next_poll.seconds
        next_poll.fn()
    end
    return intervals
end

describe("Now playing on a backend with no live volume and no metadata", function()
    it("shows the station name and 'No track info', not a blank line", function()
        local session = playing(GSTREAMER_LIKE)
        local np = screen(session)
        local title = UI:last("ButtonDialog").title
        assert_.contains(title, "Station np")
        assert_.contains(title, "No track info")
        np:close()
    end)

    it("replaces Volume −/+ with one disabled row that says where volume is", function()
        local session = playing(GSTREAMER_LIKE)
        local np = screen(session)
        local row = np:_volume_row()
        assert_.len(1, row)
        assert_.falsy(row[1].enabled)
        assert_.contains(row[1].text, "speaker")
        np:close()
    end)

    it("does not repaint while nothing changes, and polls every few seconds", function()
        local session, _player, clock = playing(GSTREAMER_LIKE)
        local np = screen(session)
        local intervals = poll(clock, 30)
        local dialogs = 0
        for _, shown in ipairs(UI.shown) do
            if shown.kind == "ButtonDialog" then dialogs = dialogs + 1 end
        end
        assert_.equal(1, dialogs, "repainted for metadata that never comes")
        -- The first poll is a second in; after that the quiet interval.
        assert_.equal(NowPlaying.QUIET_POLL_INTERVAL, intervals[#intervals])
        np:close()
    end)

    it("still repaints when the sleep timer's minute changes, and polls in time for it", function()
        local session, _player, clock = playing(GSTREAMER_LIKE)
        local np = screen(session)
        session:set_sleep(15)
        np:refresh(true)
        local before = #UI.shown
        -- Walk to two seconds before the 15 -> 14 boundary.
        clock.now = clock.now + 58
        UI.scheduled = { { seconds = 0, fn = np._poll } }
        local intervals = poll(clock, 3)
        assert_.truthy(intervals[2] <= 2, "polled past the minute boundary: " .. tostring(intervals[2]))
        assert_.truthy(#UI.shown > before, "the minute change was not shown")
        assert_.contains(UI:last("ButtonDialog").title, "Sleep in 14 min")
        np:close()
    end)

    it("polls every second while connecting", function()
        local session, _player, clock = playing(GSTREAMER_LIKE, { state = "buffering" })
        local np = screen(session)
        local intervals = poll(clock, 3)
        assert_.equal(NowPlaying.POLL_INTERVAL, intervals[3])
        np:close()
    end)

    it("does not say 'No track info' while paused or connecting", function()
        local session = playing(GSTREAMER_LIKE, { state = "paused" })
        local np = screen(session)
        local title = UI:last("ButtonDialog").title
        assert_.contains(title, "Paused")
        assert_.falsy(title:find("No track info", 1, true))
        np:close()
    end)
end)

describe("Now playing on a backend with live volume and metadata", function()
    it("keeps Volume −/+, shows the track, and polls every second", function()
        local session, player, clock, backend = playing(MPV_LIKE, { state = "playing", title = "Song A" })
        local np = screen(session)
        assert_.len(2, np:_volume_row())
        assert_.contains(UI:last("ButtonDialog").title, "Song A")
        backend.scripted = { { state = "playing", title = "Song B" } }
        local intervals = poll(clock, 2)
        assert_.equal(NowPlaying.POLL_INTERVAL, intervals[2])
        assert_.contains(UI:last("ButtonDialog").title, "Song B")
        assert_.falsy(UI:last("ButtonDialog").title:find("No track info", 1, true))
        assert_.equal(player, np.player)
        np:close()
    end)

    it("updates the Pause/Resume button when toggling or externally pausing while a track title is shown", function()
        local session, player, clock, backend = playing(MPV_LIKE, { state = "playing", title = "Song A" })
        local np = screen(session)
        assert_.equal("Pause", UI:last("ButtonDialog").buttons[1][1].text)

        -- User taps Pause while a title is displayed (status text stays the same).
        local before = #UI.shown
        backend.scripted = { { state = "paused", title = "Song A" } }
        UI:last("ButtonDialog").buttons[1][1].callback()
        assert_.equal("paused", player.state)
        assert_.equal(before + 1, #UI.shown)
        assert_.equal("Resume", UI:last("ButtonDialog").buttons[1][1].text)

        -- Unchanged poll while paused must not repaint again.
        poll(clock, 2)
        assert_.equal(before + 1, #UI.shown)

        -- User taps Resume while the same title is displayed.
        backend.scripted = { { state = "playing", title = "Song A" } }
        UI:last("ButtonDialog").buttons[1][1].callback()
        assert_.equal("playing", player.state)
        assert_.equal(before + 2, #UI.shown)
        assert_.equal("Pause", UI:last("ButtonDialog").buttons[1][1].text)

        -- External pause reported on poll also updates the button label.
        backend.scripted = { { state = "paused", title = "Song A" } }
        poll(clock, 1)
        assert_.equal("Resume", UI:last("ButtonDialog").buttons[1][1].text)
        assert_.equal(before + 3, #UI.shown)
        np:close()
    end)

    it("repaints Vote button when the vote cooldown expires while open", function()
        local Votes = require("directory.votes")
        local session, _player, clock = playing(MPV_LIKE, { state = "playing", title = "Song A" })
        local votes = Votes.new{ clock = function() return clock.now end }
        local st = station("vote-1", "MP3")
        local directory = { vote = function() return true, "ok" end }
        assert_.truthy(votes:vote(directory, st))

        UI:reset()
        local np = NowPlaying.new{
            session = session,
            config = Config.new(),
            station = st,
            votes = votes,
            on_vote = function() end,
        }:show()
        assert_.equal("Voted", UI:last("ButtonDialog").buttons[3][2].text)
        assert_.falsy(UI:last("ButtonDialog").buttons[3][2].enabled)

        local before = #UI.shown
        clock.now = clock.now + Votes.COOLDOWN
        poll(clock, 1)
        assert_.equal(before + 1, #UI.shown)
        assert_.equal("Vote", UI:last("ButtonDialog").buttons[3][2].text)
        assert_.truthy(UI:last("ButtonDialog").buttons[3][2].enabled)
        np:close()
    end)
end)

describe("Now playing with a stream that sends cue metadata", function()
    it("shows the song from a Triton text= title, not the cue fields", function()
        local session = playing(MPV_LIKE, { state = "playing",
            title = 'text="Ada - Night Drive" song_spot="M" MediaBaseId="1"' })
        local np = screen(session)
        local title = UI:last("ButtonDialog").title
        assert_.contains(title, "Ada - Night Drive")
        assert_.falsy(title:find("song_spot", 1, true), "cue fields shown: " .. title)
        np:close()
    end)

    it("shows no song during an ad break", function()
        local session = playing(MPV_LIKE, { state = "playing",
            title = ' - text="Spot Block End" amgTrackId="123"' })
        local np = screen(session)
        local title = UI:last("ButtonDialog").title
        assert_.falsy(title:find("Spot Block", 1, true), "ad cue shown as the song: " .. title)
        assert_.contains(title, "Station np")
        np:close()
    end)
end)

describe("Browsing with a backend that plays MP3 only", function()
    local MP3 = { mp3 = true }
    local list = { station("a", "MP3"), station("b", "AAC+"), station("c", nil), station("d", "AAC") }

    local function browse(config, plays)
        return Browse.new{
            directory = {}, config = config or Config.new(), accepts = MP3,
            on_play = function(s) plays[#plays + 1] = s.uuid end,
        }
    end

    it("leaves AAC out of a directory list and says how many", function()
        UI:reset()
        local b = browse(nil, {})
        b:_show_stations("jazz", list)
        local menu = UI:last("Menu")
        assert_.len(3, menu.item_table)
        assert_.equal("Station a", menu.item_table[1].text)
        assert_.equal("Station c", menu.item_table[2].text)
        assert_.contains(menu.item_table[3].text, "2 more not shown")
        assert_.contains(menu.item_table[3].text, "MP3")
        -- The count row explains itself rather than playing anything.
        menu.onMenuSelect(menu, menu.item_table[3])
        assert_.contains(UI:last("InfoMessage").text, "Settings")
    end)

    it("says so when everything was left out", function()
        UI:reset()
        browse(nil, {}):_show_stations("aac only", { station("b", "AAC+"), station("d", "AAC") })
        assert_.falsy(UI:last("Menu"))
        assert_.contains(UI:last("InfoMessage").text, "All 2 stations")
    end)

    it("lists everything, greyed, with show-all on", function()
        UI:reset()
        local config = Config.new()
        config:set("show_all_codecs", true)
        browse(config, {}):_show_stations("jazz", list)
        local menu = UI:last("Menu")
        assert_.len(4, menu.item_table)
        assert_.truthy(menu.item_table[2].dim)
        assert_.equal("AAC", menu.item_table[2].mandatory)
    end)

    it("keeps a favourite it cannot play, marked, and asks before trying it", function()
        UI:reset()
        local config = Config.new()
        config:toggle_favourite(station("b", "AAC+"))
        config:toggle_favourite(station("a", "MP3"))
        local plays = {}
        browse(config, plays):favourites()
        local menu = UI:last("Menu")
        assert_.len(2, menu.item_table)
        local aac = menu.item_table[2]
        assert_.truthy(aac.dim)
        menu.onMenuSelect(menu, aac)
        local confirm = UI:last("ConfirmBox")
        assert_.truthy(confirm, "no confirmation for an unplayable favourite")
        assert_.contains(confirm.text, "AAC")
        assert_.len(0, plays)
        confirm.ok_callback()
        assert_.equal("b", plays[1])
        -- A playable one plays straight away.
        menu.onMenuSelect(menu, menu.item_table[1])
        assert_.equal("a", plays[2])
    end)

    it("marks recently played the same way, and judges by what a stream was heard to send", function()
        UI:reset()
        local config = Config.new()
        local liar = station("l", "MP3")
        config:remember(liar)
        config:note_codec(liar, "aac")
        browse(config, {}):recently_played()
        local menu = UI:last("Menu")
        assert_.truthy(menu.item_table[1].dim)
        assert_.equal("Clear recently played", menu.item_table[2].text)
    end)

    it("does not filter at all for a backend with no codec set", function()
        UI:reset()
        Browse.new{ directory = {}, config = Config.new(), on_play = function() end }:_show_stations("jazz", list)
        assert_.len(4, UI:last("Menu").item_table)
    end)

    it("falls back to country name when a country record has no ISO code", function()
        UI:reset()
        local captured = {}
        local directory = {
            countries = function()
                return {
                    { name = "Peru", code = nil, count = 12 },
                    { name = "Germany", code = "DE", count = 900 },
                }
            end,
            search = function(_self, params)
                captured[#captured + 1] = params
                return { station("s1", "MP3") }
            end,
        }
        Browse.new{ directory = directory, config = Config.new(), on_play = function() end }:browse_by_country()
        local menu = UI:last("Menu")
        menu.onMenuSelect(menu, menu.item_table[1])
        menu.onMenuSelect(menu, menu.item_table[2])
        assert_.nil_(captured[1].countrycode)
        assert_.equal("Peru", captured[1].country)
        assert_.equal("DE", captured[2].countrycode)
        assert_.nil_(captured[2].country)
    end)
end)

describe("The MediaTek Bluetooth warning", function()
    local mtk_backend = { is_mtk_kobo = function() return true end }

    it("is due on the MTK route while the setting asks for it", function()
        local config = Config.new()
        assert_.truthy(MtkWarning.should_show(config, mtk_backend))
        MtkWarning.acknowledge(config)
        assert_.falsy(MtkWarning.should_show(config, mtk_backend))
        config:set(MtkWarning.SETTING, true)
        assert_.truthy(MtkWarning.should_show(config, mtk_backend))
    end)

    it("is not due on any other backend", function()
        local config = Config.new()
        assert_.falsy(MtkWarning.should_show(config, nil))
        assert_.falsy(MtkWarning.should_show(config, NullBackend))
        assert_.falsy(MtkWarning.should_show(config, { is_mtk_kobo = function() error("boom") end }))
        assert_.falsy(MtkWarning.should_show(config, { is_mtk_kobo = function() return false end }))
    end)

    it("GStreamer knows an MTK Kobo from KOReader's own Device:isMTK()", function()
        if os.getenv("KOAUDIO_PLATFORM") then return end -- an override would win
        device.kobo, device.mtk, device.kindle = true, true, false
        assert_.truthy(GstBackend.is_mtk_kobo())
        device.mtk = false
        assert_.falsy(GstBackend.is_mtk_kobo())
        device.kobo, device.kindle = false, true
        assert_.falsy(GstBackend.is_mtk_kobo())
        device.kindle = false
    end)

    it("says what is known and no more", function()
        local text = MtkWarning.text(function(s) return s end)
        assert_.contains(text, "Nickel")
        assert_.contains(text, "can make the Kobo restart")
        assert_.contains(text, "cannot prevent")
        assert_.contains(text, "shown once")
        for _, word in ipairs({ "brick", "damage", "data loss", "will crash" }) do
            assert_.falsy(text:lower():find(word, 1, true), "alarmist: " .. word)
        end
    end)
end)

local Radio = require("playback.radio")
local ShoutKit = require("main")

--- A fresh process-wide radio, playing through a scripted backend on a fake
-- clock. `radio.built` counts the players it has made.
local function fresh_radio(clock)
    clock = clock or { now = 1000 }
    Radio._reset_shared()
    local radio = Radio.shared()
    -- Never the real directory.
    radio.directory = { click = function() return nil end, transport = {} }
    radio.config = Config.new()
    radio.built = 0
    radio._new_player = function()
        radio.built = radio.built + 1
        return Player.new{ backend_instance = NullBackend.new{ scripted = { { state = "playing" } } } }
    end
    -- get_player builds the session on os.time; swap in the fake clock.
    radio:get_player()
    radio.session = Session.new{
        player = radio.player,
        clock = function() return clock.now end,
        on_event = function(name, detail) radio:_on_session_event(name, detail) end,
    }
    return radio
end

--- A plugin instance, as KOReader builds one per screen.
local function instance(screen)
    return ShoutKit:new{ ui = { name = screen, menu = { registerToMainMenu = function() end } } }
end

local function entry(p, text)
    local items = {}
    p:addToMainMenu(items)
    for _, e in ipairs(items.shoutkit.sub_item_table) do
        if e.text == text then return e end
    end
end

--- Runs the radio's background tick once, advancing the fake clock by the
-- delay it asked for. False when none was scheduled.
local function background(radio, clock)
    for i, task in ipairs(UI.scheduled) do
        if task.fn == radio._background then
            table.remove(UI.scheduled, i)
            clock.now = clock.now + task.seconds
            task.fn()
            return true
        end
    end
    return false
end

describe("The plugin's wiring", function()
    it("explains a stream that turned out to be AAC and remembers it", function()
        UI:reset()
        local radio = fresh_radio()
        local p = instance("filemanager")
        radio.player.backend.codecs = { mp3 = true }
        local liar = station("liar", "MP3")
        radio.current_station = liar
        radio:_on_session_event("failed", { error = "unsupported codec: aac",
            error_kind = "unsupported_codec", codec = "aac" })
        local text = UI:last("InfoMessage").text
        assert_.contains(text, "Station liar sends AAC audio")
        assert_.contains(text, "plays only MP3")
        assert_.contains(text, "lists it as MP3")
        assert_.equal("aac", p.config:station_codec(liar))
    end)

    it("asks once before the first station on an MTK Kobo, then plays", function()
        UI:reset()
        local radio = fresh_radio()
        radio.player.backend_module = { is_mtk_kobo = function() return true end }
        local s = station("first", "MP3")
        radio:play(s)
        local confirm = UI:last("ConfirmBox")
        assert_.truthy(confirm, "no warning on MTK")
        assert_.falsy(radio:is_playing())
        confirm.ok_callback()
        assert_.truthy(radio:is_playing())
        assert_.equal(false, radio.config:get(MtkWarning.SETTING))
        radio:stop()
        UI:reset()
        radio:play(s)
        assert_.falsy(UI:last("ConfirmBox"), "warned twice")
        assert_.truthy(radio:is_playing())
        radio:stop()
    end)

    it("does not warn anywhere else", function()
        UI:reset()
        local radio = fresh_radio()
        radio:play(station("x", "MP3"))
        assert_.falsy(UI:last("ConfirmBox"))
        assert_.truthy(radio:is_playing())
        radio:stop()
    end)

    it("offers both settings", function()
        fresh_radio()
        local p = instance("filemanager")
        local settings = entry(p, "Settings")
        assert_.truthy(settings, "no Settings submenu")
        local show_all, warn = settings.sub_item_table[1], settings.sub_item_table[2]
        assert_.falsy(show_all.checked_func())
        show_all.callback()
        assert_.truthy(show_all.checked_func())
        assert_.truthy(warn.checked_func())
        warn.callback()
        assert_.falsy(warn.checked_func())
        warn.callback()
        assert_.truthy(warn.checked_func())
    end)
end)

describe("Playback across the file manager and the reader", function()
    --- KOReader's switch, as the plugin sees it: the old screen's instance
    -- gets CloseWidget, and a new instance is built for the next screen.
    local function switch(from, to_screen)
        if from.onCloseWidget then from:onCloseWidget() end
        return instance(to_screen)
    end

    it("gives every screen's instance the same radio, settings and votes", function()
        local radio = fresh_radio({ now = 0 })
        local fm, reader = instance("filemanager"), instance("reader")
        assert_.equal(radio, fm.radio)
        assert_.equal(radio, reader.radio)
        assert_.equal(fm.config, reader.config)
    end)

    it("keeps playing when the file manager closes for a book", function()
        UI:reset()
        local clock = { now = 1000 }
        local radio = fresh_radio(clock)
        local fm = instance("filemanager")
        radio:play(station("a", "MP3"))
        assert_.truthy(radio:is_playing())
        local reader = switch(fm, "reader")
        assert_.truthy(radio:is_playing(), "opening a book stopped the radio")
        assert_.truthy(radio.player.backend:is_running(), "opening a book stopped the backend")
        assert_.truthy(entry(reader, "Now playing").enabled_func(), "Now playing is disabled in the reader")
        assert_.truthy(entry(reader, "Stop playback").enabled_func())
        -- And back again.
        local fm2 = switch(reader, "filemanager")
        assert_.truthy(radio:is_playing(), "going back to the file manager stopped the radio")
        assert_.truthy(entry(fm2, "Now playing").enabled_func())
        radio:stop()
    end)

    it("builds one player and keeps one background tick, however many screens come and go", function()
        UI:reset()
        local clock = { now = 1000 }
        local radio = fresh_radio(clock)
        local current = instance("filemanager")
        radio:play(station("a", "MP3"))
        for i = 1, 6 do
            current = switch(current, i % 2 == 1 and "reader" or "filemanager")
            -- Each screen can start a station of its own; still one of each.
            current.radio:play(station("s" .. i, "MP3"))
            current.radio:ensure_background()
            assert_.equal(1, UI:count(radio._background), "background ticks after switch " .. i)
        end
        assert_.equal(1, radio.built, "built a player per screen")
        radio:stop()
        assert_.equal(0, UI:count(radio._background), "a tick outlived Stop")
    end)

    it("opens Now playing from the reader's menu for what the file manager started", function()
        UI:reset()
        local radio = fresh_radio({ now = 1000 })
        local fm = instance("filemanager")
        radio:play(station("np", "MP3"))
        radio.now_playing:close()
        local reader = switch(fm, "reader")
        entry(reader, "Now playing").callback()
        assert_.truthy(radio.now_playing and radio.now_playing.dialog, "Now playing did not open")
        assert_.contains(UI:last("ButtonDialog").title, "Station np")
        entry(reader, "Stop playback").callback()
        assert_.falsy(radio:is_playing())
        assert_.falsy(radio.now_playing, "Stop left Now playing open")
    end)

    it("runs the sleep timer to the end after a switch, from the background tick", function()
        UI:reset()
        local clock = { now = 1000 }
        local radio = fresh_radio(clock)
        local fm = instance("filemanager")
        radio:play(station("zz", "MP3"))
        radio.now_playing:close()
        radio.session:set_sleep(15)
        switch(fm, "reader")
        assert_.equal(15, radio.session:sleep_minutes())
        local ticks = 0
        while radio:is_playing() and ticks < 1000 do
            assert_.truthy(background(radio, clock), "no background tick while the timer runs")
            ticks = ticks + 1
        end
        assert_.falsy(radio:is_playing(), "the sleep timer never fired")
        assert_.contains(UI:last("InfoMessage").text, "Sleep timer")
        assert_.equal(0, UI:count(radio._background))
    end)

    it("reconnects a dropped stream after a switch, from the background tick", function()
        UI:reset()
        local clock = { now = 1000 }
        local radio = fresh_radio(clock)
        local fm = instance("filemanager")
        radio:play(station("drop", "MP3"))
        radio.now_playing:close()
        radio.session:tick()
        local events = {}
        local on_event = radio.session.on_event
        radio.session.on_event = function(name, detail)
            events[#events + 1] = name
            return on_event(name, detail)
        end
        local backend = radio.player.backend
        backend.scripted = { { state = "error", error = "dropped" } }
        local play = backend.play
        backend.play = function(self, item, opts)
            self.scripted = { { state = "playing" } }
            return play(self, item, opts)
        end
        switch(fm, "reader")
        for _ = 1, 10 do
            if events[#events] == "reconnected" then break end
            assert_.truthy(background(radio, clock), "no background tick while reconnecting")
        end
        assert_.equal("reconnected", events[#events], "never reconnected: " .. table.concat(events, ","))
        assert_.truthy(radio:is_playing())
        assert_.equal(1, UI:count(radio._background))
        radio:stop()
    end)

    for _, event in ipairs({ "onExit", "onRestart", "onPowerOff", "onReboot" }) do
        it("stops on " .. event:sub(3) .. ", from whichever screen is up", function()
            UI:reset()
            local radio = fresh_radio({ now = 1000 })
            local reader = switch(instance("filemanager"), "reader")
            radio:play(station("bye", "MP3"))
            radio.session:set_sleep(30)
            reader[event](reader)
            assert_.falsy(radio:is_playing())
            assert_.falsy(radio.player.backend:is_running(), "backend left running")
            assert_.falsy(radio.now_playing, "Now playing left open")
            assert_.equal(0, UI:count(radio._background))
        end)
    end

    it("stops when KOReader quits with no event at all", function()
        UI:reset()
        local radio = fresh_radio({ now = 1000 })
        instance("filemanager")
        radio:play(station("quit", "MP3"))
        local quits = UI.quits
        UI:quit()
        assert_.falsy(radio:is_playing(), "still playing after quit")
        assert_.falsy(radio.player.backend:is_running())
        assert_.equal(quits + 1, UI.quits, "KOReader's own quit was not called")
    end)

    it("wraps quit once, however many radios and instances there are", function()
        fresh_radio({ now = 0 })
        local wrapped = UI.quit
        Radio._hook_quit()
        fresh_radio({ now = 0 })
        instance("filemanager")
        instance("reader")
        assert_.equal(wrapped, UI.quit)
    end)

    it("still quits when stopping fails", function()
        local radio = fresh_radio({ now = 1000 })
        radio.stop = function() error("backend wedged") end
        local quits = UI.quits
        UI:quit()
        assert_.equal(quits + 1, UI.quits)
        radio.stop = nil
    end)
end)

describe("No playback speed on the radio", function()
    --- Every button text in a ButtonDialog's rows, lower-cased.
    local function button_texts(dialog)
        local texts = {}
        for _, row in ipairs(dialog.buttons or {}) do
            for _, button in ipairs(row) do texts[#texts + 1] = tostring(button.text):lower() end
        end
        return texts
    end

    --- Every menu entry's text under the plugin's menu, submenus included.
    local function menu_texts(p)
        local items, texts = {}, {}
        p:addToMainMenu(items)
        local function walk(list)
            for _, e in ipairs(list or {}) do
                local text = type(e.text_func) == "function" and e.text_func() or e.text
                texts[#texts + 1] = tostring(text):lower()
                walk(e.sub_item_table)
            end
        end
        walk(items.shoutkit.sub_item_table)
        return texts
    end

    it("plays a station at 1× on a backend that could change speed, and offers no control", function()
        UI:reset()
        local radio = fresh_radio({ now = 1000 })
        local fm = instance("filemanager")
        local backend = radio.player.backend
        -- The null backend declares speed, as mpv does; a rate remembered from
        -- anywhere must still not reach a live stream.
        assert_.truthy(radio.player:capabilities().speed)
        radio.player.speed = 1.5
        radio:play(station("live", "MP3"))
        assert_.truthy(radio:is_playing())
        assert_.equal(1, backend.speed)
        assert_.falsy(radio.player:can_change_speed())
        for _, call in ipairs(backend.calls) do assert_.truthy(call.verb ~= "speed", "sent a rate") end

        -- Now playing, its sleep chooser, and both screens' menus.
        local np = radio.now_playing
        assert_.truthy(np and np.dialog, "Now playing did not open")
        local shown = { button_texts(UI:last("ButtonDialog")) }
        np:_choose_sleep()
        shown[#shown + 1] = button_texts(UI:last("ButtonDialog"))
        shown[#shown + 1] = menu_texts(fm)
        shown[#shown + 1] = menu_texts(instance("reader"))
        for _, texts in ipairs(shown) do
            assert_.truthy(#texts > 0)
            for _, text in ipairs(texts) do
                assert_.falsy(text:find("speed", 1, true), "a speed control: " .. text)
                assert_.falsy(text:find("\195\151", 1, true), "a rate label: " .. text)
            end
        end
        radio:stop()
    end)

    it("reconnects a dropped stream at 1× too", function()
        UI:reset()
        local clock = { now = 1000 }
        local radio = fresh_radio(clock)
        instance("filemanager")
        radio.player.speed = 2
        radio:play(station("drop", "MP3"))
        radio.session:tick()
        local backend = radio.player.backend
        backend.scripted = { { state = "error", error = "dropped" } }
        radio.session:tick()
        backend.scripted = { { state = "playing" } }
        for _ = 1, 40 do
            clock.now = clock.now + 5
            radio.session:tick()
        end
        local plays = 0
        for _, call in ipairs(backend.calls) do if call.verb == "play" then plays = plays + 1 end end
        assert_.truthy(plays > 1, "never reconnected")
        assert_.equal(1, backend.speed)
        radio:stop()
    end)
end)

for _, name in ipairs(STUBBED) do
    package.preload[name] = nil
    package.loaded[name] = nil
end
for _, name in ipairs(UNDER_TEST) do package.loaded[name] = nil end
