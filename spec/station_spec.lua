local Station = require("directory.station")

local function record(overrides)
    local base = {
        stationuuid = "uuid-1",
        name = "Test FM",
        url = "http://example.org/original",
        url_resolved = "http://example.org/resolved",
        tags = "jazz, smooth jazz ,blues",
        countrycode = "US",
        codec = "MP3",
        bitrate = 128,
        votes = 10,
        clickcount = 5,
        lastcheckok = 1,
        hls = 0,
    }
    for key, value in pairs(overrides or {}) do base[key] = value end
    return base
end

describe("Station.from_api", function()
    it("prefers url_resolved, which is the URL the API tells clients to use", function()
        assert_.equal("http://example.org/resolved", Station.from_api(record()).url)
    end)

    it("falls back to url when the station has never been checked", function()
        local station = Station.from_api(record{ url_resolved = "" })
        assert_.equal("http://example.org/original", station.url)
    end)

    it("drops records with nothing playable", function()
        assert_.nil_(Station.from_api(record{ url = "", url_resolved = "" }))
        assert_.nil_(Station.from_api(nil))
        assert_.nil_(Station.from_api("not a table"))
    end)

    it("rejects hostless stream URLs and falls back from broken url_resolved", function()
        local hostless = {
            "http://",
            "https://",
            "rtsp://",
            "http:///path",
            "http://?token=1",
            "http://#frag",
            "http:// example.org/live",
            "http://:8080/live",
            "http://@example.org/live",
            "http://user@/live",
            "http://user:pass@:8080/live",
            "rtsp://user@/live",
            "https://user@[]/live",
            "http://[]/live",
            "http://[:]/live",
            "http://[::1]evil.com/live",
            "https://[2001:db8::1]foo:80/live",
            "http://[::1]:notaport/live",
            "http://example.com:notaport/live",
            "http://example.com:99999/live",
            "http://example.com:0/live",
            "http://example.com:/live",
        }
        for _, bad in ipairs(hostless) do
            assert_.nil_(Station.stream_url(bad), "stream_url should reject " .. bad)
            assert_.nil_(Station.from_api(record{ url_resolved = bad, url = bad }),
                "from_api should drop " .. bad)
            assert_.nil_(Station.deserialize({ url = bad }),
                "deserialize should reject " .. bad)
            local fallback = Station.from_api(record{ url_resolved = bad })
            assert_.equal("http://example.org/original", fallback.url,
                "from_api should fall back to url from " .. bad)
        end
        assert_.equal("https://[::1]:8080/live", Station.stream_url("https://[::1]:8080/live"))
    end)

    it("splits and trims tags into a list", function()
        assert_.deep_equal({ "jazz", "smooth jazz", "blues" }, Station.from_api(record()).tags)
        assert_.deep_equal({}, Station.from_api(record{ tags = "" }).tags)
    end)

    it("carries the flags that decide playability", function()
        assert_.equal(true, Station.from_api(record()).working)
        assert_.equal(false, Station.from_api(record{ lastcheckok = 0 }).working)
        assert_.equal(true, Station.from_api(record{ hls = 1 }).is_hls)
    end)

    it("normalizes empty stationuuid to nil like deserialize", function()
        assert_.nil_(Station.from_api(record{ stationuuid = "" }).uuid)
        assert_.nil_(Station.from_api(record{ stationuuid = 123 }).uuid)
    end)

    it("normalizes negative, non-finite, and fractional numeric fields like deserialize", function()
        for _, bad in ipairs({ -64, 0 / 0, "nan", math.huge, -math.huge, "inf", "1e999", "abc" }) do
            local station = Station.from_api(record{
                bitrate = bad,
                votes = bad,
                clickcount = bad,
            })
            assert_.equal(0, station.bitrate, "bitrate for " .. tostring(bad))
            assert_.equal(0, station.votes, "votes for " .. tostring(bad))
            assert_.equal(0, station.clickcount, "clickcount for " .. tostring(bad))
            assert_.equal("US \194\183 MP3 \194\183 jazz, smooth jazz, blues", station:describe())
        end
        local frac = Station.from_api(record{ bitrate = 128.9, votes = 10.7, clickcount = "5.8" })
        assert_.equal(128, frac.bitrate)
        assert_.equal(10, frac.votes)
        assert_.equal(5, frac.clickcount)
        assert_.contains(frac:describe(), "MP3 128k")
    end)
end)

describe("Station:describe", function()
    it("summarises country, codec and the leading tags", function()
        local text = Station.from_api(record()):describe()
        assert_.contains(text, "US")
        assert_.contains(text, "MP3 128k")
        assert_.contains(text, "jazz")
    end)

    it("omits what the directory does not know", function()
        local text = Station.from_api(record{ countrycode = "", codec = "", tags = "" }):describe()
        assert_.equal("", text)
    end)
end)

describe("Station round-tripping", function()
    it("survives serialize/deserialize so favourites need no API call", function()
        local original = Station.from_api(record())
        local restored = Station.deserialize(original:serialize())
        assert_.equal(original.url, restored.url)
        assert_.equal(original.name, restored.name)
        assert_.deep_equal(original.tags, restored.tags)
        assert_.contains(restored:describe(), "MP3 128k")
    end)

    it("rejects junk rather than producing a station that cannot play", function()
        assert_.nil_(Station.deserialize({}))
        assert_.nil_(Station.deserialize("nope"))
    end)
end)

describe("Station:to_item", function()
    it("produces a koaudio item tagged as a live stream", function()
        local item = Station.from_api(record()):to_item()
        assert_.equal("stream", item.kind)
        assert_.equal("http://example.org/resolved", item.url)
        assert_.equal("uuid-1", item.station_uuid)
    end)
end)

describe("Station with malformed fields", function()
    it("describes a record whose text fields are the wrong type", function()
        local station = Station.from_api(record{
            countrycode = true, codec = {}, tags = 5, name = {},
        })
        local ok, text = pcall(station.describe, station)
        assert_.truthy(ok, "describe must not raise: " .. tostring(text))
        assert_.equal("(unnamed station)", station.name)
    end)

    it("describes a saved station whose fields were tampered with", function()
        local station = Station.deserialize{
            url = "http://x/", countrycode = 1, codec = false, bitrate = "128",
            tags = { "jazz", {}, true, "blues" },
        }
        local ok, text = pcall(station.describe, station)
        assert_.truthy(ok, "describe must not raise: " .. tostring(text))
        assert_.contains(text, "jazz, blues")
    end)

    it("trims tags in linear time", function()
        local spaces = string.rep(" ", 40000)
        local started = os.clock()
        local station = Station.from_api(record{ tags = "a" .. spaces .. "b , c" .. spaces })
        assert_.truthy(os.clock() - started < 0.1, "trim took too long")
        assert_.equal("a" .. spaces .. "b", station.tags[1])
        assert_.equal("c", station.tags[2])
    end)
end)
