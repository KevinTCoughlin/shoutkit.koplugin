--[[--
Which stations a list shows, given what the backend can decode.

Pure policy, no widgets, so it is tested directly (spec/playable_spec.lua):

  * A station whose codec the backend does not decode is **hidden** from a
    directory list (search, genre, country, popular) and counted, so the list
    can say how many went.
  * In a list the user built -- favourites, recently played -- it is **kept and
    marked** instead. Hiding someone's own favourite would look like losing it.
  * With "show all stations" on, nothing is hidden anywhere; unplayable ones
    are still marked.
  * A missing or unrecognised codec is never grounds for hiding: the directory's
    field is volunteer data, and the stream itself is checked when it starts.

`codec_of(station)` supplies the codec to judge by, which is where a codec
heard from a stream overrides the directory's listing (Config:codec_reader).
]]

local Codecs = require("koaudio.codecs")

local Playable = {}

--- rows: { station =, verdict = "playable"|"unplayable"|"unknown", codec = }
-- in the original order; hidden: how many were left out.
function Playable.sort(stations, opts)
    opts = opts or {}
    local accepts = opts.accepts
    local codec_of = opts.codec_of or function(station) return station.codec end
    local rows, hidden = {}, 0
    if type(stations) ~= "table" then return rows, hidden end
    for _, station in ipairs(stations) do
        local codec = codec_of(station)
        local verdict = Codecs.verdict(codec, accepts)
        if verdict == "unplayable" and not opts.keep and not opts.show_all then
            hidden = hidden + 1
        else
            rows[#rows + 1] = { station = station, verdict = verdict, codec = Codecs.normalize(codec) }
        end
    end
    return rows, hidden
end

return Playable
