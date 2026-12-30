local Playlist = require("playlist")

--- A transport whose responses are scripted per URL.
local function fake_transport(responses)
    return {
        requested = {},
        get = function(self, url)
            self.requested[#self.requested + 1] = url
            local body = responses[url]
            if not body then return nil, "no such URL" end
            return body
        end,
    }
end

describe("Playlist.classify", function()
    it("recognises playlist extensions", function()
        assert_.equal("pls", Playlist.classify("http://x/s.pls"))
        assert_.equal("m3u", Playlist.classify("http://x/s.m3u"))
        assert_.nil_(Playlist.classify("http://x/stream"))
    end)

    it("ignores the query string when reading the extension", function()
        assert_.equal("m3u", Playlist.classify("http://x/s.m3u?token=1"))
        assert_.equal("pls", Playlist.classify("http://x/s.pls#frag"))
    end)

    it("classifies .m3u8 as HLS, not as M3U", function()
        assert_.equal("hls", Playlist.classify("http://x/s.m3u8"))
    end)

    it("lets content-type override a misleading URL", function()
        assert_.equal("pls", Playlist.classify("http://x/stream", "audio/x-scpls; charset=utf-8"))
    end)

    it("compares content types case-insensitively", function()
        assert_.equal("hls", Playlist.classify("http://x/live", "Application/VND.Apple.MpegURL"))
        assert_.equal(
            Playlist.classify("http://x/live", "application/x-mpegurl"),
            Playlist.classify("http://x/live", "application/x-mpegURL"))
    end)
end)

describe("Playlist.needs_resolution", function()
    it("unwraps PLS and M3U", function()
        assert_.truthy(Playlist.needs_resolution("http://x/s.pls"))
        assert_.truthy(Playlist.needs_resolution("http://x/s.m3u"))
    end)

    it("never unwraps HLS -- doing so yields one segment, not a stream", function()
        assert_.falsy(Playlist.needs_resolution("http://x/s.m3u8"))
        assert_.falsy(Playlist.needs_resolution("http://x/s.m3u", nil, true))
    end)

    it("leaves a direct stream alone", function()
        assert_.falsy(Playlist.needs_resolution("http://x/stream"))
    end)
end)

describe("Playlist.parse", function()
    it("reads PLS entries in FileN order, not file order", function()
        local urls = Playlist.parse(table.concat({
            "[playlist]",
            "NumberOfEntries=2",
            "File2=http://example.org/second",
            "Title2=Second",
            "File1=http://example.org/first",
        }, "\r\n"), "pls")
        assert_.len(2, urls)
        assert_.equal("http://example.org/first", urls[1])
        assert_.equal("http://example.org/second", urls[2])
    end)

    it("skips M3U directives and comments", function()
        local urls = Playlist.parse(table.concat({
            "#EXTM3U",
            "#EXTINF:-1,Some Station",
            "http://example.org/stream",
            "",
        }, "\n"), "m3u")
        assert_.len(1, urls)
        assert_.equal("http://example.org/stream", urls[1])
    end)

    it("drops relative entries instead of guessing a base URL", function()
        assert_.len(0, Playlist.parse("stream.mp3\n../other.mp3\n", "m3u"))
    end)

    it("sniffs the format when the kind is unknown", function()
        assert_.len(1, Playlist.parse("[playlist]\nFile1=http://example.org/a\n"))
        assert_.len(1, Playlist.parse("\r\n; comment\r\n[PLAYLIST]\r\nFile1=http://example.org/a\r\n"))
    end)

    it("does not misclassify an M3U mentioning [playlist] as PLS when sniffing", function()
        local extm3u = table.concat({
            "#EXTM3U",
            "#EXTINF:-1,Best [playlist] Radio",
            "http://example.org/live",
        }, "\n")
        assert_.equal("http://example.org/live", Playlist.parse(extm3u)[1])
        assert_.equal("http://example.org/live", Playlist.parse("# [playlist]\nhttp://example.org/live\n")[1])
        assert_.equal("http://example.org/live?tag=[playlist]",
            Playlist.parse("http://example.org/live?tag=[playlist]\n")[1])
    end)

    it("does not lose the first entry to a UTF-8 byte-order mark", function()
        local urls = Playlist.parse("\239\187\191http://example.org/live\n", "m3u")
        assert_.len(1, urls)
        assert_.equal("http://example.org/live", urls[1])
        urls = Playlist.parse("\239\187\191[playlist]\nFile1=http://example.org/a\n")
        assert_.len(1, urls)
    end)

    it("trims entries in linear time", function()
        local spaces = string.rep(" ", 40000)
        local started = os.clock()
        Playlist.parse("http://a" .. spaces .. "b\n", "m3u")
        Playlist.parse("File1=http://a" .. spaces .. "b\n", "pls")
        assert_.truthy(os.clock() - started < 0.1, "trim took too long")
        assert_.equal("http://a", Playlist.parse("http://a" .. spaces .. "\n", "m3u")[1])
    end)

    it("returns an empty list for junk rather than raising", function()
        assert_.len(0, Playlist.parse("", "pls"))
        assert_.len(0, Playlist.parse(nil, "pls"))
    end)

    it("anchors PLS FileN entries to line starts and ignores comments", function()
        local urls = Playlist.parse(table.concat({
            "[playlist]",
            "; File1=http://commented.example/wrong",
            "Title1=Profile1=http://spoofed.example/wrong",
            "File1=http://real.example/live.mp3",
        }, "\r\n"), "pls")
        assert_.len(1, urls)
        assert_.equal("http://real.example/live.mp3", urls[1])
    end)

    it("matches uppercase PLS headers, FileN keys, and stream schemes", function()
        local urls = Playlist.parse(table.concat({
            "[PLAYLIST]",
            "FILE2=HTTPS://example.org/second",
            "FILE1=HTTP://example.org/first",
        }, "\n"))
        assert_.len(2, urls)
        assert_.equal("HTTP://example.org/first", urls[1])
        assert_.equal("HTTPS://example.org/second", urls[2])
        assert_.equal("RTSP://example.org/live", Playlist.parse("RTSP://example.org/live\n", "m3u")[1])
    end)

    it("rejects playlist URLs containing control characters", function()
        assert_.len(0, Playlist.parse("http://example.org/live\0bad\nhttp://example.org/x\27[31m\n", "m3u"))
        assert_.len(0, Playlist.parse("[playlist]\nFile1=http://example.org/a\tb\n", "pls"))
    end)
end)

describe("Playlist.resolve", function()
    it("returns a direct URL untouched and makes no request", function()
        local transport = fake_transport{}
        assert_.equal("http://x/stream", (Playlist.resolve("http://x/stream", transport)))
        assert_.len(0, transport.requested)
    end)

    it("unwraps a PLS to its first stream", function()
        local transport = fake_transport{
            ["http://x/s.pls"] = "[playlist]\nFile1=http://example.org/live\n",
        }
        assert_.equal("http://example.org/live", (Playlist.resolve("http://x/s.pls", transport)))
    end)

    it("follows one nested playlist hop", function()
        local transport = fake_transport{
            ["http://x/a.pls"] = "[playlist]\nFile1=http://x/b.m3u\n",
            ["http://x/b.m3u"] = "http://example.org/live\n",
        }
        assert_.equal("http://example.org/live", (Playlist.resolve("http://x/a.pls", transport)))
    end)

    it("stops rather than looping on a self-referencing playlist", function()
        local transport = fake_transport{
            ["http://x/loop.pls"] = "[playlist]\nFile1=http://x/loop.pls\n",
        }
        local url = Playlist.resolve("http://x/loop.pls", transport)
        assert_.equal("http://x/loop.pls", url)
        assert_.truthy(#transport.requested <= 3, "should not fetch unboundedly")
    end)

    it("falls back to the original URL when the fetch fails", function()
        local url, err = Playlist.resolve("http://x/missing.pls", fake_transport{})
        assert_.equal("http://x/missing.pls", url)
        assert_.truthy(err)
    end)

    it("hands back an HLS manifest served as M3U rather than its first segment", function()
        local manifest = table.concat({
            "#EXTM3U",
            "#EXT-X-TARGETDURATION:6",
            "#EXTINF:6,",
            "http://cdn.example/seg1.aac",
        }, "\n")
        local transport = fake_transport{
            ["http://x/live.m3u"] = manifest,
            ["http://x/live"] = manifest,
        }
        assert_.equal("http://x/live.m3u", (Playlist.resolve("http://x/live.m3u", transport)))
        assert_.equal("http://x/live", (Playlist.resolve("http://x/live", transport, {
            content_type = "application/x-mpegURL",
        })))
    end)

    it("never fetches an HLS manifest", function()
        local transport = fake_transport{}
        assert_.equal("http://x/s.m3u8", (Playlist.resolve("http://x/s.m3u8", transport)))
        assert_.len(0, transport.requested)
    end)
end)
