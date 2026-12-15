-- Smoke-tests shoutkit.koplugin's widgets inside real KOReader.
-- Priority 2 = runs after UIManager is ready. Not shipped; a dev harness.
local UIManager = require("ui/uimanager")
local logger = require("logger")

local PLUGIN_DIR = "plugins/shoutkit.koplugin"
package.path = PLUGIN_DIR .. "/?.lua;" .. package.path

local pass, fail, skipped = 0, 0, 0

-- Set SHOUTKIT_SMOKE_OFFLINE=1 to skip the steps that hit the public API. The
-- widget steps are deterministic and must never be allowed to fail quietly, so
-- CI runs this offline and hard-fails, and checks the live API separately.
local OFFLINE = os.getenv("SHOUTKIT_SMOKE_OFFLINE") == "1"

local function step(name, body, needs_network)
    if needs_network and OFFLINE then
        skipped = skipped + 1
        logger.warn("SMOKE SKIP: " .. name .. " (offline)")
        return
    end
    local ok, err = pcall(body)
    if ok then
        pass = pass + 1
        logger.warn("SMOKE PASS: " .. name)
    else
        fail = fail + 1
        logger.warn("SMOKE FAIL: " .. name .. " -- " .. tostring(err))
    end
end

UIManager:scheduleIn(1, function()
    local Config, Player, NullBackend, Browse, NowPlaying, Station, Session, Votes

    step("require plugin modules", function()
        Config = require("config")
        Player = require("koaudio.player")
        NullBackend = require("koaudio.backends.null")
        Browse = require("ui/browse")
        NowPlaying = require("ui/nowplaying")
        Station = require("directory.station")
        Session = require("playback.session")
        Votes = require("directory.votes")
    end)

    step("require main.lua the way PluginLoader does", function()
        assert(require("main"), "main.lua returned nothing")
    end)

    local config, player, station
    step("Config uses real LuaSettings", function()
        config = Config.new()
        assert(config.store, "expected a LuaSettings store on device")
        config:set("volume", 42)
        assert(config:get("volume") == 42)
    end)

    step("Station from an API record", function()
        station = Station.from_api{
            stationuuid = "uuid-1", name = "Smoke FM",
            url = "http://x/s", url_resolved = "http://x/s",
            tags = "jazz", countrycode = "US", codec = "MP3",
            bitrate = 128, lastcheckok = 1, hls = 0,
        }
        assert(station and station.name == "Smoke FM")
    end)

    step("favourites round-trip through LuaSettings", function()
        assert(config:toggle_favourite(station) == true)
        assert(config:is_favourite(station) == true)
        assert(#config:favourites() == 1)
        assert(config:toggle_favourite(station) == false)
        assert(#config:favourites() == 0)
    end)

    step("Player with a null backend", function()
        player = Player.new{
            backend_instance = NullBackend.new{ scripted = {
                { state = "playing", title = "Smoke Track", codec = "mp3", bitrate = "128" },
            } },
        }
        assert(player:play(station:to_item()))
        assert(player:tick() == "playing")
    end)

    step("recently played and search history round-trip through LuaSettings", function()
        config:remember(station)
        assert(#config:recent() == 1 and config:recent()[1].name == "Smoke FM")
        config:add_search("  smooth jazz ")
        assert(config:searches()[1] == "smooth jazz")
        config:clear_recent()
        config:clear_searches()
        assert(#config:recent() == 0 and #config:searches() == 0)
    end)

    local session, vote_requests = nil, 0
    local now_playing
    step("NowPlaying:show builds a ButtonDialog", function()
        session = Session.new{ player = player }
        now_playing = NowPlaying.new{
            session = session, config = config, station = station,
            votes = Votes.new{},
            on_vote = function(_s, done) vote_requests = vote_requests + 1; done() end,
        }
        now_playing:show()
        assert(now_playing.dialog, "no dialog was created")
    end)

    step("sleep timer chooser opens, sets, shows and turns off", function()
        now_playing:_choose_sleep()
        assert(now_playing.chooser, "no sleep chooser")
        -- The first choice is 15 minutes.
        now_playing.chooser.buttons[1][1].callback()
        assert(now_playing.chooser == nil, "chooser stayed open")
        assert(session:sleep_minutes() == 15)
        assert(now_playing.last_text:find("Sleep in 15 min"), "remaining time not shown")
        session:cancel_sleep()
        assert(session:sleep_minutes() == nil)
    end)

    step("Vote button calls back and repaints", function()
        local vote_button
        for _, row in ipairs(now_playing:_buttons()) do
            for _, button in ipairs(row) do
                if button.text == "Vote" then vote_button = button end
            end
        end
        assert(vote_button and vote_button.enabled, "no enabled Vote button")
        vote_button.callback()
        assert(vote_requests == 1)
    end)

    step("NowPlaying:refresh repaints without erroring", function()
        player.status.title = "Changed Track"
        now_playing:refresh()
        assert(now_playing.last_text:find("Changed Track"), "status text did not update")
    end)

    step("NowPlaying buttons are all callable", function()
        for _, row in ipairs(now_playing:_buttons()) do
            for _, button in ipairs(row) do
                assert(type(button.text) == "string" and #button.text > 0)
                assert(type(button.callback) == "function")
            end
        end
    end)

    step("NowPlaying:close unschedules and closes", function()
        now_playing:close()
        assert(now_playing.dialog == nil)
        assert(now_playing._poll == nil)
    end)

    step("NowPlaying on a backend with no live volume and no metadata", function()
        local backend = NullBackend.new{ scripted = { { state = "playing" } } }
        backend.capabilities = { pause = true, seek = true, volume = false, metadata = false }
        local quiet = Player.new{ backend_instance = backend }
        local quiet_session = Session.new{ player = quiet }
        assert(quiet_session:play(station:to_item()))
        quiet_session:tick()
        local screen = NowPlaying.new{ session = quiet_session, config = config, station = station }
        screen:show()
        assert(screen.last_text:find("Smoke FM", 1, true), "station name missing")
        assert(screen.last_text:find("No track info", 1, true), "no 'No track info' line")
        local row = screen:_volume_row()
        assert(#row == 1 and row[1].enabled == false, "volume buttons still offered")
        assert(screen:_poll_interval() == NowPlaying.QUIET_POLL_INTERVAL, "still polling every second")
        screen:close()
        quiet_session:stop()
    end)

    step("Browse hides and marks what an MP3-only backend cannot play", function()
        local aac = Station.from_api{
            stationuuid = "uuid-aac", name = "Smoke AAC", url = "http://x/aac",
            codec = "AAC+", bitrate = 64, lastcheckok = 1,
        }
        local browse = Browse.new{
            directory = {}, config = config, accepts = { mp3 = true },
            on_play = function() end,
        }
        browse:_show_stations("Smoke", { station, aac })
        assert(browse.menu and #browse.menu.item_table == 2, "expected the MP3 station and a count row")
        assert(browse.menu.item_table[2].action == "hidden")
        browse:_close_menu()

        config:toggle_favourite(aac)
        browse:favourites()
        assert(browse.menu and browse.menu.item_table[1].dim == true, "favourite not marked")
        browse:_close_menu()
        config:toggle_favourite(aac)
    end)

    step("the MediaTek warning builds as a real ConfirmBox", function()
        local ConfirmBox = require("ui/widget/confirmbox")
        local MtkWarning = require("ui/mtkwarning")
        local box = ConfirmBox:new{ text = MtkWarning.text(require("gettext")), ok_text = "Play" }
        UIManager:show(box)
        UIManager:close(box)
    end)

    step("Browse:_show_stations builds a Menu", function()
        local browse = Browse.new{
            directory = { transport = {} },
            config = config,
            on_play = function() end,
        }
        browse:_show_stations("Smoke", { station, station })
        assert(browse.menu, "no menu was created")
        assert(#browse.menu.item_table == 2)
        assert(browse.menu.item_table[1].text == "Smoke FM")
        browse:_close_menu()
        assert(browse.menu == nil)
    end)

    step("Browse:favourites with none shows a message, not a crash", function()
        local browse = Browse.new{ directory = {}, config = config, on_play = function() end }
        browse:favourites()
    end)

    step("Browse:recently_played lists stations and a clear row", function()
        local browse = Browse.new{ directory = {}, config = config, on_play = function() end }
        browse:recently_played()
        assert(browse.menu == nil, "empty list should be a message")
        config:remember(station)
        browse:recently_played()
        assert(browse.menu and #browse.menu.item_table == 2, "expected station + clear row")
        browse.menu.onMenuSelect(browse.menu, browse.menu.item_table[2])
        assert(#config:recent() == 0, "clear row did not clear")
    end)

    step("Browse:search_by_name offers past searches", function()
        local browse = Browse.new{ directory = {}, config = config, on_play = function() end }
        config:add_search("jazz")
        browse:search_by_name()
        assert(browse.menu and #browse.menu.item_table == 3, "expected new + query + clear")
        assert(browse.menu.item_table[2].text == "jazz")
        browse.menu.onMenuSelect(browse.menu, browse.menu.item_table[3])
        assert(#config:searches() == 0, "clear row did not clear")
    end)

    step("plugin instantiates and registers a menu", function()
        local ShoutKit = require("main")
        local registered
        local plugin = ShoutKit:new{
            ui = { menu = { registerToMainMenu = function(_, p) registered = p end } },
        }
        assert(registered == plugin, "plugin did not register itself")

        local menu_items = {}
        plugin:addToMainMenu(menu_items)
        local entry = menu_items.shoutkit
        assert(entry, "no shoutkit menu entry")
        assert(entry.sorting_hint == "tools")
        assert(#entry.sub_item_table >= 8, "expected the full submenu")
        for _, sub in ipairs(entry.sub_item_table) do
            assert(sub.text or sub.text_func, "submenu entry with no label")
            if sub.text_func then assert(type(sub.text_func()) == "string") end
            if sub.enabled_func then sub.enabled_func() end
        end
    end)

    step("radio session wiring: now playing, background tick, events, stop", function()
        -- A radio of its own, not the shared one the real plugin instances use.
        local Radio = require("playback.radio")
        local radio = Radio.new{ config = config }
        radio._new_player = function()
            return Player.new{ backend_instance = NullBackend.new{ scripted = { { state = "playing" } } } }
        end
        radio:get_player()
        assert(radio.session:play(station:to_item()))
        radio:ensure_background()
        assert(radio._background, "no background tick scheduled")
        radio:open_now_playing(station)
        assert(radio.now_playing and radio.now_playing.dialog, "now playing not open")
        assert(radio:is_playing())
        for _, event in ipairs({ "gave_up", "failed", "slept" }) do
            radio:_on_session_event(event, { attempts = 6, error = "smoke" })
            assert(radio.now_playing == nil, event .. " left now playing open")
            radio:open_now_playing(station)
        end
        radio:stop()
        assert(radio.now_playing == nil and radio._background == nil)
        assert(not radio:is_playing())

        -- A stream that turned out to be AAC: explained, and remembered.
        radio.current_station = station
        radio:_on_session_event("failed", {
            error = "unsupported codec: aac", error_kind = "unsupported_codec", codec = "aac",
        })
        assert(radio.config:station_codec(station) == "aac", "codec not remembered")
    end)

    step("two plugin instances share one radio", function()
        local ShoutKit = require("main")
        local ui = { menu = { registerToMainMenu = function() end } }
        local first, second = ShoutKit:new{ ui = ui }, ShoutKit:new{ ui = ui }
        assert(first.radio and first.radio == second.radio, "each instance built its own radio")
        assert(first.radio == require("playback.radio").shared())
    end)

    -- The paths that only exist on device: KOReader's own luasocket/luasec
    -- stack, and TLS through it. curl covers neither, so nothing above here
    -- has exercised what actually ships.
    step("Transport auto-selects KOReader's own HTTP stack", function()
        local Transport = require("directory.transport")
        local transport = Transport.new()
        assert(transport.kind == "koreader",
            "expected the koreader transport on device, got " .. tostring(transport.kind))
    end)

    step("HTTPS through luasec reaches the directory", function()
        local Transport = require("directory.transport")
        local body, err = Transport.new("koreader"):get(
            "https://all.api.radio-browser.info/json/servers", { timeout = 25 })
        assert(body, "luasec request failed: " .. tostring(err))
        assert(body:find("radio%-browser%.info"), "unexpected body: " .. body:sub(1, 120))
        logger.warn("SMOKE luasec got " .. #body .. " bytes")
    end, true)

    step("live faceted search over KOReader's HTTP stack", function()
        local RadioBrowser = require("directory.radiobrowser")
        local directory = RadioBrowser.new{ user_agent = "shoutkit.koplugin-smoke/0.1" }
        assert(directory.transport.kind == "koreader")
        local stations, err = directory:search{ tag = "jazz", limit = 3, order = "votes" }
        assert(stations, "search failed: " .. tostring(err))
        assert(#stations > 0, "search returned nothing")
        for _, found in ipairs(stations) do
            assert(found.url and found.url ~= "", "station with no URL survived")
            logger.warn("SMOKE   station: " .. found.name .. " -- " .. found:describe())
        end
    end, true)

    step("playlist resolution over KOReader's HTTP stack", function()
        local Playlist = require("playlist")
        local Transport = require("directory.transport")
        -- Direct URLs must not be fetched at all; that is the cheap half.
        local url = Playlist.resolve("http://example.org/stream", Transport.new("koreader"))
        assert(url == "http://example.org/stream")
    end, true)

    step("backend detection reports a reason on this device", function()
        local Detect = require("koaudio.detect")
        local _backend, name, rejections = Detect.select()
        logger.warn("SMOKE platform=" .. Detect.platform() .. " backend=" .. tostring(name))
        for backend, reason in pairs(rejections) do
            logger.warn("SMOKE   reject " .. backend .. ": " .. reason)
        end
    end)

    logger.warn(string.format("SMOKE RESULT: %d passed, %d failed, %d skipped",
        pass, fail, skipped))
    UIManager:scheduleIn(0.5, function() UIManager:quit() end)
end)
