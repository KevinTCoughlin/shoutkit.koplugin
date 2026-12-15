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
local UNDER_TEST = { "ui/nowplaying", "ui/browse", "ui/mtkwarning", "main" }

-- Records everything shown, closed and scheduled.
local UI = { shown = {}, closed = 0, scheduled = {} }
function UI:show(widget) self.shown[#self.shown + 1] = widget end
function UI:close() self.closed = self.closed + 1 end
function UI:scheduleIn(seconds, fn) self.scheduled[#self.scheduled + 1] = { seconds = seconds, fn = fn } end
function UI:unschedule() end
function UI:reset()
    self.shown, self.closed, self.scheduled = {}, 0, {}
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

describe("The plugin's wiring", function()
    local ShoutKit = require("main")

    local function plugin()
        local p = ShoutKit:new{ ui = { menu = { registerToMainMenu = function() end } } }
        -- Never the real directory.
        p.directory = { click = function() return nil end, transport = {} }
        p.player = Player.new{ backend_instance = NullBackend.new{ scripted = { { state = "playing" } } } }
        p.session = Session.new{
            player = p.player,
            on_event = function(name, detail) p:_on_session_event(name, detail) end,
        }
        return p
    end

    it("explains a stream that turned out to be AAC and remembers it", function()
        UI:reset()
        local p = plugin()
        p.player.backend.codecs = { mp3 = true }
        local liar = station("liar", "MP3")
        p.current_station = liar
        p:_on_session_event("failed", { error = "unsupported codec: aac",
            error_kind = "unsupported_codec", codec = "aac" })
        local text = UI:last("InfoMessage").text
        assert_.contains(text, "Station liar sends AAC audio")
        assert_.contains(text, "plays only MP3")
        assert_.contains(text, "lists it as MP3")
        assert_.equal("aac", p.config:station_codec(liar))
    end)

    it("asks once before the first station on an MTK Kobo, then plays", function()
        UI:reset()
        local p = plugin()
        p.player.backend_module = { is_mtk_kobo = function() return true end }
        local s = station("first", "MP3")
        p:play(s)
        local confirm = UI:last("ConfirmBox")
        assert_.truthy(confirm, "no warning on MTK")
        assert_.falsy(p:_is_playing())
        confirm.ok_callback()
        assert_.truthy(p:_is_playing())
        assert_.equal(false, p.config:get(MtkWarning.SETTING))
        p:stop()
        UI:reset()
        p:play(s)
        assert_.falsy(UI:last("ConfirmBox"), "warned twice")
        assert_.truthy(p:_is_playing())
        p:stop()
    end)

    it("does not warn anywhere else", function()
        UI:reset()
        local p = plugin()
        p:play(station("x", "MP3"))
        assert_.falsy(UI:last("ConfirmBox"))
        assert_.truthy(p:_is_playing())
        p:stop()
    end)

    it("offers both settings", function()
        local p = plugin()
        local items = {}
        p:addToMainMenu(items)
        local settings
        for _, entry in ipairs(items.shoutkit.sub_item_table) do
            if entry.text == "Settings" then settings = entry end
        end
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

for _, name in ipairs(STUBBED) do
    package.preload[name] = nil
    package.loaded[name] = nil
end
for _, name in ipairs(UNDER_TEST) do package.loaded[name] = nil end
