-- The mpv backend's request headers (`item.headers`), for a server that wants
-- a sign-in: they reach mpv through a 0600 `--include=` file that is deleted
-- once mpv has read it, and never through its command line, which any user on
-- the machine can read with `ps`.

local Mpv = require("koaudio.backends.mpv")
local Util = require("koaudio.util")

local SECRET = "s3cr3t-token-" .. tostring(os.time())
local HEADERS = { Authorization = "Bearer " .. SECRET }

local function scratch_dir()
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. Util.shell_escape(dir))
    return dir
end

local function mode_of(path)
    -- GNU stat, else BSD stat (macOS).
    local pipe = io.popen("stat -c %a " .. Util.shell_escape(path) .. " 2>/dev/null || stat -f %Lp "
        .. Util.shell_escape(path) .. " 2>/dev/null")
    local mode = pipe:read("*a"):gsub("%s", "")
    pipe:close()
    return mode
end

local function exists(path)
    local handle = io.open(path, "rb")
    if handle then handle:close() end
    return handle ~= nil
end

local function sleep(seconds)
    os.execute("sleep " .. tostring(seconds))
end

--- Runs `body(spawns)` with the mpv spawn faked: every `sh -c` command is
-- recorded in `spawns`, with the include file's text and mode as they were at
-- that moment, and nothing starts. `started` decides whether the fake writes a
-- pid file, i.e. whether play() sees a successful start. Other commands (the
-- private write's `umask 077`, kill) run for real.
local function fake_spawn(backend, started, body)
    local real_execute = os.execute
    local spawns = {}
    os.execute = function(command)
        if not command:find("^sh %-c ") then return real_execute(command) end
        local record = { command = command }
        local include = backend.headers_path
        if command:find("--include=", 1, true) and exists(include) then
            record.include = { text = Util.read_file(include), mode = mode_of(include) }
        end
        spawns[#spawns + 1] = record
        if started then
            local handle = io.open(backend.pid_path, "w")
            handle:write("4242424\n")
            handle:close()
        end
        return 0
    end
    local ok, err = pcall(body, spawns)
    os.execute = real_execute
    if not ok then error(err, 0) end
    return spawns
end

describe("mpv: request headers", function()
    it("declares the capability", function()
        assert_.truthy(Mpv.capabilities.headers)
    end)

    it("passes them in a 0600 include file, never on the command line", function()
        local dir = scratch_dir()
        local backend = Mpv.new{ runtime_dir = dir }
        local spawns = fake_spawn(backend, true, function()
            assert_.truthy(backend:play({ url = "https://abs.example/api/items/1/file", kind = "file",
                headers = HEADERS }, {}))
        end)
        local spawn = spawns[1]
        assert_.falsy(spawn.command:find(SECRET, 1, true), "the header value is on mpv's command line")
        assert_.falsy(spawn.command:find("Bearer", 1, true))
        assert_.falsy(spawn.command:find("Authorization", 1, true))
        assert_.falsy(spawn.command:find("http-header-fields", 1, true))
        assert_.contains(spawn.command, "--include=")
        assert_.truthy(spawn.include, "no include file when mpv started")
        assert_.contains(spawn.command, backend.headers_path)
        local fields = "Authorization: Bearer " .. SECRET
        -- %N% quotes the value byte for byte, so nothing in it is config syntax.
        assert_.equal("http-header-fields=%" .. #fields .. "%" .. fields .. "\n", spawn.include.text)
        assert_.equal("600", spawn.include.mode)
        -- Still there: mpv may not have read its options yet.
        assert_.truthy(exists(backend.headers_path), "deleted before mpv could read it")
        backend.pid = nil
        os.execute("rm -rf " .. Util.shell_escape(dir))
    end)

    it("sends several, sorted, in one option", function()
        assert_.equal("Authorization: Bearer x,X-Device: kobo",
            Mpv.header_fields({ ["X-Device"] = "kobo", Authorization = "Bearer x" }))
    end)

    it("deletes the include file when the start fails", function()
        local dir = scratch_dir()
        local backend = Mpv.new{ runtime_dir = dir }
        local spawns = fake_spawn(backend, false, function()
            local ok, err = backend:play({ url = "https://abs.example/a", kind = "file", headers = HEADERS }, {})
            assert_.falsy(ok)
            assert_.contains(err, "failed to start mpv")
        end)
        assert_.truthy(spawns[1].include, "no include file when mpv was spawned")
        assert_.falsy(exists(backend.headers_path), "a failed start left the headers file")
        os.execute("rm -rf " .. Util.shell_escape(dir))
    end)

    it("deletes the include file once mpv reports in, when it exits, and at stop", function()
        local dir = scratch_dir()
        local backend = Mpv.new{ runtime_dir = dir }
        local real_alive = Util.pid_alive
        local alive = true
        Util.pid_alive = function() return alive end
        local ok, err = pcall(function()
            fake_spawn(backend, true, function()
                assert_.truthy(backend:play({ url = "https://abs.example/a", kind = "file", headers = HEADERS }, {}))
            end)
            assert_.nil_(backend:poll(), "nothing to report yet")
            assert_.truthy(exists(backend.headers_path), "deleted before mpv reported in")
            -- The control script writes a status only after mpv has read its
            -- options, so the first status means the file has done its job.
            assert_.truthy(Util.write_file_atomic(backend.status_path, "state=buffering\n"))
            assert_.truthy(backend:poll())
            assert_.falsy(exists(backend.headers_path), "kept after mpv reported in")

            -- A player that dies before it reports in.
            fake_spawn(backend, true, function()
                assert_.truthy(backend:play({ url = "https://abs.example/a", kind = "file", headers = HEADERS }, {}))
            end)
            assert_.truthy(exists(backend.headers_path))
            alive = false
            assert_.equal("error", backend:poll().state)
            assert_.falsy(exists(backend.headers_path), "kept after mpv exited")

            -- Stopped before it reports in.
            alive = true
            fake_spawn(backend, true, function()
                assert_.truthy(backend:play({ url = "https://abs.example/a", kind = "file", headers = HEADERS }, {}))
                assert_.truthy(exists(backend.headers_path))
                backend:stop()
            end)
            assert_.falsy(exists(backend.headers_path), "kept after stop")
        end)
        Util.pid_alive = real_alive
        backend.pid = nil
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("refuses a header that could break out of the option, writing nothing", function()
        local dir = scratch_dir()
        local backend = Mpv.new{ runtime_dir = dir }
        local spawns = fake_spawn(backend, true, function()
            for _, headers in ipairs({
                { Authorization = "a,b" }, { Authorization = "a\nb" }, { Authorization = "a\rb" },
                { ["Bad Name"] = "x" }, { ["X:Y"] = "x" }, { Authorization = 5 },
            }) do
                local ok, err = backend:play({ url = "https://abs.example/a", headers = headers }, {})
                assert_.falsy(ok)
                assert_.contains(err, "unsafe")
            end
        end)
        assert_.len(0, spawns, "mpv was started with an unsafe header")
        assert_.falsy(exists(backend.headers_path))
        os.execute("rm -rf " .. Util.shell_escape(dir))
    end)

    it("adds no include file for an item without headers", function()
        local dir = scratch_dir()
        local backend = Mpv.new{ runtime_dir = dir }
        local spawns = fake_spawn(backend, true, function()
            assert_.truthy(backend:play({ url = "https://radio.example/s", kind = "stream" }, {}))
            backend.pid = nil
            assert_.truthy(backend:play({ url = "https://radio.example/s", kind = "stream", headers = {} }, {}))
            backend.pid = nil
        end)
        for _, spawn in ipairs(spawns) do
            assert_.falsy(spawn.command:find("--include=", 1, true))
        end
        assert_.falsy(exists(backend.headers_path))
        os.execute("rm -rf " .. Util.shell_escape(dir))
    end)
end)

describe("mpv: command framing", function()
    it("rejects invalid verbs and control characters in command arguments without advancing seq", function()
        local dir = scratch_dir()
        local backend = Mpv.new{ runtime_dir = dir }
        backend.pid = 1
        for _, bad in ipairs({
            { "loadfile", "http://x\n999 volume 100" },
            { "loadfile", "http://x\r999 stop" },
            { "loadfile", "http://x\0hidden" },
            { "loadfile", "http://x\tbar" },
            { "pause\n999 stop" },
            { "bad verb" },
            { "" },
            { nil },
        }) do
            local ok = backend:send(bad[1], bad[2])
            assert_.falsy(ok)
        end
        assert_.equal(0, backend.seq)
        assert_.equal("", Util.read_file(backend.command_path) or "")
        assert_.truthy(backend:pause())
        assert_.equal(1, backend.seq)
        assert_.equal("1 pause \n", Util.read_file(backend.command_path))
        os.execute("rm -rf " .. Util.shell_escape(dir))
    end)

    it("ignores overflowing command sequence numbers in mpv_control.lua without latching last_seq", function()
        local dir = scratch_dir()
        local ok, err = pcall(function()
            local status_path = dir .. "/mpv.status"
            local command_path = dir .. "/mpv.command"
            local env_vars = {
                KOAUDIO_STATUS = status_path,
                KOAUDIO_COMMAND = command_path,
                KOAUDIO_KIND = "stream",
            }
            local timers = {}
            local applied_volumes = {}
            local props = { volume = 70, pause = false, ["core-idle"] = false }
            local fake_mp = {
                get_property_native = function() return {} end,
                get_property_bool = function(name) return props[name] == true end,
                get_property_number = function(name) return props[name] end,
                get_property = function() return "" end,
                set_property_bool = function(name, val) props[name] = val end,
                set_property_number = function(name, val)
                    props[name] = val
                    if name == "volume" then applied_volumes[#applied_volumes + 1] = val end
                end,
                commandv = function() end,
                observe_property = function() end,
                register_event = function() end,
                add_periodic_timer = function(interval, fn) timers[#timers + 1] = { interval = interval, fn = fn } end,
            }
            local fake_os = setmetatable({
                getenv = function(name) return env_vars[name] end,
            }, { __index = os })
            local sandbox = setmetatable({ mp = fake_mp, os = fake_os }, { __index = _G })
            local chunk = assert(loadfile("shoutkit.koplugin/koaudio/backends/mpv_control.lua"))
            setfenv(chunk, sandbox)
            chunk()

            local poll_commands
            for _, t in ipairs(timers) do
                if t.interval == 0.25 then poll_commands = t.fn end
            end
            assert_.truthy(poll_commands, "expected 0.25s command polling timer")

            local f = assert(io.open(command_path, "w"))
            f:write("99999999999999999999 volume 10\n")
            f:write(string.rep("9", 400), " volume 20\n")
            f:write("000000000001 volume 33\n")
            f:close()

            poll_commands()

            local status = Util.parse_status(Util.read_file(status_path))
            assert_.equal("1", status and status.seq)
            assert_.equal("33", status and status.volume)
            assert_.deep_equal({ 33 }, applied_volumes)
        end)
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)
end)

-- A real mpv against a local listener that records the request and never
-- answers, so nothing plays. Checks the header arrives, and that neither
-- /proc/<pid>/cmdline nor `ps` shows it: the same argv checks
-- podcast.koplugin's emulator smoke makes against a real Audiobookshelf.
local LISTENER = [[
import os, socket, sys, time
server = socket.socket()
server.bind(("127.0.0.1", 0))
server.listen(1)
server.settimeout(20)
with open(sys.argv[1] + ".tmp", "w") as f:
    f.write(str(server.getsockname()[1]))
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
conn, _ = server.accept()
conn.settimeout(20)
data = b""
while b"\r\n\r\n" not in data:
    chunk = conn.recv(4096)
    if not chunk:
        break
    data += chunk
with open(sys.argv[2] + ".tmp", "wb") as f:
    f.write(data)
os.rename(sys.argv[2] + ".tmp", sys.argv[2])
time.sleep(20)
]]

describe("mpv: request headers, with a real mpv", function()
    it("sends the header, keeps it out of argv and ps, and drops the file once mpv reports in", function()
        if not (Util.has_command("mpv") and Util.has_command("python3") and exists("/proc/self/cmdline")) then
            io.write("(skipped: needs mpv, python3 and /proc) ")
            return
        end
        local dir = scratch_dir()
        local script, port_file, request_file = dir .. "/listener.py", dir .. "/port", dir .. "/request"
        local listener_pid_file = dir .. "/listener.pid"
        local handle = assert(io.open(script, "w"))
        handle:write(LISTENER)
        handle:close()
        os.execute("sh -c " .. Util.shell_escape(string.format("python3 -I %s %s %s >/dev/null 2>&1 & echo $! >%s",
            Util.shell_escape(script), Util.shell_escape(port_file), Util.shell_escape(request_file),
            Util.shell_escape(listener_pid_file))))
        local listener_pid = tonumber((Util.read_file(listener_pid_file) or ""):match("%d+"))

        local backend = Mpv.new{ runtime_dir = dir }
        local ok, err = pcall(function()
            local port
            for _ = 1, 100 do
                port = tonumber(Util.read_file(port_file) or "")
                if port then break end
                sleep(0.1)
            end
            assert_.truthy(port, "the listener did not start")

            assert_.truthy(backend:play({ url = "http://127.0.0.1:" .. port .. "/episode.mp3", kind = "file",
                headers = HEADERS }, { volume = 0 }))
            assert_.equal("600", mode_of(backend.headers_path))

            local cmdline_handle = assert(io.open("/proc/" .. tostring(backend.pid) .. "/cmdline", "rb"))
            local cmdline = cmdline_handle:read("*a"):gsub("%z", " ")
            cmdline_handle:close()
            assert_.contains(cmdline, "--include=", "not mpv's command line: " .. cmdline)
            assert_.falsy(cmdline:find(SECRET, 1, true), "the header value is in /proc/<pid>/cmdline")
            assert_.falsy(cmdline:find("Bearer", 1, true))

            local pipe = io.popen("ps -ww -eo args 2>/dev/null")
            local listing = pipe and pipe:read("*a") or ""
            if pipe then pipe:close() end
            assert_.contains(listing, backend.headers_path, "ps does not list mpv")
            assert_.falsy(listing:find(SECRET, 1, true), "the header value shows in ps")

            local request
            for _ = 1, 150 do
                backend:poll()
                request = Util.read_file(request_file)
                if request and not exists(backend.headers_path) then break end
                sleep(0.1)
            end
            assert_.truthy(request, "mpv never connected")
            assert_.contains(request, "GET /episode.mp3")
            assert_.contains(request:lower(), ("authorization: bearer " .. SECRET):lower(),
                "the header did not reach the server")
            assert_.truthy(backend:is_running(), "mpv exited")
            assert_.falsy(exists(backend.headers_path), "the headers file outlived mpv reporting in")
            local log = Util.read_file(backend.log_path) or ""
            assert_.falsy(log:find(SECRET, 1, true), "the header value is in mpv's log")
        end)
        backend:stop()
        if listener_pid then os.execute("kill " .. listener_pid .. " 2>/dev/null") end
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)
end)
