-- koaudio/util.lua: where the players put their files, and the private write
-- that request headers go through.

local Util = require("koaudio.util")

--- Runs `body` with os.getenv answering from `env` alone.
local function with_env(env, body)
    local real = os.getenv
    os.getenv = function(name) return env[name] end
    local ok, result = pcall(body)
    os.getenv = real
    if not ok then error(result, 0) end
    return result
end

local function mode_of(path)
    -- GNU stat, else BSD stat (macOS).
    local pipe = io.popen("stat -c %a " .. Util.shell_escape(path) .. " 2>/dev/null || stat -f %Lp "
        .. Util.shell_escape(path) .. " 2>/dev/null")
    local mode = pipe:read("*a"):gsub("%s", "")
    pipe:close()
    return mode
end

describe("Util.runtime_dir", function()
    it("takes SHOUTKIT_RUNTIME_DIR first, without a trailing slash", function()
        assert_.equal("/srv/sk", with_env({ SHOUTKIT_RUNTIME_DIR = "/srv/sk/", XDG_RUNTIME_DIR = "/run/user/1" },
            Util.runtime_dir))
    end)

    -- The bug: the candidates were a list of getenv results, which starts with
    -- a nil whenever SHOUTKIT_RUNTIME_DIR is unset, and ipairs stops at a nil.
    it("falls through an unset SHOUTKIT_RUNTIME_DIR to XDG_RUNTIME_DIR", function()
        assert_.equal("/run/user/1000", with_env({ XDG_RUNTIME_DIR = "/run/user/1000", TMPDIR = "/var/tmp" },
            Util.runtime_dir))
    end)

    it("then TMPDIR, then /tmp, and never the working directory", function()
        assert_.equal("/var/tmp", with_env({ TMPDIR = "/var/tmp/" }, Util.runtime_dir))
        assert_.equal("/tmp", with_env({}, Util.runtime_dir))
    end)

    it("skips a variable set to the empty string", function()
        assert_.equal("/var/tmp", with_env({ SHOUTKIT_RUNTIME_DIR = "", XDG_RUNTIME_DIR = "", TMPDIR = "/var/tmp" },
            Util.runtime_dir))
    end)

    it("is where the mpv backend puts its status, command and log files", function()
        local Mpv = require("koaudio.backends.mpv")
        local backend = with_env({ XDG_RUNTIME_DIR = "/run/user/1000" }, function() return Mpv.new() end)
        for _, key in ipairs({ "status_path", "command_path", "log_path", "pid_path", "headers_path" }) do
            assert_.equal(1, backend[key]:find("/run/user/1000/koaudio-mpv.", 1, true), key)
        end
    end)
end)

describe("Util.write_private", function()
    it("writes the content to a file only this user can read", function()
        local path = os.tmpname()
        os.remove(path)
        assert_.truthy(Util.write_private(path, "secret\n"))
        assert_.equal("600", mode_of(path))
        assert_.equal("secret\n", Util.read_file(path))
        os.remove(path)
    end)
end)
