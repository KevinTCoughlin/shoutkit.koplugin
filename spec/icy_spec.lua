-- The ICY title as the now-playing screen shows it (playback/icy.lua). Inputs
-- are what mpv puts in the status file's `title=`: the StreamTitle value, as
-- mpv cut it from the metadata block. Cases follow the dialects the ShoutKit
-- browser extension's parser handles (shoutkit-browser-extension#285).
-- Property fuzzing over generated titles is the `icy` target in spec/fuzz.lua.

local Icy = require("playback.icy")

local CASES = {
    -- { raw, shown, why }
    { "Daft Punk - One More Time", "Daft Punk - One More Time", "plain Artist - Title" },
    { "Earth, Wind & Fire - September", "Earth, Wind & Fire - September", "commas in the artist" },
    { "  Ada - Night Drive  ", "Ada - Night Drive", "surrounding spaces" },
    { "Just A Title", "Just A Title", "no separator" },
    { " - Orphan Title", "Orphan Title", "an empty artist is not part of the title" },
    { "Lonely Artist - ", "Lonely Artist", "an empty title" },
    { "A - B - C", "A - B - C", "only the first separator splits" },
    { "E=MC2 - Song", "E=MC2 - Song", "an = in a plain title" },
    { "Don't Stop - Guns N' Roses", "Don't Stop - Guns N' Roses", "apostrophes" },
    -- Triton Digital cue metadata.
    { 'text="Ada - Night Drive" song_spot="M" MediaBaseId="1" itunesTrackId="0"',
        "Ada - Night Drive", "Triton text=" },
    { 'text="Spot Block End" amgTrackId="123"', nil, "a Triton ad cue" },
    { 'text="Spot Block Start"', nil, "an ad cue alone" },
    -- iHeart: an empty artist wrapping a Triton block.
    { ' - text="Spot Block End" amgTrackId="123"', nil, "iHeart ad cue" },
    { ' - text="Kenny Loggins - Footloose" song_spot="M" length="00:03:45"',
        "Kenny Loggins - Footloose", "iHeart song" },
    { 'amgTrackId="123" length="00:00:30"', nil, "cue fields with no title" },
    -- Split fields.
    { 'title ="Song",artist ="Ada"', "Ada - Song", "spaces before equals in split fields" },
    { 'title= "Song",artist= "Ada"', "Ada - Song", "spaces after equals in split fields" },
    { 'text = "Ada - Night Drive" song_spot = "M"', "Ada - Night Drive",
        "spaces around equals in Triton text=" },
    { 'text = "Spot Block End" amgTrackId = "123"', nil,
        "spaces around equals in Triton ad cue" },
    { "title= 'Song',artist= 'Ada'", "Ada - Song", "spaces after equals with single quotes" },
    { 'title="Spot Block End",artist=""', nil, "a split-field ad cue with an empty artist" },
    { 'text="" title="Song",artist="Ada"', "Ada - Song", "empty text= falls back to split fields" },
    { 'StreamTitle="   " title="Song",artist="Ada"', "Ada - Song", "blank StreamTitle= falls back to split fields" },
    { 'StreamTitle="" text="Ada - Night Drive"', "Ada - Night Drive", "empty StreamTitle= falls back to text=" },
    { 'text="Spot Block End" title="Real Song",artist="Ada"', nil, "non-empty ad cue still suppresses split fields" },
    { 'title="Boom Boom Pow",artist="Black Eyed Peas"', "Black Eyed Peas - Boom Boom Pow", "quoted split fields" },
    { 'title="Boom Boom Pow",artist=Black Eyed Peas', "Black Eyed Peas - Boom Boom Pow",
        "an unquoted value runs to the next field, not the first space" },
    { "title=Only The Title", "Only The Title", "one field that means something alone" },
    -- Nothing to show.
    { "", nil, "empty" },
    { "   ", nil, "blank" },
    { "\0\0\0", nil, "padding" },
    { 'text="', nil, "a field cut off" },
    { 'Artist - Song="x', nil, "wire format that did not come apart" },
}

describe("ICY titles", function()
    for _, case in ipairs(CASES) do
        local raw, shown, why = case[1], case[2], case[3]
        it(why, function()
            assert_.equal(shown, Icy.title(raw), string.format("%q", raw))
        end)
    end

    it("ignores anything that is not a string", function()
        for _, junk in ipairs({ nil, 5, true, {} }) do
            assert_.nil_(Icy.title(junk))
        end
    end)

    it("keeps accented UTF-8 as it is", function()
        -- mpv has already turned the block into UTF-8 (--metadata-codepage).
        assert_.equal("Sólstöður - Café", Icy.title("Sólstöður - Café"))
    end)

    it("reads nested fields, and stops at four layers", function()
        assert_.equal("Song", Icy.title(string.rep("text=", 3) .. "Song"))
        assert_.nil_(Icy.title(string.rep("text=", 6) .. "Song"))
    end)
end)
