--[[--
A URL that starts with "-" must reach mpv, curl and wget as a URL, never as an
option. Shell quoting is not enough: each of them reads any argument that
starts with "-" as an option. A station whose URL was `--log-file=<path>` had
mpv overwrite that file with its log, and wget and curl take options that read
and write files too.

Each case builds the real command line, then runs it with a fake mpv, curl or
wget first on PATH that writes down the arguments it was given.
]]

local Mpv = require("koaudio.backends.mpv")
local Station = require("directory.station")
local Transport = require("directory.transport")
local Util = require("koaudio.util")

local HOSTILE = {
    "--log-file=/tmp/clobbered",
    "--script=/tmp/evil.lua",
    "-o/tmp/owned",
    "--execute=output_document=/tmp/owned",
    "-K/etc/passwd",
}

local function scratch_dir()
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. Util.shell_escape(dir))
    return dir
end

local function sleep(seconds)
    os.execute("sleep " .. tostring(seconds))
end

--- A directory holding a fake for each of `names`, each writing its
-- arguments, one per line, to `<dir>/<name>.args`. `linger` keeps the fake
-- running for a few seconds afterwards, as a stream fetcher would.
local function fakes(names, linger)
    local dir = scratch_dir()
    for _, name in ipairs(names) do
        local path = dir .. "/" .. name
        local f = assert(io.open(path, "w"))
        f:write("#!/bin/sh\n",
            "printf '%s\\n' \"$@\" > ", Util.shell_escape(path .. ".args.tmp"), "\n",
            "mv ", Util.shell_escape(path .. ".args.tmp"), " ", Util.shell_escape(path .. ".args"), "\n",
            linger and "sleep 5\n" or "")
        f:close()
        os.execute("chmod +x " .. Util.shell_escape(path))
    end
    return dir
end

--- The arguments a fake was called with, waiting up to five seconds for them.
local function args_of(dir, name)
    for _ = 1, 50 do
        local text = Util.read_file(dir .. "/" .. name .. ".args")
        if text then
            local args = {}
            for line in text:gmatch("([^\n]*)\n") do args[#args + 1] = line end
            return args
        end
        sleep(0.1)
    end
    error(name .. " was never run")
end

--- Asserts that `url` is in `args` only after a "--" that ends the options.
local function assert_positional(args, url, who)
    local seen_end = false
    for _, arg in ipairs(args) do
        if arg == "--" then seen_end = true end
        if arg == url then
            assert_.truthy(seen_end, who .. " was given " .. url .. " where it reads options")
            return
        end
    end
    error(who .. " was not given the URL " .. url)
end

--- Runs `body` with os.execute and io.popen recording, not running, the
-- command lines they are handed. Returns the recorded lines.
local function capture(body)
    local real_execute, real_popen = os.execute, io.popen
    local commands = {}
    os.execute = function(command)
        if command:find("^sh %-c ") then
            commands[#commands + 1] = command
            return 0
        end
        return real_execute(command)
    end
    io.popen = function(command, mode)
        commands[#commands + 1] = command
        return real_popen("echo 200", mode)
    end
    local ok, err = pcall(body)
    os.execute, io.popen = real_execute, real_popen
    if not ok then error(err, 0) end
    return commands
end

local function run_with_path(dir, command)
    return os.execute("PATH=" .. Util.shell_escape(dir) .. ":\"$PATH\"; export PATH; " .. command)
end

describe("mpv: a URL that looks like an option", function()
    for _, url in ipairs(HOSTILE) do
        it("passes " .. url .. " after --", function()
            local dir = fakes({ "mpv" })
            local backend = Mpv.new{ runtime_dir = dir }
            local commands = capture(function()
                backend:play({ url = url, kind = "stream" }, {})
            end)
            assert_.len(1, commands)
            run_with_path(dir, commands[1])
            assert_positional(args_of(dir, "mpv"), url, "mpv")
            os.execute("rm -rf " .. Util.shell_escape(dir))
        end)
    end

    it("reads ICY titles that are not UTF-8 as Windows-1252", function()
        local dir = fakes({ "mpv" })
        local backend = Mpv.new{ runtime_dir = dir }
        local commands = capture(function()
            backend:play({ url = "http://s/x", kind = "stream" }, {})
        end)
        run_with_path(dir, commands[1])
        local found = false
        for _, arg in ipairs(args_of(dir, "mpv")) do
            if arg == "--metadata-codepage=cp1252" then found = true end
        end
        assert_.truthy(found, "no --metadata-codepage=cp1252")
        os.execute("rm -rf " .. Util.shell_escape(dir))
    end)
end)

describe("Directory transport: a URL that looks like an option", function()
    for _, url in ipairs(HOSTILE) do
        it("rejects " .. url .. " before invoking curl", function()
            local body, err
            local commands = capture(function()
                body, err = Transport.new("curl"):get(url)
            end)
            assert_.nil_(body)
            assert_.equal("unsupported protocol", err)
            assert_.len(0, commands)
        end)
    end

    it("passes a valid HTTP URL to curl after --", function()
        local url = "https://example.com/playlist.pls"
        local dir = fakes({ "curl" })
        local commands = capture(function()
            Transport.new("curl"):get(url)
        end)
        assert_.len(1, commands)
        run_with_path(dir, commands[1])
        assert_positional(args_of(dir, "curl"), url, "curl")
        os.execute("rm -rf " .. Util.shell_escape(dir))
    end)
end)

describe("GStreamer control script: a URL that looks like an option", function()
    local SCRIPT = (debug.getinfo(Mpv.new, "S").source:match("@?(.*/)") or "./") .. "gst_control.sh"

    for _, fetch in ipairs({ "wget", "curl" }) do
        it("passes it to " .. fetch .. " after --", function()
            local url = HOSTILE[2]
            local dir = fakes({ fetch, "gst-launch-1.0" }, true)
            local base = dir .. "/koaudio-gst"
            local env = table.concat({
                "KOAUDIO_STATUS=" .. Util.shell_escape(base .. ".status"),
                "KOAUDIO_COMMAND=" .. Util.shell_escape(base .. ".command"),
                "KOAUDIO_LOG=" .. Util.shell_escape(base .. ".log"),
                "KOAUDIO_URL=" .. Util.shell_escape(url),
                "KOAUDIO_KIND=stream",
                "KOAUDIO_SINK=fakesink",
                "KOAUDIO_FETCH=" .. fetch,
            }, " ")
            run_with_path(dir, env .. " sh " .. Util.shell_escape(SCRIPT)
                .. " >/dev/null 2>&1 & echo $! > " .. Util.shell_escape(base .. ".pid"))
            local ok, err = pcall(function()
                assert_positional(args_of(dir, fetch), url, fetch)
            end)
            -- Ask the script to stop, and then make sure.
            local f = io.open(base .. ".command", "a")
            if f then f:write("1 stop\n") f:close() end
            sleep(1.5)
            local pid = tonumber((Util.read_file(base .. ".pid") or ""):match("%d+"))
            if pid then os.execute("kill " .. pid .. " 2>/dev/null") end
            os.execute("pkill -f " .. Util.shell_escape(dir) .. " 2>/dev/null")
            os.execute("rm -rf " .. Util.shell_escape(dir))
            if not ok then error(err, 0) end
        end)
    end
end)

describe("Station URLs", function()
    local function api(url) return Station.from_api{ name = "x", url = url } end

    it("refuses anything but http, https and rtsp", function()
        for _, url in ipairs(HOSTILE) do
            assert_.nil_(api(url), url)
            assert_.nil_(Station.deserialize{ url = url }, url)
        end
        for _, url in ipairs({ "file:///etc/passwd", "javascript:alert(1)", "ftp://h/x.mp3",
            "data:audio/mpeg;base64,AA", "/local/file.mp3", "http:/one-slash", "://x" }) do
            assert_.nil_(api(url), url)
            assert_.nil_(Station.deserialize{ url = url }, url)
        end
    end)

    it("refuses a URL with a control character, which would split a command line", function()
        assert_.nil_(api("http://s/x\n2 loadfile --script=/tmp/evil.lua"))
        assert_.nil_(api("http://s/x\0y"))
        assert_.nil_(Station.deserialize{ url = "http://s/x\r\nstate=error" })
    end)

    it("keeps http, https and rtsp in any case, trimmed", function()
        assert_.equal("http://s/a", api("http://s/a").url)
        assert_.equal("HTTPS://s/a", api("HTTPS://s/a").url)
        assert_.equal("rtsp://s/a", api("rtsp://s/a").url)
        assert_.equal("http://s/a b", api("http://s/a b").url, "an inner space is the server's business")
        assert_.equal("http://s/a", api("  http://s/a \t").url)
    end)

    it("falls back to url when url_resolved is not a stream URL", function()
        local station = Station.from_api{ name = "x", url_resolved = "-oowned", url = "http://s/ok" }
        assert_.equal("http://s/ok", station.url)
    end)
end)
