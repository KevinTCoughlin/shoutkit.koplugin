--[[--
The GStreamer backend's codec sniffer, and the control script around it.

The sniffer is what turns "a station listed as MP3 sends AAC" from silence into
a message. Its verdicts are checked here on frames built from the format specs
(spec/audio_frames.lua). The control script is then run for real -- `sh`, `od`,
`awk`, `dd` -- with stand-ins for `gst-launch-1.0` and `wget` on PATH, so this
needs no GStreamer and no network. `just gst-smoke` repeats the important
cases against a real GStreamer and real encoder output.
]]

local Frames = require("audio_frames")
local Util = require("koaudio.util")

local TMP = os.getenv("TMPDIR") or "/tmp"

describe("Codec sniffer verdicts", function()
    local mp3 = Frames.run(Frames.mpeg, 8)
    local aac = Frames.run(Frames.adts, 8)

    local cases = {
        { "mp3", mp3 },
        { "aac", aac },
        { "mp3", "ID3\3\0\0\0\0\0\20" .. string.rep("\0", 20) .. mp3 },
        { "mp3", mp3:sub(200) },                       -- joined mid-frame
        { "aac", aac:sub(150) },
        { "mp3", Frames.run(Frames.mpeg, 4, { version = 2, layer = 1, bitrate = 4, rate = 1 }) },
        { "mp3", Frames.run(Frames.mpeg, 4, { version = 0, layer = 1, bitrate = 2, rate = 2 }) },
        { "mp3", Frames.run(Frames.mpeg, 4, { layer = 2, bitrate = 11 }) },   -- MP2
        { "mp3", Frames.run(Frames.mpeg, 4, { layer = 3, bitrate = 3 }) },    -- MP1
        { "mp3", Frames.run(Frames.mpeg, 4, { padding = 1 }) },
        { "ogg", "OggS\0\2" .. string.rep("\0", 40) },
        { "flac", "fLaC\0\0\0\34" .. string.rep("\0", 40) },
        { "mp4", "\0\0\0\32ftypM4A " .. string.rep("\0", 40) },
        { "aac", "ADIF" .. string.rep("\0", 40) },
        { "hls", "#EXTM3U\n#EXT-X-VERSION:3\n" },
        { "hls", "\239\187\191#EXTM3U\n" },
        { "empty", "" },
        { "unknown", "<html><body>404</body></html>" },
        { "unknown", string.rep("\0", 5000) },
        -- One ADTS header, or two, is not enough to refuse a station on.
        { "unknown", Frames.adts() },
        { "unknown", Frames.adts() .. Frames.adts() },
        -- A single MPEG header with garbage where the next should be.
        { "unknown", (Frames.mpeg()) .. "\1\2\3\4\5" },
        -- Reserved fields are not headers.
        { "unknown", string.rep("\255\255\255\255", 300) },
    }

    local inputs = {}
    for i, case in ipairs(cases) do inputs[i] = case[2] end
    local verdicts = Frames.classify(inputs, TMP)

    for i, case in ipairs(cases) do
        it("case " .. i .. " is " .. case[1], function()
            assert_.equal(case[1], verdicts[i])
        end)
    end

    it("finds MP3 even when the payload happens to hold an ADTS-looking header", function()
        local tricky = Frames.run(Frames.mpeg, 6, { fill = 0xF1 })
        assert_.equal("mp3", Frames.classify({ tricky }, TMP)[1])
    end)

    it("returns unknown when an input line contains non-numeric tokens", function()
        local awk_script = (debug.getinfo(1, "S").source:match("@?(.*/)") or "./")
            .. "../shoutkit.koplugin/koaudio/backends/gst_sniff.awk"
        local cmd = "printf '79 103 103 83 garbage\\n102 76 97 67 abc\\n' | awk -f "
            .. Util.shell_escape(awk_script)
        local pipe = assert(io.popen(cmd, "r"))
        local out = pipe:read("*a") or ""
        pipe:close()
        assert_.equal("unknown\nunknown\n", out)
    end)
end)

--- A scratch directory per scenario, with stand-ins for gst-launch-1.0 and
-- wget on PATH.
local ROOT = TMP .. "/koaudio-sniff-spec"

local function rig(name)
    local dir = ROOT .. "/" .. name
    os.execute("mkdir -p " .. Util.shell_escape(dir .. "/bin"))
    local function script(file, body)
        local path = dir .. "/bin/" .. file
        local f = assert(io.open(path, "w"))
        f:write("#!/bin/sh\n", body, "\n")
        f:close()
        os.execute("chmod +x " .. Util.shell_escape(path))
    end
    -- Reads what it is fed until end of stream, like a pipeline would.
    script("gst-launch-1.0", "cat > \"$STUB_DIR/gst-input\"")
    -- Serves the fixture, then holds the connection open like a live stream.
    script("wget", "cat \"$STUB_DIR/body\"; sleep \"${STUB_HOLD:-5}\"")
    return dir
end

local CONTROL = (debug.getinfo(1, "S").source:match("@?(.*/)") or "./")
    .. "../shoutkit.koplugin/koaudio/backends/gst_control.sh"

--- Starts the control script in its own scratch directory. Returns a handle
-- for `settle`.
local function start_control(name, body, opts)
    opts = opts or {}
    local dir = rig(name)
    local f = assert(io.open(dir .. "/body", "wb"))
    f:write(body)
    f:close()
    local base = dir .. "/player"
    local cf = assert(io.open(base .. ".command", "w"))
    cf:close()
    local url = opts.url or "http://stub/stream"
    if type(url) == "function" then url = url(dir) end
    os.execute(string.format(
        "PATH=%s:$PATH STUB_DIR=%s STUB_HOLD=%d KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s "
        .. "KOAUDIO_LOG=%s KOAUDIO_URL=%s KOAUDIO_KIND=%s KOAUDIO_SINK=fakesink KOAUDIO_FETCH=wget "
        .. "sh %s >/dev/null 2>&1 & echo $! > %s",
        Util.shell_escape(dir .. "/bin"), Util.shell_escape(dir), opts.hold or 5,
        Util.shell_escape(base .. ".status"), Util.shell_escape(base .. ".command"),
        Util.shell_escape(base .. ".log"), Util.shell_escape(url),
        opts.kind or "stream", Util.shell_escape(CONTROL), Util.shell_escape(base .. ".pid")))
    return {
        dir = dir, base = base, wait = opts.wait or 6,
        pid = tonumber((Util.read_file(base .. ".pid") or ""):match("%d+")),
    }
end

local function read_status(run)
    return Util.parse_status(Util.read_file(run.base .. ".status"))
end

--- Waits until every run's status says something other than opening or
-- buffering (or its `wait` runs out), records that as `run.status`, stops
-- them the way the backend does, and records the last word as `run.final`.
-- All at once, because each stop costs the control script about a second.
local function settle(runs)
    local deadline = 0
    for _, run in pairs(runs) do deadline = math.max(deadline, run.wait * 10) end
    for tick = 1, deadline do
        local pending = false
        for _, run in pairs(runs) do
            if not run.status then
                local status = read_status(run)
                local decided = status and status.state ~= "opening" and status.state ~= "buffering"
                if decided or tick >= run.wait * 10 then run.status = status or {} else pending = true end
            end
        end
        if not pending then break end
        os.execute("sleep 0.1")
    end
    -- Let the pipes drain into the stand-ins before stopping.
    os.execute("sleep 0.3")
    for _, run in pairs(runs) do
        run.status = run.status or read_status(run) or {}
        local f = io.open(run.base .. ".command", "a")
        if f then f:write("1 stop\n") f:close() end
    end
    for _ = 1, 60 do
        local alive = false
        for _, run in pairs(runs) do
            if Util.pid_alive(run.pid) then alive = true end
        end
        if not alive then break end
        os.execute("sleep 0.1")
    end
    for _, run in pairs(runs) do
        if Util.pid_alive(run.pid) then os.execute("kill " .. run.pid .. " 2>/dev/null") end
        run.final = read_status(run) or {}
        run.fed = Util.read_file(run.dir .. "/gst-input") or ""
    end
end

describe("Control script with the sniffer in the pipe", function()
    os.execute("rm -rf " .. Util.shell_escape(ROOT))
    local episode = ROOT .. "/episode.m4a"
    os.execute("mkdir -p " .. Util.shell_escape(ROOT))
    local f = assert(io.open(episode, "wb"))
    f:write("\0\0\0\32ftypM4A " .. string.rep("\0", 4000))
    f:close()

    local runs = {
        mp3 = start_control("mp3", Frames.run(Frames.mpeg, 40)),
        aac = start_control("aac", Frames.run(Frames.adts, 80)),
        file = start_control("file", "", { url = episode, kind = "file" }),
        unknown = start_control("unknown", string.rep("\0", 20000)),
        silent = start_control("silent", "", { wait = 2, hold = 4 }),
        hostile = start_control("hostile", Frames.run(Frames.mpeg, 4), {
            hold = 1, wait = 2,
            url = function(dir)
                return "http://stub/x';touch " .. dir .. "/pwned;'$(touch " .. dir .. "/pwned)"
            end,
        }),
    }
    settle(runs)

    it("plays an MP3 stream and names the codec", function()
        local status = runs.mp3.status
        assert_.equal("playing", status.state)
        assert_.equal("mp3", status.codec)
        assert_.nil_(status.fatal)
        -- Every byte, the sniffed head included, reached the pipeline.
        assert_.equal(40 * 417, #runs.mp3.fed)
    end)

    it("refuses an AAC stream with a reason, instead of playing silence", function()
        local status = runs.aac.status
        assert_.equal("error", status.state)
        assert_.equal("unsupported_codec", status.error_kind)
        assert_.equal("aac", status.codec)
        assert_.equal("1", status.fatal)
        assert_.contains(status.error, "aac")
        assert_.equal("error", runs.aac.final.state)
        -- Nothing reached the decoder.
        assert_.equal("", runs.aac.fed)
    end)

    it("refuses an AAC file before starting a pipeline", function()
        local status = runs.file.status
        assert_.equal("error", status.state)
        assert_.equal("unsupported_codec", status.error_kind)
        assert_.equal("mp4", status.codec)
    end)

    it("lets a stream it cannot identify through to the decoder", function()
        assert_.equal("playing", runs.unknown.status.state)
        assert_.equal("", runs.unknown.status.codec)
    end)

    it("does not call a stream that sends nothing playing", function()
        assert_.equal("buffering", runs.silent.status.state)
    end)

    it("keeps a hostile URL to one argument", function()
        assert_.falsy(io.open(runs.hostile.dir .. "/pwned", "r"), "a command in the URL ran")
    end)

    os.execute("rm -rf " .. Util.shell_escape(ROOT))
end)

describe("Control script pause, resume, seek and log sanitization", function()
    os.execute("rm -rf " .. Util.shell_escape(ROOT))

    local function write_file(path, data)
        local f = assert(io.open(path, "wb"))
        f:write(data)
        f:close()
    end

    local function send_cmd(run, seq, line)
        local f = assert(io.open(run.base .. ".command", "a"))
        f:write(seq, " ", line, "\n")
        f:close()
    end

    local function wait_for(run, predicate, timeout_s)
        local ticks = (timeout_s or 4) * 10
        local last
        for _ = 1, ticks do
            last = read_status(run)
            if last and predicate(last) then return last end
            os.execute("sleep 0.1")
        end
        return last or {}
    end

    local function stop_run(run, seq)
        send_cmd(run, seq or 99, "stop")
        for _ = 1, 50 do
            if not Util.pid_alive(run.pid) then break end
            os.execute("sleep 0.1")
        end
        if Util.pid_alive(run.pid) then os.execute("kill " .. run.pid .. " 2>/dev/null") end
    end

    it("keeps a resumed stream in buffering until the sniffer sees bytes", function()
        local dir = rig("resume-silent")
        write_file(dir .. "/body", Frames.run(Frames.mpeg, 40))
        -- First fetch sends MP3; second fetch (after resume) sends nothing and holds.
        local wget_path = dir .. "/bin/wget"
        write_file(wget_path, "#!/bin/sh\n"
            .. "if [ -f \"$STUB_DIR/second\" ]; then sleep 6; exit 0; fi\n"
            .. "touch \"$STUB_DIR/second\"\n"
            .. "cat \"$STUB_DIR/body\"\n"
            .. "sleep 6\n")
        os.execute("chmod +x " .. Util.shell_escape(wget_path))

        local base = dir .. "/player"
        write_file(base .. ".command", "")
        os.execute(string.format(
            "PATH=%s:$PATH STUB_DIR=%s KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s "
            .. "KOAUDIO_LOG=%s KOAUDIO_URL=http://stub/stream KOAUDIO_KIND=stream "
            .. "KOAUDIO_SINK=fakesink KOAUDIO_FETCH=wget sh %s >/dev/null 2>&1 & echo $! > %s",
            Util.shell_escape(dir .. "/bin"), Util.shell_escape(dir),
            Util.shell_escape(base .. ".status"), Util.shell_escape(base .. ".command"),
            Util.shell_escape(base .. ".log"), Util.shell_escape(CONTROL),
            Util.shell_escape(base .. ".pid")))
        local run = { dir = dir, base = base, pid = tonumber((Util.read_file(base .. ".pid") or ""):match("%d+")) }

        local playing = wait_for(run, function(s) return s.state == "playing" end, 5)
        assert_.equal("playing", playing.state)

        send_cmd(run, 1, "pause")
        local paused = wait_for(run, function(s) return s.state == "paused" end, 4)
        assert_.equal("paused", paused.state)

        send_cmd(run, 2, "resume")
        os.execute("sleep 0.8")
        local resumed = read_status(run) or {}
        stop_run(run, 3)

        assert_.equal("buffering", resumed.state)
    end)

    it("seeks a paused file from PAUSED_AT and leaves PAUSED mode so playback resumes", function()
        local dir = rig("seek-paused")
        local mp3 = dir .. "/episode.mp3"
        write_file(mp3, Frames.run(Frames.mpeg, 40))
        -- Stub gst-launch-1.0 stays alive for a file pipeline (filesrc or fdsrc).
        local gst_path = dir .. "/bin/gst-launch-1.0"
        write_file(gst_path, "#!/bin/sh\nsleep 10\n")
        os.execute("chmod +x " .. Util.shell_escape(gst_path))

        local base = dir .. "/player"
        write_file(base .. ".command", "")
        os.execute(string.format(
            "PATH=%s:$PATH STUB_DIR=%s KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s "
            .. "KOAUDIO_LOG=%s KOAUDIO_URL=%s KOAUDIO_KIND=file KOAUDIO_START=10 "
            .. "KOAUDIO_BYTE_RATE=4096 KOAUDIO_SINK=fakesink KOAUDIO_FETCH=none "
            .. "sh %s >/dev/null 2>&1 & echo $! > %s",
            Util.shell_escape(dir .. "/bin"), Util.shell_escape(dir),
            Util.shell_escape(base .. ".status"), Util.shell_escape(base .. ".command"),
            Util.shell_escape(base .. ".log"), Util.shell_escape(mp3),
            Util.shell_escape(CONTROL), Util.shell_escape(base .. ".pid")))
        local run = { dir = dir, base = base, pid = tonumber((Util.read_file(base .. ".pid") or ""):match("%d+")) }

        local playing = wait_for(run, function(s) return s.state == "playing" end, 4)
        assert_.equal("playing", playing.state)

        send_cmd(run, 1, "pause")
        local paused = wait_for(run, function(s) return s.state == "paused" end, 4)
        assert_.equal("paused", paused.state)
        local paused_at = tonumber(paused.elapsed)

        -- Let wall clock advance while paused; a seek must base on PAUSED_AT.
        os.execute("sleep 3")
        send_cmd(run, 2, "seek 5")
        local after = wait_for(run, function(s) return s.state == "playing" end, 4)
        stop_run(run, 3)

        assert_.equal("playing", after.state)
        local elapsed = tonumber(after.elapsed)
        assert_.truthy(elapsed >= paused_at + 5 and elapsed <= paused_at + 6,
            "expected elapsed near " .. tostring(paused_at + 5) .. ", got " .. tostring(elapsed))
    end)

    it("sanitizes carriage returns in pipeline error logs so status fields cannot be forged", function()
        local dir = rig("cr-log")
        write_file(dir .. "/body", Frames.run(Frames.mpeg, 4))
        local wget_path = dir .. "/bin/wget"
        write_file(wget_path, "#!/bin/sh\ncat \"$STUB_DIR/body\"\n")
        os.execute("chmod +x " .. Util.shell_escape(wget_path))
        local gst_path = dir .. "/bin/gst-launch-1.0"
        write_file(gst_path, "#!/bin/sh\ncat >/dev/null\nprintf 'pipeline failed\\rstate=playing\\n' >&2\nexit 1\n")
        os.execute("chmod +x " .. Util.shell_escape(gst_path))

        local base = dir .. "/player"
        write_file(base .. ".command", "")
        os.execute(string.format(
            "PATH=%s:$PATH STUB_DIR=%s KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s "
            .. "KOAUDIO_LOG=%s KOAUDIO_URL=http://stub/stream KOAUDIO_KIND=stream "
            .. "KOAUDIO_SINK=fakesink KOAUDIO_FETCH=wget sh %s >/dev/null 2>&1 & echo $! > %s",
            Util.shell_escape(dir .. "/bin"), Util.shell_escape(dir),
            Util.shell_escape(base .. ".status"), Util.shell_escape(base .. ".command"),
            Util.shell_escape(base .. ".log"), Util.shell_escape(CONTROL),
            Util.shell_escape(base .. ".pid")))
        local run = { dir = dir, base = base, pid = tonumber((Util.read_file(base .. ".pid") or ""):match("%d+")) }

        for _ = 1, 50 do
            if not Util.pid_alive(run.pid) then break end
            os.execute("sleep 0.1")
        end
        if Util.pid_alive(run.pid) then stop_run(run, 1) end

        local final = read_status(run) or {}
        assert_.equal("error", final.state)
        assert_.contains(final.error or "", "pipeline failed")
    end)

    it("stops processing queued commands in the same batch after stop", function()
        local dir = rig("stop-breaks-batch")
        local first = dir .. "/first.mp3"
        local second = dir .. "/second.mp3"
        write_file(first, "")
        write_file(second, "")
        local calls = dir .. "/gst-calls"
        local gst_path = dir .. "/bin/gst-launch-1.0"
        write_file(gst_path, "#!/bin/sh\necho \"$*\" >> " .. Util.shell_escape(calls) .. "\nsleep 2\n")
        os.execute("chmod +x " .. Util.shell_escape(gst_path))

        local base = dir .. "/player"
        write_file(base .. ".command", "1 stop\n2 volume 12\n3 loadfile " .. second .. "\n")
        os.execute(string.format(
            "PATH=%s:$PATH STUB_DIR=%s KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s "
            .. "KOAUDIO_LOG=%s KOAUDIO_URL=%s KOAUDIO_KIND=file KOAUDIO_VOLUME=70 "
            .. "KOAUDIO_SINK=fakesink KOAUDIO_FETCH=none sh %s >/dev/null 2>&1",
            Util.shell_escape(dir .. "/bin"), Util.shell_escape(dir),
            Util.shell_escape(base .. ".status"), Util.shell_escape(base .. ".command"),
            Util.shell_escape(base .. ".log"), Util.shell_escape(first),
            Util.shell_escape(CONTROL)))

        local final = Util.parse_status(Util.read_file(base .. ".status")) or {}
        local invoked = Util.read_file(calls) or ""
        assert_.equal("stopped", final.state)
        assert_.equal("1", final.seq)
        assert_.equal("70", final.volume)
        assert_.falsy(invoked:find("second.mp3", 1, true), "loadfile ran after stop: " .. invoked)
    end)

    os.execute("rm -rf " .. Util.shell_escape(ROOT))
end)
