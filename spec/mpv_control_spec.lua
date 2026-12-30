-- koaudio/backends/mpv_control.lua runs inside mpv, so it is loaded here with a
-- stub of mpv's `mp` API and its status file read back the way the KOReader
-- side reads it.
local Util = require("koaudio.util")

local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]+$") or "."
local SCRIPT = here .. "/../shoutkit.koplugin/koaudio/backends/mpv_control.lua"
local TMP = os.getenv("TMPDIR") or "/tmp"

local function load_control(status_path, command_path, kind)
    local properties = { volume = 70, speed = 1, ["time-pos"] = 0, duration = 0 }
    local commands, timers, events = {}, {}, {}
    local mp = {
        get_property_native = function() return {} end,
        get_property_bool = function(name) return properties[name] == true end,
        get_property = function(name) return properties[name] end,
        get_property_number = function(name) return properties[name] end,
        set_property_bool = function(name, value) properties[name] = value end,
        set_property_number = function(name, value) properties[name] = value end,
        commandv = function(...) commands[#commands + 1] = { ... } end,
        observe_property = function() end,
        add_periodic_timer = function(_, fn) timers[#timers + 1] = fn end,
        register_event = function(name, handler) events[name] = handler end,
    }
    local fake_os = setmetatable({
        getenv = function(name)
            if name == "KOAUDIO_STATUS" then return status_path end
            if name == "KOAUDIO_COMMAND" then return command_path end
            if name == "KOAUDIO_KIND" then return kind end
        end,
    }, { __index = os })
    local chunk = assert(loadfile(SCRIPT))
    setfenv(chunk, setmetatable({ mp = mp, os = fake_os }, { __index = _G }))
    chunk()
    return {
        properties = properties,
        commands = commands,
        timers = timers,
        events = events,
    }
end

describe("mpv_control stop handling", function()
    it("stops applying queued commands after stop and still writes end-file status", function()
        local base = TMP .. "/shoutkit-spec-mpvctl-" .. tostring(os.time()) .. "-" .. tostring(math.random(1e6))
        local status_path = base .. ".status"
        local cmd_path = base .. ".command"
        local ok, err = pcall(function()
            local ctl = load_control(status_path, cmd_path, "stream")
            local f = assert(io.open(cmd_path, "w"))
            f:write("1 stop\n2 volume 12\n3 loadfile https://example.com/other.mp3\n")
            f:close()

            -- timers[2] polls commands; timers[1] writes status.
            ctl.timers[2]()
            assert_.len(1, ctl.commands, "commands after stop must not run")
            assert_.equal("quit", ctl.commands[1][1])
            assert_.equal(70, ctl.properties.volume, "volume after stop must not apply")

            -- A subsequent poll before mpv exits must also ignore later commands.
            f = assert(io.open(cmd_path, "a"))
            f:write("4 volume 9\n")
            f:close()
            ctl.timers[2]()
            assert_.len(1, ctl.commands)
            assert_.equal(70, ctl.properties.volume)

            -- end-file still records the terminal stopped state and seq=1.
            ctl.events["end-file"]({ reason = "quit" })
            local status = Util.parse_status(Util.read_file(status_path))
            assert_.equal("stopped", status.state)
            assert_.equal("1", status.seq)
        end)
        os.remove(status_path)
        os.remove(status_path .. ".tmp")
        os.remove(cmd_path)
        if not ok then error(err, 0) end
    end)
end)
