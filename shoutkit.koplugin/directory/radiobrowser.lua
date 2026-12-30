--[[--
Radio-Browser directory client.

Radio-Browser is the community station directory Radio-Browser-backed clients
use (including ShoutKit's own `RadioDirectory`): free, no API key, ~50k
stations. It is also a volunteer-run cluster of mirrors, and the docs are
explicit that "any of them may go down in the future", so a client that hardcodes
one host is a client that breaks.

This differs from KinAMP's approach on purpose. KinAMP ships a frozen 3.4 MB
JSON dump of the directory and greps it on device: no network needed, but no
tags, no countries, no codec filter, no vote counts, and it goes stale. This
queries the live API instead, which is what makes faceted browsing possible at
all -- at the cost of needing a working connection at browse time.

Etiquette the API asks of clients, all implemented here:
  * send a real, identifying User-Agent (enforced: see `new`);
  * report a click to /json/url/<uuid> whenever the user actually plays a
    station, which is how the directory's popularity ranking stays meaningful;
  * use the UUID fields, never the legacy integer ids.
]]

local Json = require("lib.json")
local Station = require("directory.station")
local Transport = require("directory.transport")

local RadioBrowser = {}
RadioBrowser.__index = RadioBrowser

RadioBrowser.DISCOVERY_URL = "https://all.api.radio-browser.info/json/servers"

--- Used when discovery itself fails. `all.api` is round-robin DNS across the
-- live mirrors, so it is the best single guess; the named hosts are there for
-- the case where that record is the thing that is broken.
RadioBrowser.FALLBACK_MIRRORS = {
    "all.api.radio-browser.info",
    "de1.api.radio-browser.info",
    "de2.api.radio-browser.info",
    "at1.api.radio-browser.info",
}

local RESERVED = {
    [" "] = "%20",
}

local function urlencode(value)
    return (tostring(value):gsub("[^%w%-%._~]", function(char)
        return RESERVED[char] or string.format("%%%02X", char:byte())
    end))
end

local function build_query(params)
    if not params or next(params) == nil then return "" end
    local keys = {}
    for key in pairs(params) do keys[#keys + 1] = key end
    -- Sorted so a given request produces a byte-identical URL every time,
    -- which makes caching and test assertions possible.
    table.sort(keys)
    local parts = {}
    for _, key in ipairs(keys) do
        local value = params[key]
        if type(value) == "boolean" then value = value and "true" or "false" end
        parts[#parts + 1] = urlencode(key) .. "=" .. urlencode(value)
    end
    return "?" .. table.concat(parts, "&")
end

local function shuffle(list)
    for i = #list, 2, -1 do
        local j = math.random(i)
        list[i], list[j] = list[j], list[i]
    end
    return list
end

--- True when `name` is a bare DNS hostname safe to put after `https://`.
-- Discovery is a public endpoint, so a row carrying `/`, `?`, `#`, `@`, `:`,
-- whitespace or control characters must not steer requests to another host or path.
local function is_mirror_host(name)
    if type(name) ~= "string" or name == "" or #name > 253 then return false end
    if name:find("..", 1, true) then return false end
    for label in (name .. "."):gmatch("([^.]*)%.") do
        if label == "" or #label > 63 then return false end
        if not label:match("^[%w][%w%-]*[%w]$") and not label:match("^[%w]$") then
            return false
        end
    end
    return true
end

function RadioBrowser.new(opts)
    opts = opts or {}
    local user_agent = opts.user_agent or "shoutkit.koplugin/0.1.0"
    return setmetatable({
        user_agent = user_agent,
        transport = Transport.new(opts.transport, { user_agent = user_agent }),
        timeout = opts.timeout or 20,
        _mirrors = opts.mirrors,
        -- Mirrors are rediscovered at most this often; the cluster membership
        -- changes on the order of months, not minutes.
        _mirrors_fetched_at = opts.mirrors and os.time() or nil,
        mirror_ttl = opts.mirror_ttl or 24 * 60 * 60,
    }, RadioBrowser)
end

--- The mirror list, in the order this client will try them.
-- Discovery failure is not an error: we fall back and carry on.
function RadioBrowser:mirrors()
    local fresh = self._mirrors_fetched_at
        and (os.time() - self._mirrors_fetched_at) < self.mirror_ttl
    if self._mirrors and fresh then return self._mirrors end

    local body = self.transport:get(RadioBrowser.DISCOVERY_URL, {
        timeout = self.timeout,
        user_agent = self.user_agent,
    })
    local servers = body and Json.decode(body)

    local names, seen = {}, {}
    if type(servers) == "table" then
        for _, server in ipairs(servers) do
            -- Each mirror appears once per address family; we want hostnames.
            local name = type(server) == "table" and server.name
            if is_mirror_host(name) and not seen[name] then
                seen[name] = true
                names[#names + 1] = name
            end
        end
    end

    if #names == 0 then
        names = {}
        for _, name in ipairs(RadioBrowser.FALLBACK_MIRRORS) do names[#names + 1] = name end
    else
        shuffle(names)
    end

    self._mirrors = names
    self._mirrors_fetched_at = os.time()
    return names
end

--- Issues `path` against each mirror in turn until one answers.
-- Returns decoded, err, status. A mirror that returns malformed JSON is
-- treated as a failed mirror, not a failed request, because that is what it
-- is. HTTP 429 is the exception that stops the failover: being rate-limited is
-- about us, not the mirror, and asking the next one is exactly what a rate
-- limit is there to prevent.
function RadioBrowser:request(path, params)
    local query = build_query(params)
    local errors = {}

    for _, mirror in ipairs(self:mirrors()) do
        local url = "https://" .. mirror .. path .. query
        local body, err, status = self.transport:get(url, {
            timeout = self.timeout,
            user_agent = self.user_agent,
        })
        if tonumber(status) == 429 then
            return nil, mirror .. ": " .. tostring(err or "HTTP 429"), 429
        end
        if body then
            local decoded, decode_err = Json.decode(body)
            if decoded then return decoded end
            errors[#errors + 1] = mirror .. ": " .. tostring(decode_err)
        else
            errors[#errors + 1] = mirror .. ": " .. tostring(err)
        end
    end

    return nil, "all mirrors failed (" .. table.concat(errors, "; ") .. ")"
end

local ORDER_FIELDS = {
    name = true, votes = true, clickcount = true, clicktrend = true,
    bitrate = true, random = true, lastcheckok = true, country = true,
}

--- Faceted station search. Every field is optional.
--
--   name, country, countrycode, state, language, tag  -- substring match
--   tag_list                                          -- table, ANDed
--   codec                                             -- "MP3", "AAC", ...
--   bitrate_min, bitrate_max
--   order        -- one of ORDER_FIELDS, default "clickcount"
--   reverse      -- default true, i.e. most popular first
--   limit, offset
--   include_broken -- default false; see Station.working
--
-- Returns a list of Station, or nil plus an error.
function RadioBrowser:search(opts)
    opts = opts or {}
    local params = {
        limit = opts.limit or 60,
        offset = opts.offset or 0,
        hidebroken = not opts.include_broken,
    }

    local order = opts.order or "clickcount"
    if not ORDER_FIELDS[order] then
        return nil, "unsupported order: " .. tostring(order)
    end
    params.order = order
    params.reverse = (opts.reverse == nil) and true or opts.reverse

    if opts.name and opts.name ~= "" then params.name = opts.name end
    if opts.country and opts.country ~= "" then params.country = opts.country end
    if opts.countrycode and opts.countrycode ~= "" then params.countrycode = opts.countrycode end
    if opts.state and opts.state ~= "" then params.state = opts.state end
    if opts.language and opts.language ~= "" then params.language = opts.language end
    if opts.tag and opts.tag ~= "" then params.tag = opts.tag end
    if opts.tag_list and #opts.tag_list > 0 then
        params.tagList = table.concat(opts.tag_list, ",")
    end
    if opts.codec and opts.codec ~= "" then params.codec = opts.codec end
    if opts.bitrate_min then params.bitrateMin = opts.bitrate_min end
    if opts.bitrate_max then params.bitrateMax = opts.bitrate_max end

    local records, err = self:request("/json/stations/search", params)
    if not records then return nil, err end
    if type(records) ~= "table" then return nil, "unexpected response shape" end

    local stations = {}
    for _, record in ipairs(records) do
        local station = Station.from_api(record)
        -- from_api drops records with no playable URL; a directory entry that
        -- cannot be played is noise in a list someone has to scroll.
        if station then stations[#stations + 1] = station end
    end
    return stations
end

function RadioBrowser:top_clicked(limit)
    return self:search{ order = "clickcount", reverse = true, limit = limit }
end

function RadioBrowser:top_voted(limit)
    return self:search{ order = "votes", reverse = true, limit = limit }
end

--- A count field as a finite, non-negative whole number; anything else is 0.
local function count_field(value)
    value = tonumber(value)
    if not value or value ~= value or value < 0 or value == math.huge then return 0 end
    return math.floor(value)
end

--- The directory's tag vocabulary, most-used first, as { name =, count = }.
function RadioBrowser:tags(limit)
    local records, err = self:request("/json/tags", {
        order = "stationcount", reverse = true, limit = limit or 100, hidebroken = true,
    })
    if not records then return nil, err end
    if type(records) ~= "table" then return nil, "unexpected response shape" end
    local tags = {}
    for _, record in ipairs(records) do
        if type(record) == "table" and type(record.name) == "string" and record.name ~= "" then
            tags[#tags + 1] = { name = record.name, count = count_field(record.stationcount) }
        end
    end
    return tags
end

--- Countries, as { name =, code =, count = }.
function RadioBrowser:countries()
    local records, err = self:request("/json/countries", {
        order = "stationcount", reverse = true, hidebroken = true,
    })
    if not records then return nil, err end
    if type(records) ~= "table" then return nil, "unexpected response shape" end
    local countries = {}
    for _, record in ipairs(records) do
        if type(record) == "table" and type(record.name) == "string" and record.name ~= "" then
            countries[#countries + 1] = {
                name = record.name,
                code = type(record.iso_3166_1) == "string" and record.iso_3166_1 or nil,
                count = count_field(record.stationcount),
            }
        end
    end
    return countries
end

--- Reports that the user played this station, and returns the URL the directory
-- wants us to use. Best-effort by design: the click is courtesy to the
-- directory, never a precondition for playing, so a failure here is swallowed.
function RadioBrowser:click(uuid)
    if not uuid or uuid == "" then return nil end
    local response = self:request("/json/url/" .. urlencode(uuid))
    if type(response) == "table" then
        return Station.stream_url(response.url)
    end
    return nil
end

--- Upvotes a station. Returns true, message on success, or false, message,
-- reason, where reason is one of:
--
--   "already_voted"  the directory allows one vote per station per IP every
--                    ten minutes, and refuses the rest with `ok: false`
--   "rate_limited"   an HTTP 429 from the mirror
--   "rejected"       any other refusal (an unknown station, say)
--   "network"        no mirror answered
--   "invalid"        no UUID, or a reply of the wrong shape
function RadioBrowser:vote(uuid)
    if type(uuid) ~= "string" or uuid == "" then return false, "no uuid", "invalid" end
    local response, err, status = self:request("/json/vote/" .. urlencode(uuid))
    if not response then
        return false, err, status == 429 and "rate_limited" or "network"
    end
    if type(response) ~= "table" then return false, "unexpected response shape", "invalid" end
    local message = type(response.message) == "string" and response.message ~= ""
        and response.message or nil
    if response.ok == true or response.ok == "true" then
        return true, message or "voted"
    end
    message = message or "vote rejected"
    -- The server's wording is "you are voting for the same station too often";
    -- match loosely, since it is prose and not an error code.
    local lower = message:lower()
    if lower:find("too often", 1, true) or lower:find("already", 1, true) then
        return false, message, "already_voted"
    end
    return false, message, "rejected"
end

return RadioBrowser
