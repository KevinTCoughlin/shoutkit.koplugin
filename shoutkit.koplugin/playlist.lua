--[[--
Turns a directory link into something a player can actually open.

A meaningful share of Radio-Browser URLs are not streams but one-line playlist
files -- PLS or M3U -- wrapping the real stream. Some backends unwrap those
themselves (mpv and GStreamer do); the ALSA/decoder-daemon route does not. So
resolution happens here, once, above the backend seam, and every backend gets
handed a direct URL.

The trap this module exists to avoid: **.m3u8 is not an M3U playlist.** It is an
HLS manifest, and the player must be given the manifest URL, not the first
segment inside it. Unwrapping one yields a two-second audio chunk that plays and
then stops, which looks exactly like a flaky station. `is_hls` from the
directory, the `.m3u8` extension and the HLS content types are all checked.
]]

local Station = require("directory.station")

local Playlist = {}

--- Keys are lower case: MIME types are case-insensitive, and `classify`
-- lower-cases before looking up. `application/x-mpegurl` is sent both for plain
-- M3U and (as Apple's `x-mpegURL`) for HLS, so it is treated as M3U and the
-- fetched body decides: `resolve` hands back the original URL for anything
-- carrying HLS `#EXT-X-` tags, so a misclassified manifest still plays.
Playlist.PLAYLIST_CONTENT_TYPES = {
    ["audio/x-scpls"] = "pls",
    ["application/pls+xml"] = "pls",
    ["audio/x-mpegurl"] = "m3u",
    ["audio/mpegurl"] = "m3u",
    ["application/x-mpegurl"] = "m3u",
    ["application/vnd.apple.mpegurl"] = "hls",
}

--- Strips the query string and fragment before looking at the extension, so
-- `...stream.m3u?token=abc` is still recognised.
local function extension_of(url)
    local path = tostring(url or ""):gsub("#.*$", ""):gsub("%?.*$", "")
    return (path:match("%.([%w]+)$") or ""):lower()
end

--- "pls", "m3u", "hls" or nil.
-- `content_type` wins over the extension when both are known, because servers
-- are more reliable about the former than URLs are about the latter.
function Playlist.classify(url, content_type)
    if content_type then
        local bare = tostring(content_type):gsub(";.*$", ""):gsub("%s", "")
        local kind = Playlist.PLAYLIST_CONTENT_TYPES[bare:lower()]
        if kind then return kind end
    end
    local ext = extension_of(url)
    if ext == "pls" then return "pls" end
    if ext == "m3u8" then return "hls" end
    if ext == "m3u" then return "m3u" end
    return nil
end

--- True when the URL should be fetched and unwrapped. HLS never should.
function Playlist.needs_resolution(url, content_type, is_hls)
    if is_hls then return false end
    local kind = Playlist.classify(url, content_type)
    return kind == "pls" or kind == "m3u"
end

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

--- A UTF-8 byte-order mark, which Windows tools put at the start of a playlist
-- and which would otherwise glue itself to the first entry.
local BOM = "\239\187\191"

local function strip_bom(body)
    if body:sub(1, 3) == BOM then return body:sub(4) end
    return body
end

--- Extracts every stream URL from a PLS body, in FileN order.
local function parse_pls(body)
    local entries = {}
    for line in body:gmatch("[^\r\n]+") do
        line = trim(line)
        local index, raw_url = line:match("^[Ff][Ii][Ll][Ee](%d+)%s*=%s*(.+)$")
        if index then
            local url = Station.stream_url(raw_url)
            if url then
                entries[#entries + 1] = { index = tonumber(index), url = url }
            end
        end
    end
    table.sort(entries, function(a, b) return a.index < b.index end)
    local urls = {}
    for _, entry in ipairs(entries) do urls[#urls + 1] = entry.url end
    return urls
end

--- Extracts every stream URL from an M3U body, skipping #EXT directives and
-- comments. Relative entries are dropped rather than guessed at: a relative
-- path in a radio M3U is almost always a local-file playlist that leaked into
-- the directory, and resolving it would produce a URL that 404s.
local function parse_m3u(body)
    local urls = {}
    for line in body:gmatch("[^\r\n]+") do
        line = trim(line)
        if line ~= "" and line:sub(1, 1) ~= "#" then
            local url = Station.stream_url(line)
            if url then urls[#urls + 1] = url end
        end
    end
    return urls
end

--- Returns the list of stream URLs inside a playlist body.
function Playlist.parse(body, kind)
    if type(body) ~= "string" or body == "" then return {} end
    body = strip_bom(body)
    if kind == "pls" then return parse_pls(body) end
    if kind == "m3u" then return parse_m3u(body) end
    -- Unknown kind: sniff. A PLS always carries a [playlist] section header
    -- on its own line (allowing leading blank lines or ; comments); matching
    -- anywhere in the body misclassified M3U files mentioning "[playlist]".
    for line in body:gmatch("[^\r\n]+") do
        line = trim(line)
        if line ~= "" and line:sub(1, 1) ~= ";" then
            if line:lower() == "[playlist]" then return parse_pls(body) end
            break
        end
    end
    return parse_m3u(body)
end

--- Resolves `url` to a direct stream URL, fetching it if it is a playlist.
--
-- `opts.is_hls` should be the directory's own flag. `opts.depth` guards against
-- a playlist that points at itself, which exists in the wild.
--
-- Returns url, kind_or_nil. Never returns nil for the URL: an unresolvable
-- playlist falls back to the original, on the theory that the backend may well
-- unwrap it itself, and failing loudly here would hide stations that work.
function Playlist.resolve(url, transport, opts)
    opts = opts or {}
    if not Playlist.needs_resolution(url, opts.content_type, opts.is_hls) then
        return url, nil
    end

    local depth = opts.depth or 0
    if depth >= 2 then return url, nil end

    local body, err = transport:get(url, { timeout = opts.timeout or 10 })
    if not body then return url, err end

    local kind = Playlist.classify(url, opts.content_type)
    -- An HLS manifest behind an .m3u URL or an M3U content type. Its entries
    -- are segments, and the first one plays for a few seconds and stops; the
    -- player needs the manifest itself.
    if kind ~= "pls" and type(body) == "string" and body:find("#EXT-X-", 1, true) then
        return url, nil
    end
    local entries = Playlist.parse(body, kind)
    if #entries == 0 then return url, "playlist contained no stream" end

    local first = entries[1]
    -- A playlist whose first entry is itself another playlist: one more hop.
    if Playlist.needs_resolution(first, nil, false) then
        return Playlist.resolve(first, transport, {
            depth = depth + 1,
            timeout = opts.timeout,
        })
    end
    return first, nil
end

return Playlist
