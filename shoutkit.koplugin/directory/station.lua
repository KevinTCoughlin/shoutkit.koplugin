--[[--
The normalized station model.

Radio-Browser's JSON carries about thirty fields, half of them legacy or
bookkeeping. This flattens it to what a player and a list row actually need,
and -- more importantly -- makes the decisions that must not be made twice:

  * which URL to play (`url_resolved` when the server has followed the
    redirects for us, `url` otherwise);
  * whether the entry is an HLS manifest, which must *not* be unwrapped as a
    playlist even though it ends in .m3u8;
  * tags as a list rather than a comma-joined string.
]]

local Station = {}
Station.__index = Station

--- Strips leading and trailing whitespace in linear time. `gsub("%s+$", "")`
-- restarts its scan at every space in a run, so a long run of inner spaces
-- (one hostile line) costs quadratic time; this walks back from the end once.
local function trim(text)
    local first = text:find("%S")
    if not first then return "" end
    local last = #text
    while last > first do
        local byte = text:byte(last)
        -- %s in Lua's patterns: space, and \t \n \v \f \r (9-13).
        if byte == 32 or (byte >= 9 and byte <= 13) then
            last = last - 1
        else
            break
        end
    end
    return text:sub(first, last)
end

--- A record field as display text, or nil. The API is volunteer-run and a
-- mirror can return a number, a boolean or a nested object where a string
-- belongs; letting one through would raise in string concatenation later.
local function text_field(value)
    if type(value) == "string" then return value end
    if type(value) == "number" then return tostring(value) end
    return nil
end

--- `value`, trimmed, if it is a URL a player can be given, else nil: http,
-- https or rtsp, with no control characters. A directory record or a settings
-- file is not trusted to hold one. The URL ends up as an argument to mpv,
-- curl and wget, and each of them reads an argument that starts with "-" as
-- an option: "--log-file=<path>" as a station's URL had mpv overwrite that
-- file with its log. A
-- newline would also start a line of its own in the backends' line-based
-- command files.
local function stream_url(value)
    if type(value) ~= "string" then return nil end
    value = trim(value)
    if value:find("%c") then return nil end
    local scheme, authority = value:match("^(%a[%w+.-]*)://([^/?#]+)")
    if not scheme or not authority:match("^[^/%s?#:@]") or authority:find("%s") then return nil end
    scheme = scheme:lower()
    if scheme ~= "http" and scheme ~= "https" and scheme ~= "rtsp" then return nil end
    local hostport = authority:gsub("^.*@", "")
    local host, rest
    if hostport:sub(1, 1) == "[" then
        host, rest = hostport:match("^(%[[%x:%.]+%])(.*)$")
        if not host or (not host:find("%x") and host ~= "[::]") then return nil end
    else
        host, rest = hostport:match("^([^:]+)(.*)$")
        if not host or host == "" then return nil end
    end
    if rest ~= "" then
        local port = rest:match("^:(%d+)$")
        if not port or tonumber(port) < 1 or tonumber(port) > 65535 then return nil end
    end
    return value
end
Station.stream_url = stream_url

local function split_tags(tags)
    local out = {}
    tags = text_field(tags)
    if not tags or tags == "" then return out end
    for tag in tags:gmatch("[^,]+") do
        tag = trim(tag)
        if tag ~= "" then out[#out + 1] = tag end
    end
    return out
end

--- A count field as a finite, non-negative whole number; anything else is 0.
local function count_field(value)
    value = tonumber(value)
    if not value or value ~= value or value < 0 or value == math.huge then return 0 end
    return math.floor(value)
end

--- Builds a Station from one Radio-Browser search result.
-- Returns nil for a record with nothing playable, so callers can filter with
-- a single pass and never carry an unplayable row into the UI.
function Station.from_api(record)
    if type(record) ~= "table" then return nil end
    -- `url_resolved` is the server's already-followed version and is what the
    -- API docs tell clients to prefer; it is empty for stations never checked.
    local url = stream_url(record.url_resolved) or stream_url(record.url)
    if not url then return nil end

    local name = text_field(record.name)
    return setmetatable({
        uuid = type(record.stationuuid) == "string" and record.stationuuid ~= "" and record.stationuuid or nil,
        name = (name and name ~= "") and name or "(unnamed station)",
        url = url,
        homepage = text_field(record.homepage),
        favicon = text_field(record.favicon),
        tags = split_tags(record.tags),
        country = text_field(record.country),
        countrycode = text_field(record.countrycode),
        language = text_field(record.language),
        codec = text_field(record.codec),
        bitrate = count_field(record.bitrate),
        votes = count_field(record.votes),
        clickcount = count_field(record.clickcount),
        -- 1 means the directory's own checker last reached it. A 0 here is the
        -- single best predictor of a station that will not play.
        working = record.lastcheckok == 1,
        is_hls = record.hls == 1,
    }, Station)
end

--- The subtitle for a list row: the few facts that help someone choose.
-- Also called on stations rebuilt from saved settings, so it checks types
-- itself rather than trusting from_api to have been the constructor.
function Station:describe()
    local parts = {}
    local countrycode = text_field(self.countrycode)
    if countrycode and countrycode ~= "" then parts[#parts + 1] = countrycode end
    local codec = text_field(self.codec)
    if codec and codec ~= "" then
        local bitrate = tonumber(self.bitrate) or 0
        if bitrate > 0 then codec = codec .. " " .. bitrate .. "k" end
        parts[#parts + 1] = codec
    end
    local tags = {}
    if type(self.tags) == "table" then
        for _, tag in ipairs(self.tags) do
            tag = text_field(tag)
            if tag and tag ~= "" then tags[#tags + 1] = tag end
            if #tags == 3 then break end
        end
    end
    if #tags > 0 then
        parts[#parts + 1] = table.concat(tags, ", ")
    end
    return table.concat(parts, " \194\183 ")
end

--- The item to hand to a koaudio Player.
function Station:to_item()
    return {
        url = self.url,
        title = self.name,
        kind = "stream",
        station_uuid = self.uuid,
        is_hls = self.is_hls,
    }
end

--- Everything needed to rebuild this station from settings, with no API call.
function Station:serialize()
    return {
        uuid = self.uuid, name = self.name, url = self.url,
        homepage = self.homepage, favicon = self.favicon,
        tags = self.tags, country = self.country, countrycode = self.countrycode,
        language = self.language, codec = self.codec, bitrate = self.bitrate,
        votes = self.votes, clickcount = self.clickcount,
        working = self.working, is_hls = self.is_hls,
    }
end

--- Rebuilds a Station from a saved record, or returns nil.
-- Settings files are hand-editable and survive across plugin versions, so a
-- record is checked field by field and copied, never trusted or adopted: a
-- number where the URL belongs would otherwise reach the playlist parser and
-- raise there, far from the cause.
function Station.deserialize(saved)
    if type(saved) ~= "table" then return nil end
    local url = stream_url(saved.url)
    if not url then return nil end

    local tags = {}
    if type(saved.tags) == "table" then
        for _, tag in ipairs(saved.tags) do
            tag = text_field(tag)
            if tag and tag ~= "" then tags[#tags + 1] = tag end
        end
    end
    local name = text_field(saved.name)

    return setmetatable({
        uuid = type(saved.uuid) == "string" and saved.uuid ~= "" and saved.uuid or nil,
        name = (name and name ~= "") and name or "(unnamed station)",
        url = url,
        homepage = text_field(saved.homepage),
        favicon = text_field(saved.favicon),
        tags = tags,
        country = text_field(saved.country),
        countrycode = text_field(saved.countrycode),
        language = text_field(saved.language),
        codec = text_field(saved.codec),
        bitrate = count_field(saved.bitrate),
        votes = count_field(saved.votes),
        clickcount = count_field(saved.clickcount),
        working = saved.working == true,
        is_hls = saved.is_hls == true,
    }, Station)
end

return Station
