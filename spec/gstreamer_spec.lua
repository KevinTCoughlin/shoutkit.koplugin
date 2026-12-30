--[[--
Tests for the GStreamer backend.

Nothing here needs GStreamer installed: `is_available()` and the sink choice are
exercised through `KOAUDIO_PLATFORM` and `KOAUDIO_SINK`, and everything else is
file protocol and arithmetic. The parts that genuinely need a pipeline are in
`tools/gst-smoke.sh`, which is opt-in because CI has no audio device.
]]

local Frames = require("audio_frames")
local GstBackend = require("koaudio.backends.gstreamer")
local Util = require("koaudio.util")

local HERE = debug.getinfo(1, "S").source:match("@?(.*/)") or "./"
local CONTROL_SCRIPT = HERE .. "../shoutkit.koplugin/koaudio/backends/gst_control.sh"

local TMP = os.getenv("TMPDIR") or "/tmp"

local function scratch_dir()
    local dir = TMP .. "/koaudio-spec"
    os.execute("mkdir -p " .. Util.shell_escape(dir))
    return dir
end

local function backend()
    return GstBackend.new{ runtime_dir = scratch_dir() }
end

--- A file of exactly `bytes` bytes, so byte-rate arithmetic has something real
-- to measure rather than a mock that agrees with whatever we wrote.
local function file_of_size(name, bytes)
    local path = scratch_dir() .. "/" .. name
    local f = assert(io.open(path, "wb"))
    f:write(string.rep("x", bytes))
    f:close()
    return path
end

describe("GStreamer backend capabilities", function()
    it("does not claim live volume control, because gst-launch has no channel", function()
        assert_.falsy(GstBackend.capabilities.volume)
    end)

    it("does not claim metadata: no device here has an ICY source element", function()
        assert_.falsy(GstBackend.capabilities.metadata)
    end)

    it("claims pause and seek", function()
        assert_.truthy(GstBackend.capabilities.pause)
        assert_.truthy(GstBackend.capabilities.seek)
    end)
end)

describe("GStreamer seeking", function()
    it("refuses to seek a live stream", function()
        local b = backend()
        b.pid = 1
        b.item = { url = "http://x/s", kind = "stream" }
        local ok, why = b:seek(30)
        assert_.falsy(ok)
        assert_.equal("cannot seek a live stream", why)
    end)

    it("refuses to seek a file whose duration nobody knows", function()
        local b = backend()
        b.pid = 1
        b.item = { url = "/tmp/x.mp3", kind = "file" }
        b.byte_rate = 0
        local ok, why = b:seek(30)
        assert_.falsy(ok)
        assert_.truthy(why:match("duration"))
    end)

    it("seeks a file when the duration gives it a byte rate", function()
        local b = backend()
        b.pid = 1
        b.item = { url = "/tmp/x.mp3", kind = "file" }
        b.byte_rate = 16000
        os.remove(b.command_path)
        assert_.truthy(b:seek(-30))
        local written = Util.read_file(b.command_path) or ""
        assert_.truthy(written:match("1 seek %-30"))
    end)

    it("rejects non-finite seek offsets and ignores NaN volume", function()
        local b = backend()
        b.pid = 1
        b.item = { url = "/tmp/x.mp3", kind = "file" }
        b.byte_rate = 16000
        b.volume = 55
        os.remove(b.command_path)
        assert_.falsy(b:seek(0 / 0))
        assert_.falsy(b:seek(math.huge))
        assert_.falsy(b:seek(-math.huge))
        assert_.falsy(b:seek_to(0 / 0))
        assert_.falsy(b:seek_to(math.huge))
        assert_.falsy(b:seek_to(-math.huge))
        assert_.equal(55, b.volume)
        b:set_volume(0 / 0)
        assert_.equal(55, b.volume)
        assert_.equal("", Util.read_file(b.command_path) or "")
    end)

    it("clamps seek and seek_to offsets to gst_control.sh 10-digit limit without scientific notation", function()
        local b = backend()
        b.pid = 1
        b.item = { url = "/tmp/x.mp3", kind = "file" }
        b.byte_rate = 16000
        os.remove(b.command_path)
        assert_.truthy(b:seek(1e12))
        assert_.truthy(b:seek(-1e12))
        assert_.truthy(b:seek(1e20))
        assert_.truthy(b:seek_to(1e12))
        assert_.truthy(b:seek_to(-50))
        assert_.truthy(b:seek(-0.0))
        local written = Util.read_file(b.command_path) or ""
        assert_.equal(
            "1 seek 9999999999\n"
            .. "2 seek -9999999999\n"
            .. "3 seek 9999999999\n"
            .. "4 seek_to 9999999999\n"
            .. "5 seek_to 0\n"
            .. "6 seek 0\n",
            written
        )
    end)
end)

describe("GStreamer byte-rate arithmetic", function()
    it("divides the size on disk by the duration the caller knows", function()
        local path = file_of_size("rate.mp3", 160000)
        assert_.equal(16000, GstBackend._byte_rate{ url = path, kind = "file", duration = 10 })
        os.remove(path)
    end)

    it("gives up on a file with no duration, which disables seeking", function()
        local path = file_of_size("norate.mp3", 4096)
        assert_.equal(0, GstBackend._byte_rate{ url = path, kind = "file" })
        os.remove(path)
    end)

    it("gives up on a stream, where byte offsets mean nothing", function()
        assert_.equal(0, GstBackend._byte_rate{ url = "http://x/s", kind = "stream", duration = 60 })
    end)

    it("gives up on a file that is not there", function()
        assert_.equal(0, GstBackend._byte_rate{ url = "/nope/missing.mp3", kind = "file", duration = 60 })
    end)

    it("gives up on non-finite, negative or overflowing durations", function()
        local path = file_of_size("badrate.mp3", 4096)
        assert_.equal(0, GstBackend._byte_rate{ url = path, kind = "file", duration = 0 / 0 })
        assert_.equal(0, GstBackend._byte_rate{ url = path, kind = "file", duration = math.huge })
        assert_.equal(0, GstBackend._byte_rate{ url = path, kind = "file", duration = -math.huge })
        assert_.equal(0, GstBackend._byte_rate{ url = path, kind = "file", duration = -10 })
        assert_.equal(0, GstBackend._byte_rate{ url = path, kind = "file", duration = 1e-308 })
        assert_.equal(0, GstBackend._byte_rate{ url = path, kind = "file", duration = 1e-20 })
        assert_.equal(0, GstBackend._byte_rate{ url = path, kind = "file", duration = 1e-8 })
        os.remove(path)
    end)

    it("refuses to seek when byte_rate is non-finite or exceeds control limit", function()
        local b = backend()
        b.pid = 1
        b.item = { url = "/tmp/x.mp3", kind = "file" }
        os.remove(b.command_path)
        for _, bad in ipairs({ 0 / 0, math.huge, -math.huge, 1e10, 1e23 }) do
            b.byte_rate = bad
            local ok, why = b:seek(10)
            assert_.falsy(ok)
            assert_.truthy(why and why:match("duration"))
            local ok_to, why_to = b:seek_to(10)
            assert_.falsy(ok_to)
            assert_.truthy(why_to and why_to:match("duration"))
        end
        assert_.equal("", Util.read_file(b.command_path) or "")
    end)

    it("clamps oversized item.position to the control script 10-digit limit in play()", function()
        local b = backend()
        b.sink = "fakesink"
        local real_execute = os.execute
        local captured = nil
        os.execute = function(cmd)
            captured = cmd
            local f = io.open(b.pid_path, "w")
            if f then f:write("12345\n") f:close() end
            return 0
        end
        local ok, call_ok, err = pcall(function()
            return b:play({ url = "/tmp/x.mp3", kind = "file", position = 1e25 })
        end)
        os.execute = real_execute
        b.pid = nil
        assert_.truthy(ok, tostring(call_ok))
        assert_.truthy(call_ok, tostring(err))
        assert_.truthy(captured and captured:find("KOAUDIO_START=9999999999", 1, true),
            "expected clamped KOAUDIO_START=9999999999, got: " .. tostring(captured))
    end)
end)

describe("GStreamer command protocol", function()
    it("numbers commands from one and increments", function()
        local b = backend()
        b.pid = 1
        os.remove(b.command_path)
        b:pause()
        b:resume()
        local written = Util.read_file(b.command_path) or ""
        assert_.truthy(written:match("1 pause"))
        assert_.truthy(written:match("2 resume"))
    end)

    it("refuses to queue a command with no player running", function()
        local b = backend()
        local ok, why = b:pause()
        assert_.falsy(ok)
        assert_.equal("no player running", why)
    end)

    it("records a volume change even though it cannot take effect at once", function()
        local b = backend()
        b.pid = 1
        os.remove(b.command_path)
        assert_.truthy(b:set_volume(35))
        assert_.equal(35, b.volume)
        assert_.truthy((Util.read_file(b.command_path) or ""):match("volume 35"))
    end)

    it("clamps a volume outside 0-100", function()
        local b = backend()
        b.pid = 1
        b:set_volume(400)
        assert_.equal(100, b.volume)
    end)

    it("floors fractional volume values for the integer control protocol", function()
        local b = backend()
        b.pid = 1
        os.remove(b.command_path)
        assert_.truthy(b:set_volume(50.7))
        assert_.equal(50, b.volume)
        assert_.equal("1 volume 50\n", Util.read_file(b.command_path))
    end)

    it("rejects invalid verbs and control characters in command arguments without advancing seq", function()
        local b = backend()
        b.pid = 1
        os.remove(b.command_path)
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
            local ok = b:send(bad[1], bad[2])
            assert_.falsy(ok)
        end
        assert_.equal(0, b.seq)
        assert_.equal("", Util.read_file(b.command_path) or "")
        assert_.truthy(b:pause())
        assert_.equal(1, b.seq)
        assert_.equal("1 pause \n", Util.read_file(b.command_path))
    end)
end)

describe("GStreamer polling", function()
    it("reports nothing when no player has been started", function()
        local b = backend()
        assert_.falsy(b:poll())
    end)

    it("calls a player that vanished without a terminal state an error", function()
        local b = backend()
        -- A pid that cannot be alive: we are not running as init.
        b.pid = 999999
        os.remove(b.status_path)
        local status = b:poll()
        assert_.equal("error", status.state)
        assert_.truthy(status.error:match("unexpectedly"))
    end)

    it("believes a terminal state the player did write", function()
        local b = backend()
        b.pid = 999999
        Util.write_file_atomic(b.status_path, "state=stopped\nseq=4\n")
        local status = b:poll()
        assert_.equal("stopped", status.state)
        os.remove(b.status_path)
    end)
end)

describe("GStreamer refusals", function()
    it("refuses an item with no URL", function()
        local ok, why = backend():play{ kind = "stream" }
        assert_.falsy(ok)
        assert_.equal("no URL", why)
    end)

    it("sanitizes non-finite volume and position in play()", function()
        local b = backend()
        b.sink = "fakesink"
        b.volume = 55
        local real_execute, commands = os.execute, {}
        os.execute = function(cmd)
            if cmd:find("^sh %-c ") then
                commands[#commands + 1] = cmd
                local f = io.open(b.pid_path, "w")
                f:write("12345\n")
                f:close()
            end
            return 0
        end
        local ok_play, err = pcall(function()
            assert_.truthy(b:play({ url = "/tmp/ep.mp3", kind = "file", position = math.huge },
                { volume = 0 / 0 }))
            assert_.equal(55, b.volume)
            b.pid = nil
            assert_.truthy(b:play({ url = "/tmp/ep.mp3", kind = "file", position = -15 },
                { volume = math.huge }))
            assert_.equal(55, b.volume)
            b.pid = nil
        end)
        os.execute = real_execute
        assert(ok_play, err)
        assert_.contains(commands[1], "KOAUDIO_VOLUME=55")
        assert_.contains(commands[1], "KOAUDIO_START=0")
        assert_.contains(commands[2], "KOAUDIO_VOLUME=55")
        assert_.contains(commands[2], "KOAUDIO_START=0")
    end)

    it("floors fractional volume in play() so state and KOAUDIO_VOLUME match", function()
        local b = backend()
        b.sink = "fakesink"
        local real_execute, commands = os.execute, {}
        os.execute = function(cmd)
            if cmd:find("^sh %-c ") then
                commands[#commands + 1] = cmd
                local f = io.open(b.pid_path, "w")
                f:write("12345\n")
                f:close()
            end
            return 0
        end
        local ok_play, err = pcall(function()
            assert_.truthy(b:play({ url = "/tmp/ep.mp3", kind = "file" }, { volume = 42.9 }))
            assert_.equal(42, b.volume)
            b.pid = nil
        end)
        os.execute = real_execute
        assert(ok_play, err)
        assert_.contains(commands[1], "KOAUDIO_VOLUME=42")
    end)

    it("ignores a stale pid file when spawning fails", function()
        local b = backend()
        b.sink = "fakesink"
        local pid_file = assert(io.open(b.pid_path, "w"))
        pid_file:write("4242424\n")
        pid_file:close()
        local real_execute = os.execute
        os.execute = function() return 1 end
        local ok_call, ok_play, err = pcall(b.play, b, { url = "/tmp/ep.mp3", kind = "file" })
        os.execute = real_execute
        assert(ok_call, ok_play)
        assert_.falsy(ok_play)
        assert_.contains(err or "", "failed to start")
        assert_.nil_(b.pid)
    end)
end)

describe("GStreamer availability", function()
    it("reports why rather than just false", function()
        local available, why = GstBackend.is_available()
        if not available then
            -- Whatever the host is missing, the reason has to name it, because
            -- this string is what the UI shows a user with no sound.
            assert_.truthy(type(why) == "string" and #why > 0)
        end
    end)
end)

local function write_executable(path, content)
    local f = assert(io.open(path, "wb"))
    f:write(content)
    f:close()
    os.execute("chmod +x " .. Util.shell_escape(path))
end

local function wait_status(status_path, pred, timeout_tenths)
    local last
    for _ = 1, (timeout_tenths or 40) do
        last = Util.parse_status(Util.read_file(status_path))
        if last and pred(last) then return last end
        os.execute("sleep 0.1")
    end
    return last
end

local function wait_exit(pid, timeout_tenths)
    for _ = 1, (timeout_tenths or 40) do
        if not Util.pid_alive(pid) then return true end
        os.execute("sleep 0.1")
    end
    return false
end

local function append_cmd(cmd_path, seq, line)
    local f = assert(io.open(cmd_path, "a"))
    f:write(seq, " ", line, "\n")
    f:close()
end

local function with_control(name, opts, fn)
    local dir = scratch_dir() .. "/ctl-" .. name
    local bin = dir .. "/bin"
    os.execute("rm -rf " .. Util.shell_escape(dir) .. " && mkdir -p " .. Util.shell_escape(bin))

    write_executable(bin .. "/gst-launch-1.0", opts.gst_launch or "#!/bin/sh\nexec sleep 30\n")
    if opts.wget then
        write_executable(bin .. "/wget", opts.wget)
    end
    if opts.curl then
        write_executable(bin .. "/curl", opts.curl)
    end
    if opts.dd then
        write_executable(bin .. "/dd", opts.dd)
    end

    local status_path = dir .. "/ctl.status"
    local cmd_path = dir .. "/ctl.command"
    local log_path = dir .. "/ctl.log"
    local pid_path = dir .. "/ctl.pid"
    assert(io.open(cmd_path, "w")):close()

    local env = {
        "PATH=" .. Util.shell_escape(bin .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin")),
        "KOAUDIO_STATUS=" .. Util.shell_escape(status_path),
        "KOAUDIO_COMMAND=" .. Util.shell_escape(cmd_path),
        "KOAUDIO_LOG=" .. Util.shell_escape(log_path),
        "KOAUDIO_URL=" .. Util.shell_escape(opts.url),
        "KOAUDIO_KIND=" .. Util.shell_escape(opts.kind),
        "KOAUDIO_SINK=" .. Util.shell_escape(opts.sink ~= nil and tostring(opts.sink) or "fakesink"),
        "KOAUDIO_VOLUME=" .. Util.shell_escape(opts.volume ~= nil and tostring(opts.volume) or "70"),
        "KOAUDIO_FETCH=" .. Util.shell_escape(opts.fetch or "none"),
        "KOAUDIO_START=" .. Util.shell_escape(tostring(opts.start or 0)),
        "KOAUDIO_BYTE_RATE=" .. Util.shell_escape(tostring(opts.byte_rate or 0)),
    }
    for k, v in pairs(opts.extra_env or {}) do
        env[#env + 1] = k .. "=" .. Util.shell_escape(v)
    end

    local launch = table.concat(env, " ")
        .. " sh " .. Util.shell_escape(CONTROL_SCRIPT)
        .. " >>" .. Util.shell_escape(log_path) .. " 2>&1 & echo $! >" .. Util.shell_escape(pid_path)
    os.execute("sh -c " .. Util.shell_escape(launch))

    local pid = tonumber((Util.read_file(pid_path) or ""):match("%d+"))
    assert_.truthy(pid)

    local ok, err = pcall(fn, {
        dir = dir,
        pid = pid,
        status_path = status_path,
        cmd_path = cmd_path,
    })

    if Util.pid_alive(pid) then
        append_cmd(cmd_path, 999, "stop")
        if not wait_exit(pid, 20) then
            os.execute("kill -TERM " .. pid .. " 2>/dev/null")
            wait_exit(pid, 10)
        end
    end
    os.execute("rm -rf " .. Util.shell_escape(dir))
    if not ok then error(err, 0) end
end

describe("GStreamer control script pause, resume, and seek", function()
    it("keeps a resumed live stream in buffering until the sniffer sees audio", function()
        local mp3_path = scratch_dir() .. "/ctl-stream.mp3"
        local f = assert(io.open(mp3_path, "wb"))
        f:write(Frames.run(Frames.mpeg, 60))
        f:close()
        local seen_path = scratch_dir() .. "/ctl-stream.seen"
        os.remove(seen_path)

        with_control("stream-resume", {
            kind = "stream",
            url = "http://example.invalid/live.mp3",
            fetch = "wget",
            extra_env = { FAKE_MP3 = mp3_path, FAKE_SEEN = seen_path },
            wget = "#!/bin/sh\nif [ ! -f \"$FAKE_SEEN\" ]; then\n  : > \"$FAKE_SEEN\"\n  cat \"$FAKE_MP3\"\nfi\nexec sleep 30\n",
            gst_launch = "#!/bin/sh\ncat >/dev/null\n",
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)

            append_cmd(ctx.cmd_path, 1, "pause")
            s = wait_status(ctx.status_path, function(st) return st.state == "paused" end)
            assert_.equal("paused", s and s.state)

            append_cmd(ctx.cmd_path, 2, "resume")
            s = wait_status(ctx.status_path, function(st) return tonumber(st.seq) == 2 end)
            assert_.equal("buffering", s and s.state)
            assert_.equal("", s.codec or "")
        end)

        os.remove(mp3_path)
        os.remove(seen_path)
    end)

    it("unpauses and keeps paused position when seeking a paused file", function()
        local mp3_path = scratch_dir() .. "/ctl-seek.mp3"
        local f = assert(io.open(mp3_path, "wb"))
        f:write(Frames.run(Frames.mpeg, 60))
        f:close()

        with_control("file-seek-paused", {
            kind = "file",
            url = mp3_path,
            start = 10,
            byte_rate = 4096,
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)

            append_cmd(ctx.cmd_path, 1, "pause")
            s = wait_status(ctx.status_path, function(st) return st.state == "paused" end)
            assert_.equal("paused", s and s.state)
            local paused_elapsed = tonumber(s.elapsed)

            -- Wait so wall clock drifts past paused_elapsed before seeking.
            os.execute("sleep 2")
            append_cmd(ctx.cmd_path, 2, "seek 5")
            s = wait_status(ctx.status_path, function(st)
                return tonumber(st.seq) == 2 and st.state == "playing"
            end, 25)
            assert_.equal("playing", s and s.state)
            local after = tonumber(s and s.elapsed) or 999
            assert_.truthy(after >= paused_elapsed + 5 and after <= paused_elapsed + 6,
                "expected elapsed near " .. (paused_elapsed + 5) .. ", got " .. tostring(after))
        end)

        os.remove(mp3_path)
    end)

    it("resumes a SIGSTOP-paused file pipeline so SIGTERM stops it cleanly", function()
        local mp3_path = scratch_dir() .. "/ctl-stop-paused.mp3"
        local ready_path = scratch_dir() .. "/ctl-stop-paused.ready"
        local marker_path = scratch_dir() .. "/ctl-stop-paused.term"
        local f = assert(io.open(mp3_path, "wb"))
        f:write(Frames.run(Frames.mpeg, 60))
        f:close()
        os.remove(ready_path)
        os.remove(marker_path)

        with_control("file-stop-paused", {
            kind = "file",
            url = mp3_path,
            extra_env = { READY_MARKER = ready_path, TERM_MARKER = marker_path },
            gst_launch = "#!/bin/sh\n"
                .. "trap 'kill $child 2>/dev/null; echo clean > \"$TERM_MARKER\"; exit 0' TERM\n"
                .. "sleep 30 &\nchild=$!\n: > \"$READY_MARKER\"\nwait $child\n",
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)
            local ready = false
            for _ = 1, 40 do
                if Util.read_file(ready_path) ~= nil then
                    ready = true
                    break
                end
                os.execute("sleep 0.1")
            end
            assert_.truthy(ready, "gst-launch stub did not install TERM trap in time")

            append_cmd(ctx.cmd_path, 1, "pause")
            s = wait_status(ctx.status_path, function(st) return st.state == "paused" end)
            assert_.equal("paused", s and s.state)

            append_cmd(ctx.cmd_path, 2, "stop")
            assert_.truthy(wait_exit(ctx.pid, 40), "control script did not exit")
            local final = Util.parse_status(Util.read_file(ctx.status_path))
            assert_.equal("stopped", final and final.state)
            assert_.equal("clean\n", Util.read_file(marker_path),
                "paused pipeline must receive SIGCONT so SIGTERM runs instead of hanging until SIGKILL")
        end)

        os.remove(mp3_path)
        os.remove(ready_path)
        os.remove(marker_path)
    end)

    it("reports stopped on normal file EOF and error when a file pipeline exits non-zero", function()
        local mp3_path = scratch_dir() .. "/ctl-file-exit.mp3"
        local f = assert(io.open(mp3_path, "wb"))
        f:write(Frames.run(Frames.mpeg, 60))
        f:close()

        with_control("file-eof-ok", {
            kind = "file",
            url = mp3_path,
            gst_launch = "#!/bin/sh\nexit 0\n",
        }, function(ctx)
            assert_.truthy(wait_exit(ctx.pid, 40), "control script did not exit on file EOF")
            local final = Util.parse_status(Util.read_file(ctx.status_path))
            assert_.equal("stopped", final and final.state)
            assert_.nil_(final and final.error)
        end)

        with_control("file-exit-error", {
            kind = "file",
            url = mp3_path,
            gst_launch = "#!/bin/sh\nprintf 'file decode failed\\rstate=stopped\\n' >&2\nexit 1\n",
        }, function(ctx)
            assert_.truthy(wait_exit(ctx.pid, 40), "control script did not exit on file error")
            local final = Util.parse_status(Util.read_file(ctx.status_path))
            assert_.equal("error", final and final.state)
            assert_.contains(final and final.error or "", "file decode failed")
        end)

        os.remove(mp3_path)
    end)

    it("ignores invalid or empty seek, seek_to and volume arguments without crashing", function()
        local mp3_path = scratch_dir() .. "/ctl-bad-args.mp3"
        local f = assert(io.open(mp3_path, "wb"))
        f:write(Frames.run(Frames.mpeg, 60))
        f:close()

        with_control("file-bad-args", {
            kind = "file",
            url = mp3_path,
            start = 10,
            byte_rate = 4096,
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)

            append_cmd(ctx.cmd_path, 1, "seek abc")
            append_cmd(ctx.cmd_path, 2, "seek nan")
            append_cmd(ctx.cmd_path, 3, "seek")
            append_cmd(ctx.cmd_path, 4, "seek_to")
            append_cmd(ctx.cmd_path, 5, "seek_to abc")
            append_cmd(ctx.cmd_path, 6, "volume abc")
            append_cmd(ctx.cmd_path, 7, "volume nan")
            append_cmd(ctx.cmd_path, 8, "volume 150")
            s = wait_status(ctx.status_path, function(st) return tonumber(st.seq) == 8 end, 30)
            assert_.truthy(s, "control script stopped responding after bad numeric args")
            assert_.equal(8, tonumber(s.seq), "control script stopped responding after bad numeric args")
            assert_.equal("playing", s.state)
            assert_.equal("100", s.volume)
            local elapsed = tonumber(s.elapsed) or 0
            assert_.truthy(elapsed >= 10, "invalid seek_to must not reset OFFSET below 10, got " .. tostring(elapsed))

            append_cmd(ctx.cmd_path, 9, "stop")
            assert_.truthy(wait_exit(ctx.pid, 40), "control script did not exit cleanly")
            local final = Util.parse_status(Util.read_file(ctx.status_path))
            assert_.equal("stopped", final and final.state)
        end)

        os.remove(mp3_path)
    end)

    it("sanitizes and clamps startup KOAUDIO_VOLUME, KOAUDIO_START and KOAUDIO_BYTE_RATE", function()
        local mp3_path = scratch_dir() .. "/ctl-env-args.mp3"
        local marker_path = scratch_dir() .. "/ctl-env-pwned"
        local args_path = scratch_dir() .. "/ctl-env-gst-args"
        local f = assert(io.open(mp3_path, "wb"))
        f:write(Frames.run(Frames.mpeg, 60))
        f:close()
        os.remove(marker_path)
        os.remove(args_path)

        local capture_gst = "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$GST_ARGS\"\nexec sleep 30\n"

        with_control("file-env-inject", {
            kind = "file",
            url = mp3_path,
            volume = '0; system("touch ' .. marker_path .. '")',
            start = "08",
            byte_rate = "4096",
            extra_env = { GST_ARGS = args_path },
            gst_launch = capture_gst,
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)
            assert_.equal("70", s and s.volume)
            assert_.nil_(Util.read_file(marker_path), "KOAUDIO_VOLUME must not execute awk code")
            local gst_args = Util.read_file(args_path) or ""
            assert_.contains(gst_args, "volume=0.700")
            local elapsed = tonumber(s and s.elapsed) or -1
            assert_.truthy(elapsed >= 8 and elapsed <= 10, "expected normalized start=8, got " .. tostring(elapsed))
        end)

        with_control("file-env-clamp", {
            kind = "file",
            url = mp3_path,
            volume = "150",
            start = "-5",
            byte_rate = "abc",
            extra_env = { GST_ARGS = args_path },
            gst_launch = capture_gst,
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)
            assert_.equal("100", s and s.volume)
            local gst_args = Util.read_file(args_path) or ""
            assert_.contains(gst_args, "volume=1.000")
            local elapsed = tonumber(s and s.elapsed) or -1
            assert_.truthy(elapsed >= 0 and elapsed <= 2, "expected clamped start=0, got " .. tostring(elapsed))
            append_cmd(ctx.cmd_path, 1, "seek 5")
            s = wait_status(ctx.status_path, function(st) return tonumber(st.seq) == 1 end, 20)
            assert_.equal("playing", s and s.state)
            elapsed = tonumber(s and s.elapsed) or -1
            assert_.truthy(elapsed >= 0 and elapsed <= 2, "expected seek disabled with invalid byte_rate, got " .. tostring(elapsed))
            assert_.contains(Util.read_file(args_path) or "", "filesrc")
        end)

        os.remove(mp3_path)
        os.remove(marker_path)
        os.remove(args_path)
    end)

    it("rejects shell injection in KOAUDIO_SINK and falls back to autoaudiosink", function()
        local mp3_path = scratch_dir() .. "/ctl-sink-inject.mp3"
        local marker_path = scratch_dir() .. "/ctl-sink-pwned"
        local args_path = scratch_dir() .. "/ctl-sink-gst-args"
        local f = assert(io.open(mp3_path, "wb"))
        f:write(Frames.run(Frames.mpeg, 60))
        f:close()
        os.remove(marker_path)
        os.remove(args_path)

        local capture_gst = "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$GST_ARGS\"\nexec sleep 30\n"

        with_control("file-sink-inject", {
            kind = "file",
            url = mp3_path,
            sink = "fakesink; touch " .. marker_path,
            extra_env = { GST_ARGS = args_path },
            gst_launch = capture_gst,
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)
            assert_.nil_(Util.read_file(marker_path), "KOAUDIO_SINK must not execute shell commands")
            local gst_args = Util.read_file(args_path) or ""
            assert_.contains(gst_args, "autoaudiosink")
        end)

        with_control("file-sink-cmdsub", {
            kind = "file",
            url = mp3_path,
            sink = "$(touch " .. marker_path .. ")",
            extra_env = { GST_ARGS = args_path },
            gst_launch = capture_gst,
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)
            assert_.nil_(Util.read_file(marker_path), "KOAUDIO_SINK must not expand command substitution")
            local gst_args = Util.read_file(args_path) or ""
            assert_.contains(gst_args, "autoaudiosink")
        end)

        with_control("file-sink-props", {
            kind = "file",
            url = mp3_path,
            sink = "fakesink sync=true",
            extra_env = { GST_ARGS = args_path },
            gst_launch = capture_gst,
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)
            local gst_args = Util.read_file(args_path) or ""
            assert_.contains(gst_args, "fakesink")
            assert_.contains(gst_args, "sync=true")
        end)

        os.remove(mp3_path)
        os.remove(marker_path)
        os.remove(args_path)
    end)

    it("gstreamer backend accepts safe sink properties and refuses invalid sink names", function()
        local b = backend()
        local marker = scratch_dir() .. "/should-not-run"
        os.remove(marker)
        b.sink = "fakesink; touch " .. marker
        local ok, why = b:play{ url = "/tmp/ep.mp3", kind = "file" }
        assert_.falsy(ok)
        assert_.contains(why or "", "sink")
        assert_.nil_(Util.read_file(marker))

        -- Safe element + property pairs (as in tools/gst-smoke.sh) pass through.
        b.sink = "fakesink sync=true"
        local real_execute, commands = os.execute, {}
        os.execute = function(cmd)
            if cmd:find("^sh %-c ") then
                commands[#commands + 1] = cmd
                local f = io.open(b.pid_path, "w")
                f:write("12345\n")
                f:close()
            end
            return 0
        end
        local ok_play, err = pcall(function()
            assert_.truthy(b:play{ url = "/tmp/ep.mp3", kind = "file" })
            b.pid = nil
        end)
        os.execute = real_execute
        assert(ok_play, err)
        assert_.contains(commands[1], "KOAUDIO_SINK='\\''fakesink sync=true'\\''")

        -- Reject invalid forms: extra positional, trailing newline, empty value.
        for _, bad in ipairs({ "fakesink extra", "fakesink sync=true\n", "fakesink sync=", "fakesink a=1=2", "-bad" }) do
            b.sink = bad
            local bad_ok = b:play{ url = "/tmp/ep.mp3", kind = "file" }
            assert_.falsy(bad_ok, "expected rejection for sink: " .. bad)
        end
        os.remove(marker)
    end)

    it("applies fractional set_volume() updates in gst_control.sh instead of dropping them", function()
        local mp3_path = scratch_dir() .. "/ctl-frac-vol.mp3"
        local f = assert(io.open(mp3_path, "wb"))
        f:write(Frames.run(Frames.mpeg, 60))
        f:close()

        with_control("file-frac-volume", {
            kind = "file",
            url = mp3_path,
            volume = "70",
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)

            local b = backend()
            b.pid = ctx.pid
            b.command_path = ctx.cmd_path
            assert_.truthy(b:set_volume(50.7))
            assert_.equal(50, b.volume)

            s = wait_status(ctx.status_path, function(st) return tonumber(st.seq) == 1 end, 25)
            assert_.equal("50", s and s.volume)
        end)

        os.remove(mp3_path)
    end)

    it("restricts curl redirects to http and https in gst_control.sh", function()
        local args_path = scratch_dir() .. "/ctl-curl-args"
        os.remove(args_path)

        with_control("stream-curl-proto-redir", {
            kind = "stream",
            url = "https://example.invalid/live.mp3",
            fetch = "curl",
            extra_env = { CURL_ARGS = args_path },
            curl = "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$CURL_ARGS\"\nexec sleep 30\n",
            gst_launch = "#!/bin/sh\ncat >/dev/null\n",
        }, function()
            local args = ""
            for _ = 1, 30 do
                args = Util.read_file(args_path) or ""
                if args ~= "" then break end
                os.execute("sleep 0.1")
            end
            assert_.contains(args, "--proto\n=http,https\n")
            assert_.contains(args, "--proto-redir\n=http,https\n")
        end)

        os.remove(args_path)
    end)

    it("ignores overflowing command sequence numbers and empty loadfile args", function()
        local mp3_path = scratch_dir() .. "/ctl-seq-loadfile.mp3"
        local f = assert(io.open(mp3_path, "wb"))
        f:write(Frames.run(Frames.mpeg, 60))
        f:close()

        with_control("file-seq-loadfile", {
            kind = "file",
            url = mp3_path,
            volume = "70",
        }, function(ctx)
            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)

            append_cmd(ctx.cmd_path, "99999999999999999999", "volume 10")
            append_cmd(ctx.cmd_path, 1, "volume 33")
            s = wait_status(ctx.status_path, function(st) return tonumber(st.seq) == 1 end, 25)
            assert_.equal("33", s and s.volume)
            local log = Util.read_file(ctx.dir .. "/ctl.log") or ""
            assert_.falsy(log:find("integer expression expected", 1, true)
                or log:find("Illegal number", 1, true),
                "overflowing seq must not produce shell comparison errors: " .. log)

            append_cmd(ctx.cmd_path, 2, "loadfile ")
            s = wait_status(ctx.status_path, function(st) return tonumber(st.seq) == 2 end, 25)
            assert_.equal("playing", s and s.state)
            assert_.equal("33", s and s.volume)
        end)

        os.remove(mp3_path)
    end)

    it("avoids dd skip overflow and clamps overflowing forward seek targets", function()
        local mp3_path = scratch_dir() .. "/ctl-seek-overflow.mp3"
        local dd_args_path = scratch_dir() .. "/ctl-dd-args"
        local f = assert(io.open(mp3_path, "wb"))
        f:write(Frames.run(Frames.mpeg, 60))
        f:close()
        os.remove(dd_args_path)

        local dd_pipe = io.popen("command -v dd")
        local real_dd = dd_pipe and (dd_pipe:read("*l") or "") or "/bin/dd"
        if dd_pipe then dd_pipe:close() end
        if real_dd == "" then real_dd = "/bin/dd" end
        local capture_dd = "#!/bin/sh\ncase \"$*\" in\n"
            .. "*skip=*) printf '%s\\n' \"$@\" > \"$DD_ARGS\" ;;\n"
            .. "esac\nexec " .. Util.shell_escape(real_dd) .. " \"$@\"\n"
        local capture_gst = "#!/bin/sh\nexec sleep 30\n"

        with_control("file-skip-overflow", {
            kind = "file",
            url = mp3_path,
            start = "9999999999",
            byte_rate = "1000000000",
            extra_env = { DD_ARGS = dd_args_path },
            dd = capture_dd,
            gst_launch = capture_gst,
        }, function(ctx)
            local dd_args = ""
            for _ = 1, 30 do
                dd_args = Util.read_file(dd_args_path) or ""
                if dd_args ~= "" then break end
                os.execute("sleep 0.1")
            end
            assert_.contains(dd_args, "skip=2441406249755859")

            local s = wait_status(ctx.status_path, function(st) return st.state == "playing" end)
            assert_.equal("playing", s and s.state)
            append_cmd(ctx.cmd_path, 1, "seek 100")
            s = wait_status(ctx.status_path, function(st) return tonumber(st.seq) == 1 and st.state == "playing" end, 25)
            local elapsed = tonumber(s and s.elapsed) or -1
            assert_.truthy(elapsed >= 9999999999,
                "overflowing forward seek must clamp instead of resetting to 0, got " .. tostring(elapsed))
        end)

        os.remove(mp3_path)
        os.remove(dd_args_path)
    end)
end)
