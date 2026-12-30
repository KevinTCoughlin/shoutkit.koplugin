local Player = require("koaudio.player")
local NullBackend = require("koaudio.backends.null")

local function player_with(scripted, opts)
    local backend = NullBackend.new{ scripted = scripted or {} }
    opts = opts or {}
    opts.backend_instance = backend
    return Player.new(opts), backend
end

describe("Player lifecycle", function()
    it("starts stopped and moves to opening on play", function()
        local player = player_with()
        assert_.equal("stopped", player.state)
        assert_.truthy(player:play{ url = "http://x/s", title = "S" })
        assert_.equal("opening", player.state)
    end)

    it("refuses an item with no URL", function()
        local player = player_with()
        local ok = player:play{ title = "nothing" }
        assert_.falsy(ok)
        assert_.equal("error", player.state)
    end)

    it("reconciles its state from what the backend reports", function()
        local player = player_with{
            { state = "buffering" },
            { state = "playing", title = "Track One" },
        }
        player:play{ url = "http://x/s" }
        assert_.equal("buffering", player:tick())
        assert_.equal("playing", player:tick())
        assert_.equal("Track One", player:now_playing())
    end)

    it("falls back to the item title until the stream names a track", function()
        local player = player_with{ { state = "playing", title = "" } }
        player:play{ url = "http://x/s", title = "Station Name" }
        player:tick()
        assert_.equal("Station Name", player:now_playing())
    end)

    it("surfaces a backend error state", function()
        local player = player_with{ { state = "error", error = "stream dropped" } }
        player:play{ url = "http://x/s" }
        assert_.equal("error", player:tick())
        assert_.equal("stream dropped", player.status.error)
    end)

    it("notices a backend that died before reporting anything", function()
        local player, backend = player_with{}
        player:play{ url = "http://x/s" }
        backend.running = false
        assert_.equal("error", player:tick())
    end)

    it("does not poll once stopped", function()
        local player, backend = player_with{ { state = "playing" } }
        player:play{ url = "http://x/s" }
        player:stop()
        local before = #backend.calls
        player:tick()
        assert_.equal(before, #backend.calls)
        assert_.equal("stopped", player.state)
    end)
end)

describe("Player transport controls", function()
    it("pauses only from playing, and resumes only from paused", function()
        local player = player_with{ { state = "playing" } }
        player:play{ url = "http://x/s" }
        player:tick()
        assert_.truthy(player:pause())
        assert_.equal("paused", player.state)
        assert_.falsy(player:pause())
        assert_.truthy(player:resume())
        assert_.equal("playing", player.state)
    end)

    it("toggle restarts the last item after a stop", function()
        local player = player_with{ { state = "playing" } }
        player:play{ url = "http://x/s" }
        player:tick()
        player:pause()
        player:toggle()
        assert_.equal("playing", player.state)
    end)

    it("clamps volume to 0-100 and forwards it", function()
        local player, backend = player_with()
        assert_.equal(100, player:set_volume(150))
        assert_.equal(0, player:set_volume(-5))
        assert_.equal(0, backend.volume)
    end)

    it("ignores non-finite volume values without poisoning state or calling the backend", function()
        local player, backend = player_with()
        assert_.equal(42, player:set_volume(42))
        assert_.equal(42, player:set_volume(0 / 0))
        assert_.equal(42, player:set_volume(math.huge))
        assert_.equal(42, player:set_volume(-math.huge))
        assert_.equal(42, player:set_volume("nan"))
        assert_.equal(42, player:set_volume("abc"))
        assert_.equal(42, player.volume)
        assert_.equal(42, backend.volume)
    end)

    it("normalizes opts.volume in Player.new", function()
        assert_.equal(70, Player.new{ backend_instance = NullBackend.new{}, volume = 0 / 0 }.volume)
        assert_.equal(70, Player.new{ backend_instance = NullBackend.new{}, volume = math.huge }.volume)
        assert_.equal(70, Player.new{ backend_instance = NullBackend.new{}, volume = -math.huge }.volume)
        assert_.equal(70, Player.new{ backend_instance = NullBackend.new{}, volume = "abc" }.volume)
        assert_.equal(0, Player.new{ backend_instance = NullBackend.new{}, volume = -10 }.volume)
        assert_.equal(100, Player.new{ backend_instance = NullBackend.new{}, volume = 150 }.volume)
        assert_.equal(80, Player.new{ backend_instance = NullBackend.new{}, volume = "80" }.volume)
    end)

    it("refuses to seek a live stream", function()
        local player = player_with()
        player:play{ url = "http://x/s", kind = "stream" }
        local ok, err = player:seek(30)
        assert_.falsy(ok)
        assert_.contains(err, "live stream")
    end)

    it("allows seeking a file, which is what podcasts need", function()
        local player = player_with()
        player:play{ url = "file:///ep.mp3", kind = "file" }
        assert_.truthy(player:seek(30))
    end)
end)

describe("Player subscribers", function()
    it("notifies on every state change", function()
        local player = player_with{ { state = "playing", title = "T" } }
        local seen = {}
        player:subscribe(function(state) seen[#seen + 1] = state end)
        player:play{ url = "http://x/s" }
        player:tick()
        assert_.equal("opening", seen[1])
        assert_.equal("playing", seen[2])
    end)

    it("survives a listener that raises", function()
        local player = player_with{ { state = "playing" } }
        player:subscribe(function() error("widget bug") end)
        local reached = false
        player:subscribe(function() reached = true end)
        player:play{ url = "http://x/s" }
        assert_.truthy(reached, "a broken listener must not stop the others")
    end)

    it("stops notifying after unsubscribe", function()
        local player = player_with{ { state = "playing" } }
        local count = 0
        local unsubscribe = player:subscribe(function() count = count + 1 end)
        player:play{ url = "http://x/s" }
        unsubscribe()
        player:tick()
        assert_.equal(1, count)
    end)

    it("does not let a repeated unsubscribe remove a later listener", function()
        local player = player_with{ { state = "playing" } }
        local seen = {}
        local unsub_first = player:subscribe(function() seen[#seen + 1] = "first" end)
        unsub_first()
        local unsub_second = player:subscribe(function() seen[#seen + 1] = "second" end)
        unsub_first()
        player:play{ url = "http://x/s" }
        assert_.deep_equal({ "second" }, seen)
        unsub_second()
        seen = {}
        player:tick()
        assert_.deep_equal({}, seen)
    end)

    it("does not start the backend when a listener stops during opening", function()
        local player, backend = player_with()
        local stopped = false
        player:subscribe(function(state)
            if state == "opening" and not stopped then
                stopped = true
                player:stop()
            end
        end)
        local ok = player:play{ url = "http://x/s" }
        assert_.falsy(ok)
        assert_.equal("stopped", player.state)
        assert_.nil_(player.item)
        assert_.falsy(backend.running)
        for _, call in ipairs(backend.calls) do
            assert_.truthy(call.verb ~= "play", "backend:play must not run after stop")
        end
    end)

    it("does not overwrite a reentrant play started during opening", function()
        local player, backend = player_with()
        local first = { url = "http://x/first" }
        local second = { url = "http://x/second" }
        local swapped = false
        player:subscribe(function(state)
            if state == "opening" and not swapped then
                swapped = true
                player:play(second)
            end
        end)
        local ok = player:play(first)
        assert_.falsy(ok)
        assert_.equal("opening", player.state)
        assert_.equal(second, player.item)
        local plays = {}
        for _, call in ipairs(backend.calls) do
            if call.verb == "play" then plays[#plays + 1] = call.arg end
        end
        assert_.deep_equal({ "http://x/second" }, plays)
    end)

    it("does not overwrite state with error if backend:play is interrupted reentrantly", function()
        local player, backend = player_with()
        local orig_play = backend.play
        backend.play = function(self, item, opts)
            if item.url == "http://x/fail-after-stop" then
                player:stop()
                return false, "late error"
            end
            return orig_play(self, item, opts)
        end
        local ok = player:play{ url = "http://x/fail-after-stop" }
        assert_.falsy(ok)
        assert_.equal("stopped", player.state)
        assert_.nil_(player.item)
    end)
end)

describe("Player without a backend", function()
    it("explains why rather than pretending to play", function()
        local player = Player.new{ backend = "definitely-not-a-backend" }
        assert_.falsy(player:is_usable())
        assert_.contains(player:unavailable_reason(), "no audio backend available")
        local ok, err = player:play{ url = "http://x/s" }
        assert_.falsy(ok)
        assert_.truthy(err)
    end)
end)

describe("mpv control script status file", function()
    local Util = require("koaudio.util")

    --- Loads mpv_control.lua against a stub `mp`, the way mpv itself would, and
    --- returns the registered callbacks plus the status path it writes.
    local function load_control(metadata, kind)
        local path = package.path:match("([^;]*)%?%.lua")
        local script = assert(loadfile(path .. "koaudio/backends/mpv_control.lua"))
        local status_path = os.tmpname()
        local callbacks = {}
        local mp = {
            get_property_native = function() return metadata end,
            get_property_bool = function() return false end,
            get_property_number = function() return 0 end,
            get_property = function() return "mp3" end,
            observe_property = function(_, _, fn) callbacks.observe = fn end,
            add_periodic_timer = function() end,
            register_event = function(name, fn) callbacks[name] = fn end,
        }
        local env = setmetatable({
            mp = mp,
            os = setmetatable({
                getenv = function(name)
                    if name == "KOAUDIO_STATUS" then return status_path end
                    if name == "KOAUDIO_KIND" then return kind end
                end,
            }, { __index = os }),
        }, { __index = _G })
        setfenv(script, env)
        script()
        return callbacks, status_path
    end

    it("cannot be steered by a newline in the ICY title", function()
        local _, status_path = load_control{
            ["icy-title"] = "Song\nstate=error\r\nerror=injected",
            artist = "A\nseq=99",
        }
        local status = Util.parse_status(Util.read_file(status_path))
        os.remove(status_path)
        assert_.equal("playing", status.state)
        assert_.nil_(status.error)
        assert_.equal("0", status.seq)
        assert_.equal("Song state=error  error=injected", status.title)
    end)

    it("keeps the end-file error reason on one line", function()
        local callbacks, status_path = load_control{}
        callbacks["end-file"]{ reason = "error", error = "boom\nstate=stopped" }
        local status = Util.parse_status(Util.read_file(status_path))
        os.remove(status_path)
        assert_.equal("error", status.state)
        assert_.equal("boom state=stopped", status.error)
    end)

    it("reports stopped on normal eof for a file, and error for a stream or file error", function()
        local file_cb, file_status_path = load_control({}, "file")
        file_cb["end-file"]{ reason = "eof" }
        local file_status = Util.parse_status(Util.read_file(file_status_path))
        os.remove(file_status_path)
        assert_.equal("stopped", file_status.state)
        assert_.nil_(file_status.error)

        local file_err_cb, file_err_path = load_control({}, "file")
        file_err_cb["end-file"]{ reason = "error", file_error = "loading failed" }
        local file_err_status = Util.parse_status(Util.read_file(file_err_path))
        os.remove(file_err_path)
        assert_.equal("error", file_err_status.state)
        assert_.equal("loading failed", file_err_status.error)

        local stream_cb, stream_status_path = load_control({}, "stream")
        stream_cb["end-file"]{ reason = "eof" }
        local stream_status = Util.parse_status(Util.read_file(stream_status_path))
        os.remove(stream_status_path)
        assert_.equal("error", stream_status.state)
    end)

    it("applies a speed command in range, reports it, and keeps elapsed in media time", function()
        local path = package.path:match("([^;]*)%?%.lua")
        local script = assert(loadfile(path .. "koaudio/backends/mpv_control.lua"))
        local status_path, command_path = os.tmpname(), os.tmpname()
        local properties = { speed = 1, ["time-pos"] = 90.7, duration = 1800 }
        local timers = {}
        local mp = {
            get_property_native = function() return {} end,
            get_property_bool = function(name) return properties[name] == true end,
            get_property = function(name) return properties[name] end,
            get_property_number = function(name) return properties[name] end,
            set_property_bool = function(name, value) properties[name] = value end,
            set_property_number = function(name, value) properties[name] = value end,
            commandv = function() end,
            observe_property = function() end,
            add_periodic_timer = function(_, fn) timers[#timers + 1] = fn end,
            register_event = function() end,
        }
        setfenv(script, setmetatable({
            mp = mp,
            os = setmetatable({
                getenv = function(name)
                    if name == "KOAUDIO_STATUS" then return status_path end
                    if name == "KOAUDIO_COMMAND" then return command_path end
                end,
            }, { __index = os }),
        }, { __index = _G }))
        script()
        local handle = assert(io.open(command_path, "w"))
        handle:write("1 speed 1.500\n2 speed 0.01\n3 speed fast\n4 speed 1e9\n")
        handle:close()
        -- The second timer polls commands; the first writes the status.
        timers[2]()
        timers[1]()
        local status = Util.parse_status(Util.read_file(status_path))
        os.remove(command_path)
        os.remove(status_path)
        assert_.equal(1.5, properties.speed, "only the in-range rate is applied")
        assert_.equal("1.500", status.speed)
        assert_.equal("90", status.elapsed)
        assert_.equal("4", status.seq)
    end)

    it("clamps volume and ignores non-finite volume, seek and seek_to commands", function()
        local path = package.path:match("([^;]*)%?%.lua")
        local script = assert(loadfile(path .. "koaudio/backends/mpv_control.lua"))
        local status_path, command_path = os.tmpname(), os.tmpname()
        local properties = { volume = 50, speed = 1 }
        local seeks = {}
        local timers = {}
        local mp = {
            get_property_native = function() return {} end,
            get_property_bool = function(name) return properties[name] == true end,
            get_property = function(name) return properties[name] end,
            get_property_number = function(name) return properties[name] end,
            set_property_bool = function(name, value) properties[name] = value end,
            set_property_number = function(name, value) properties[name] = value end,
            commandv = function(cmd, amount, mode)
                if cmd == "seek" then seeks[#seeks + 1] = { amount, mode } end
            end,
            observe_property = function() end,
            add_periodic_timer = function(_, fn) timers[#timers + 1] = fn end,
            register_event = function() end,
        }
        setfenv(script, setmetatable({
            mp = mp,
            os = setmetatable({
                getenv = function(name)
                    if name == "KOAUDIO_STATUS" then return status_path end
                    if name == "KOAUDIO_COMMAND" then return command_path end
                end,
            }, { __index = os }),
        }, { __index = _G }))
        script()
        local handle = assert(io.open(command_path, "w"))
        handle:write(table.concat({
            "1 volume nan",
            "2 volume inf",
            "3 volume -inf",
            "4 volume 150",
            "5 volume -10",
            "6 seek nan",
            "7 seek inf",
            "8 seek -inf",
            "9 seek_to nan",
            "10 seek_to inf",
            "11 seek 15",
            "12 seek_to 30",
        }, "\n") .. "\n")
        handle:close()
        timers[2]()
        os.remove(command_path)
        os.remove(status_path)
        assert_.equal(0, properties.volume)
        assert_.len(2, seeks)
        assert_.equal("15", seeks[1][1])
        assert_.equal("relative", seeks[1][2])
        assert_.equal("30", seeks[2][1])
        assert_.equal("absolute", seeks[2][2])
    end)
end)

describe("Player playback speed", function()
    local Util = require("koaudio.util")

    --- A backend instance of `module` that records calls but plays nothing.
    local function instance_of(module)
        local calls = {}
        local backend = setmetatable({ calls = calls }, { __index = module })
        backend.play = function(_, item, opts) calls[#calls + 1] = { "play", item.url, opts }; return true end
        backend.stop = function() return true end
        backend.poll = function() return { state = "playing", elapsed = "1" } end
        backend.is_running = function() return true end
        return backend
    end

    it("changes the rate where the backend declares it, and remembers it for the next play", function()
        local player, backend = player_with{ { state = "playing", elapsed = "10" } }
        assert_.truthy(player:can_change_speed())
        assert_.truthy(player:set_speed(1.5))
        assert_.equal(1.5, player.speed)
        -- Nothing playing yet: remembered, and the next play starts at it.
        assert_.len(0, backend.calls)
        player:play{ url = "file:///ep.mp3", kind = "file" }
        assert_.equal(1.5, backend.speed)
        player:tick()
        assert_.truthy(player:set_speed(2))
        assert_.equal("speed", backend.calls[#backend.calls].verb)
        assert_.equal(2, backend.calls[#backend.calls].arg)
    end)

    it("refuses a rate that is not a finite number, and clamps a wild one", function()
        local player = player_with()
        assert_.falsy(player:set_speed("fast"))
        assert_.falsy(player:set_speed(0 / 0))
        assert_.falsy(player:set_speed(math.huge))
        assert_.falsy(player:set_speed(-math.huge))
        assert_.falsy(player:set_speed("inf"))
        assert_.falsy(player:set_speed("-inf"))
        assert_.falsy(player:set_speed(nil))
        assert_.equal(1, player.speed)
        assert_.equal(nil, Player.normalize_speed(math.huge))
        assert_.equal(nil, Player.normalize_speed(-math.huge))
        assert_.truthy(player:set_speed(100))
        assert_.equal(Player.SPEED_MAX, player.speed)
        assert_.truthy(player:set_speed(0))
        assert_.equal(Player.SPEED_MIN, player.speed)
        assert_.equal(1, Player.new{ backend_instance = NullBackend.new{}, speed = "junk" }.speed)
        assert_.equal(1, Player.new{ backend_instance = NullBackend.new{}, speed = math.huge }.speed)
        assert_.equal(1, Player.new{ backend_instance = NullBackend.new{}, speed = -math.huge }.speed)
    end)

    it("does not send a rate to a stopped player, but keeps it", function()
        local player, backend = player_with{ { state = "playing" } }
        player:play{ url = "file:///ep.mp3", kind = "file" }
        player:stop()
        local before = #backend.calls
        assert_.truthy(player:set_speed(1.25))
        assert_.equal(before, #backend.calls)
        assert_.equal(1.25, player.speed)
    end)

    it("plays a live stream at 1×, whatever rate is remembered, and refuses to change it", function()
        local player, backend = player_with({ { state = "playing" } }, { speed = 1.5 })
        player:play{ url = "http://radio/stream", kind = "stream" }
        assert_.equal(1, backend.speed)
        assert_.falsy(player:can_change_speed())
        local ok, err = player:set_speed(1.2)
        assert_.falsy(ok)
        assert_.contains(err, "live stream")
        for _, call in ipairs(backend.calls) do assert_.truthy(call.verb ~= "speed") end
        -- The remembered rate is untouched, for the next file.
        assert_.equal(1.5, player.speed)
        player:play{ url = "file:///ep.mp3", kind = "file" }
        assert_.equal(1.5, backend.speed)
    end)

    for _, name in ipairs({ "gstreamer", "alsa", "android" }) do
        it(name .. " has no speed control, and plays at 1×", function()
            local module = require("koaudio.backends." .. name)
            assert_.falsy(module.capabilities.speed)
            local backend = instance_of(module)
            local player = Player.new{ backend_instance = backend, speed = 1.5 }
            assert_.falsy(player:can_change_speed())
            local ok, err = player:set_speed(1.5)
            assert_.falsy(ok)
            assert_.contains(err, "cannot change speed")
            player:play{ url = "/ep.mp3", kind = "file" }
            assert_.equal(1, backend.calls[1][3].speed)
        end)
    end

    it("mpv declares it, and sends the rate clamped", function()
        local Mpv = require("koaudio.backends.mpv")
        assert_.truthy(Mpv.capabilities.speed)
        local dir = os.tmpname()
        os.remove(dir)
        os.execute("mkdir -p '" .. dir .. "'")
        local backend = Mpv.new{ runtime_dir = dir }
        -- "Running" without a process: only the command file is read.
        backend.pid = "no-process"
        assert_.truthy(backend:set_speed(1.5))
        assert_.truthy(backend:set_speed(9))
        local text = Util.read_file(backend.command_path)
        os.execute("rm -rf '" .. dir .. "'")
        assert_.contains(text, "1 speed 1.500")
        assert_.contains(text, "2 speed 4.000")
    end)

    it("mpv starts at the rate, with pitch correction on", function()
        local Mpv = require("koaudio.backends.mpv")
        local dir = os.tmpname()
        os.remove(dir)
        os.execute("mkdir -p '" .. dir .. "'")
        local backend = Mpv.new{ runtime_dir = dir }
        -- Nothing is spawned: the command line is captured and a pid written.
        local real_execute, commands = os.execute, {}
        os.execute = function(cmd)
            commands[#commands + 1] = cmd
            local f = io.open(backend.pid_path, "w")
            f:write("12345\n")
            f:close()
            return 0
        end
        local ok_play, err = pcall(function()
            assert_.truthy(backend:play({ url = "file:///ep.mp3", kind = "file" }, { volume = 50, speed = 1.5 }))
            assert_.equal(1.5, backend.speed)
            backend.pid = nil
            assert_.truthy(backend:play({ url = "file:///ep.mp3", kind = "file" }, { volume = 50, speed = 99 }))
            assert_.equal(4, backend.speed)
            backend.pid = nil
        end)
        os.execute = real_execute
        os.execute("rm -rf '" .. dir .. "'")
        assert(ok_play, err)
        assert_.contains(commands[1], "--speed=1.500")
        assert_.contains(commands[1], "--audio-pitch-correction=yes")
        assert_.contains(commands[1], "KOAUDIO_KIND=file")
        assert_.contains(commands[2], "--speed=4.000")
    end)

    it("mpv passes KOAUDIO_KIND=stream for live streams", function()
        local Mpv = require("koaudio.backends.mpv")
        local dir = os.tmpname()
        os.remove(dir)
        os.execute("mkdir -p '" .. dir .. "'")
        local backend = Mpv.new{ runtime_dir = dir }
        local real_execute, commands = os.execute, {}
        os.execute = function(cmd)
            commands[#commands + 1] = cmd
            local f = io.open(backend.pid_path, "w")
            f:write("12345\n")
            f:close()
            return 0
        end
        local ok_play, err = pcall(function()
            assert_.truthy(backend:play({ url = "http://radio/stream", kind = "stream" }, { volume = 50 }))
            backend.pid = nil
        end)
        os.execute = real_execute
        os.execute("rm -rf '" .. dir .. "'")
        assert(ok_play, err)
        assert_.contains(commands[1], "KOAUDIO_KIND=stream")
    end)

    it("mpv rejects non-finite volume, speed and seek args and sanitizes play opts", function()
        local Mpv = require("koaudio.backends.mpv")
        local dir = os.tmpname()
        os.remove(dir)
        os.execute("mkdir -p '" .. dir .. "'")
        local backend = Mpv.new{ runtime_dir = dir, volume = 55 }
        backend.pid = "no-process"
        assert_.falsy(backend:set_volume(0 / 0))
        assert_.falsy(backend:set_volume(math.huge))
        assert_.falsy(backend:set_volume(-math.huge))
        assert_.falsy(backend:set_speed(0 / 0))
        assert_.falsy(backend:set_speed(math.huge))
        assert_.falsy(backend:set_speed(-math.huge))
        assert_.falsy(backend:seek(0 / 0))
        assert_.falsy(backend:seek(math.huge))
        assert_.falsy(backend:seek(-math.huge))
        assert_.falsy(backend:seek_to(0 / 0))
        assert_.falsy(backend:seek_to(math.huge))
        assert_.falsy(backend:seek_to(-math.huge))
        assert_.equal(55, backend.volume)
        assert_.equal(1, backend.speed)
        assert_.equal("", Util.read_file(backend.command_path) or "")

        local real_execute, commands = os.execute, {}
        os.execute = function(cmd)
            if cmd:find("^sh %-c ") then
                commands[#commands + 1] = cmd
                local f = io.open(backend.pid_path, "w")
                f:write("12345\n")
                f:close()
            end
            return 0
        end
        local ok_play, err = pcall(function()
            backend.pid = nil
            assert_.truthy(backend:play({ url = "file:///ep.mp3", kind = "file" },
                { volume = 0 / 0, speed = 0 / 0 }))
            assert_.equal(55, backend.volume)
            assert_.equal(1, backend.speed)
            backend.pid = nil
        end)
        os.execute = real_execute
        os.execute("rm -rf '" .. dir .. "'")
        assert(ok_play, err)
        assert_.contains(commands[1], "--volume=55")
        assert_.contains(commands[1], "--speed=1.000")
    end)
end)
