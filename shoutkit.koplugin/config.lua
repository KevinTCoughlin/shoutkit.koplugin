--[[--
Persisted settings and favourites.

Backed by KOReader's LuaSettings when running on device, and by an in-memory
table otherwise so the directory and playback code stay testable off-device.
Favourites are stored as serialized Stations rather than UUIDs: a favourite has
to be playable with the network down and the directory unreachable, which a
UUID alone is not.
]]

local Codecs = require("koaudio.codecs")
local Station = require("directory.station")

local Config = {}
Config.__index = Config

local DEFAULTS = {
    volume = 60,
    last_station = nil,
    -- Wi-Fi on an e-ink device is the dominant battery cost of streaming, so
    -- this is opt-in per session rather than something the plugin assumes.
    auto_connect = false,
    result_limit = 60,
    -- Directory lists hide stations whose codec the backend cannot decode
    -- (an AAC station on an MTK Kobo). On: list them anyway, marked.
    show_all_codecs = false,
    -- The one-time warning about the MediaTek Bluetooth driver; turned off
    -- once it has been shown, and back on from the settings menu.
    mtk_bluetooth_warning = true,
}

--- How many entries each history list keeps. Both are bounded because
-- LuaSettings rewrites the whole file on every save, and on an e-reader that
-- file sits on slow flash.
Config.RECENT_LIMIT = 20
Config.SEARCH_LIMIT = 15
--- Longer queries are cut, not refused: nobody types 200 characters on an
-- e-ink keyboard, so anything longer came from a paste or a corrupt file.
Config.SEARCH_MAX_LENGTH = 200
--- Codecs heard from streams that the directory got wrong, newest first.
-- Bounded for the same reason as the history lists.
Config.CODEC_NOTES_LIMIT = 100

local function open_store()
    local ok, LuaSettings = pcall(require, "luasettings")
    if not ok then return nil end
    local ok_storage, DataStorage = pcall(require, "datastorage")
    if not ok_storage then return nil end
    return LuaSettings:open(DataStorage:getSettingsDir() .. "/shoutkit.lua")
end

function Config.new()
    local self = setmetatable({ store = open_store(), memory = {} }, Config)
    return self
end

--- True when a stored value can stand in for `default`: the same type, and
-- for a number a finite one. A key without a default takes anything.
local function fits(value, default)
    if default == nil then return true end
    if type(value) ~= type(default) then return false end
    if type(value) == "number" then
        return value == value and value ~= math.huge and value ~= -math.huge
    end
    return true
end

--- The stored value, or the default when there is none. The settings file is
-- hand-editable, so a value of the wrong type for a key with a default reads
-- as the default: `volume = "80"` reached the backend as a string, and its
-- clamp raised comparing it with a number, so nothing would play.
function Config:get(key)
    local value
    if self.store then
        value = self.store:readSetting(key)
    else
        value = self.memory[key]
    end
    if value ~= nil and fits(value, DEFAULTS[key]) then return value end
    return DEFAULTS[key]
end

function Config:set(key, value)
    if self.store then
        self.store:saveSetting(key, value)
        self.store:flush()
    else
        self.memory[key] = value
    end
end

--- Favourites, newest first, as Station objects.
function Config:favourites()
    local saved = self:get("favourites")
    local stations = {}
    if type(saved) ~= "table" then return stations end
    for _, record in ipairs(saved) do
        local station = Station.deserialize(record)
        if station then stations[#stations + 1] = station end
    end
    return stations
end

--- Whether a saved favourite and a station are the same entry.
-- The directory UUID is the identity when both sides have one: the directory
-- lists the same stream under several entries, and two of them sharing a URL
-- are still two favourites. Only when neither has a UUID -- a station from
-- somewhere other than the directory -- does the URL stand in for it.
local function non_empty_uuid(entry)
    return type(entry.uuid) == "string" and entry.uuid ~= "" and entry.uuid or nil
end

local function same_station(saved, station)
    if type(saved) ~= "table" then return false end
    local saved_uuid = non_empty_uuid(saved)
    local station_uuid = non_empty_uuid(station)
    if saved_uuid and station_uuid then
        return saved_uuid == station_uuid
    end
    if not saved_uuid and not station_uuid then
        return saved.url ~= nil and saved.url == station.url
    end
    return false
end

function Config:is_favourite(station)
    if not station then return false end
    local list = self:get("favourites")
    if type(list) ~= "table" then return false end
    for _, saved in ipairs(list) do
        if same_station(saved, station) then return true end
    end
    return false
end

--- Adds or removes; returns true when the station is a favourite afterwards.
function Config:toggle_favourite(station)
    if not station then return false end
    local saved = self:get("favourites")
    if type(saved) ~= "table" then saved = {} end
    -- Every match goes, not just the first: a settings file holding the same
    -- station twice would otherwise still show it as a favourite after
    -- "Remove favourite".
    local kept, removed = {}, false
    for _, entry in ipairs(saved) do
        if same_station(entry, station) then
            removed = true
        else
            kept[#kept + 1] = entry
        end
    end
    if removed then
        self:set("favourites", kept)
        return false
    end
    saved = kept
    table.insert(saved, 1, station:serialize())
    self:set("favourites", saved)
    return true
end

--- The last thing played, so the plugin can offer to resume it, and the head
-- of the recently played list.
function Config:remember(station)
    if station and station.serialize then
        self:set("last_station", station:serialize())
        self:add_recent(station)
    end
end

--- A saved list as a plain array, whatever the settings file holds. A list that
-- is missing, is not a table, has holes or has grown past `limit` (an older
-- version, a hand edit, a half-written file) reads as its usable prefix.
local function saved_list(value, limit)
    local list = {}
    if type(value) ~= "table" then return list end
    for _, entry in ipairs(value) do
        if #list >= limit then break end
        list[#list + 1] = entry
    end
    return list
end

--- Recently played stations, newest first, as Station objects. Entries that no
-- longer deserialize are skipped, and the same station never appears twice
-- even if the file says it does.
function Config:recent()
    local stations = {}
    for _, record in ipairs(saved_list(self:get("recently_played"), Config.RECENT_LIMIT)) do
        local station = Station.deserialize(record)
        if station then
            local duplicate = false
            for _, kept in ipairs(stations) do
                if same_station(kept, station) then duplicate = true break end
            end
            if not duplicate then stations[#stations + 1] = station end
        end
    end
    return stations
end

--- Moves a station to the top of the recently played list. Rewrites the list
-- from what `recent()` could read, so one bad entry is dropped on the next
-- play rather than carried forever.
function Config:add_recent(station)
    if not station or not station.serialize then return end
    local list = { station:serialize() }
    for _, kept in ipairs(self:recent()) do
        if #list >= Config.RECENT_LIMIT then break end
        if not same_station(kept, station) then list[#list + 1] = kept:serialize() end
    end
    self:set("recently_played", list)
end

function Config:clear_recent()
    self:set("recently_played", {})
end

--- The longest prefix of `text` within `limit` bytes that does not end
-- partway through a UTF-8 sequence.
local function utf8_prefix(text, limit)
    if #text <= limit then return text end
    local cut = limit
    -- Back up over continuation bytes to the start of the last character...
    local start = cut
    while start > 0 and text:byte(start) >= 128 and text:byte(start) < 192 do
        start = start - 1
    end
    if start > 0 then
        local lead = text:byte(start)
        local length = lead >= 240 and 4 or lead >= 224 and 3 or lead >= 192 and 2 or 1
        -- ...and drop it if it does not fit whole.
        if start + length - 1 > cut then cut = start - 1 end
    end
    return text:sub(1, cut)
end

--- A search query in the form it is stored and compared: trimmed, internal
-- whitespace collapsed, capped. Returns nil for anything that is not text.
local function normalize_query(query)
    if type(query) ~= "string" then return nil end
    query = query:gsub("%s+", " ")
    query = query:match("^ ?(.-) ?$")
    if query == "" then return nil end
    if #query > Config.SEARCH_MAX_LENGTH then
        query = utf8_prefix(query, Config.SEARCH_MAX_LENGTH)
    end
    return query ~= "" and query or nil
end

--- Station-name searches, newest first. Case-insensitive duplicates collapse
-- to the newest spelling.
function Config:searches()
    local queries, seen = {}, {}
    for _, entry in ipairs(saved_list(self:get("search_history"), Config.SEARCH_LIMIT)) do
        local query = normalize_query(entry)
        if query and not seen[query:lower()] then
            seen[query:lower()] = true
            queries[#queries + 1] = query
        end
    end
    return queries
end

function Config:add_search(query)
    query = normalize_query(query)
    if not query then return end
    local list = { query }
    for _, kept in ipairs(self:searches()) do
        if #list >= Config.SEARCH_LIMIT then break end
        if kept:lower() ~= query:lower() then list[#list + 1] = kept end
    end
    self:set("search_history", list)
end

function Config:clear_searches()
    self:set("search_history", {})
end

--- The key a codec note is stored under: the directory UUID when there is
-- one, the URL otherwise, and nil for anything that has neither.
local function codec_key(station)
    if type(station) ~= "table" then return nil end
    if type(station.uuid) == "string" and station.uuid ~= "" then return "uuid:" .. station.uuid end
    if type(station.url) == "string" and station.url ~= "" then return "url:" .. station.url end
    return nil
end

--- Codec notes as a clean list of { key =, codec = }, whatever the file holds.
function Config:_codec_notes()
    local notes, seen = {}, {}
    for _, entry in ipairs(saved_list(self:get("codec_notes"), Config.CODEC_NOTES_LIMIT)) do
        if type(entry) == "table" and type(entry.key) == "string" and not seen[entry.key] then
            local codec = Codecs.normalize(entry.codec)
            if codec then
                seen[entry.key] = true
                notes[#notes + 1] = { key = entry.key, codec = codec }
            end
        end
    end
    return notes
end

--- Records the codec a station actually sent, when the stream showed the
-- directory's listing to be wrong. Later lists use it instead of the listing.
-- Returns true when something was stored.
function Config:note_codec(station, codec)
    local key = codec_key(station)
    codec = Codecs.normalize(codec)
    if not key or not codec then return false end
    local list = { { key = key, codec = codec } }
    for _, note in ipairs(self:_codec_notes()) do
        if #list >= Config.CODEC_NOTES_LIMIT then break end
        if note.key ~= key then list[#list + 1] = note end
    end
    self:set("codec_notes", list)
    return true
end

--- A function from station to the codec to judge it by: what its stream was
-- heard to send, if a note says, otherwise the directory's listing (which may
-- be nil). The notes are read once, so a whole list costs one settings read.
function Config:codec_reader()
    local heard = {}
    for _, note in ipairs(self:_codec_notes()) do heard[note.key] = note.codec end
    return function(station)
        local key = codec_key(station)
        if key and heard[key] then return heard[key] end
        return type(station) == "table" and station.codec or nil
    end
end

function Config:station_codec(station)
    return self:codec_reader()(station)
end

function Config:last_station()
    return Station.deserialize(self:get("last_station") or {})
end

return Config
