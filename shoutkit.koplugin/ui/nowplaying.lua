--[[--
The now-playing surface.

Two things make this different from a phone's player UI, and both are e-ink
constraints rather than taste:

  * **Refreshes cost.** A full-screen update is ~300 ms of visible flashing. So
    the widget only repaints when the text actually changed, and the poll timer
    only runs while this widget is on screen -- a stream keeps playing with the
    UI closed, and costs nothing to do so.
  * **There is no scrubber for radio.** Seeking a live stream is meaningless,
    and the Player refuses it, so the controls here are transport-only.

It drives a playback Session rather than the bare Player, so reconnects and
the sleep timer advance while it is up. Nothing on screen counts seconds: the
sleep timer shows whole minutes and a reconnect shows its attempt number, so
the text -- and with it the screen -- changes at most once a minute.

**A backend that cannot change volume live and reports no track metadata**
(GStreamer: `gst-launch` has no control channel, and no device it runs on has
an ICY source element) gets a screen that says so instead of pretending:

  * no Volume −/+ buttons, which would do nothing until the next station;
    one disabled row says the volume is on the speaker instead;
  * the station name and "No track info", never a blank line where a title
    would go and never a title left over from something else;
  * once the stream is playing steadily there is nothing on screen that can
    change except the sleep timer's minutes, so the poll slows from once a
    second to once every few seconds (or the next minute boundary, whichever
    is sooner). The repaint was already change-only; this is the wake-ups.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local Codecs = require("koaudio.codecs")
local Icy = require("playback.icy")
local SleepTimer = require("playback.sleeptimer")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local NowPlaying = {}
NowPlaying.__index = NowPlaying

--- How often to ask the backend for a status snapshot while visible.
-- One second matches what the backends write; anything faster only burns CPU.
local POLL_INTERVAL = 1
--- How often once a stream with no metadata is playing steadily: nothing it
-- reports can change the screen, so polling every second buys nothing.
local QUIET_POLL_INTERVAL = 5
NowPlaying.POLL_INTERVAL = POLL_INTERVAL
NowPlaying.QUIET_POLL_INTERVAL = QUIET_POLL_INTERVAL

function NowPlaying.new(opts)
    return setmetatable({
        session = opts.session,
        player = opts.session.player,
        config = opts.config,
        station = opts.station,
        -- on_vote(station, done): votes off the UI thread, then calls done().
        on_vote = opts.on_vote,
        votes = opts.votes,
        on_close = opts.on_close,
        on_toggle_favourite = opts.on_toggle_favourite,
        dialog = nil,
        last_text = nil,
        last_paused = nil,
        last_voted = nil,
    }, NowPlaying)
end

function NowPlaying:_status_text()
    local player = self.player
    local lines = { self.station and self.station.name or _("Radio") }

    local state = player.state
    local reconnect = self.session:reconnect_status()
    if reconnect and (reconnect.phase == "waiting" or reconnect.phase == "connecting") then
        lines[#lines + 1] = string.format(_("Stream dropped. Reconnecting (attempt %d of %d)…"),
            reconnect.attempt, reconnect.max)
    elseif state == "opening" or state == "buffering" then
        lines[#lines + 1] = _("Connecting…")
    elseif state == "error" then
        lines[#lines + 1] = _("Error: ") .. tostring(player.status.error or "?")
    else
        -- The song in the ICY title, not the title as sent: that can be a
        -- Triton cue block or an ad break (playback/icy.lua).
        local title = Icy.title(player.status.title)
        if title then
            lines[#lines + 1] = title
        elseif state == "paused" then
            lines[#lines + 1] = _("Paused")
        elseif state == "playing" and not player:capabilities().metadata then
            -- Said once, and never replaced: this backend has no way to learn
            -- the track, so there is nothing to wait for.
            lines[#lines + 1] = _("No track info")
        end
    end

    local codec = player.status.codec
    if codec and codec ~= "" then
        codec = Codecs.label(codec) or codec
        local bitrate = tonumber(player.status.bitrate) or 0
        lines[#lines + 1] = bitrate > 0
            and string.format("%s · %d kbps", codec, bitrate)
            or codec
    end

    local minutes = self.session:sleep_minutes()
    if minutes then
        lines[#lines + 1] = string.format(_("Sleep in %d min"), minutes)
    end
    return table.concat(lines, "\n")
end

--- The sleep timer menu: a few durations, and a way to turn it off.
function NowPlaying:_choose_sleep()
    local chooser
    local function done()
        UIManager:close(chooser)
        self.chooser = nil
    end
    local row = {}
    local rows = { row }
    for _i, minutes in ipairs(SleepTimer.CHOICES) do
        if #row == 3 then
            row = {}
            rows[#rows + 1] = row
        end
        row[#row + 1] = {
            text = string.format(_("%d min"), minutes),
            callback = function()
                done()
                self.session:set_sleep(minutes)
                self:refresh(true)
            end,
        }
    end
    rows[#rows + 1] = {
        {
            text = _("Turn off"),
            enabled = self.session:sleep_minutes() ~= nil,
            callback = function()
                done()
                self.session:cancel_sleep()
                self:refresh(true)
            end,
        },
        {
            text = _("Cancel"),
            callback = done,
        },
    }
    -- Said up front, because "fades out" is the half people notice missing.
    local title = _("Stop the radio after…")
    if not self.player:capabilities().volume then
        title = title .. "\n" .. _("(This device cannot fade the volume; it will just stop.)")
    end
    chooser = ButtonDialog:new{
        title = title,
        title_align = "center",
        buttons = rows,
        -- Dismissed by tapping outside, too.
        tap_close_callback = function() self.chooser = nil end,
    }
    self.chooser = chooser
    UIManager:show(chooser)
end

--- Volume −/+ where the backend can change volume while playing; otherwise a
-- single disabled row that says where the volume is. The buttons would record
-- a level that only takes effect on the next station, which reads as broken.
function NowPlaying:_volume_row()
    local player = self.player
    if not player:capabilities().volume then
        return {
            {
                text = _("Volume: use your speaker or headphones"),
                enabled = false,
                callback = function() end,
            },
        }
    end
    return {
        {
            text = _("Volume −"),
            callback = function()
                self.config:set("volume", player:set_volume(player.volume - 10))
                self:refresh()
            end,
        },
        {
            text = _("Volume +"),
            callback = function()
                self.config:set("volume", player:set_volume(player.volume + 10))
                self:refresh()
            end,
        },
    }
end

--- Seconds until the next poll. Once a second while anything on screen can
-- change from one poll to the next -- connecting, reconnecting, a backend
-- that reports track titles. Otherwise only the state and the sleep minutes
-- can, so wait longer, but never past the session's own next deadline.
function NowPlaying:_poll_interval()
    local player = self.player
    if player:capabilities().metadata then return POLL_INTERVAL end
    if player.state ~= "playing" and player.state ~= "paused" then return POLL_INTERVAL end
    if self.session:reconnect_status() then return POLL_INTERVAL end
    local wake = self.session:next_wake()
    local interval = QUIET_POLL_INTERVAL
    if wake and wake < interval then interval = wake end
    local minutes = self.session:sleep_minutes()
    if minutes then
        -- The minutes shown change on the minute; land just after it.
        local remaining = self.session.sleep:remaining() or 0
        local to_boundary = remaining - (minutes - 1) * 60
        if to_boundary > 0 and to_boundary < interval then interval = to_boundary end
    end
    return math.max(POLL_INTERVAL, interval)
end

function NowPlaying:_is_voted()
    local uuid = self.station and self.station.uuid
    local can_vote = self.on_vote ~= nil and type(uuid) == "string" and uuid ~= ""
    return (can_vote and self.votes ~= nil and self.votes:recently_voted(uuid)) and true or false
end

function NowPlaying:_buttons(voted)
    local player = self.player
    local is_favourite = self.config:is_favourite(self.station)
    local minutes = self.session:sleep_minutes()
    local uuid = self.station and self.station.uuid
    local can_vote = self.on_vote ~= nil and type(uuid) == "string" and uuid ~= ""
    if voted == nil then voted = self:_is_voted() end

    return {
        {
            {
                text = (player.state == "paused") and _("Resume") or _("Pause"),
                -- A live stream cannot be resumed from where it paused; the
                -- backend reconnects. Say so rather than silently doing it.
                enabled = player:capabilities().pause and player.state ~= "error",
                callback = function()
                    player:toggle()
                    self:refresh()
                end,
            },
            {
                text = _("Stop"),
                callback = function()
                    self.session:stop()
                    self:close()
                end,
            },
        },
        self:_volume_row(),
        {
            {
                text = is_favourite and _("Remove favourite") or _("Add favourite"),
                enabled = self.station ~= nil,
                callback = function()
                    self.config:toggle_favourite(self.station)
                    if self.on_toggle_favourite then self.on_toggle_favourite() end
                    -- Forced: the label changed even though the status did not.
                    self:refresh(true)
                end,
            },
            {
                text = voted and _("Voted") or _("Vote"),
                -- Only directory stations have a UUID to vote for, and a vote
                -- the directory would refuse is not worth a round trip.
                enabled = can_vote and not voted,
                callback = function()
                    self.on_vote(self.station, function() self:refresh(true) end)
                end,
            },
        },
        {
            {
                text = minutes and string.format(_("Sleep: %d min"), minutes) or _("Sleep timer"),
                callback = function() self:_choose_sleep() end,
            },
            {
                text = _("Close"),
                -- Closing is not stopping: the stream keeps running and the
                -- poll timer stops, which is the cheap state to sit in.
                callback = function() self:close() end,
            },
        },
    }
end

function NowPlaying:show()
    -- Remembered, so the first poll does not repaint an unchanged screen: on
    -- e-ink that second paint is a visible flash a second after opening.
    self.last_text = self:_status_text()
    self.last_paused = self.player.state == "paused"
    self.last_voted = self:_is_voted()
    self.dialog = ButtonDialog:new{
        title = self.last_text,
        title_align = "center",
        buttons = self:_buttons(self.last_voted),
    }
    UIManager:show(self.dialog)
    self:_schedule_poll()
    return self
end

--- Repaints only when the text or Pause/Resume/Vote button state changed, so an
-- unchanging stream does not flash the screen once a second. `force` is for a
-- button whose label changed on its own. Holds off while the sleep chooser is
-- open, since repainting would raise this dialog over it.
function NowPlaying:refresh(force)
    if not self.dialog or self.chooser then return end
    local text = self:_status_text()
    local paused = self.player.state == "paused"
    local voted = self:_is_voted()
    if text == self.last_text and paused == self.last_paused and voted == self.last_voted and not force then
        return
    end
    self.last_text = text
    self.last_paused = paused
    self.last_voted = voted

    UIManager:close(self.dialog)
    self.dialog = ButtonDialog:new{
        title = text,
        title_align = "center",
        buttons = self:_buttons(voted),
    }
    UIManager:show(self.dialog)
end

--- Ticks the session once a second while visible. Whatever ends the session
-- (a give-up, the sleep timer, a stream that never played) is reported by the
-- plugin's event handler, which also closes this screen; if the session ended
-- some other way, the screen closes itself.
function NowPlaying:_schedule_poll()
    self._poll = function()
        if not self.dialog then return end
        self.session:tick()
        if not self.dialog then return end
        if not self.session:is_active() then
            self:close()
            return
        end
        self:refresh()
        UIManager:scheduleIn(self:_poll_interval(), self._poll)
    end
    UIManager:scheduleIn(POLL_INTERVAL, self._poll)
end

--- Closes the widget and stops polling. Does *not* stop playback.
function NowPlaying:close()
    if self._poll then
        UIManager:unschedule(self._poll)
        self._poll = nil
    end
    if self.chooser then
        UIManager:close(self.chooser)
        self.chooser = nil
    end
    if self.dialog then
        UIManager:close(self.dialog)
        self.dialog = nil
        if self.on_close then self.on_close(self) end
    end
end

return NowPlaying
