local Config = require("config")
local Playable = require("directory.playable")
local Station = require("directory.station")

local function station(uuid, codec, url)
    return Station.from_api{
        stationuuid = uuid, name = uuid, url = url or ("http://s/" .. uuid), codec = codec,
    }
end

local function names(rows)
    local out = {}
    for _, row in ipairs(rows) do out[#out + 1] = row.station.name end
    return table.concat(out, ",")
end

local MP3 = { mp3 = true }

describe("Station list filtering", function()
    local list = {
        station("a", "MP3"), station("b", "AAC+"), station("c", "UNKNOWN"),
        station("d", "OGG"), station("e", nil), station("f", "MP3,H.264"),
    }

    it("hides what the backend cannot decode from a directory list, and counts it", function()
        local rows, hidden = Playable.sort(list, { accepts = MP3 })
        assert_.equal("a,c,e,f", names(rows))
        assert_.equal(2, hidden)
    end)

    it("keeps stations with a missing or unknown codec", function()
        local rows = Playable.sort(list, { accepts = MP3 })
        assert_.equal("unknown", rows[2].verdict)
        assert_.equal("unknown", rows[3].verdict)
    end)

    it("keeps and marks them in a list the user built", function()
        local rows, hidden = Playable.sort(list, { accepts = MP3, keep = true })
        assert_.equal(0, hidden)
        assert_.equal(6, #rows)
        assert_.equal("unplayable", rows[2].verdict)
        assert_.equal("aac", rows[2].codec)
    end)

    it("hides nothing with show-all on, but still marks", function()
        local rows, hidden = Playable.sort(list, { accepts = MP3, show_all = true })
        assert_.equal(0, hidden)
        assert_.equal("unplayable", rows[4].verdict)
    end)

    it("hides nothing for a backend that names no codec set", function()
        local rows, hidden = Playable.sort(list, {})
        assert_.equal(6, #rows)
        assert_.equal(0, hidden)
        for _, row in ipairs(rows) do assert_.equal("playable", row.verdict) end
    end)

    it("judges by the codec a stream was heard to send over the listing", function()
        local config = Config.new()
        local wrong = station("w", "MP3")
        config:note_codec(wrong, "aac")
        local rows, hidden = Playable.sort({ wrong, station("x", "MP3") }, {
            accepts = MP3, codec_of = config:codec_reader(),
        })
        assert_.equal("x", names(rows))
        assert_.equal(1, hidden)
    end)

    it("copes with a list that is not a list", function()
        local rows, hidden = Playable.sort(nil, { accepts = MP3 })
        assert_.len(0, rows)
        assert_.equal(0, hidden)
    end)
end)

describe("Codec notes", function()
    it("records what a stream sent, by UUID", function()
        local config = Config.new()
        local s = station("u1", "MP3")
        assert_.truthy(config:note_codec(s, "aac"))
        assert_.equal("aac", config:station_codec(s))
        -- Another entry for the same stream URL is another station.
        assert_.equal("MP3", config:station_codec(station("u2", "MP3", s.url)))
    end)

    it("falls back to the URL for a station with no UUID", function()
        local config = Config.new()
        local s = Station.deserialize{ url = "http://no-uuid/", name = "x", codec = "MP3" }
        assert_.truthy(config:note_codec(s, "mp4"))
        assert_.equal("aac", config:station_codec(s))
    end)

    it("ignores a codec it cannot name and a station it cannot key", function()
        local config = Config.new()
        assert_.falsy(config:note_codec(station("u1", "MP3"), "hls"))
        assert_.falsy(config:note_codec(station("u1", "MP3"), nil))
        assert_.falsy(config:note_codec({}, "aac"))
        assert_.falsy(config:note_codec(nil, "aac"))
        assert_.equal("MP3", config:station_codec(station("u1", "MP3")))
    end)

    it("keeps one note per station, the newest", function()
        local config = Config.new()
        local s = station("u1", "MP3")
        config:note_codec(s, "aac")
        config:note_codec(s, "ogg")
        assert_.equal("ogg", config:station_codec(s))
        assert_.len(1, config:get("codec_notes"))
    end)

    it("is bounded", function()
        local config = Config.new()
        for i = 1, Config.CODEC_NOTES_LIMIT + 25 do
            config:note_codec(station("u" .. i, "MP3"), "aac")
        end
        assert_.len(Config.CODEC_NOTES_LIMIT, config:get("codec_notes"))
        -- The newest survive.
        assert_.equal("aac", config:station_codec(station("u" .. (Config.CODEC_NOTES_LIMIT + 25), "MP3")))
        assert_.equal("MP3", config:station_codec(station("u1", "MP3")))
    end)

    it("reads a damaged setting as its usable part", function()
        local config = Config.new()
        config:set("codec_notes", { 5, { key = "uuid:u1", codec = "aac" }, { key = 3, codec = "aac" },
            { key = "uuid:u2", codec = {} }, "x" })
        assert_.equal("aac", config:station_codec(station("u1", "MP3")))
        assert_.equal("MP3", config:station_codec(station("u2", "MP3")))
        config:set("codec_notes", "garbage")
        assert_.equal("MP3", config:station_codec(station("u1", "MP3")))
    end)
end)

describe("Codec settings", function()
    it("hide unplayable stations and warn about MediaTek by default", function()
        local config = Config.new()
        assert_.equal(false, config:get("show_all_codecs"))
        assert_.equal(true, config:get("mtk_bluetooth_warning"))
    end)
end)
