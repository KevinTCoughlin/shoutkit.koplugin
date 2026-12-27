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

    it("never writes a secret through a pre-existing world-readable file or symlink", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/shoutkit-spec-priv-" .. tostring(os.time())
        os.execute("mkdir -p " .. Util.shell_escape(dir))
        local ok, err = pcall(function()
            local loose = dir .. "/headers.conf"
            local handle = assert(io.open(loose, "wb"))
            handle:write("old")
            handle:close()
            os.execute("chmod 644 " .. Util.shell_escape(loose))

            assert_.truthy(Util.write_private(loose, "secret-1"))
            assert_.equal("600", mode_of(loose))
            assert_.equal("secret-1", Util.read_file(loose))

            local target = dir .. "/elsewhere"
            handle = assert(io.open(target, "wb"))
            handle:write("untouched")
            handle:close()
            local link = dir .. "/link.conf"
            os.execute("ln -s " .. Util.shell_escape(target) .. " " .. Util.shell_escape(link))

            assert_.truthy(Util.write_private(link, "secret-2"))
            assert_.equal("untouched", Util.read_file(target), "wrote through the symlink")
            assert_.equal("secret-2", Util.read_file(link))
            assert_.equal("600", mode_of(link))

            local subdir = dir .. "/existing-dir"
            os.execute("mkdir -p " .. Util.shell_escape(subdir))
            assert_.falsy(Util.write_private(subdir, "secret-3"))
        end)
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("refuses to write when private file creation fails", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/shoutkit-spec-priv-fail-" .. tostring(os.time())
        os.execute("mkdir -p " .. Util.shell_escape(dir))
        local path = dir .. "/headers.conf"
        local real_execute = os.execute
        os.execute = function() return 1 end
        local ok, err = pcall(function()
            assert_.falsy(Util.write_private(path, "secret-4"))
            assert_.nil_(Util.read_file(path), "must not create file with default umask on failure")
        end)
        os.execute = real_execute
        os.execute("rm -rf " .. Util.shell_escape(dir))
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
