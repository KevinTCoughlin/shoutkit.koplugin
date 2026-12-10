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
