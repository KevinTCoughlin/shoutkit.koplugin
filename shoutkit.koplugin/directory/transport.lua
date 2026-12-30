--[[--
HTTP transport, behind a seam.

Two implementations of one interface:

  * `koreader` -- luasocket/luasec through KOReader's `socketutil`, which is
    what runs on device and what respects KOReader's own timeout and proxy
    settings;
  * `curl` -- `io.popen` around the curl binary, which is what runs during
    development and in CI, where none of KOReader's frontend exists. It is also
    a usable fallback on any device that has curl but a broken luasec.

Tests inject a third: a table with a `get` field. That is the only reason the
directory client is testable without the network.
]]

local Transport = {}
Transport.__index = Transport

local DEFAULT_TIMEOUT = 20

--- Quotes a string for safe use as a single POSIX shell word.
local function shell_escape(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function runtime_dir()
    for _, name in ipairs({ "SHOUTKIT_RUNTIME_DIR", "XDG_RUNTIME_DIR", "TMPDIR" }) do
        local dir = os.getenv(name)
        if dir and dir ~= "" then return (dir:gsub("/+$", "")) end
    end
    return "/tmp"
end

--- Creates an empty temporary file readable only by this user, without
-- following symlinks or colliding across unseeded LuaJIT processes.
local function create_tmp_file()
    local dir = runtime_dir()
    if dir == "" then dir = "/tmp" end
    local salt = tostring({}):match("0x(%x+)") or "0"
    for _ = 1, 16 do
        local path = string.format("%s/shoutkit-http-%d-%s-%d", dir, os.time(), salt, math.random(1e9))
        local quoted = shell_escape(path)
        local made = os.execute("(umask 077 && set -C && : > " .. quoted
            .. " && [ -f " .. quoted .. " ] && [ ! -L " .. quoted .. " ]) 2>/dev/null")
        if made == true or made == 0 then
            return path
        end
    end
    return nil
end

--- The lowercase scheme when `url` is http or https with a host and no control
-- characters or whitespace, else nil.
local function http_scheme(url)
    if type(url) ~= "string" then return nil end
    if url:find("[%c%s]") then return nil end
    local scheme = url:match("^([Hh][Tt][Tt][Pp][Ss]?)://[^/%s?#:@]")
    return scheme and scheme:lower() or nil
end

--- A finite positive timeout in seconds, or nil for anything invalid (including
-- strings that could inject shell tokens into curl's command line).
local function parse_timeout(value)
    if value == nil then return DEFAULT_TIMEOUT end
    if type(value) ~= "number" and type(value) ~= "string" then return nil end
    local n = tonumber(value)
    if not n or n ~= n or n <= 0 or n == math.huge then return nil end
    return n
end

--- True when `value` is a string header value without CR, LF, or NUL bytes.
local function valid_header_value(value)
    return type(value) == "string" and not value:find("[\r\n%z]")
end

--- True when `headers` is nil or contains only valid HTTP token names and
-- values without CR, LF, or NUL bytes.
local function valid_headers(headers)
    if headers == nil then return true end
    if type(headers) ~= "table" then return false end
    for name, value in pairs(headers) do
        if type(name) ~= "string" or not name:match("^[%w!#$%%&'*+%-.^_`|~]+$") then
            return false
        end
        if not valid_header_value(value) then
            return false
        end
    end
    return true
end

local CurlTransport = {}
CurlTransport.__index = CurlTransport

function CurlTransport:get(url, opts)
    opts = opts or {}
    if not http_scheme(url) then return nil, "unsupported protocol" end
    local timeout = parse_timeout(opts.timeout)
    if not timeout then return nil, "invalid timeout" end
    if not valid_headers(opts.headers) then return nil, "invalid header" end
    local user_agent = opts.user_agent
    if user_agent == nil then user_agent = self.user_agent end
    if not valid_header_value(user_agent) then return nil, "invalid header" end
    local body_file = create_tmp_file()
    if not body_file then return nil, "cannot create temp file" end
    local parts = {
        "curl", "-sS", "-L",
        "--proto", "'=http,https'", "--proto-redir", "'=http,https'",
        "--max-time", tostring(timeout),
        "-A", shell_escape(user_agent),
        "-o", shell_escape(body_file),
        "-w", "'%{http_code}'",
    }
    for name, value in pairs(opts.headers or {}) do
        parts[#parts + 1] = "-H"
        parts[#parts + 1] = shell_escape(name .. ": " .. value)
    end
    -- `--` ends the options, so a URL that starts with "-" is not read as one.
    parts[#parts + 1] = "--"
    parts[#parts + 1] = shell_escape(url)

    local pipe = io.popen(table.concat(parts, " ") .. " 2>/dev/null")
    if not pipe then
        os.remove(body_file)
        return nil, "cannot spawn curl"
    end
    local code = tonumber((pipe:read("*a") or ""):match("%d+"))
    pipe:close()

    local file = io.open(body_file, "r")
    local body = file and file:read("*a") or nil
    if file then file:close() end
    os.remove(body_file)

    if not code or code == 0 then return nil, "request failed (no response)" end
    if code < 200 or code >= 300 then
        return nil, "HTTP " .. code, code
    end
    return body, nil, code
end

local KoreaderTransport = {}
KoreaderTransport.__index = KoreaderTransport

function KoreaderTransport:get(url, opts)
    opts = opts or {}
    local scheme = http_scheme(url)
    if not scheme then return nil, "unsupported protocol" end
    local timeout = parse_timeout(opts.timeout)
    if not timeout then return nil, "invalid timeout" end
    if not valid_headers(opts.headers) then return nil, "invalid header" end
    local user_agent = opts.user_agent
    if user_agent == nil then user_agent = self.user_agent end
    if not valid_header_value(user_agent) then return nil, "invalid header" end
    local ltn12 = require("ltn12")
    local socketutil = require("socketutil")
    local client = scheme == "https" and require("ssl.https") or require("socket.http")

    local headers = { ["User-Agent"] = user_agent }
    for name, value in pairs(opts.headers or {}) do headers[name] = value end

    local sink = {}
    socketutil:set_timeout(timeout, timeout)
    local called_ok, ok, code = pcall(client.request, {
        url = url,
        method = "GET",
        headers = headers,
        sink = ltn12.sink.table(sink),
    })
    socketutil:reset_timeout()

    if not called_ok then return nil, tostring(ok or "request failed") end
    if not ok then return nil, tostring(code or "request failed") end
    code = tonumber(code)
    if not code or code < 200 or code >= 300 then
        return nil, "HTTP " .. tostring(code), code
    end
    return table.concat(sink), nil, code
end

--- `kind` is "auto", "curl", "koreader", or a table implementing `get`.
-- "auto" prefers KOReader's own stack when it is loadable, because that is the
-- one that honours the device's network settings.
function Transport.new(kind, opts)
    opts = opts or {}
    local user_agent = opts.user_agent or "shoutkit.koplugin/0.1.0"

    if type(kind) == "table" then return kind end

    if kind == nil or kind == "auto" then
        kind = pcall(require, "socketutil") and "koreader" or "curl"
    end

    if kind == "koreader" then
        return setmetatable({ user_agent = user_agent, kind = "koreader" }, KoreaderTransport)
    end
    return setmetatable({ user_agent = user_agent, kind = "curl" }, CurlTransport)
end

return Transport
