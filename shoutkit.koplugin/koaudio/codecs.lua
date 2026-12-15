--[[--
Codec names, and whether a backend can play one.

Backends differ in what they decode. mpv plays anything ffmpeg does; the
GStreamer chain on an MTK Kobo has `mpg123audiodec` and nothing else, so it
plays MP3 and only MP3. A backend says which codecs it plays with a `codecs`
set (see docs/BACKENDS.md); a backend without one plays whatever it is given.

The other half is the item's codec, and that comes from places nobody here
controls: Radio-Browser's `codec` field ("MP3", "AAC+", "MP3,H.264",
"UNKNOWN", ""), a podcast enclosure's MIME type ("audio/mpeg", "audio/x-m4a"),
or mpv's decoder name ("mp3float"). Everything is reduced to one short name
here, so the comparison is made once and the same way everywhere.

The directory's field is volunteer data and can be wrong or missing. So a
missing or unrecognised codec is "unknown", never "unplayable": a station is
only hidden on the strength of a codec we recognise and the backend lacks.
A listing that turns out to be wrong is caught when the stream starts (the
GStreamer control script sniffs the first bytes) and reported then.
]]

local Codecs = {}

--- Canonical names and every spelling that maps to them.
local ALIASES = {
    mp3 = "mp3", mpeg = "mp3", mpga = "mp3", mp3float = "mp3", ["mpeg audio"] = "mp3",
    ["audio/mpeg"] = "mp3", ["audio/mp3"] = "mp3", ["audio/mpeg3"] = "mp3",
    ["audio/x-mpeg"] = "mp3", ["audio/x-mp3"] = "mp3", ["audio/mpg"] = "mp3",
    mp2 = "mp3", mp1 = "mp3", -- MPEG layers I and II: mpg123 decodes them too

    aac = "aac", ["aac+"] = "aac", aacp = "aac", ["he-aac"] = "aac", heaac = "aac",
    ["he-aacv2"] = "aac", ["aac-lc"] = "aac", mp4a = "aac", m4a = "aac", mp4 = "aac",
    ["audio/aac"] = "aac", ["audio/aacp"] = "aac", ["audio/x-aac"] = "aac",
    ["audio/mp4"] = "aac", ["audio/x-m4a"] = "aac", ["audio/m4a"] = "aac",

    ogg = "ogg", vorbis = "ogg", ["audio/ogg"] = "ogg", ["audio/vorbis"] = "ogg",
    ["application/ogg"] = "ogg", ["audio/x-vorbis"] = "ogg",

    opus = "opus", ["audio/opus"] = "opus",
    flac = "flac", ["audio/flac"] = "flac", ["audio/x-flac"] = "flac",
    wma = "wma", ["audio/x-ms-wma"] = "wma",
}

--- Display names, for messages and list rows.
Codecs.LABELS = {
    mp3 = "MP3", aac = "AAC", ogg = "Ogg Vorbis", opus = "Opus", flac = "FLAC", wma = "WMA",
}

--- Video codecs that Radio-Browser lists alongside the audio one for video
-- streams ("MP3,H.264"). They say nothing about the audio, so they are skipped.
local VIDEO = { ["h.264"] = true, h264 = true, avc = true, hevc = true, ["h.265"] = true,
    h265 = true, vp8 = true, vp9 = true, theora = true, av1 = true, flv = true }

--- One codec name, or nil when the value names none we recognise.
-- Accepts anything: a value of the wrong type is nil, not an error.
function Codecs.normalize(value)
    if type(value) ~= "string" then return nil end
    if #value > 200 then return nil end
    local lowered = value:lower()
    for part in lowered:gmatch("[^,;|]+") do
        -- "audio/mpeg; charset=..." and stray whitespace both reduce to the name.
        part = part:match("^%s*(.-)%s*$")
        local name = ALIASES[part]
        if name then return name end
        if part ~= "" and not VIDEO[part] then
            -- "audio/mpeg codecs=mp3" and the like: try the first word alone.
            local first = part:match("^([%w%./%+%-]+)")
            if first and ALIASES[first] then return ALIASES[first] end
        end
    end
    return nil
end

--- The display name for any codec value: the canonical label when we know it,
-- otherwise nil.
function Codecs.label(value)
    local name = Codecs.normalize(value)
    return name and Codecs.LABELS[name] or nil
end

--- A set of canonical names from a list of spellings. nil stays nil, which
-- means "no restriction".
function Codecs.set(list)
    if type(list) ~= "table" then return nil end
    local set = {}
    for key, value in pairs(list) do
        local name = Codecs.normalize(type(key) == "string" and value == true and key or value)
        if name then set[name] = true end
    end
    return set
end

--- "playable", "unplayable" or "unknown" for one codec value against a
-- backend's set. With no set, everything is playable: the backend has not
-- said it is picky. With a set, only a recognised codec outside it is
-- unplayable; a missing or unrecognised one is unknown.
function Codecs.verdict(value, accepts)
    if accepts == nil then return "playable" end
    local name = Codecs.normalize(value)
    if not name then return "unknown" end
    if accepts[name] then return "playable" end
    return "unplayable"
end

--- "MP3", or "MP3 and AAC": what a backend's set says it plays, for messages.
function Codecs.describe(accepts)
    if type(accepts) ~= "table" then return nil end
    local names = {}
    for name in pairs(accepts) do
        if Codecs.LABELS[name] then names[#names + 1] = Codecs.LABELS[name] end
    end
    if #names == 0 then return nil end
    table.sort(names)
    if #names == 1 then return names[1] end
    return table.concat(names, ", ", 1, #names - 1) .. " and " .. names[#names]
end

return Codecs
