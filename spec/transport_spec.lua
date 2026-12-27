local Transport = require("directory.transport")

describe("Transport protocol restrictions", function()
    it("refuses non-HTTP(S) URLs in CurlTransport without invoking curl", function()
        local curl = Transport.new("curl", { user_agent = "test/1.0" })
        local real_popen = io.popen
        local called = false
        io.popen = function()
            called = true
            return nil
        end
        local ok, err = pcall(function()
            for _, url in ipairs({
                "file:///etc/passwd",
                "ftp://example.com/playlist.pls",
                "gopher://example.com/1",
                "rtsp://example.com/stream",
                "http://",
                "-H",
            }) do
                local body, get_err = curl:get(url)
                assert_.nil_(body, "expected nil body for " .. url)
                assert_.equal("unsupported protocol", get_err, url)
            end
            assert_.falsy(called, "curl must not be spawned for disallowed schemes")
        end)
        io.popen = real_popen
        if not ok then error(err, 0) end
    end)

    it("passes --proto and --proto-redir http/https restrictions to curl", function()
        local curl = Transport.new("curl", { user_agent = "test/1.0" })
        local real_popen = io.popen
        local seen_cmd
        io.popen = function(cmd)
            seen_cmd = cmd
            return nil
        end
        local ok, err = pcall(function()
            curl:get("https://example.com/stream.pls")
            assert_.truthy(seen_cmd, "expected curl command")
            assert_.contains(seen_cmd, "--proto '=http,https'")
            assert_.contains(seen_cmd, "--proto-redir '=http,https'")
            assert_.contains(seen_cmd, "-- 'https://example.com/stream.pls'")
        end)
        io.popen = real_popen
        if not ok then error(err, 0) end
    end)

    it("refuses non-HTTP(S) URLs in KoreaderTransport and routes uppercase HTTPS to ssl.https", function()
        local saved_loaded = {}
        local saved_preload = {}
        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            saved_loaded[name] = package.loaded[name]
            saved_preload[name] = package.preload[name]
            package.loaded[name] = nil
        end

        local calls = {}
        package.preload["ltn12"] = function()
            return { sink = { table = function() return function() return 1 end end } }
        end
        package.preload["socketutil"] = function()
            return { set_timeout = function() end, reset_timeout = function() end }
        end
        package.preload["ssl.https"] = function()
            return {
                request = function(req)
                    calls[#calls + 1] = { client = "https", url = req.url }
                    return 1, 200
                end,
            }
        end
        package.preload["socket.http"] = function()
            return {
                request = function(req)
                    calls[#calls + 1] = { client = "http", url = req.url }
                    return 1, 200
                end,
            }
        end

        local ok, err = pcall(function()
            local client = Transport.new("koreader", { user_agent = "test/1.0" })
            for _, url in ipairs({
                "file:///etc/passwd",
                "ftp://example.com/playlist.pls",
                "rtsp://example.com/stream",
                "http://",
            }) do
                local body, get_err = client:get(url)
                assert_.nil_(body, "expected nil body for " .. url)
                assert_.equal("unsupported protocol", get_err, url)
            end
            assert_.len(0, calls)

            local body, get_err, code = client:get("HTTPS://example.com/stream.pls")
            assert_.equal("", body)
            assert_.nil_(get_err)
            assert_.equal(200, code)
            assert_.len(1, calls)
            assert_.equal("https", calls[1].client, "uppercase HTTPS must use ssl.https, not socket.http")
        end)

        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            package.loaded[name] = saved_loaded[name]
            package.preload[name] = saved_preload[name]
        end
        if not ok then error(err, 0) end
    end)
end)
