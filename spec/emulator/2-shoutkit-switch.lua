-- Plays a station in real KOReader and moves between the file manager and
-- books, checking that the radio survives every switch and stops on exit.
-- Not shipped; a dev harness, run by `tools/emulator.sh smoke` in its own
-- KOReader process after the widget smoke test.
--
-- KOReader builds a new plugin instance for every screen and closes the old
-- one as it goes, so this is the test the widget smoke cannot be: it needs the
-- real FileManager and ReaderUI coming and going, which takes UI ticks. Each
-- step therefore waits for a condition rather than running straight through.
--
-- Environment:
--   SHOUTKIT_SWITCH_BOOKS   directory holding book-a.txt and book-b.txt
--   SHOUTKIT_SWITCH_EXIT    "event" (default): leave through KOReader's Exit
--                           event, as the menu and the Kobo do.
--                           "close": close the file manager with no event,
--                           as its own Exit confirmation does.
--   SHOUTKIT_SWITCH_URL     optional: play this URL through the backend this
--                           machine detects (mpv), so a real player process
--                           has to survive. Unset: a scripted null backend,
--                           which is what CI runs.
--
-- 8-shoutkit-switch-exit.lua runs after KOReader's main loop has returned and
-- reports the result; the tally is shared through SHOUTKIT_SWITCH.
local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local PLUGIN_DIR = "plugins/shoutkit.koplugin"
package.path = PLUGIN_DIR .. "/?.lua;" .. package.path

local tally = { pass = 0, fail = 0 }
SHOUTKIT_SWITCH = tally -- luacheck: ignore

local BOOKS = assert(os.getenv("SHOUTKIT_SWITCH_BOOKS"), "SHOUTKIT_SWITCH_BOOKS not set")
local URL = os.getenv("SHOUTKIT_SWITCH_URL")
if URL == "" then URL = nil end
local EXIT = os.getenv("SHOUTKIT_SWITCH_EXIT") or "event"

local function record(ok, name, err)
    if ok then
        tally.pass = tally.pass + 1
        logger.warn("SMOKE PASS: " .. name)
    else
        tally.fail = tally.fail + 1
        logger.warn("SMOKE FAIL: " .. name .. " -- " .. tostring(err))
    end
end
tally.record = record

local FileManager = require("apps/filemanager/filemanager")
local ReaderUI = require("apps/reader/readerui")
local Radio = require("playback.radio")

local radio, player, station
local backend_pids = {}

--- The one tick the radio keeps in the background, counted in UIManager's
-- queue: a second one would mean something built its own.
local function background_tasks()
    local count = 0
    for _, task in ipairs(UIManager._task_queue) do
        if radio._background and task.action == radio._background then count = count + 1 end
    end
    return count
end

local function plugin_of(ui)
    return ui and ui.shoutkit
end

local function backend_pid()
    return radio.player.backend and radio.player.backend.pid
end

--- Everything that has to hold wherever we are: one radio, one player, still
-- playing, the backend still running, one background tick.
local function assert_playing(where)
    local ui = ReaderUI.instance or FileManager.instance
    local plugin = plugin_of(ui)
    assert(plugin, where .. ": no shoutkit instance on the current screen")
    assert(plugin.radio == radio, where .. ": this screen has a different radio")
    assert(radio.player == player, where .. ": a second player was built")
    assert(radio:is_playing(), where .. ": the session ended")
    assert(radio.player.backend:is_running(), where .. ": the backend is not running")
    if backend_pid() then backend_pids[backend_pid()] = true end
    local ticks = background_tasks()
    assert(ticks == 1, where .. ": expected one background tick, found " .. ticks)
end

local function menu_entry(plugin, text)
    local items = {}
    plugin:addToMainMenu(items)
    for _, entry in ipairs(items.shoutkit.sub_item_table) do
        if entry.text == text then return entry end
    end
end

local function open_book(name)
    ReaderUI:showReader(BOOKS .. "/" .. name)
end

local function reader_open(name)
    return function()
        local reader = ReaderUI.instance
        return reader and reader.document and reader.document.file:match(name .. "$")
            and not FileManager.instance
    end
end

local function file_manager_open()
    return FileManager.instance ~= nil and ReaderUI.instance == nil
end

--- A fresh KOReader home starts with a notice under the file manager, which
-- would keep the window stack from emptying. Leaves only the current screen,
-- so closing it is what makes the main loop quit, as on a device in use.
local function close_leftovers()
    local screen = ReaderUI.instance or FileManager.instance
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if widget ~= screen then
            logger.warn("SMOKE switch closing leftover: " .. tostring(widget.name or widget.text or widget))
            UIManager:close(widget)
        end
    end
end

local fm_instance
local steps = {
    { "start a station from the file manager", function()
        assert(FileManager.instance, "KOReader did not start in the file manager")
        fm_instance = plugin_of(FileManager.instance)
        assert(fm_instance, "no shoutkit instance in the file manager")
        radio = fm_instance.radio
        assert(radio == Radio.shared(), "the instance is not using the shared radio")
        if not URL then
            local NullBackend = require("koaudio.backends.null")
            local Player = require("koaudio.player")
            radio._new_player = function()
                return Player.new{ backend_instance = NullBackend.new{ scripted = { { state = "playing" } } } }
            end
        end
        player = radio:get_player()
        logger.warn("SMOKE switch backend: " .. tostring(player.backend_name))
        local Station = require("directory.station")
        station = Station.from_api{
            stationuuid = "uuid-switch", name = "Switch FM", codec = "MP3", bitrate = 64,
            url = URL or "http://127.0.0.1:9/never", url_resolved = URL or "http://127.0.0.1:9/never",
        }
        radio.current_station = station
        assert(radio.session:play(station:to_item()))
        radio:ensure_background()
        assert(radio.session:set_sleep(30), "sleep timer refused")
    end, function() return radio.player.state == "playing" end },

    { "playing in the file manager", function() assert_playing("file manager") end },

    { "open a book: the radio survives", function() open_book("book-a.txt") end, reader_open("book%-a.txt") },

    { "in the reader: same radio, same player, one tick", function()
        assert_playing("reader")
        local reader_instance = plugin_of(ReaderUI.instance)
        assert(reader_instance ~= fm_instance, "expected a new instance for the reader")
    end },

    { "the reader's menu offers Radio, with Now playing and Stop enabled", function()
        local reader = ReaderUI.instance
        local plugin = plugin_of(reader)
        local registered = false
        for _, widget in ipairs(reader.menu.registered_widgets or {}) do
            if widget == plugin then registered = true end
        end
        assert(registered, "the plugin is not registered in the reader's main menu")
        local now = menu_entry(plugin, "Now playing")
        local stop = menu_entry(plugin, "Stop playback")
        assert(now and now.enabled_func(), "Now playing is not enabled in the reader")
        assert(stop and stop.enabled_func(), "Stop playback is not enabled in the reader")
        now.callback()
        assert(radio.now_playing and radio.now_playing.dialog, "Now playing did not open from the reader")
        assert(radio.now_playing.last_text:find("Switch FM", 1, true), "wrong station on Now playing")
        radio.now_playing:close()
    end },

    { "the reader's own menu opens, lists Radio, and closes over the radio", function()
        local reader = ReaderUI.instance
        reader.menu:onShowMenu()
        assert(reader.menu.menu_container, "the reader menu did not open")
        local found = false
        for _, tab in ipairs(reader.menu.tab_item_table or {}) do
            for _, item in ipairs(tab) do
                if item.text == "Radio" then found = true end
            end
        end
        assert(found, "no Radio entry in any tab of the reader's menu")
        reader.menu:onCloseReaderMenu()
        assert_playing("after the reader menu")
    end },

    { "a dropped stream reconnects while reading", function()
        radio._reconnected = nil
        local on_event = radio.session.on_event
        radio.session.on_event = function(name, detail)
            if name == "reconnected" then radio._reconnected = true end
            return on_event(name, detail)
        end
        if URL then
            os.execute("kill " .. tostring(backend_pid()) .. " 2>/dev/null")
        else
            local backend = radio.player.backend
            backend.scripted = { { state = "error", error = "smoke drop" }, { state = "playing" } }
            -- The retry calls play() again, which must find the stream back.
            local play = backend.play
            backend.play = function(self, item, opts)
                self.scripted = { { state = "playing" } }
                return play(self, item, opts)
            end
        end
    end, function() return radio._reconnected and radio.player.state == "playing" end, 30 },

    { "after the reconnect: still one player and one tick", function()
        assert_playing("after reconnect")
        assert(radio.session:sleep_minutes() == 30, "the reconnect moved the sleep timer")
    end },

    { "back to the file manager", function() ReaderUI.instance:onHome() end, file_manager_open },

    { "in the file manager again: the same radio", function()
        assert_playing("file manager again")
        assert(plugin_of(FileManager.instance) ~= fm_instance, "expected a new file-manager instance")
        assert(menu_entry(plugin_of(FileManager.instance), "Now playing").enabled_func())
    end },

    { "open another book", function() open_book("book-b.txt") end, reader_open("book%-b.txt") },

    { "switch books from inside the reader", function()
        assert_playing("book b")
        ReaderUI.instance:switchDocument(BOOKS .. "/book-a.txt")
    end, reader_open("book%-a.txt") },

    { "suspend and resume", function()
        assert_playing("book a, second time")
        UIManager:broadcastEvent(Event:new("Suspend"))
        assert_playing("suspended")
        UIManager:broadcastEvent(Event:new("Resume"))
    end },

    { "after resume: still playing, sleep timer intact", function()
        assert_playing("resumed")
        assert(radio.session:sleep_minutes() == 30, "sleep timer lost: " .. tostring(radio.session:sleep_minutes()))
    end },

    { "the sleep timer fires in the reader from the background tick", function()
        radio._slept = nil
        local on_event = radio.session.on_event
        radio.session.on_event = function(name, detail)
            if name == "slept" then radio._slept = true end
            return on_event(name, detail)
        end
        assert(radio.session:set_sleep(2 / 60))
        -- Reschedule, so the tick comes for the new deadline rather than in five seconds.
        radio:_stop_background()
        radio:ensure_background()
    end, function() return radio._slept end, 20 },

    { "slept: stopped, no tick left, the reader still up", function()
        assert(not radio:is_playing(), "still playing after the sleep timer")
        assert(not radio.player.backend:is_running(), "backend still running after the sleep timer")
        assert(background_tasks() == 0, "a background tick outlived the session")
        assert(ReaderUI.instance, "the reader closed")
        assert(not menu_entry(plugin_of(ReaderUI.instance), "Now playing").enabled_func())
    end },

    { "play again from the reader", function()
        assert(radio.session:play(station:to_item()))
        radio:ensure_background()
    end, function() return radio.player.state == "playing" end },

    { "playing again in the reader", function() assert_playing("reader, replayed") end },
}

if EXIT == "close" then
    -- The file manager's own Exit confirmation closes it and sends no event;
    -- the main loop quits on the empty window stack.
    steps[#steps + 1] = { "back to the file manager to leave", function()
        ReaderUI.instance:onHome()
    end, file_manager_open }
    steps[#steps + 1] = { "close the file manager with no Exit event", function()
        assert_playing("file manager, before closing")
        close_leftovers()
        tally.closed_at = os.time()
        FileManager.instance:onClose()
    end }
else
    steps[#steps + 1] = { "the Exit event stops playback at once", function()
        close_leftovers()
        tally.closed_at = os.time()
        UIManager:broadcastEvent(Event:new("Exit"))
        assert(not radio:is_playing(), "still playing after Exit")
        assert(not radio.player.backend:is_running(), "backend still running after Exit")
        assert(background_tasks() == 0, "a background tick survived Exit")
    end }
end

tally.radio = function() return radio end
tally.pids = backend_pids

-- One step at a time: run it, then poll its condition every quarter second.
local index = 0
local function run_next()
    index = index + 1
    local step = steps[index]
    if not step then return end
    local name, body, ready, timeout = step[1], step[2], step[3], step[4] or 15
    local ok, err = pcall(body)
    if not ok or not ready then
        record(ok, name, err)
        if ok then UIManager:scheduleIn(0.5, run_next) else UIManager:quit() end
        return
    end
    local deadline = os.time() + timeout
    local function wait()
        local done, result = pcall(ready)
        if done and result then
            record(true, name)
            UIManager:scheduleIn(0.5, run_next)
        elseif os.time() > deadline or not done then
            record(false, name, done and "timed out waiting" or result)
            UIManager:quit()
        else
            UIManager:scheduleIn(0.25, wait)
        end
    end
    UIManager:scheduleIn(0.25, wait)
end

-- Give the file manager a moment to finish starting.
UIManager:scheduleIn(1, run_next)
