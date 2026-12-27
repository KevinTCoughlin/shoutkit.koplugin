--[[--
The song in a stream's ICY title, as something fit to show.

mpv hands over the value of `StreamTitle='...'` as it came off the wire, and
stations put more in there than "Artist - Title":

  * Triton Digital: `text="Artist - Title" song_spot="M" MediaBaseId="..."`;
  * iHeart: an empty artist wrapping a Triton cue block,
    ` - text="Spot Block End" amgTrackId="..."`, which describes an ad break,
    not a song;
  * split fields: `title="Song",artist="Name"`.

Shown as they came, the now-playing screen read `text="Spot Block End"
amgTrackId="..."` as the song. The rules follow the ShoutKit Android, iOS and
browser-extension parsers (shoutkit-browser-extension#285): a value ends at a
field boundary, combined fields are parsed again up to four layers, ad cues and
leftover `key="` text are hidden.

Pure: no widgets, no I/O, tested directly (spec/icy_spec.lua).
]]

local Icy = {}

--- Nested dialects go one level deep; this only stops a pathological title.
local MAX_DEPTH = 4

--- An ICY metadata block is at most 255 * 16 bytes; anything longer is not one.
local MAX_LENGTH = 4080

--- Keys that are wire format even as the only field in a title.
local SINGLE_FIELD_KEYS = {
    streamtitle = true, streamurl = true, title = true, artist = true, album = true, text = true,
}

--- Fields that bundle "Artist - Title", in priority order.
local COMBINED_KEYS = { "streamtitle", "text" }

--- Triton ad-break cues.
local AD_CUES = { ["spot block start"] = true, ["spot block end"] = true }

local function trim(text)
    local first = text:find("%S")
    if not first then return "" end
    local last = #text
    while last > first do
        local byte = text:byte(last)
        if byte == 32 or (byte >= 9 and byte <= 13) then
            last = last - 1
        else
            break
        end
    end
    return text:sub(first, last)
end

local function is_separator(byte)
    return byte == 59 or byte == 44 or byte == 32 or (byte >= 9 and byte <= 13) -- ; , space \t-\r
end

local function is_key_byte(byte)
    return byte == 95 -- _
        or (byte >= 48 and byte <= 57)
        or (byte >= 65 and byte <= 90)
        or (byte >= 97 and byte <= 122)
end

--- True at the end of `text`, or where a `key=` field starts after any
-- separators from `index` on.
local function field_boundary(text, index)
    local length = #text
    while index <= length and is_separator(text:byte(index)) do index = index + 1 end
    if index > length then return true end
    local key_end = index
    while key_end <= length and is_key_byte(text:byte(key_end)) do key_end = key_end + 1 end
    if key_end == index then return false end
    -- Match the whitespace trimmed from keys by split_fields.
    return text:find("^%s*=", key_end) ~= nil
end

--- The index of the quote that ends a value starting at `from`. An apostrophe
-- inside a title (`Don't Stop`) is kept: no `;` or field follows it.
local function closing_quote(text, from, quote)
    local search = from
    while true do
        local index = text:find(quote, search, true)
        if not index then return nil end
        if text:find("^%s*;", index + 1) or field_boundary(text, index + 1) then return index end
        search = index + 1
    end
end

--- Lower-cased fields, or nil when the text is not wire format: it does not
-- start with `key=`, or it is one field whose key means nothing on its own
-- (`E=MC2 - Song`).
local function split_fields(raw)
    local fields, count = {}, 0
    local function set(key, value)
        if fields[key] == nil then count = count + 1 end
        fields[key] = value
    end
    local cursor, length = 1, #raw
    while cursor <= length do
        while cursor <= length and is_separator(raw:byte(cursor)) do cursor = cursor + 1 end
        if cursor > length then break end
        local equals = raw:find("=", cursor, true)
        -- Trailing text after the last field: keep what was read.
        if not equals and count > 0 then break end
        if not equals or equals <= cursor then return nil end
        local key = trim(raw:sub(cursor, equals - 1)):lower()
        if not key:find("^[%w_]+$") then return nil end
        cursor = equals + 1
        -- Skip whitespace after `=` before inspecting an opening quote,
        -- matching the whitespace already allowed before `=`.
        while cursor <= length do
            local byte = raw:byte(cursor)
            if byte == 32 or (byte >= 9 and byte <= 13) then
                cursor = cursor + 1
            else
                break
            end
        end
        local quote = raw:sub(cursor, cursor)
        if quote == "'" or quote == '"' then
            cursor = cursor + 1
            local close = closing_quote(raw, cursor, quote)
            if not close then
                set(key, raw:sub(cursor))
                break
            end
            set(key, raw:sub(cursor, close - 1))
            cursor = close + 1
        else
            -- An unquoted value can hold spaces and commas of its own; it
            -- ends at a `;` or `,` that starts another field, or at the end.
            local stop = cursor
            while stop <= length do
                local byte = raw:byte(stop)
                if (byte == 59 or byte == 44) and field_boundary(raw, stop + 1) then break end
                stop = stop + 1
            end
            set(key, raw:sub(cursor, stop - 1))
            cursor = stop
        end
    end
    if count == 0 then return nil end
    if count < 2 then
        local key = next(fields)
        if not SINGLE_FIELD_KEYS[key] then return nil end
    end
    return fields
end

--- Splits at the first " - " of the untrimmed value: trimming first would turn
-- an empty artist (` - Title`, which is also how iHeart hides a cue block) into
-- the title `- Title`.
local function split_artist_title(value)
    local separator = value:find(" - ", 1, true)
    if not separator then return { title = trim(value), artist = "" } end
    return { title = trim(value:sub(separator + 3)), artist = trim(value:sub(1, separator - 1)) }
end

--- `="` or `='` left in a title is wire format that did not come apart.
local function has_soup(value)
    return value:find('="', 1, true) ~= nil or value:find("='", 1, true) ~= nil
end

local function track_or_nil(track)
    if track.artist == "" and AD_CUES[track.title:lower()] then return nil end
    if track.title ~= "" or track.artist ~= "" then return track end
    return nil
end

local function parse_layer(raw, depth)
    if depth >= MAX_DEPTH then return nil end
    local fields = split_fields(raw)
    if fields then
        for _, key in ipairs(COMBINED_KEYS) do
            if fields[key] ~= nil and trim(fields[key]) ~= "" then
                return parse_layer(fields[key], depth + 1)
            end
        end
        if fields.title or fields.artist then
            local track = { title = trim(fields.title or ""), artist = trim(fields.artist or "") }
            if has_soup(track.title) or has_soup(track.artist) then return nil end
            return track_or_nil(track)
        end
        -- Wire format with no title in it (a cue's track id and length).
        return nil
    end
    local track = split_artist_title(raw)
    if has_soup(track.artist) then return nil end
    if track.title == "" then return track_or_nil(track) end
    -- A leading " - " hid a nested block from split_fields.
    if split_fields(track.title) then return parse_layer(track.title, depth + 1) end
    if has_soup(track.title) then return nil end
    return track_or_nil(track)
end

--- { title =, artist = } for an ICY title, or nil when it carries no song.
function Icy.parse(raw)
    if type(raw) ~= "string" then return nil end
    -- Not trimmed: a leading " - " is an empty artist, and trimming it away
    -- turned the title into "- Title" and hid iHeart's nested cue block.
    raw = raw:sub(1, MAX_LENGTH):gsub("%z", "")
    if not raw:find("%S") then return nil end
    return parse_layer(raw, 0)
end

--- The line to show for an ICY title: "Artist - Title", either half alone, or
-- nil when there is no song to show.
function Icy.title(raw)
    local track = Icy.parse(raw)
    if not track then return nil end
    if track.artist == "" then return track.title end
    if track.title == "" then return track.artist end
    return track.artist .. " - " .. track.title
end

return Icy
