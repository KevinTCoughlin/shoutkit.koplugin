--[[--
shoutkit.koplugin -- internet radio for KOReader.

This file is only wiring: the menu, and the one decision that does not belong
in either the directory client or the playback core, which is what happens
between "the user picked a station" and "the backend gets a URL".

That sequence, in order and for a reason:
  1. report the click to the directory (courtesy, and it may hand back a
     better URL than the one in the search result);
  2. resolve a PLS/M3U wrapper to a direct stream, because not every backend
     can do that itself;
  3. remember the station, so it survives a restart;
  4. hand it to the Player.

Steps 1 and 2 are network calls, so the whole thing runs inside Trapper.

After that, playback belongs to a Session (playback/session.lua), which
reconnects a dropped stream and runs the sleep timer. A session needs ticking
even with the now-playing screen closed, so while one is active a background
task ticks it every few seconds: a status-file read, never a repaint.
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

-- Submodules, not the `koaudio` aggregate: KOReader's PluginLoader puts only
-- "<plugin>/?.lua" on package.path (pluginloader.lua), never "?/init.lua", so
-- `require("koaudio")` cannot resolve the directory from inside a plugin.
local Codecs = require("koaudio.codecs")
local Detect = require("koaudio.detect")
local Player = require("koaudio.player")
local Browse = require("ui/browse")
local Config = require("config")
local MtkWarning = require("ui/mtkwarning")
local NowPlaying = require("ui/nowplaying")
local Playlist = require("playlist")
local RadioBrowser = require("directory.radiobrowser")
local Session = require("playback.session")
local Votes = require("directory.votes")

local ShoutKit = WidgetContainer:extend{
    name = "shoutkit",
    is_doc_only = false,
}

function ShoutKit:init()
    self.config = Config.new()
    self.directory = RadioBrowser.new{
        user_agent = "shoutkit.koplugin/0.1.0 (+https://github.com/KevinTCoughlin/shoutkit.koplugin)",
    }
    -- The player is created lazily: constructing it probes for backends, and
    -- there is no reason to do that for a user who never opens the menu.
    self.player = nil
    self.session = nil
    self.votes = Votes.new{ gettext = _ }
    self.now_playing = nil
    self.ui.menu:registerToMainMenu(self)
end

function ShoutKit:_get_player()
    if not self.player then
        self.player = Player.new{ volume = self.config:get("volume") }
        self.session = Session.new{
            player = self.player,
            on_event = function(name, detail) self:_on_session_event(name, detail) end,
        }
    end
    return self.player
end

function ShoutKit:_is_playing()
    return self.session ~= nil and self.session:is_active()
end

--- Whatever ends a session is said once, here, whether or not the
-- now-playing screen is up.
function ShoutKit:_on_session_event(name, detail)
    local text
    if name == "gave_up" then
        text = string.format(_("Lost the stream and gave up after %d reconnect attempts."),
            detail.attempts or 0)
        if detail.error then text = text .. "\n\n" .. tostring(detail.error) end
    elseif name == "failed" and detail.error_kind == "unsupported_codec" then
        text = self:_on_codec_failure(detail.codec)
    elseif name == "failed" then
        text = _("Playback stopped: ") .. tostring(detail.error or "?")
    elseif name == "slept" then
        text = _("Sleep timer: radio off.")
    else
        return
    end
    if self.now_playing then self.now_playing:close() end
    UIManager:show(InfoMessage:new{ text = text, timeout = name == "slept" and 5 or nil })
end

--- A stream that turned out to be in a codec the backend cannot decode. The
-- directory's listing was wrong (or the user chose "Try anyway"); remember
-- what was actually heard, so the lists judge this station by it from now on.
function ShoutKit:_on_codec_failure(codec)
    local station = self.current_station
    local heard = Codecs.LABELS[Codecs.normalize(codec) or ""]
        or (codec == "hls" and "HLS") or tostring(codec or "?"):upper()
    local plays = Codecs.describe(self.player and self.player:codecs()) or "?"
    if station then self.config:note_codec(station, codec) end

    local name = station and station.name or _("This station")
    local text = string.format(_("%s sends %s audio, and this device plays only %s."),
        name, heard, plays)
    local listed = station and Codecs.label(station.codec)
    if listed and listed ~= heard then
        text = text .. "\n\n" .. string.format(
            _("The station directory lists it as %s, which is wrong; it will be marked as %s from now on."),
            listed, heard)
    end
    return text
end

--- Keeps one background tick scheduled while the session is active.
function ShoutKit:_ensure_background()
    if self._background then return end
    self._background = function()
        self._background = nil
        if not self.session then return end
        self.session:tick()
        if self.session:is_active() then self:_ensure_background() end
    end
    UIManager:scheduleIn(self.session:next_wake() or Session.IDLE_WAKE, self._background)
end

function ShoutKit:_stop_background()
    if self._background then
        UIManager:unschedule(self._background)
        self._background = nil
    end
end

function ShoutKit:stop()
    self:_stop_background()
    if self.now_playing then self.now_playing:close() end
    if self.session then self.session:stop() end
end

--- Votes for the station in the background; `done` repaints the button.
function ShoutKit:_vote(station, done)
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            Trapper:info(_("Voting…"))
            local _ok, message = self.votes:vote(self.directory, station)
            Trapper:clear()
            UIManager:show(InfoMessage:new{ text = message, timeout = 4 })
            if done then done() end
        end)
    end)
end

function ShoutKit:_open_now_playing(station)
    if self.now_playing then self.now_playing:close() end
    self.now_playing = NowPlaying.new{
        session = self.session,
        config = self.config,
        station = station,
        votes = self.votes,
        on_vote = function(s, done) self:_vote(s, done) end,
        on_close = function(closed)
            if self.now_playing == closed then self.now_playing = nil end
        end,
    }:show()
end

function ShoutKit:_browse()
    return Browse.new{
        directory = self.directory,
        config = self.config,
        on_play = function(station) self:play(station) end,
        -- What the backend decodes, so lists can leave out what it cannot.
        accepts = self:_get_player():codecs(),
    }
end

--- Resolves and plays a station, then shows the now-playing screen.
function ShoutKit:play(station)
    local player = self:_get_player()
    if not player:is_usable() then
        UIManager:show(InfoMessage:new{
            text = _("No audio backend on this device.\n\n") .. player:unavailable_reason(),
        })
        return
    end

    -- Once per install, on MTK Kobo: what can happen on the way back to Nickel.
    if MtkWarning.should_show(self.config, player.backend_module) then
        UIManager:show(ConfirmBox:new{
            text = MtkWarning.text(_),
            ok_text = _("Play"),
            ok_callback = function()
                MtkWarning.acknowledge(self.config)
                self:_play(station)
            end,
        })
        return
    end
    self:_play(station)
end

function ShoutKit:_play(station)
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            Trapper:info(_("Connecting to ") .. station.name .. "…")

            local item = station:to_item()

            -- Best-effort: a directory that is down must not stop playback.
            local preferred = self.directory:click(station.uuid)
            if preferred and preferred ~= "" then item.url = preferred end

            local resolved, err = Playlist.resolve(item.url, self.directory.transport, {
                is_hls = item.is_hls,
            })
            if err then logger.dbg("ShoutKit: playlist resolution:", err) end
            item.url = resolved

            Trapper:clear()

            self.current_station = station
            local ok, play_err = self.session:play(item)
            if not ok then
                UIManager:show(InfoMessage:new{
                    text = _("Could not play this station.\n\n") .. tostring(play_err),
                })
                return
            end

            self.config:remember(station)
            self:_ensure_background()
            self:_open_now_playing(station)
        end)
    end)
end

--- Reopens the now-playing screen for whatever is already playing.
function ShoutKit:_show_now_playing()
    self:_get_player()
    if not self:_is_playing() then
        UIManager:show(InfoMessage:new{ text = _("Nothing is playing."), timeout = 3 })
        return
    end
    self:_open_now_playing(self.config:last_station())
end

function ShoutKit:addToMainMenu(menu_items)
    menu_items.shoutkit = {
        text = _("Radio"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Now playing"),
                enabled_func = function() return self:_is_playing() end,
                callback = function() self:_show_now_playing() end,
            },
            {
                text = _("Favourites"),
                callback = function() self:_browse():favourites() end,
            },
            {
                text = _("Recently played"),
                separator = true,
                callback = function() self:_browse():recently_played() end,
            },
            {
                text = _("Popular stations"),
                callback = function() self:_browse():top_stations() end,
            },
            {
                text = _("Browse by genre"),
                callback = function() self:_browse():browse_by_tag() end,
            },
            {
                text = _("Browse by country"),
                callback = function() self:_browse():browse_by_country() end,
            },
            {
                text = _("Search by name"),
                separator = true,
                callback = function() self:_browse():search_by_name() end,
            },
            {
                text = _("Stop playback"),
                enabled_func = function() return self:_is_playing() end,
                callback = function() self:stop() end,
            },
            {
                text = _("Settings"),
                sub_item_table = {
                    {
                        text = _("Show stations this device can't play"),
                        help_text = _("Directory lists leave out stations in codecs the audio backend cannot decode, such as AAC on a Kobo. With this on they are listed anyway, greyed out."),
                        checked_func = function() return self.config:get("show_all_codecs") == true end,
                        callback = function()
                            self.config:set("show_all_codecs", self.config:get("show_all_codecs") ~= true)
                        end,
                    },
                    {
                        text = _("Warn about the MediaTek Bluetooth bug"),
                        help_text = _("Shown once, before the first station plays on a MediaTek Kobo (Clara Colour, Clara BW, Libra Colour). Tick to see it again next time."),
                        checked_func = function() return self.config:get(MtkWarning.SETTING) ~= false end,
                        callback = function()
                            self.config:set(MtkWarning.SETTING, self.config:get(MtkWarning.SETTING) == false)
                        end,
                    },
                },
            },
            {
                text_func = function()
                    local _p, name = Detect.select()
                    return _("Audio backend: ") .. tostring(name or _("none"))
                end,
                keep_menu_open = true,
                callback = function()
                    local _p, name, rejections = Detect.select()
                    local lines = { _("Platform: ") .. Detect.platform() }
                    lines[#lines + 1] = _("Selected: ") .. tostring(name or _("none"))
                    for backend, reason in pairs(rejections) do
                        lines[#lines + 1] = backend .. ": " .. reason
                    end
                    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
                end,
            },
        },
    }
end

--- Playback outlives the reader UI, so a closing document must not orphan the
-- backend process. KOReader calls this on teardown.
function ShoutKit:onCloseWidget()
    self:stop()
end

return ShoutKit
