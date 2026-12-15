--[[--
shoutkit.koplugin -- internet radio for KOReader.

This file is only wiring: the menu, and the plugin's side of KOReader's
lifecycle. KOReader builds one instance of this plugin for the file manager and
another for every book it opens, and closes the old one as it goes, so nothing
that has to outlive a screen can live here. Playback belongs to the radio in
playback/radio.lua, one per KOReader process, which every instance shares:
the same menu, with the same Now playing and Stop, in the file manager and in
the reader.

What happens between "the user picked a station" and "the backend gets a URL"
is in radio.lua too (`Radio:_play`), in order and for a reason:
  1. report the click to the directory (courtesy, and it may hand back a
     better URL than the one in the search result);
  2. resolve a PLS/M3U wrapper to a direct stream, because not every backend
     can do that itself;
  3. remember the station, so it survives a restart;
  4. hand it to the Session (playback/session.lua), which reconnects a dropped
     stream and runs the sleep timer, ticked in the background every few
     seconds: a status-file read, never a repaint.
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

-- Submodules, not the `koaudio` aggregate: KOReader's PluginLoader puts only
-- "<plugin>/?.lua" on package.path (pluginloader.lua), never "?/init.lua", so
-- `require("koaudio")` cannot resolve the directory from inside a plugin.
local Detect = require("koaudio.detect")
local MtkWarning = require("ui/mtkwarning")
local Radio = require("playback.radio")

local ShoutKit = WidgetContainer:extend{
    name = "shoutkit",
    is_doc_only = false,
}

function ShoutKit:init()
    self.radio = Radio.shared()
    self.config = self.radio.config
    self.ui.menu:registerToMainMenu(self)
end

function ShoutKit:addToMainMenu(menu_items)
    menu_items.shoutkit = {
        text = _("Radio"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Now playing"),
                enabled_func = function() return self.radio:is_playing() end,
                callback = function() self.radio:show_now_playing() end,
            },
            {
                text = _("Favourites"),
                callback = function() self.radio:browse():favourites() end,
            },
            {
                text = _("Recently played"),
                separator = true,
                callback = function() self.radio:browse():recently_played() end,
            },
            {
                text = _("Popular stations"),
                callback = function() self.radio:browse():top_stations() end,
            },
            {
                text = _("Browse by genre"),
                callback = function() self.radio:browse():browse_by_tag() end,
            },
            {
                text = _("Browse by country"),
                callback = function() self.radio:browse():browse_by_country() end,
            },
            {
                text = _("Search by name"),
                separator = true,
                callback = function() self.radio:browse():search_by_name() end,
            },
            {
                text = _("Stop playback"),
                enabled_func = function() return self.radio:is_playing() end,
                callback = function() self.radio:stop() end,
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

-- Lifecycle. None of these return true: other modules need the same events.

--- KOReader is exiting, restarting, or the device is powering off: stop now.
-- Closing this screen alone (`CloseWidget`) is deliberately not handled: it
-- also happens on every switch between the file manager and a book, and the
-- radio outlives those (see playback/radio.lua).
function ShoutKit:onExit() self.radio:shutdown() end
ShoutKit.onRestart = ShoutKit.onExit
ShoutKit.onPowerOff = ShoutKit.onExit
ShoutKit.onReboot = ShoutKit.onExit

return ShoutKit
