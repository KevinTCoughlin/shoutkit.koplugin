--[[--
The one long-lived owner of playback.

KOReader builds a fresh instance of every plugin for each UI: one for the file
manager, and another each time a book opens (ReaderUI), and it closes the old
instance as it goes. Anything a plugin instance owns dies with the screen it
was built for. That is wrong for a radio: opening a book is the moment the
radio matters, and an instance that stopped the stream on `CloseWidget` cut it
off exactly then.

So the player, the session, the background tick, the now-playing screen, the
settings and the vote cooldowns live here, in one object per KOReader process
(`Radio.shared()`), and every plugin instance uses that one. Lua modules are
loaded once per process, which is what keeps it alive across the switch;
KOReader's own readtimer plugin carries its timer over the same way, on its
class.

The radio never stops because a screen closed, since it cannot tell a screen
being replaced from the last one going (from a book back to the file manager,
the reader closes before the file manager exists). It stops when KOReader
does:

  * **`Exit`, `Restart`, `PowerOff`, `Reboot`.** The plugin instance of the
    active screen gets these and calls `shutdown()` at once. Power-off matters
    most: KOReader powers the device down a tick before it quits.
  * **`UIManager:quit()`**, which every way out of KOReader ends in, with or
    without one of those events (the file manager's own *Exit* confirmation
    sends none; it closes the last screen and the main loop quits on an empty
    window stack). The radio wraps it once per process and stops first. It has
    to be there rather than in a scheduled task: `quit()` drops every task
    still queued.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

local Codecs = require("koaudio.codecs")
local Player = require("koaudio.player")
local Browse = require("ui/browse")
local Config = require("config")
local MtkWarning = require("ui/mtkwarning")
local NowPlaying = require("ui/nowplaying")
local Playlist = require("playlist")
local RadioBrowser = require("directory.radiobrowser")
local Session = require("playback.session")
local Votes = require("directory.votes")

local Radio = {}
Radio.__index = Radio

Radio.USER_AGENT = "shoutkit.koplugin/0.1.0 (+https://github.com/KevinTCoughlin/shoutkit.koplugin)"

local shared = nil

function Radio.new(opts)
    opts = opts or {}
    return setmetatable({
        config = opts.config or Config.new(),
        directory = opts.directory or RadioBrowser.new{ user_agent = Radio.USER_AGENT },
        votes = opts.votes or Votes.new{ gettext = _ },
        -- The player is created lazily: constructing it probes for backends,
        -- and there is no reason to do that for a user who never opens the menu.
        player = nil,
        session = nil,
        now_playing = nil,
        current_station = nil,
        _background = nil,
    }, Radio)
end

--- The radio for this KOReader process, created on first use.
function Radio.shared()
    if not shared then
        shared = Radio.new()
        Radio._hook_quit()
    end
    return shared
end

--- Forgets the process-wide radio. Specs only: a real KOReader never needs to.
function Radio._reset_shared()
    if shared then shared:shutdown() end
    shared = nil
end

--- Builds the Player. A method, so specs can hand in a scripted backend.
function Radio:_new_player()
    return Player.new{ volume = self.config:get("volume") }
end

function Radio:get_player()
    if not self.player then
        self.player = self:_new_player()
        self.session = Session.new{
            player = self.player,
            on_event = function(name, detail) self:_on_session_event(name, detail) end,
        }
    end
    return self.player
end

function Radio:is_playing()
    return self.session ~= nil and self.session:is_active()
end

-- Lifecycle ------------------------------------------------------------------

--- Every way out of KOReader ends in `UIManager:quit()`, including the ones
-- that send no event a plugin could hear. Wrapped once per process; a failure
-- to stop must never be what keeps KOReader from quitting.
local quit_hooked = false
function Radio._hook_quit()
    if quit_hooked or type(UIManager.quit) ~= "function" then return end
    quit_hooked = true
    local quit = UIManager.quit
    UIManager.quit = function(...)
        if shared then
            local ok, err = pcall(shared.shutdown, shared)
            if not ok then logger.warn("ShoutKit: stopping on quit:", err) end
        end
        return quit(...)
    end
end

--- KOReader is going away: stop the backend process rather than orphan it.
function Radio:shutdown()
    self:stop()
end

-- Playback -------------------------------------------------------------------

--- Whatever ends a session is said once, here, whether or not the
-- now-playing screen is up.
function Radio:_on_session_event(name, detail)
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
function Radio:_on_codec_failure(codec)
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

--- Keeps one background tick scheduled while the session is active. There is
-- only ever one, however many screens have come and gone.
function Radio:ensure_background()
    if self._background then return end
    self._background = function()
        self._background = nil
        if not self.session then return end
        self.session:tick()
        if self.session:is_active() then self:ensure_background() end
    end
    UIManager:scheduleIn(self.session:next_wake() or Session.IDLE_WAKE, self._background)
end

function Radio:_stop_background()
    if self._background then
        UIManager:unschedule(self._background)
        self._background = nil
    end
end

function Radio:stop()
    self:_stop_background()
    if self.now_playing then self.now_playing:close() end
    if self.session then self.session:stop() end
end

--- Votes for the station in the background; `done` repaints the button.
function Radio:_vote(station, done)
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

function Radio:open_now_playing(station)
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

function Radio:browse()
    return Browse.new{
        directory = self.directory,
        config = self.config,
        on_play = function(station) self:play(station) end,
        -- What the backend decodes, so lists can leave out what it cannot.
        accepts = self:get_player():codecs(),
    }
end

--- Resolves and plays a station, then shows the now-playing screen.
function Radio:play(station)
    local player = self:get_player()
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

function Radio:_play(station)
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
            self:ensure_background()
            self:open_now_playing(station)
        end)
    end)
end

--- Reopens the now-playing screen for whatever is already playing.
function Radio:show_now_playing()
    self:get_player()
    if not self:is_playing() then
        UIManager:show(InfoMessage:new{ text = _("Nothing is playing."), timeout = 3 })
        return
    end
    self:open_now_playing(self.current_station or self.config:last_station())
end

return Radio
