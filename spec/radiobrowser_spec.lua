local RadioBrowser = require("directory.radiobrowser")

--- Records every URL requested and replays scripted bodies. Matching is by
--- substring so tests can assert on a path without spelling out the mirror.
local function fake_transport(routes)
    return {
        requested = {},
        get = function(self, url)
            self.requested[#self.requested + 1] = url
            for pattern, body in pairs(routes) do
                if url:find(pattern, 1, true) then
                    if body == false then return nil, "simulated failure" end
                    -- { status = n }: the HTTP error the transports report.
                    if type(body) == "table" then
                        return nil, "HTTP " .. body.status, body.status
                    end
                    return body
                end
            end
            return nil, "unrouted: " .. url
        end,
    }
end

local STATION_JSON = [[
[{"stationuuid":"a","name":"Alpha","url":"http://a/","url_resolved":"http://a/r",
  "tags":"jazz","countrycode":"US","codec":"MP3","bitrate":128,"lastcheckok":1,"hls":0},
 {"stationuuid":"b","name":"Broken","url":"","url_resolved":"",
  "tags":"","countrycode":"US","codec":"MP3","bitrate":64,"lastcheckok":0,"hls":0}]
]]

local function client(routes, opts)
    opts = opts or {}
    opts.transport = fake_transport(routes)
    opts.mirrors = opts.mirrors or { "mirror.test" }
    return RadioBrowser.new(opts), opts.transport
end

describe("RadioBrowser:mirrors", function()
    it("deduplicates the v4/v6 rows the discovery endpoint returns", function()
        local directory = RadioBrowser.new{
            transport = fake_transport{
                ["all.api.radio-browser.info"] =
                    '[{"ip":"1.2.3.4","name":"de1.api.radio-browser.info"},' ..
                    '{"ip":"::1","name":"de1.api.radio-browser.info"}]',
            },
        }
        assert_.len(1, directory:mirrors())
    end)

    it("falls back to known hosts when discovery fails", function()
        local directory = RadioBrowser.new{
            transport = fake_transport{ ["all.api"] = false },
        }
        local mirrors = directory:mirrors()
        assert_.truthy(#mirrors > 0)
        assert_.equal("all.api.radio-browser.info", mirrors[1])
    end)

    it("caches, so a browse session does not re-discover on every query", function()
        local directory, transport = client{
            ["/json/stations/search"] = STATION_JSON,
        }
        directory:search{}
        directory:search{}
        for _, url in ipairs(transport.requested) do
            assert_.falsy(url:find("all.api", 1, true), "should not rediscover mirrors")
        end
    end)
end)

describe("RadioBrowser:request", function()
    it("tries the next mirror when one fails", function()
        local directory, transport = client({
            ["down.test"] = false,
            ["up.test"] = STATION_JSON,
        }, { mirrors = { "down.test", "up.test" } })
        assert_.truthy(directory:search{})
        assert_.len(2, transport.requested)
    end)

    it("treats malformed JSON as a bad mirror, not a bad request", function()
        local directory, transport = client({
            ["first.test"] = "<html>502</html>",
            ["second.test"] = STATION_JSON,
        }, { mirrors = { "first.test", "second.test" } })
        assert_.len(1, directory:search{})
        assert_.len(2, transport.requested)
    end)

    it("reports every mirror's reason when all of them fail", function()
        local directory = client({ ["mirror.test"] = false })
        local stations, err = directory:search{}
        assert_.nil_(stations)
        assert_.contains(err, "all mirrors failed")
        assert_.contains(err, "mirror.test")
    end)

    it("builds a deterministic, sorted, percent-encoded query", function()
        local directory, transport = client{ ["/json/stations/search"] = STATION_JSON }
        directory:search{ name = "smooth jazz", countrycode = "US", limit = 5 }
        local url = transport.requested[1]
        assert_.contains(url, "countrycode=US")
        assert_.contains(url, "name=smooth%20jazz")
        assert_.contains(url, "hidebroken=true")
        -- Sorted: countrycode before hidebroken before limit before name.
        assert_.truthy(url:find("countrycode") < url:find("hidebroken"))
        assert_.truthy(url:find("limit") < url:find("name="))
    end)
end)

describe("RadioBrowser:search", function()
    it("drops directory rows with no playable URL", function()
        local directory = client{ ["/json/stations/search"] = STATION_JSON }
        local stations = directory:search{}
        assert_.len(1, stations)
        assert_.equal("Alpha", stations[1].name)
        assert_.equal("http://a/r", stations[1].url)
    end)

    it("defaults to most-clicked first", function()
        local directory, transport = client{ ["/json/stations/search"] = STATION_JSON }
        directory:search{}
        assert_.contains(transport.requested[1], "order=clickcount")
        assert_.contains(transport.requested[1], "reverse=true")
    end)

    it("rejects an unsupported sort instead of letting the API 400", function()
        local directory, transport = client{ ["/json/stations/search"] = STATION_JSON }
        local stations, err = directory:search{ order = "bogus" }
        assert_.nil_(stations)
        assert_.contains(err, "unsupported order")
        assert_.len(0, transport.requested)
    end)

    it("passes the facets through under the API's own parameter names", function()
        local directory, transport = client{ ["/json/stations/search"] = STATION_JSON }
        directory:search{ tag_list = { "jazz", "blues" }, bitrate_min = 128, codec = "MP3" }
        local url = transport.requested[1]
        assert_.contains(url, "tagList=jazz%2Cblues")
        assert_.contains(url, "bitrateMin=128")
        assert_.contains(url, "codec=MP3")
    end)

    it("can include broken stations when asked", function()
        local directory, transport = client{ ["/json/stations/search"] = STATION_JSON }
        directory:search{ include_broken = true }
        assert_.contains(transport.requested[1], "hidebroken=false")
    end)
end)

describe("RadioBrowser:click", function()
    it("reports the play and returns the URL the directory prefers", function()
        local directory, transport = client{
            ["/json/url/"] = '{"ok":true,"url":"http://preferred/"}',
        }
        assert_.equal("http://preferred/", directory:click("uuid-1"))
        assert_.contains(transport.requested[1], "/json/url/uuid-1")
    end)

    it("stays silent on failure -- a click must never block playback", function()
        local directory = client{ ["mirror.test"] = false }
        assert_.nil_(directory:click("uuid-1"))
        assert_.nil_(directory:click(nil))
    end)

    it("rejects non-stream, option-shaped, or control-char URLs returned by a mirror", function()
        for _, bad in ipairs({
            "file:///etc/passwd",
            "--log-file=/tmp/pwn",
            "http://preferred/\n99 stop",
            "javascript:alert(1)",
        }) do
            local escaped = bad:gsub("\n", "\\n")
            local directory = client{
                ["/json/url/"] = '{"ok":true,"url":"' .. escaped .. '"}',
            }
            assert_.nil_(directory:click("uuid-1"), "must reject: " .. escaped)
        end
    end)
end)

describe("RadioBrowser:tags and :countries", function()
    it("normalises the tag vocabulary", function()
        local directory = client{
            ["/json/tags"] = '[{"name":"jazz","stationcount":"120"},{"name":"","stationcount":"1"}]',
        }
        local tags = directory:tags()
        assert_.len(1, tags)
        assert_.equal("jazz", tags[1].name)
        assert_.equal(120, tags[1].count)
    end)

    it("normalises countries with their ISO code", function()
        local directory = client{
            ["/json/countries"] = '[{"name":"Germany","iso_3166_1":"DE","stationcount":"900"}]',
        }
        local countries = directory:countries()
        assert_.equal("DE", countries[1].code)
        assert_.equal(900, countries[1].count)
    end)
end)

describe("RadioBrowser with an unexpected response shape", function()
    it("fails tags and countries cleanly when the body is not a list", function()
        local directory = client{ ["/json/tags"] = "42", ["/json/countries"] = '"x"' }
        local ok, tags, err = pcall(directory.tags, directory)
        assert_.truthy(ok, "tags must not raise: " .. tostring(tags))
        assert_.nil_(tags)
        assert_.truthy(err)
        local countries
        ok, countries, err = pcall(directory.countries, directory)
        assert_.truthy(ok, "countries must not raise: " .. tostring(countries))
        assert_.nil_(countries)
        assert_.truthy(err)
    end)

    it("skips malformed tag and country rows", function()
        local directory = client{
            ["/json/tags"] = '[1, null, {"name":5}, {"name":"jazz","stationcount":3}]',
            ["/json/countries"] = '["x", {"name":{}}, {"name":"Peru","iso_3166_1":7}]',
        }
        local tags = directory:tags()
        assert_.len(1, tags)
        assert_.equal("jazz", tags[1].name)
        local countries = directory:countries()
        assert_.len(1, countries)
        assert_.nil_(countries[1].code)
    end)

    it("normalizes non-finite, negative and fractional stationcount values in tags and countries", function()
        local directory = client{
            ["/json/tags"] = '[' ..
                '{"name":"a","stationcount":"nan"},' ..
                '{"name":"b","stationcount":"inf"},' ..
                '{"name":"c","stationcount":"-inf"},' ..
                '{"name":"d","stationcount":-5},' ..
                '{"name":"e","stationcount":"12.9"},' ..
                '{"name":"f","stationcount":"bad"}' ..
                ']',
            ["/json/countries"] = '[' ..
                '{"name":"A","stationcount":"nan"},' ..
                '{"name":"B","stationcount":"inf"},' ..
                '{"name":"C","stationcount":"-inf"},' ..
                '{"name":"D","stationcount":-3},' ..
                '{"name":"E","stationcount":"7.8"},' ..
                '{"name":"F","stationcount":{}}' ..
                ']',
        }
        local tags = directory:tags()
        assert_.len(6, tags)
        assert_.equal(0, tags[1].count)
        assert_.equal(0, tags[2].count)
        assert_.equal(0, tags[3].count)
        assert_.equal(0, tags[4].count)
        assert_.equal(12, tags[5].count)
        assert_.equal(0, tags[6].count)

        local countries = directory:countries()
        assert_.len(6, countries)
        assert_.equal(0, countries[1].count)
        assert_.equal(0, countries[2].count)
        assert_.equal(0, countries[3].count)
        assert_.equal(0, countries[4].count)
        assert_.equal(7, countries[5].count)
        assert_.equal(0, countries[6].count)
    end)

    it("reports a vote failure rather than indexing a number", function()
        local directory = client{ ["/json/vote/"] = "1" }
        local ok, voted, err = pcall(directory.vote, directory, "abc")
        assert_.truthy(ok, "vote must not raise: " .. tostring(voted))
        assert_.falsy(voted)
        assert_.truthy(err)
    end)

    it("ignores mirror rows whose name is not a string", function()
        local directory = RadioBrowser.new{
            transport = fake_transport{
                ["all.api.radio-browser.info"] =
                    '[{"name":5},{"name":{}},{"name":"de1.api.radio-browser.info"}]',
                ["/json/stations/search"] = STATION_JSON,
            },
        }
        local ok, mirrors = pcall(directory.mirrors, directory)
        assert_.truthy(ok, "mirrors must not raise: " .. tostring(mirrors))
        assert_.len(1, mirrors)
        local found = pcall(directory.search, directory, {})
        assert_.truthy(found)
    end)

    it("ignores mirror rows whose name is not a valid hostname", function()
        local directory = RadioBrowser.new{
            transport = fake_transport{
                ["all.api.radio-browser.info"] =
                    '[{"name":"evil.example/steal?x=#"},' ..
                    '{"name":"user@evil.example"},' ..
                    '{"name":"evil.example:8443"},' ..
                    '{"name":"bad host\\r\\n"},' ..
                    '{"name":"-bad.example"},' ..
                    '{"name":"bad..example"},' ..
                    '{"name":"de1.api.radio-browser.info"}]',
                ["/json/stations/search"] = STATION_JSON,
            },
        }
        local mirrors = directory:mirrors()
        assert_.len(1, mirrors)
        assert_.equal("de1.api.radio-browser.info", mirrors[1])

        local all_bad = RadioBrowser.new{
            transport = fake_transport{
                ["all.api.radio-browser.info"] = '[{"name":"evil.example/steal?x=#"}]',
            },
        }
        assert_.equal("all.api.radio-browser.info", all_bad:mirrors()[1])
    end)
end)

describe("RadioBrowser:vote", function()
    it("votes, and says so", function()
        local directory, transport = client{
            ["/json/vote/"] = '{"ok":true,"message":"voted for station successfully"}',
        }
        local ok, message = directory:vote("uuid-1")
        assert_.truthy(ok)
        assert_.equal("voted for station successfully", message)
        assert_.contains(transport.requested[1], "/json/vote/uuid-1")
    end)

    it("recognises the directory's ten-minute refusal", function()
        local directory = client{
            ["/json/vote/"] = '{"ok":false,"message":"you are voting for the same station too often"}',
        }
        local ok, message, reason = directory:vote("uuid-1")
        assert_.falsy(ok)
        assert_.equal("already_voted", reason)
        assert_.contains(message, "too often")
    end)

    it("does not take a rate limit to the next mirror", function()
        local directory, transport = client({
            ["first.test"] = { status = 429 },
            ["second.test"] = '{"ok":true}',
        }, { mirrors = { "first.test", "second.test" } })
        local ok, _message, reason = directory:vote("uuid-1")
        assert_.falsy(ok)
        assert_.equal("rate_limited", reason)
        assert_.len(1, transport.requested)
    end)

    it("still fails over on other HTTP errors", function()
        local directory, transport = client({
            ["first.test"] = { status = 503 },
            ["second.test"] = '{"ok":true}',
        }, { mirrors = { "first.test", "second.test" } })
        assert_.truthy(directory:vote("uuid-1"))
        assert_.len(2, transport.requested)
    end)

    it("tells a network failure from a refusal", function()
        local directory = client{ ["mirror.test"] = false }
        local ok, _message, reason = directory:vote("uuid-1")
        assert_.falsy(ok)
        assert_.equal("network", reason)
    end)

    it("passes any other refusal through", function()
        local directory = client{ ["/json/vote/"] = '{"ok":false,"message":"station not found"}' }
        local ok, message, reason = directory:vote("uuid-1")
        assert_.falsy(ok)
        assert_.equal("rejected", reason)
        assert_.equal("station not found", message)
        directory = client{ ["/json/vote/"] = '{"ok":false,"message":7}' }
        ok, message, reason = directory:vote("uuid-1")
        assert_.equal("rejected", reason)
        assert_.equal("vote rejected", message)
    end)

    it("does not call the API without a UUID", function()
        local directory, transport = client{ ["/json/vote/"] = '{"ok":true}' }
        for _, uuid in ipairs({ "", 5, {} }) do
            local ok, _message, reason = directory:vote(uuid)
            assert_.falsy(ok)
            assert_.equal("invalid", reason)
        end
        local ok = directory:vote(nil)
        assert_.falsy(ok)
        assert_.len(0, transport.requested)
    end)
end)

describe("Votes", function()
    local Votes = require("directory.votes")

    local function scripted(...)
        local replies = { ... }
        return {
            calls = 0,
            vote = function(self)
                self.calls = self.calls + 1
                return unpack(replies[math.min(self.calls, #replies)])
            end,
        }
    end

    local function votes_at(clock)
        return Votes.new{ clock = function() return clock.now end }
    end

    local STATION = { uuid = "uuid-1", name = "Jazz FM" }

    it("remembers a vote for the directory's ten minutes", function()
        local clock = { now = 0 }
        local votes = votes_at(clock)
        local directory = scripted({ true, "voted" })
        local ok, message = votes:vote(directory, STATION)
        assert_.truthy(ok)
        assert_.equal("Voted for Jazz FM.", message)
        assert_.truthy(votes:recently_voted("uuid-1"))

        ok, message = votes:vote(directory, STATION)
        assert_.falsy(ok)
        assert_.contains(message, "already voted")
        assert_.equal(1, directory.calls, "a vote the directory would refuse is not sent")

        clock.now = Votes.COOLDOWN
        assert_.falsy(votes:recently_voted("uuid-1"))
        assert_.truthy(votes:vote(directory, STATION))
        assert_.equal(2, directory.calls)
    end)

    it("takes the directory's word that a vote was already cast", function()
        local votes = votes_at{ now = 0 }
        local ok, message = votes:vote(scripted({ false, "too often", "already_voted" }), STATION)
        assert_.falsy(ok)
        assert_.contains(message, "already voted for Jazz FM")
        assert_.truthy(votes:recently_voted("uuid-1"))
    end)

    it("lets a rate-limited or failed vote be tried again", function()
        local votes = votes_at{ now = 0 }
        local ok, message = votes:vote(scripted({ false, "HTTP 429", "rate_limited" }), STATION)
        assert_.falsy(ok)
        assert_.contains(message, "busy")
        assert_.falsy(votes:recently_voted("uuid-1"))
        ok, message = votes:vote(scripted({ false, "timeout", "network" }), STATION)
        assert_.falsy(ok)
        assert_.contains(message, "Could not reach")
        assert_.falsy(votes:recently_voted("uuid-1"))
    end)

    it("explains a refusal in the directory's own words", function()
        local votes = votes_at{ now = 0 }
        local _ok, message = votes:vote(scripted({ false, "station not found", "rejected" }), STATION)
        assert_.contains(message, "station not found")
    end)

    it("does not try to vote for a station that is not from the directory", function()
        local votes = votes_at{ now = 0 }
        local directory = scripted({ true })
        local ok = votes:vote(directory, { name = "Local", url = "http://x/" })
        assert_.falsy(ok)
        assert_.falsy(votes:vote(directory, nil))
        assert_.equal(0, directory.calls)
    end)
end)
