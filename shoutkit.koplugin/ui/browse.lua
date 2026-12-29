--[[--
Station browsing: the lists, and the network calls behind them.

Every directory call here goes through Trapper, which is KOReader's way of
running something slow without freezing the UI and while letting the user
cancel. That matters more on an e-reader than it sounds: a Radio-Browser mirror
that has gone away takes the full timeout to fail, times the number of mirrors,
and without Trapper that is a frozen device.

NetworkMgr:runWhenOnline wraps the entry points because an e-reader's Wi-Fi is
usually *off*, and the honest place to ask about turning it on is when the user
asks to browse -- not at plugin load.

Stations the backend cannot decode (AAC on an MTK Kobo) are hidden from
directory lists and marked in favourites and recently played; the rules are in
directory/playable.lua. Choosing a marked one asks first, because the codec it
is marked with came from the directory and may be wrong.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen
local _ = require("gettext")
local Codecs = require("koaudio.codecs")
local Playable = require("directory.playable")

local Browse = {}
Browse.__index = Browse

function Browse.new(opts)
    return setmetatable({
        directory = opts.directory,
        config = opts.config,
        on_play = opts.on_play,
        -- The backend's codec set (Player:codecs()), or nil for no filtering.
        accepts = opts.accepts,
    }, Browse)
end

local function show_error(message)
    UIManager:show(InfoMessage:new{ text = tostring(message), timeout = 5 })
end

--- Runs `work` with a cancellable progress message, then hands the result to
--- `present`. Returns nothing; everything happens in the Trapper coroutine.
function Browse:_fetch(message, work, present)
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            Trapper:info(message)
            local result, err = work()
            Trapper:clear()
            if not result then
                show_error(err or _("Could not reach the station directory."))
                return
            end
            present(result)
        end)
    end)
end

function Browse:_close_menu()
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
end

function Browse:_show_menu(title, items, on_select)
    self:_close_menu()
    self.menu = Menu:new{
        title = title,
        item_table = items,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_menu, item)
            on_select(item)
            return true
        end,
        close_callback = function() self.menu = nil end,
    }
    UIManager:show(self.menu)
end

--- What the backend plays, for messages: "MP3".
function Browse:_accepted_label()
    return Codecs.describe(self.accepts) or "?"
end

--- Turns Stations into menu rows, and says how many were hidden. The subtitle
-- is what makes an unfamiliar station choosable at all, so it is never
-- omitted. `keep` is for the user's own lists, which mark rather than hide.
function Browse:_station_items(stations, keep)
    local rows, hidden = Playable.sort(stations, {
        accepts = self.accepts,
        keep = keep,
        show_all = self.config:get("show_all_codecs") == true,
        codec_of = self.config:codec_reader(),
    })
    local items = {}
    for _, row in ipairs(rows) do
        local station = row.station
        local bitrate = tonumber(station.bitrate) or 0
        local item = {
            text = station.name,
            mandatory = bitrate > 0 and (bitrate .. "k") or nil,
            help_text = station:describe(),
            station = station,
        }
        if row.verdict == "unplayable" then
            -- Greyed, with the codec where the bitrate would be: the reason
            -- is visible without opening anything.
            item.dim = true
            item.mandatory = Codecs.LABELS[row.codec] or row.codec
            item.unplayable = row.codec
        end
        items[#items + 1] = item
    end
    return items, hidden
end

--- Plays a row, asking first when it is marked unplayable.
function Browse:_choose(item)
    if not item.unplayable then
        self:_close_menu()
        self.on_play(item.station)
        return
    end
    UIManager:show(ConfirmBox:new{
        text = string.format(
            _("%s is listed as %s. This device plays only %s, so it will probably not play.\n\nThe directory's codec information is sometimes wrong. Try anyway?"),
            item.station.name, Codecs.LABELS[item.unplayable] or item.unplayable,
            self:_accepted_label()),
        ok_text = _("Try anyway"),
        ok_callback = function()
            self:_close_menu()
            self.on_play(item.station)
        end,
    })
end

--- The row at the foot of a directory list that accounts for what is missing.
function Browse:_hidden_row(hidden)
    return {
        text = string.format(_("%d more not shown: this device plays only %s"),
            hidden, self:_accepted_label()),
        dim = true,
        action = "hidden",
    }
end

local function explain_hidden(label)
    show_error(string.format(
        _("Stations in codecs this device cannot play (it plays only %s) are left out of directory lists.\n\nTo list them anyway: Radio → Settings → Show stations this device can't play."),
        label))
end

function Browse:_show_stations(title, stations)
    if #stations == 0 then
        show_error(_("No stations matched."))
        return
    end
    local items, hidden = self:_station_items(stations)
    if #items == 0 then
        show_error(string.format(
            _("All %d stations here use codecs this device cannot play (it plays only %s).\n\nTo list them anyway: Radio → Settings → Show stations this device can't play."),
            hidden, self:_accepted_label()))
        return
    end
    if hidden > 0 then items[#items + 1] = self:_hidden_row(hidden) end
    self:_show_menu(title, items, function(item)
        if item.action == "hidden" then
            explain_hidden(self:_accepted_label())
            return
        end
        self:_choose(item)
    end)
end

--- A list the user built: everything stays, unplayable rows are marked.
function Browse:_show_saved(title, stations)
    self:_show_menu(title, (self:_station_items(stations, true)), function(item)
        self:_choose(item)
    end)
end

--- Station search. With nothing searched yet this goes straight to the
-- keyboard; otherwise it offers the past queries first, because retyping a
-- station name on an e-ink keyboard is the slow part.
function Browse:search_by_name()
    local past = self.config:searches()
    if #past == 0 then return self:_search_dialog() end

    local items = { { text = _("New search…"), action = "new" } }
    for _, query in ipairs(past) do
        items[#items + 1] = { text = query, query = query }
    end
    items[#items + 1] = { text = _("Clear search history"), action = "clear" }
    self:_show_menu(_("Search stations"), items, function(item)
        self:_close_menu()
        if item.action == "new" then
            self:_search_dialog()
        elseif item.action == "clear" then
            self.config:clear_searches()
            show_error(_("Search history cleared."))
        else
            self:_search(item.query)
        end
    end)
end

function Browse:_search(query)
    self.config:add_search(query)
    self:_fetch(_("Searching…"), function()
        return self.directory:search{
            name = query,
            limit = self.config:get("result_limit"),
        }
    end, function(stations)
        self:_show_stations(query, stations)
    end)
end

function Browse:_search_dialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Search stations"),
        input_hint = _("Station name"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Search"),
                is_enter_default = true,
                callback = function()
                    local query = dialog:getInputText()
                    UIManager:close(dialog)
                    if not query or not query:find("%S") then return end
                    self:_search(query)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Browse:browse_by_tag()
    self:_fetch(_("Loading genres…"), function()
        return self.directory:tags(120)
    end, function(tags)
        local items = {}
        for _, tag in ipairs(tags) do
            items[#items + 1] = { text = tag.name, mandatory = tostring(tag.count), tag = tag.name }
        end
        self:_show_menu(_("Genres"), items, function(item)
            self:_fetch(_("Loading stations…"), function()
                return self.directory:search{
                    tag = item.tag,
                    order = "votes",
                    limit = self.config:get("result_limit"),
                }
            end, function(stations)
                self:_show_stations(item.tag, stations)
            end)
        end)
    end)
end

function Browse:browse_by_country()
    self:_fetch(_("Loading countries…"), function()
        return self.directory:countries()
    end, function(countries)
        local items = {}
        for _, country in ipairs(countries) do
            items[#items + 1] = {
                text = country.name,
                mandatory = tostring(country.count),
                code = country.code,
            }
        end
        self:_show_menu(_("Countries"), items, function(item)
            self:_fetch(_("Loading stations…"), function()
                local params = {
                    order = "votes",
                    limit = self.config:get("result_limit"),
                }
                if item.code and item.code ~= "" then
                    params.countrycode = item.code
                else
                    params.country = item.text
                end
                return self.directory:search(params)
            end, function(stations)
                self:_show_stations(item.text, stations)
            end)
        end)
    end)
end

function Browse:top_stations()
    self:_fetch(_("Loading popular stations…"), function()
        return self.directory:top_clicked(self.config:get("result_limit"))
    end, function(stations)
        self:_show_stations(_("Popular stations"), stations)
    end)
end

--- Favourites need no network at all -- that is the whole point of storing the
-- full station rather than its UUID.
function Browse:favourites()
    local stations = self.config:favourites()
    if #stations == 0 then
        show_error(_("No favourites yet. Add one from the now-playing screen."))
        return
    end
    self:_show_saved(_("Favourites"), stations)
end

--- Recently played, newest first, with a way to clear it. Like favourites,
-- it plays with the network down.
function Browse:recently_played()
    local stations = self.config:recent()
    if #stations == 0 then
        show_error(_("Nothing played yet."))
        return
    end
    local items = self:_station_items(stations, true)
    items[#items + 1] = { text = _("Clear recently played"), action = "clear" }
    self:_show_menu(_("Recently played"), items, function(item)
        if item.action == "clear" then
            self:_close_menu()
            self.config:clear_recent()
            show_error(_("Recently played cleared."))
        else
            self:_choose(item)
        end
    end)
end

return Browse
