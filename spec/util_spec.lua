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

    it("replaces a pre-existing world-readable file with mode 600", function()
        local path = os.tmpname()
        local ok, err = pcall(function()
            local f = assert(io.open(path, "w"))
            f:write("old\n")
            f:close()
            os.execute("chmod 644 " .. Util.shell_escape(path))
            assert_.equal("644", mode_of(path))
            assert_.truthy(Util.write_private(path, "secret\n"))
            assert_.equal("600", mode_of(path))
            assert_.equal("secret\n", Util.read_file(path))
        end)
        os.remove(path)
        if not ok then error(err, 0) end
    end)

    it("replaces a symlink instead of writing through it", function()
        local target = os.tmpname()
        local link = target .. ".link"
        local ok, err = pcall(function()
            os.remove(link)
            local f = assert(io.open(target, "w"))
            f:write("keep\n")
            f:close()
            os.execute("chmod 644 " .. Util.shell_escape(target))
            os.execute("ln -s " .. Util.shell_escape(target) .. " " .. Util.shell_escape(link))
            assert_.truthy(Util.write_private(link, "secret\n"))
            assert_.equal("600", mode_of(link))
            assert_.equal("secret\n", Util.read_file(link))
            assert_.equal("keep\n", Util.read_file(target))
        end)
        os.remove(link)
        os.remove(target)
        if not ok then error(err, 0) end
    end)

    it("returns false when the destination cannot be replaced", function()
        local dir = os.tmpname()
        os.remove(dir)
        os.execute("mkdir " .. Util.shell_escape(dir))
        local ok, err = pcall(function()
            assert_.falsy(Util.write_private(dir, "secret\n"))
        end)
        os.execute("rmdir " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)
end)

describe("Util.pid_alive", function()
    it("returns false for nil, non-numeric, zero, negative, fractional, or non-finite pids without calling kill", function()
        local real_execute = os.execute
        local calls = 0
        os.execute = function()
            calls = calls + 1
            return 0
        end
        local ok, err = pcall(function()
            assert_.falsy(Util.pid_alive(nil))
            assert_.falsy(Util.pid_alive(""))
            assert_.falsy(Util.pid_alive("not-a-pid"))
            assert_.falsy(Util.pid_alive(0))
            assert_.falsy(Util.pid_alive(-1))
            assert_.falsy(Util.pid_alive(12.5))
            assert_.falsy(Util.pid_alive(math.huge))
            assert_.falsy(Util.pid_alive(0 / 0))
            assert_.equal(0, calls, "invalid pids must not invoke kill")
        end)
        os.execute = real_execute
        if not ok then error(err, 0) end
    end)

    it("invokes os.execute only once per check on LuaJIT (exit code 0)", function()
        local real_execute = os.execute
        local calls = 0
        local seen_cmd
        os.execute = function(cmd)
            calls = calls + 1
            seen_cmd = cmd
            return 0
        end
        local ok, err = pcall(function()
            assert_.truthy(Util.pid_alive(12345))
            assert_.equal(1, calls)
            assert_.equal("kill -0 12345 2>/dev/null", seen_cmd)
        end)
        os.execute = real_execute
        if not ok then error(err, 0) end
    end)
end)
