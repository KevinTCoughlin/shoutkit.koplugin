local Config = require("config")
local Station = require("directory.station")

local function station(uuid, url)
    return Station.from_api{ stationuuid = uuid, name = uuid or "local", url = url }
end

describe("Config favourites", function()
    it("keeps two directory entries that share a stream URL apart", function()
        -- The directory lists duplicates; Now Playing for B showed "Add
        -- favourite", and the tap used to remove A and never add B.
        local config = Config.new()
        local a = station("uuid-A", "http://s/jazz")
        local b = station("uuid-B", "http://s/jazz")
        assert_.truthy(config:toggle_favourite(a))
        assert_.falsy(config:is_favourite(b))
        assert_.truthy(config:toggle_favourite(b), "B should be added")
        assert_.len(2, config:favourites())
        assert_.truthy(config:is_favourite(a), "A must survive adding B")
    end)

    it("does not treat two stations without a UUID as one", function()
        local config = Config.new()
        assert_.truthy(config:toggle_favourite(station(nil, "http://s/one")))
        assert_.truthy(config:toggle_favourite(station(nil, "http://s/two")))
        assert_.len(2, config:favourites())
    end)

    it("does not collide two API stations whose stationuuid is empty", function()
        local config = Config.new()
        local a = station("", "http://s/one")
        local b = station("", "http://s/two")
        assert_.truthy(config:toggle_favourite(a))
        assert_.falsy(config:is_favourite(b))
        assert_.truthy(config:toggle_favourite(b), "B should be added, not remove A")
        assert_.len(2, config:favourites())
        assert_.truthy(config:is_favourite(a))
        assert_.truthy(config:is_favourite(b))

        config:remember(a)
        config:remember(b)
        config:remember(a)
        local recent = config:recent()
        assert_.len(2, recent)
        assert_.equal("http://s/one", recent[1].url)
        assert_.equal("http://s/two", recent[2].url)
    end)

    it("treats empty or non-string saved UUIDs as missing when matching", function()
        local config = Config.new()
        local s = station(nil, "http://s/one")
        config:set("favourites", { { uuid = "", url = "http://s/one", name = "one" } })
        assert_.truthy(config:is_favourite(s))
        assert_.falsy(config:toggle_favourite(s))
        assert_.len(0, config:favourites())

        config:set("favourites", { { uuid = 42, url = "http://s/one", name = "one" } })
        assert_.truthy(config:is_favourite(s))
        assert_.falsy(config:toggle_favourite(s))
        assert_.len(0, config:favourites())
    end)

    it("matches a station without a UUID by its URL, both ways", function()
        local config = Config.new()
        local s = station(nil, "http://s/one")
        config:toggle_favourite(s)
        assert_.truthy(config:is_favourite(s))
        assert_.falsy(config:toggle_favourite(s))
        assert_.len(0, config:favourites())
    end)

    it("agrees between is_favourite and toggle_favourite", function()
        local config = Config.new()
        local a = station("uuid-A", "http://s/jazz")
        config:toggle_favourite(a)
        assert_.truthy(config:is_favourite(a))
        assert_.falsy(config:toggle_favourite(a))
        assert_.falsy(config:is_favourite(a))
    end)
end)

describe("Config favourites from a corrupt settings file", function()
    it("reads a favourites value that is not a list as no favourites", function()
        local config = Config.new()
        local s = station("uuid-A", "http://s/a")
        for _, junk in ipairs({ "x", 5, true }) do
            config:set("favourites", junk)
            local ok, list = pcall(config.favourites, config)
            assert_.truthy(ok, "favourites must not raise: " .. tostring(list))
            assert_.len(0, list)
            assert_.falsy(config:is_favourite(s))
            assert_.truthy(config:toggle_favourite(s), "adding must replace the junk")
            assert_.len(1, config:favourites())
        end
    end)

    it("removes every copy of a station saved twice", function()
        local config = Config.new()
        local s = station("uuid-A", "http://s/a")
        config:set("favourites", { s:serialize(), station("uuid-B", "http://s/b"):serialize(), s:serialize() })
        assert_.falsy(config:toggle_favourite(s))
        assert_.falsy(config:is_favourite(s), "a second copy kept it a favourite")
        assert_.len(1, config:favourites())
    end)
end)

describe("Config recently played", function()
    it("keeps the newest first and each station once", function()
        local config = Config.new()
        local a, b = station("uuid-A", "http://s/a"), station("uuid-B", "http://s/b")
        config:remember(a)
        config:remember(b)
        config:remember(a)
        local recent = config:recent()
        assert_.len(2, recent)
        assert_.equal("uuid-A", recent[1].uuid)
        assert_.equal("uuid-B", recent[2].uuid)
    end)

    it("is bounded", function()
        local config = Config.new()
        for index = 1, Config.RECENT_LIMIT + 5 do
            config:add_recent(station("uuid-" .. index, "http://s/" .. index))
        end
        local recent = config:recent()
        assert_.len(Config.RECENT_LIMIT, recent)
        assert_.equal("uuid-" .. (Config.RECENT_LIMIT + 5), recent[1].uuid)
        assert_.len(Config.RECENT_LIMIT, config:get("recently_played"))
    end)

    it("can be cleared", function()
        local config = Config.new()
        config:remember(station("uuid-A", "http://s/a"))
        config:clear_recent()
        assert_.len(0, config:recent())
    end)

    it("reads a corrupt list as whatever of it is usable", function()
        local config = Config.new()
        for _, junk in ipairs({ "x", 5, true, { 1, "a", false } }) do
            config:set("recently_played", junk)
            local ok, recent = pcall(config.recent, config)
            assert_.truthy(ok, "recent must not raise: " .. tostring(recent))
            assert_.len(0, recent)
        end
        config:set("recently_played", {
            { url = 5 }, { url = "" }, { name = "no url" },
            { url = "http://ok/", uuid = "u", name = { "not text" }, tags = "jazz", bitrate = "x" },
            { url = "http://ok/", uuid = "u" },
        })
        local recent = config:recent()
        assert_.len(1, recent, "duplicates in the file collapse")
        assert_.equal("(unnamed station)", recent[1].name)
        assert_.equal(0, recent[1].bitrate)
        local ok, text = pcall(recent[1].describe, recent[1])
        assert_.truthy(ok, tostring(text))
    end)

    it("drops the unreadable entries on the next play", function()
        local config = Config.new()
        config:set("recently_played", { "junk", { url = 7 }, { url = "http://ok/", uuid = "u" } })
        config:add_recent(station("uuid-A", "http://s/a"))
        assert_.len(2, config:get("recently_played"))
    end)
end)

describe("Config search history", function()
    it("keeps the newest first, case-insensitively unique, trimmed", function()
        local config = Config.new()
        config:add_search("jazz")
        config:add_search("  Smooth   Jazz ")
        config:add_search("JAZZ")
        local searches = config:searches()
        assert_.len(2, searches)
        assert_.equal("JAZZ", searches[1])
        assert_.equal("Smooth Jazz", searches[2])
    end)

    it("ignores blank queries and non-text", function()
        local config = Config.new()
        config:add_search("   ")
        config:add_search(nil)
        config:add_search(42)
        assert_.len(0, config:searches())
    end)

    it("is bounded", function()
        local config = Config.new()
        for index = 1, Config.SEARCH_LIMIT + 4 do config:add_search("q" .. index) end
        local searches = config:searches()
        assert_.len(Config.SEARCH_LIMIT, searches)
        assert_.equal("q" .. (Config.SEARCH_LIMIT + 4), searches[1])
    end)

    it("cuts a very long query without splitting a character", function()
        local config = Config.new()
        -- "é" is two bytes, so the limit falls mid-character.
        config:add_search(string.rep("é", Config.SEARCH_MAX_LENGTH))
        local saved = config:searches()[1]
        assert_.truthy(#saved <= Config.SEARCH_MAX_LENGTH)
        assert_.equal(Config.SEARCH_MAX_LENGTH, #saved)
        config:add_search("a" .. string.rep("é", Config.SEARCH_MAX_LENGTH))
        saved = config:searches()[1]
        assert_.equal(Config.SEARCH_MAX_LENGTH - 1, #saved, "half an é must not survive")
        assert_.falsy(saved:find("[\192-\255]$"))
    end)

    it("can be cleared", function()
        local config = Config.new()
        config:add_search("jazz")
        config:clear_searches()
        assert_.len(0, config:searches())
    end)

    it("reads a corrupt list as whatever of it is usable", function()
        local config = Config.new()
        for _, junk in ipairs({ "x", 5, { 1, {}, true } }) do
            config:set("search_history", junk)
            local ok, searches = pcall(config.searches, config)
            assert_.truthy(ok, "searches must not raise: " .. tostring(searches))
            assert_.len(0, searches)
        end
        config:set("search_history", { 1, "  ", "jazz", "Jazz", "blues" })
        local searches = config:searches()
        assert_.len(2, searches)
        assert_.equal("jazz", searches[1])
    end)
end)

describe("Config settings of the wrong type", function()
    -- What LuaSettings hands back for a hand-edited or corrupt shoutkit.lua.
    local function stored(values)
        local config = Config.new()
        config.store = {
            readSetting = function(_, key) return values[key] end,
            saveSetting = function(_, key, value) values[key] = value end,
            flush = function() end,
        }
        return config
    end

    it("reads a volume that is not a finite number as the default", function()
        for _, junk in ipairs({ "80", "loud", true, {}, 0 / 0, 1 / 0, -1 / 0 }) do
            assert_.equal(60, stored({ volume = junk }):get("volume"), "volume = " .. tostring(junk))
            local config = Config.new()
            config:set("volume", junk)
            assert_.equal(60, config:get("volume"), "in memory, volume = " .. tostring(junk))
        end
        assert_.equal(35, stored({ volume = 35 }):get("volume"))
    end)

    it("reads a result limit or a switch of the wrong type as the default", function()
        local config = stored({ result_limit = "lots", show_all_codecs = "yes", auto_connect = 1 })
        assert_.equal(60, config:get("result_limit"))
        assert_.equal(false, config:get("show_all_codecs"))
        assert_.equal(false, config:get("auto_connect"))
    end)

    it("still returns any value for a key without a default", function()
        local config = stored({ favourites = "junk", last_station = 5 })
        assert_.equal("junk", config:get("favourites"))
        assert_.equal(5, config:get("last_station"))
    end)

    it("plays through mpv with a volume saved as a string", function()
        -- The string reached the backend's clamp, which raised comparing it
        -- with a number: nothing would play until the file was fixed.
        local Mpv = require("koaudio.backends.mpv")
        local Player = require("koaudio.player")
        local config = stored({ volume = "80" })
        local backend = Mpv.new{ runtime_dir = os.getenv("TMPDIR") or "/tmp" }
        local spawned
        local real_execute = os.execute
        os.execute = function(command)
            if command:find("^sh %-c ") then spawned = command return 0 end
            return real_execute(command)
        end
        local ok, err = pcall(function()
            Player.new{ backend_instance = backend, volume = config:get("volume") }
                :play{ url = "http://s/x", kind = "stream" }
        end)
        os.execute = real_execute
        assert_.truthy(ok, tostring(err))
        assert_.contains(spawned, "--volume=60")
    end)
end)
