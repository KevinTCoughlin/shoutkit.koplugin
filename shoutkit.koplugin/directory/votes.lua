--[[--
Voting from the now-playing screen: remembering what was voted for, and
saying what happened in words.

The directory accepts one vote per station per IP address every ten minutes
and refuses the rest. Remembering our own votes for that long means the button
can say "Voted" instead of spending a network round trip to be told no. It is
kept in memory only: after a restart the directory itself is the record, and
asking it once costs nothing.

The UI-free half of the feature, so the wording is tested off-device.
]]

local Votes = {}
Votes.__index = Votes

--- The directory's own rule.
Votes.COOLDOWN = 10 * 60

function Votes.new(opts)
    opts = opts or {}
    return setmetatable({
        clock = opts.clock or os.time,
        -- KOReader's gettext on device; the identity off it.
        gettext = opts.gettext or function(text) return text end,
        cast = {},  -- uuid -> time of the vote
    }, Votes)
end

function Votes:recently_voted(uuid)
    local at = uuid and self.cast[uuid]
    if not at then return false end
    local now = self.clock()
    if now < at or now - at >= Votes.COOLDOWN then
        self.cast[uuid] = nil
        return false
    end
    return true
end

--- Votes for `station` through `directory`, unless that would only be refused.
-- Returns ok, message: a sentence for the user either way.
function Votes:vote(directory, station)
    local _ = self.gettext
    local uuid = station and station.uuid
    local name = station and type(station.name) == "string" and station.name or _("this station")
    local already = string.format(
        _("You already voted for %s. The directory counts one vote per station every ten minutes."),
        name)
    if type(uuid) ~= "string" or uuid == "" then
        return false, _("This station is not from the directory, so it cannot be voted for.")
    end
    if self:recently_voted(uuid) then return false, already end

    local ok, detail, reason = directory:vote(uuid)
    if ok then
        self.cast[uuid] = self.clock()
        return true, string.format(_("Voted for %s."), name)
    end
    if reason == "already_voted" then
        -- Voted from another app, or before a restart: the directory knows.
        self.cast[uuid] = self.clock()
        return false, already
    end
    if reason == "rate_limited" then
        return false, _("The station directory is busy. Try voting again in a few minutes.")
    end
    if reason == "network" then
        return false, _("Could not reach the station directory to vote.")
    end
    return false, _("The directory did not accept the vote: ") .. tostring(detail or _("no reason given"))
end

return Votes
