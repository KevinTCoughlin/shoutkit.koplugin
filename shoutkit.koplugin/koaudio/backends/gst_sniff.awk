# Names the codec at the start of an audio stream, from its first bytes.
#
# Input: one case per line, each line the bytes as decimal numbers separated by
# spaces -- what `od -An -tu1 -v FILE | tr '\n' ' '` prints. Output: one word
# per input line:
#
#   mp3      two consecutive, consistent MPEG audio frame headers (layer I-III)
#   aac      three consecutive ADTS headers, an ADIF header, or (as "mp4") an
#            MP4/M4A container
#   mp4      an ISO/MP4 container ("ftyp"), which on the radio means AAC
#   ogg      an Ogg page ("OggS"): Vorbis or Opus
#   flac     a native FLAC stream ("fLaC")
#   hls      an HLS manifest ("#EXTM3U"): a playlist, not audio
#   empty    no bytes at all
#   unknown  none of the above
#
# Why this exists: the GStreamer chain on an MTK Kobo decodes MP3 only, and
# `mpegaudioparse` fed an AAC stream does not fail -- it skips what it cannot
# parse, forever, and the pipeline sits in PLAYING making no sound. Radio-Browser's
# codec field is volunteer data and is sometimes wrong, so the bytes are the
# only honest answer.
#
# Calling a stream AAC refuses to play it, so that verdict needs three frames
# in a row; calling it MP3 (or unknown) only lets it through to a decoder that
# would have tried anyway, so two will do. Nothing here can raise: every index
# is bounds-checked against the bytes present.
#
# Portable awk only: no bitwise functions (mawk on Debian has none), so bit
# fields are taken with int() and %. Busybox awk, mawk and gawk all run this.

BEGIN {
    split("32 64 96 128 160 192 224 256 288 320 352 384 416 448", V1L1, " ")
    split("32 48 56 64 80 96 112 128 160 192 224 256 320 384", V1L2, " ")
    split("32 40 48 56 64 80 96 112 128 160 192 224 256 320", V1L3, " ")
    split("32 48 56 64 80 96 112 128 144 160 176 192 224 256", V2L1, " ")
    split("8 16 24 32 40 48 56 64 80 96 112 128 144 160", V2L23, " ")
    split("44100 48000 32000", SR1, " ")
    split("22050 24000 16000", SR2, " ")
    split("11025 12000 8000", SR25, " ")
}

function byte_at(p) { return (p >= 0 && p < N) ? B[p] : -1 }

function starts(p, a, b2, c, d) {
    return byte_at(p) == a && byte_at(p + 1) == b2 && byte_at(p + 2) == c && byte_at(p + 3) == d
}

# Length of the ADTS frame at p, or 0 when there is no valid header there.
function adts_len(p,   b1, sfi, len) {
    if (p + 6 >= N) return 0
    if (B[p] != 255) return 0
    b1 = B[p + 1]
    # 12-bit sync, any MPEG id bit, layer 00, either protection bit.
    if (b1 != 240 && b1 != 241 && b1 != 248 && b1 != 249) return 0
    sfi = int(B[p + 2] / 4) % 16
    if (sfi > 12) return 0
    len = (B[p + 3] % 4) * 2048 + B[p + 4] * 8 + int(B[p + 5] / 32)
    if (len < 7) return 0
    return len
}

# Length of the MPEG audio frame at p, or 0. Sets HDR to the fields that must
# agree between consecutive frames of one stream.
function mpeg_len(p,   b1, b2, version, layer, bri, sri, pad, br, sr) {
    HDR = ""
    if (p + 3 >= N) return 0
    if (B[p] != 255 || B[p + 1] < 224) return 0
    b1 = B[p + 1]
    b2 = B[p + 2]
    version = int(b1 / 8) % 4      # 0 = 2.5, 1 = reserved, 2 = MPEG-2, 3 = MPEG-1
    layer = int(b1 / 2) % 4        # 0 = reserved (ADTS lives here), 1 = III, 2 = II, 3 = I
    bri = int(b2 / 16)
    sri = int(b2 / 4) % 4
    pad = int(b2 / 2) % 2
    if (version == 1 || layer == 0 || bri == 0 || bri == 15 || sri == 3) return 0

    if (version == 3) {
        sr = SR1[sri + 1]
        if (layer == 3) br = V1L1[bri]
        else if (layer == 2) br = V1L2[bri]
        else br = V1L3[bri]
    } else {
        sr = (version == 2) ? SR2[sri + 1] : SR25[sri + 1]
        br = (layer == 3) ? V2L1[bri] : V2L23[bri]
    }
    HDR = version ":" layer ":" sri
    if (layer == 3) return (int(12 * br * 1000 / sr) + pad) * 4
    if (layer == 1 && version != 3) return int(72 * br * 1000 / sr) + pad
    return int(144 * br * 1000 / sr) + pad
}

function classify(   start, i, l1, l2, first) {
    if (N == 0) return "empty"
    start = 0
    # A UTF-8 byte-order mark in front of a text manifest.
    if (byte_at(0) == 239 && byte_at(1) == 187 && byte_at(2) == 191) start = 3
    if (starts(start, 35, 69, 88, 84) && byte_at(start + 4) == 77 && byte_at(start + 5) == 51 \
        && byte_at(start + 6) == 85) return "hls"
    start = 0

    # An ID3v2 tag in front of the audio: skip it. Its size is four
    # seven-bit bytes; a footer adds ten more.
    if (starts(0, 73, 68, 51, byte_at(3)) && N >= 10) {
        if (B[6] < 128 && B[7] < 128 && B[8] < 128 && B[9] < 128) {
            start = 10 + B[6] * 2097152 + B[7] * 16384 + B[8] * 128 + B[9]
            if (int(B[5] / 16) % 2 == 1) start += 10
            if (start >= N) return "unknown"
        }
    }

    if (starts(start, 79, 103, 103, 83)) return "ogg"
    if (starts(start, 102, 76, 97, 67)) return "flac"
    if (starts(start, 65, 68, 73, 70)) return "aac"
    if (starts(start + 4, 102, 116, 121, 112)) return "mp4"

    # A stream can start mid-frame, so look for the first header that the
    # next one confirms, rather than insisting on one at offset zero.
    for (i = start; i + 3 < N; i++) {
        if (B[i] != 255 || B[i + 1] < 224) continue
        l1 = adts_len(i)
        if (l1 > 0) {
            l2 = adts_len(i + l1)
            if (l2 > 0 && adts_len(i + l1 + l2) > 0) return "aac"
        }
        l1 = mpeg_len(i)
        if (l1 > 0) {
            first = HDR
            if (mpeg_len(i + l1) > 0 && HDR == first) return "mp3"
        }
    }
    return "unknown"
}

{
    N = 0
    for (i = 1; i <= NF; i++) {
        # Anything that is not a byte makes the line unreadable; say so
        # rather than guess.
        if ($i !~ /^[0-9]+$/) { N = -1; break }
        v = $i + 0
        if (v < 0 || v > 255 || v != int(v)) { N = -1; break }
        B[N++] = v
    }
    if (N < 0) print "unknown"
    else print classify()
    for (i = 0; i < NF; i++) delete B[i]
}
