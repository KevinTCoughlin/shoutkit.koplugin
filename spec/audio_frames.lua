--[[--
Synthetic audio frames, and a way to run the GStreamer backend's codec sniffer
(koaudio/backends/gst_sniff.awk) over many byte strings in one awk process.

Shared by spec/sniff_spec.lua and the fuzz harness. The frames are built from
the format specs (ISO 11172-3 for MPEG audio, ISO 13818-7 for ADTS), not by an
encoder, so the tests need neither GStreamer nor ffmpeg -- `tools/gst-smoke.sh`
is where real encoder output is checked.
]]

local Frames = {}

local HERE = debug.getinfo(1, "S").source:match("@?(.*/)") or "./"
Frames.AWK = HERE .. "../shoutkit.koplugin/koaudio/backends/gst_sniff.awk"

local BITRATES = {
    v1l1 = { 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448 },
    v1l2 = { 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384 },
    v1l3 = { 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 },
    v2l1 = { 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256 },
    v2l23 = { 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 },
}
local RATES = { [3] = { 44100, 48000, 32000 }, [2] = { 22050, 24000, 16000 }, [0] = { 11025, 12000, 8000 } }

--- One MPEG audio frame. opts: version (3 MPEG-1, 2 MPEG-2, 0 MPEG-2.5),
-- layer (1 = III, 2 = II, 3 = I), bitrate (index 1-14), rate (index 0-2),
-- padding (0/1), fill (payload byte, default 0).
function Frames.mpeg(opts)
    opts = opts or {}
    local version, layer = opts.version or 3, opts.layer or 1
    local bri, sri, pad = opts.bitrate or 9, opts.rate or 0, opts.padding or 0
    local table_name
    if version == 3 then
        table_name = layer == 3 and "v1l1" or layer == 2 and "v1l2" or "v1l3"
    else
        table_name = layer == 3 and "v2l1" or "v2l23"
    end
    local kbps = BITRATES[table_name][bri]
    local hz = RATES[version][sri + 1]
    local length
    if layer == 3 then
        length = (math.floor(12 * kbps * 1000 / hz) + pad) * 4
    elseif layer == 1 and version ~= 3 then
        length = math.floor(72 * kbps * 1000 / hz) + pad
    else
        length = math.floor(144 * kbps * 1000 / hz) + pad
    end
    local b1 = 0xE0 + version * 8 + layer * 2 + 1          -- no CRC
    local b2 = bri * 16 + sri * 4 + pad * 2
    local header = string.char(0xFF, b1, b2, 0x64)
    return header .. string.rep(string.char(opts.fill or 0), length - 4), length
end

--- One ADTS (AAC) frame of `length` bytes in all, header included.
-- opts: length (>= 7), rate (sampling index 0-12), profile (0-3).
function Frames.adts(opts)
    opts = opts or {}
    local length = opts.length or 300
    local sfi = opts.rate or 4
    local profile = opts.profile or 1
    local channels = 2
    local b2 = profile * 64 + sfi * 4 + math.floor(channels / 4)
    local b3 = (channels % 4) * 64 + math.floor(length / 2048) % 4
    local b4 = math.floor(length / 8) % 256
    local b5 = (length % 8) * 32 + 0x1F
    local header = string.char(0xFF, 0xF1, b2, b3, b4, b5, 0xFC)
    return header .. string.rep(string.char(opts.fill or 0), length - 7)
end

--- `count` frames from `make`, concatenated.
function Frames.run(make, count, opts)
    local parts = {}
    for i = 1, count do parts[i] = make(opts) end
    return table.concat(parts)
end

local function to_line(bytes)
    local out = {}
    for i = 1, #bytes do out[i] = tostring(bytes:byte(i)) end
    return table.concat(out, " ")
end

--- Runs the sniffer over each byte string, in one awk process, and returns
-- its verdicts in order. Raises if awk does not give one verdict per case.
function Frames.classify(cases, scratch)
    local path = (scratch or os.getenv("TMPDIR") or "/tmp") .. "/koaudio-sniff-cases.txt"
    local f = assert(io.open(path, "w"))
    for _, bytes in ipairs(cases) do f:write(to_line(bytes), "\n") end
    f:close()
    local pipe = assert(io.popen("awk -f '" .. Frames.AWK .. "' '" .. path .. "' 2>&1"))
    local verdicts = {}
    for line in pipe:lines() do verdicts[#verdicts + 1] = line end
    pipe:close()
    os.remove(path)
    if #verdicts ~= #cases then
        error(string.format("awk gave %d verdicts for %d cases: %s", #verdicts, #cases,
            tostring(verdicts[#verdicts])))
    end
    return verdicts
end

return Frames
