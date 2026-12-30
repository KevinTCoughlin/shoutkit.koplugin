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
                "http:///path",
                "http://?token=1",
                "http://#frag",
                "http://:8080/live",
                "http://@example.org/live",
                "http://user@/live",
                "http://user:pass@:8080/live",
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

    it("creates the curl response temp file exclusively with mode 0600 and removes it", function()
        local curl = Transport.new("curl", { user_agent = "test/1.0" })
        local real_popen = io.popen
        local body_file, mode, existed_before_curl
        io.popen = function(cmd)
            body_file = cmd:match("%-o '([^']+)'")
            if body_file then
                local f = io.open(body_file, "r")
                existed_before_curl = (f ~= nil)
                if f then f:close() end
                local p = real_popen("stat -c %a '" .. body_file .. "' 2>/dev/null || stat -f %Lp '"
                    .. body_file .. "' 2>/dev/null")
                if p then
                    mode = p:read("*a"):gsub("%s", "")
                    p:close()
                end
            end
            return nil
        end
        local ok, err = pcall(function()
            local body, get_err = curl:get("https://example.com/stream.pls")
            assert_.nil_(body)
            assert_.equal("cannot spawn curl", get_err)
            assert_.truthy(body_file, "expected -o temp file path in curl command")
            assert_.truthy(existed_before_curl, "temp file must be created exclusively before curl runs")
            assert_.equal("600", mode, "temp file must be mode 0600")
            local leftover = io.open(body_file, "r")
            if leftover then leftover:close() end
            assert_.nil_(leftover, "temp file must be removed on failure")
        end)
        io.popen = real_popen
        if not ok then error(err, 0) end
    end)

    it("uses SHOUTKIT_RUNTIME_DIR and does not reuse predictable temp paths across processes", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/shoutkit-transport-spec-" .. tostring(os.time())
        os.execute("mkdir -p '" .. dir .. "'")
        local script = [[
            package.path = "shoutkit.koplugin/?.lua;shoutkit.koplugin/?/init.lua;" .. package.path
            local Transport = require("directory.transport")
            local curl = Transport.new("curl", { user_agent = "test/1.0" })
            io.popen = function(cmd)
                print(cmd:match("%-o '([^']+)'") or "")
                return nil
            end
            curl:get("https://example.com/stream.pls")
        ]]
        local min_idx = 0
        while arg and arg[min_idx - 1] do min_idx = min_idx - 1 end
        local lua_bin = (arg and arg[min_idx]) or "luajit"
        local function capture()
            local p = assert(io.popen("SHOUTKIT_RUNTIME_DIR='" .. dir .. "' '" .. lua_bin .. "' -e '"
                .. script:gsub("'", "'\\''") .. "'"))
            local out = p:read("*a"):gsub("%s+$", "")
            p:close()
            return out
        end
        local ok, err = pcall(function()
            local first = capture()
            local second = capture()
            assert_.equal(1, first:find(dir .. "/", 1, true), "temp file should live in SHOUTKIT_RUNTIME_DIR")
            assert_.truthy(first ~= second, "separate processes must not pick the same temp path")
        end)
        os.execute("rm -rf '" .. dir .. "'")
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
                "http:///path",
                "http://?token=1",
                "http://#frag",
                "http://:8080/live",
                "http://@example.org/live",
                "http://user@/live",
                "http://user:pass@:8080/live",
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

    it("rejects control chars and whitespace in URLs in both transports", function()
        local bad_urls = {
            "https://example.com/a\r\nInjected: 1",
            "https://example.com/a\nb",
            "https://example.com/a\0b",
            "https://example.com/a b",
            "http://example.com/\tfoo",
        }
        local curl = Transport.new("curl", { user_agent = "test/1.0" })
        local real_popen = io.popen
        local called = false
        io.popen = function()
            called = true
            return nil
        end
        local ok, err = pcall(function()
            for _, url in ipairs(bad_urls) do
                local body, get_err = curl:get(url)
                assert_.nil_(body)
                assert_.equal("unsupported protocol", get_err)
            end
            assert_.falsy(called, "curl must not be spawned for URLs with control chars or whitespace")
        end)
        io.popen = real_popen
        if not ok then error(err, 0) end

        local saved_loaded, saved_preload = {}, {}
        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            saved_loaded[name] = package.loaded[name]
            saved_preload[name] = package.preload[name]
            package.loaded[name] = nil
        end
        local requested = false
        package.preload["ltn12"] = function()
            return { sink = { table = function() return function() return 1 end end } }
        end
        package.preload["socketutil"] = function()
            return { set_timeout = function() end, reset_timeout = function() end }
        end
        package.preload["ssl.https"] = function()
            return { request = function() requested = true; return 1, 200 end }
        end
        package.preload["socket.http"] = function()
            return { request = function() requested = true; return 1, 200 end }
        end
        local ko_ok, ko_err = pcall(function()
            local client = Transport.new("koreader", { user_agent = "test/1.0" })
            for _, url in ipairs(bad_urls) do
                local body, get_err = client:get(url)
                assert_.nil_(body)
                assert_.equal("unsupported protocol", get_err)
            end
            assert_.falsy(requested, "koreader transport must not request URLs with control chars or whitespace")
        end)
        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            package.loaded[name] = saved_loaded[name]
            package.preload[name] = saved_preload[name]
        end
        if not ko_ok then error(ko_err, 0) end
    end)

    it("rejects unsafe or non-finite timeouts and invalid headers without spawning curl", function()
        local curl = Transport.new("curl", { user_agent = "test/1.0" })
        local real_popen = io.popen
        local called = false
        io.popen = function()
            called = true
            return nil
        end
        local ok, err = pcall(function()
            for _, bad_timeout in ipairs({ "10; echo pwned", "inf", "nan", 0, -5, 0 / 0, math.huge, {} }) do
                local body, get_err = curl:get("https://example.com/stream.pls", { timeout = bad_timeout })
                assert_.nil_(body)
                assert_.equal("invalid timeout", get_err)
            end
            for _, bad_headers in ipairs({
                { ["X-Test\r\nInjected"] = "1" },
                { ["X-Test"] = "ok\r\nInjected: 1" },
                { ["X-Test"] = "ok\0nul" },
                { [""] = "1" },
                { ["Bad Name"] = "1" },
            }) do
                local body, get_err = curl:get("https://example.com/stream.pls", { headers = bad_headers })
                assert_.nil_(body)
                assert_.equal("invalid header", get_err)
            end
            assert_.falsy(called, "curl must not be spawned for invalid timeout or header")
        end)
        io.popen = real_popen
        if not ok then error(err, 0) end

        local saved_loaded, saved_preload = {}, {}
        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            saved_loaded[name] = package.loaded[name]
            saved_preload[name] = package.preload[name]
            package.loaded[name] = nil
        end
        local requested = false
        package.preload["ltn12"] = function()
            return { sink = { table = function() return function() return 1 end end } }
        end
        package.preload["socketutil"] = function()
            return { set_timeout = function() end, reset_timeout = function() end }
        end
        package.preload["ssl.https"] = function()
            return { request = function() requested = true; return 1, 200 end }
        end
        package.preload["socket.http"] = function()
            return { request = function() requested = true; return 1, 200 end }
        end
        local ko_ok, ko_err = pcall(function()
            local client = Transport.new("koreader", { user_agent = "test/1.0" })
            local body, get_err = client:get("https://example.com/stream.pls", { timeout = 0 / 0 })
            assert_.nil_(body)
            assert_.equal("invalid timeout", get_err)
            body, get_err = client:get("https://example.com/stream.pls", { headers = { ["X-Test"] = "a\r\nb: c" } })
            assert_.nil_(body)
            assert_.equal("invalid header", get_err)
            assert_.falsy(requested)
        end)
        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            package.loaded[name] = saved_loaded[name]
            package.preload[name] = saved_preload[name]
        end
        if not ko_ok then error(ko_err, 0) end
    end)

    it("rejects control chars and non-string user_agent values in both transports", function()
        local bad_agents = {
            "shoutkit\r\nX-Injected: 1",
            "shoutkit\nX-Injected: 1",
            "shoutkit\rX-Injected: 1",
            "shoutkit\0nul",
            false,
            123,
            {},
        }
        local real_popen = io.popen
        local called = false
        io.popen = function()
            called = true
            return nil
        end
        local ok, err = pcall(function()
            local curl = Transport.new("curl", { user_agent = "test/1.0" })
            for _, ua in ipairs(bad_agents) do
                local body, get_err = curl:get("https://example.com/stream.pls", { user_agent = ua })
                assert_.nil_(body)
                assert_.equal("invalid header", get_err)
                if ua ~= false then
                    local bad_curl = Transport.new("curl", { user_agent = ua })
                    body, get_err = bad_curl:get("https://example.com/stream.pls")
                    assert_.nil_(body)
                    assert_.equal("invalid header", get_err)
                end
            end
            assert_.falsy(called, "curl must not be spawned for invalid user_agent")
        end)
        io.popen = real_popen
        if not ok then error(err, 0) end

        local saved_loaded, saved_preload = {}, {}
        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            saved_loaded[name] = package.loaded[name]
            saved_preload[name] = package.preload[name]
            package.loaded[name] = nil
        end
        local requested = false
        package.preload["ltn12"] = function()
            return { sink = { table = function() return function() return 1 end end } }
        end
        package.preload["socketutil"] = function()
            return { set_timeout = function() end, reset_timeout = function() end }
        end
        package.preload["ssl.https"] = function()
            return { request = function() requested = true; return 1, 200 end }
        end
        package.preload["socket.http"] = function()
            return { request = function() requested = true; return 1, 200 end }
        end
        local ko_ok, ko_err = pcall(function()
            local client = Transport.new("koreader", { user_agent = "test/1.0" })
            for _, ua in ipairs(bad_agents) do
                local body, get_err = client:get("https://example.com/stream.pls", { user_agent = ua })
                assert_.nil_(body)
                assert_.equal("invalid header", get_err)
                if ua ~= false then
                    local bad_client = Transport.new("koreader", { user_agent = ua })
                    body, get_err = bad_client:get("https://example.com/stream.pls")
                    assert_.nil_(body)
                    assert_.equal("invalid header", get_err)
                end
            end
            assert_.falsy(requested, "koreader transport must not send invalid user_agent")
        end)
        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            package.loaded[name] = saved_loaded[name]
            package.preload[name] = saved_preload[name]
        end
        if not ko_ok then error(ko_err, 0) end
    end)

    it("resets socketutil timeout and returns an error when client.request raises", function()
        local saved_loaded, saved_preload = {}, {}
        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            saved_loaded[name] = package.loaded[name]
            saved_preload[name] = package.preload[name]
            package.loaded[name] = nil
        end
        local set_calls, reset_calls = 0, 0
        package.preload["ltn12"] = function()
            return { sink = { table = function() return function() return 1 end end } }
        end
        package.preload["socketutil"] = function()
            return {
                set_timeout = function() set_calls = set_calls + 1 end,
                reset_timeout = function() reset_calls = reset_calls + 1 end,
            }
        end
        package.preload["ssl.https"] = function()
            return {
                request = function() error("socket failure") end,
            }
        end
        package.preload["socket.http"] = function()
            return {
                request = function() error("socket failure") end,
            }
        end
        local ok, err = pcall(function()
            local client = Transport.new("koreader", { user_agent = "test/1.0" })
            local body, get_err, code = client:get("https://example.com/stream.pls", { timeout = 7 })
            assert_.nil_(body)
            assert_.contains(get_err, "socket failure")
            assert_.nil_(code)
            assert_.equal(1, set_calls)
            assert_.equal(1, reset_calls, "socketutil:reset_timeout() must run even if client.request raises")
        end)
        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            package.loaded[name] = saved_loaded[name]
            package.preload[name] = saved_preload[name]
        end
        if not ok then error(err, 0) end
    end)

    it("follows cross-scheme and relative redirects with redirect=false and validates targets", function()
        local saved_loaded, saved_preload = {}, {}
        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            saved_loaded[name] = package.loaded[name]
            saved_preload[name] = package.preload[name]
            package.loaded[name] = nil
        end

        local routes, calls, resets = {}, {}, 0
        package.preload["ltn12"] = function()
            return {
                sink = {
                    table = function(t)
                        return function(chunk)
                            if chunk then t[#t + 1] = chunk end
                            return 1
                        end
                    end,
                },
            }
        end
        package.preload["socketutil"] = function()
            return {
                set_timeout = function() end,
                reset_timeout = function() resets = resets + 1 end,
            }
        end
        local function make_client(scheme)
            return {
                request = function(req)
                    calls[#calls + 1] = { client = scheme, url = req.url, redirect = req.redirect }
                    local res = routes[req.url]
                    if not res then return nil, "unrouted: " .. req.url end
                    if res.body and req.sink then req.sink(res.body) end
                    return 1, res.code, res.headers
                end,
            }
        end
        package.preload["socket.http"] = function() return make_client("http") end
        package.preload["ssl.https"] = function() return make_client("https") end

        local ok, err = pcall(function()
            local client = Transport.new("koreader", { user_agent = "test/1.0" })

            -- http -> https -> relative path redirect.
            routes = {
                ["http://example.com/dir/start.pls"] = {
                    code = 301, headers = { location = "HTTPS://example.com/dir/mid.pls" },
                },
                ["HTTPS://example.com/dir/mid.pls"] = {
                    code = 302, headers = { location = "final.pls" },
                },
                ["HTTPS://example.com/dir/final.pls"] = {
                    code = 200, body = "ok-body",
                },
            }
            calls, resets = {}, 0
            local body, get_err, code = client:get("http://example.com/dir/start.pls")
            assert_.equal("ok-body", body)
            assert_.nil_(get_err)
            assert_.equal(200, code)
            assert_.len(3, calls)
            assert_.equal("http", calls[1].client)
            assert_.equal(false, calls[1].redirect)
            assert_.equal("https", calls[2].client)
            assert_.equal(false, calls[2].redirect)
            assert_.equal("HTTPS://example.com/dir/final.pls", calls[3].url)
            assert_.equal(1, resets)

            -- Disallowed redirect targets are rejected without requesting them.
            for _, target in ipairs({
                "file:///etc/passwd",
                "ftp://evil.example/a.pls",
                "http://?token=1",
                "http://user@/live",
                "http://user:pass@:8080/live",
                "https://evil.example/\r\nX: 1",
            }) do
                routes = {
                    ["https://example.com/start.pls"] = { code = 302, headers = { location = target } },
                }
                calls, resets = {}, 0
                body, get_err, code = client:get("https://example.com/start.pls")
                assert_.nil_(body, target)
                assert_.equal("unsupported protocol", get_err, target)
                assert_.equal(302, code, target)
                assert_.len(1, calls, "must not follow redirect to " .. target)
                assert_.equal(1, resets, target)
            end

            -- Redirect loops stop at MAX_REDIRECTS (10).
            routes = {
                ["https://example.com/loop"] = { code = 302, headers = { location = "https://example.com/loop" } },
            }
            calls, resets = {}, 0
            body, get_err, code = client:get("https://example.com/loop")
            assert_.nil_(body)
            assert_.equal("too many redirects", get_err)
            assert_.equal(302, code)
            assert_.equal(11, #calls)
            assert_.equal(1, resets)
        end)

        for _, name in ipairs({ "ltn12", "socketutil", "ssl.https", "socket.http" }) do
            package.loaded[name] = saved_loaded[name]
            package.preload[name] = saved_preload[name]
        end
        if not ok then error(err, 0) end
    end)
end)
